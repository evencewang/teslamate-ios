import XCTest
import WebKit
@testable import Drive

final class AccessSignInTests: XCTestCase {
    private let resource = URL(string: "https://car.example.org/mobile/v1/snapshot")!
    private let login = URL(string: "https://sample.cloudflareaccess.com/cdn-cgi/access/login/car.example.org?kid=demo")!
    private let verify = URL(string: "https://sample.cloudflareaccess.com/cdn-cgi/access/verify-code/car.example.org")!
    private let callback = URL(string: "https://car.example.org/cdn-cgi/access/authorized?nonce=example")!

    func testEmailCodeFlowForBothSources() {
        for target in [resource, URL(string: "https://car.example.org/?locale=en")!] {
            var policy = AccessPolicy(resource: target)
            XCTAssertEqual(policy.destination(login, method: "GET"), .blocked)
            XCTAssertEqual(policy.destination(target, method: "GET"), .resource)
            XCTAssertEqual(policy.destination(verify, method: "POST"), .blocked)
            XCTAssertEqual(policy.destination(callback, method: "GET"), .blocked)
            XCTAssertEqual(policy.destination(login, method: "GET"), .issuer)
            XCTAssertEqual(policy.destination(verify, method: "POST"), .issuer)
            XCTAssertEqual(policy.destination(verify, method: "GET"), .issuer)
            let exchange = URL(string: "https://sample.cloudflareaccess.com/cdn-cgi/access/callback?code=example")
            XCTAssertEqual(policy.destination(exchange, method: "GET"), .issuer)
            XCTAssertEqual(policy.destination(callback, method: "GET"), .callback)
            XCTAssertEqual(policy.destination(target, method: "GET"), .resource)
        }
    }

    func testRejectsOtherOriginsAndPinsFirstIssuer() {
        var policy = AccessPolicy(resource: resource)
        XCTAssertEqual(policy.destination(resource, method: "GET"), .resource)
        for origin in ["http://sample.cloudflareaccess.com", "https://sample.cloudflareaccess.com.evil.test",
                       "https://evil.test@sample.cloudflareaccess.com", "https://a.b.cloudflareaccess.com",
                       "https://sample.cloudflareaccess.com:444", "https://sample.cloudflareaccess.com@evil.test",
                       "https://notcloudflareaccess.com", "file://sample.cloudflareaccess.com"] {
            let url = URL(string: origin + "/cdn-cgi/access/login/car.example.org")
            XCTAssertEqual(policy.destination(url, method: "GET"), .blocked)
        }
        XCTAssertEqual(policy.destination(login, method: "GET"), .issuer)
        let second = URL(string: "https://other.cloudflareaccess.com/cdn-cgi/access/login/car.example.org")
        XCTAssertEqual(policy.destination(second, method: "GET"), .blocked)
        XCTAssertEqual(policy.destination(verify, method: "PUT"), .blocked)
    }

    func testOnlyAllowsFixedResourceAndAppCallbackGET() {
        var policy = AccessPolicy(resource: resource)
        XCTAssertEqual(policy.destination(resource, method: "GET"), .resource)
        XCTAssertEqual(policy.destination(login, method: "GET"), .issuer)
        for path in ["/", "/settings", "/mobile/v1/snapshot?x=1", "/cdn-cgi/access/logout",
                     "/cdn-cgi/access/authorized/other", "/cdn-cgi/access/%61uthorized"] {
            let url = URL(string: "https://car.example.org" + path)
            XCTAssertEqual(policy.destination(url, method: "GET"), .blocked)
        }
        XCTAssertEqual(policy.destination(resource, method: "POST"), .blocked)
        XCTAssertEqual(policy.destination(callback, method: "POST"), .blocked)
        let invalid = URL(string: "https://car.example.org/settings")!
        var badPolicy = AccessPolicy(resource: invalid)
        XCTAssertEqual(badPolicy.destination(invalid, method: "GET"), .blocked)
    }

    @MainActor func testSignInUsesOnlyTheAppsHttpOnlyCookie() async throws {
        var policy = AccessPolicy(resource: resource)
        _ = policy.destination(resource, method: "GET")
        _ = policy.destination(login, method: "GET")
        let site = WKWebsiteDataStore.nonPersistent()
        for (url, value) in [(login, "sample.team.session"), (resource, "sample.app.session")] {
            let header = "CF_Authorization=\(value); Path=/; Secure; SameSite=None; HttpOnly; Max-Age=3600"
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
            await site.httpCookieStore.setCookie(try XCTUnwrap(cookies.first))
        }
        let cookies = await site.httpCookieStore.allCookies()
        let appCookie = try XCTUnwrap(policy.session(in: cookies))
        XCTAssertTrue(appCookie.isHTTPOnly)
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        let store = DriveStore(vault: vault) { reader, token in
            guard let token else { throw ReadFailure.signIn }
            let request = try reader.request(token: token)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "CF_Authorization=sample.app.session")
            return .demo()
        }
        store.address = "car.example.org"
        store.source = .history
        await store.refresh(interactive: true)
        XCTAssertEqual(store.signInURL, resource)
        await store.refresh(interactive: true, cookie: appCookie)
        XCTAssertNil(store.signInURL)
        XCTAssertEqual(store.reading?.battery, 74)
        XCTAssertEqual(try vault.load()?.validToken, "sample.app.session")
        XCTAssertNil(try vault.load()?.summary?.trips)
    }

    func testOnlyAcceptsCurrentSecureApplicationCookie() throws {
        func cookie(_ domain: String, secure: Bool = true, name: String = "CF_Authorization",
                    path: String = "/", expires: Date = .distantFuture) throws -> HTTPCookie {
            var values: [HTTPCookiePropertyKey: Any] = [
                .domain: domain, .path: path, .name: name, .value: "synthetic.session.example", .expires: expires
            ]
            if secure { values[.secure] = "TRUE" }
            return try XCTUnwrap(HTTPCookie(properties: values))
        }

        var policy = AccessPolicy(resource: resource)
        let app = try cookie("car.example.org")
        let others = try [cookie("sample.cloudflareaccess.com"), cookie(".example.org"),
                          cookie("car.example.org", secure: false), cookie("car.example.org", path: "/admin"),
                          cookie("car.example.org", name: "CF_Session"), cookie("car.example.org", expires: .distantPast)]
        XCTAssertNil(policy.session(in: [app]))
        XCTAssertEqual(policy.destination(resource, method: "GET"), .resource)
        XCTAssertEqual(policy.destination(login, method: "GET"), .issuer)
        XCTAssertNil(policy.session(in: others))
        XCTAssertEqual(policy.session(in: others + [app])?.domain, app.domain)
        XCTAssertNotNil(policy.session(in: [try cookie(".car.example.org")]))
    }
}
