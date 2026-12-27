import CryptoKit
import XCTest
@testable import Drive

final class AtriumLoginTests: XCTestCase {
    private let hosts = AtriumHosts(["DriveHost": "cars.example.org",
                                     "DriveMobileHost": "api.example.org", "DriveLoginHost": "id.example.org"])!

    func testBoundHostsAndCookieIsolation() throws {
        for bad in ["", "https://example.org/", "api.example.org", "id.example.org/a", "other@example.test"] {
            XCTAssertNil(AtriumHosts(["DriveHost": hosts.standard, "DriveMobileHost": hosts.mobile, "DriveLoginHost": bad]))
        }
        let api = try Reader(address: hosts.mobile, source: .history)
        let handle = "atrium:synthetic.handle"
        for req in [try api.request(token: handle), try api.request(token: handle, tripID: 1),
                    try api.controlRequest(FleetRequest(op: "status", car: 1), token: handle),
                    try api.historyRequest(offset: 0, token: handle)] {
            XCTAssertNil(req.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
            XCTAssertFalse(req.url!.absoluteString.contains(handle))
        }
        XCTAssertEqual(try api.request(token: "session").value(forHTTPHeaderField: "Cookie"), "CF_Authorization=session")
    }

    func testSessionProofIncludesOperationAndBothHosts() async throws {
        let login = AtriumLogin(hosts: hosts) { request in
            XCTAssertEqual(request.url?.absoluteString, "https://id.example.org/mobile/v1/account")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Login"), "1")
            return Data(#"{"nonce":"ABCDEFGHIJKLMNOPQRSTUVWXYZ"}"#.utf8)
        }
        let key = P256.Signing.PrivateKey()
        let result = try await login.proof("renew", publicKey: key.publicKey.x963Representation) { message in
            try key.signature(for: message).derRepresentation
        }
        let fields = result.fields
        XCTAssertEqual(Set(fields.keys), ["op", "key", "nonce", "proof"])
        let expected = ["Atrium Drive session v1", hosts.login, hosts.mobile, "renew",
                        key.publicKey.x963Representation.base64EncodedString(), "ABCDEFGHIJKLMNOPQRSTUVWXYZ"]
        XCTAssertEqual(result.message, Data(expected.joined(separator: "\n").utf8))
        let sig = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(Data(base64Encoded: fields["proof"]!)))
        XCTAssertTrue(key.publicKey.isValidSignature(sig, for: result.message))
    }

    @MainActor func testCoalescesRenewalAndInvalidatesLogout() async throws {
        actor Count {
            var value = 0
            func increment() { value += 1 }
        }
        let calls = Count()
        let session = AtriumSession { _ in
            await calls.increment()
            try await Task.sleep(for: .milliseconds(20))
            return AtriumGrant(access: "renewed", expires: .now.addingTimeInterval(300), until: .now.addingTimeInterval(86400))
        }
        session.activate("one")
        async let first = session.access("one")
        async let second = session.access("one")
        let result = try await [first, second]
        XCTAssertEqual(result, ["renewed", "renewed"])
        let count = await calls.value
        XCTAssertEqual(count, 1)
        session.activate(nil)
        do { _ = try await session.access("one"); XCTFail("reused after logout") } catch ReadFailure.signIn {}
    }
}

extension AtriumLoginTests {
    private struct Wire: Sendable {
        let value: String
        var grant: AtriumGrant {
            AtriumGrant(access: value, expires: .now.addingTimeInterval(300), until: .now.addingTimeInterval(86400))
        }
    }

    func testTemporaryRejectionRenewsOneReadAndNeverReplaysWrites() async throws {
        let session = await AtriumSession { _ in Wire(value: "renewed").grant }
        let api = try Reader(address: hosts.mobile, source: .history)
        let handle = "atrium:fixture"
        for method in ["GET", "POST", "PATCH"] {
            await session.activate(handle, grant: Wire(value: "old").grant)
            var r = try api.request(token: handle)
            r.httpMethod = method
            var sent: [String] = []
            do {
                let ok = try await session.authorized(r, handle: handle, host: hosts.mobile) { request in
                    sent.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
                    if sent.count == 1 { throw MobileFailure.rejected }
                    return true
                }
                XCTAssertTrue(ok && method == "GET")
            } catch MobileFailure.notSent {
                XCTAssertNotEqual(method, "GET")
            }
            XCTAssertEqual(sent, method == "GET" ? ["Bearer old", "Bearer renewed"] : ["Bearer old"])
            let next = try await session.access(handle)
            XCTAssertEqual(next, "renewed")
        }
    }

    func testFailureOfTemporaryCredentialsPreservesSessionAndLimitsRetries() async throws {
        let session = await AtriumSession { _ in Wire(value: "renewed").grant }
        let handle = "atrium:fixture"
        await session.activate(handle, grant: Wire(value: "old").grant)
        let req = try Reader(address: hosts.mobile, source: .history).request(token: handle)
        var sent = 0
        do {
            try await session.authorized(req, handle: handle, host: hosts.mobile) { _ in
                sent += 1
                throw MobileFailure.rejected
            }
            XCTFail()
        } catch MobileFailure.notSent {}
        XCTAssertEqual(sent, 2)
        do {
            try await session.authorized(req, handle: handle, host: hosts.login) { _ in
                XCTFail("authorization sent to another origin")
            }
            XCTFail()
        } catch MobileFailure.notSent {}
        let next = try await session.access(handle)
        XCTAssertEqual(next, "renewed")
    }

    @MainActor func testLostSessionAndLostConnectivityDiffer() async throws {
        for revoked in [false, true] {
            let session = AtriumSession { _ in throw revoked ? LoginFailure.expired : LoginFailure.unavailable }
            session.activate("active")
            do { _ = try await session.access("active"); XCTFail() }
            catch ReadFailure.signIn { XCTAssertTrue(revoked) }
            catch ReadFailure.unavailable { XCTAssertFalse(revoked) }
        }
    }

    @MainActor func testNewLoginRequiresApprovedCarAndVerifiedStorage() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete(); AtriumSession.shared.activate(nil) }
        let original = Connection(host: hosts.standard, source: .history, token: "before", expires: .now.addingTimeInterval(900))
        try vault.save(original)
        let store = DriveStore(vault: vault)
        let grant = Wire(value: "short").grant
        do {
            try await store.installAtrium(handle: "atrium:fake", grant: grant, hosts: hosts) { _, _ in .demo() }
            XCTFail("accepted missing owner or car")
        } catch LoginFailure.connection {}
        XCTAssertEqual(try vault.load(), original)
        XCTAssertNil(AtriumSession.shared.expiry("atrium:fake"))
        try await store.installAtrium(handle: "atrium:fake", grant: grant, hosts: hosts) { _, _ in
            var snap = Snapshot.demo()
            snap.hasArchive = true
            snap.archiveScope = String(repeating: "a", count: 64)
            snap.controlsCarID = 4
            return snap
        }
        let saved = try XCTUnwrap(vault.load())
        XCTAssertEqual(saved.host, hosts.mobile)
        XCTAssertEqual(saved.validToken, "atrium:fake")
        XCTAssertEqual(saved.expires, grant.until)
        XCTAssertNil(saved.summary?.controlsCarID)
        XCTAssertNil(saved.summary?.status)
        XCTAssertFalse(store.needsSignIn)
    }

    @MainActor func testLogoutWhileRenewingCannotActivateOldResult() async throws {
        let session = AtriumSession { _ in
            try? await Task.sleep(for: .milliseconds(100))
            return Wire(value: "old").grant
        }
        session.activate("first")
        let old = Task { try await session.access("first") }
        await Task.yield()
        session.activate("second", grant: Wire(value: "current").grant)
        do { _ = try await old.value; XCTFail("old session returned") } catch {}
        let value = try await session.access("second")
        XCTAssertEqual(value, "current")
    }
}
