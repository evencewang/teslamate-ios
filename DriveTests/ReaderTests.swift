import XCTest
@testable import Drive

final class ReaderTests: XCTestCase {
    func testOnlyAcceptsBareDNSOrHTTPSOrigins() throws {
        for address in ["Car.Example.org", "https://CAR.example.org:443/", "HTTPS://car.example.org"] {
            XCTAssertEqual(try Reader(address: address, source: .standard).host, "car.example.org")
        }
        for address in ["", "http://car.example.org", "car.example.org:8443", "https://car.example.org//",
                        "https://user@car.example.org", "https://car.example.org#test", "car.example.org?x=1",
                        "car.example.org/settings", "car.example.org%2F", "car.example.org\\@other.test",
                        "car..example.org", "-car.example.org", "car-.example.org", "K.example.org",
                        "127.0.0.1", "127.1", "car.example.org\n", String(repeating: "z", count: 64) + ".org"] {
            XCTAssertThrowsError(try Reader(address: address, source: .history)) {
                XCTAssertEqual($0 as? ReadFailure, .address)
            }
        }
    }

    func testOnlyFixedGETWithAnOptionalAccessCookie() throws {
        for source in Source.allCases {
            let reader = try Reader(address: "car.example.org", source: source)
            let request = try reader.request(token: nil)
            let path = source == .standard ? "/?locale=en" : "/mobile/v1/snapshot"
            XCTAssertEqual(request.url?.absoluteString, "https://car.example.org" + path)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), source == .standard ? "text/html" : "application/json")
            XCTAssertNil(request.httpBody)
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let signed = try reader.request(token: "sample.fake_session.test-2")
            XCTAssertEqual(signed.value(forHTTPHeaderField: "Cookie"), "CF_Authorization=sample.fake_session.test-2")
            for invalid in ["", "fake; another=test", "fake\r\nInjected: value", "fake value"] {
                XCTAssertThrowsError(try reader.request(token: invalid))
            }
        }
    }

    func testSeparatesSignInFromUnexpectedRedirects() async throws {
        let reader = try Reader(address: "car.example.org", source: .history)
        let login = "https://demo.cloudflareaccess.com/cdn-cgi/access/login/car.example.org?test"
        try await check(reader, status: 302, headers: ["Location": login], expect: .failure(.signIn))
        for location in ["https://other.example.org", login.replacing("demo.", with: "fake.demo."),
                         login.replacing("car.example", with: "other.example"), login.replacing("https:", with: "http:")] {
            try await check(reader, status: 302, headers: ["Location": location], expect: .failure(.unsupported))
        }
        for (code, reason) in [(401, ReadFailure.signIn), (403, .signIn), (404, .unsupported), (503, .unavailable)] {
            try await check(reader, status: code, expect: .failure(reason))
        }
    }

    func testRefusesUnexpectedAndOversizeResponses() async throws {
        let standard = try Reader(address: "car.example.org", source: .standard)
        let html = ["Content-Type": "text/html; charset=utf-8"]
        let card = #"<div class="car card"><table><tr><td>Status</td><td>online</td></tr></table></div>"#
        try await check(standard, headers: html, body: card, expect: .success(Snapshot(unit: "km", state: "online")))
        try await check(standard, headers: html, body: card + card, expect: .failure(.multipleVehicles))
        try await check(standard, headers: html, body: "<form>Sign in</form>", expect: .failure(.unsupported))
        try await check(standard, headers: ["Content-Type": "text/html", "Content-Length": "1048577"],
                        body: card, expect: .failure(.unsupported))

        let history = try Reader(address: "car.example.org", source: .history)
        let json = ["Content-Type": "application/json"]
        let days = (1...7).map { Day(day: Date(timeIntervalSince1970: Double($0 * 86400)), km: 5, kWh: 0) }
        let snapshot = Snapshot(unit: "mi", state: "asleep", week: days, trips: [], charges: [], zone: "UTC")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let payload = String(decoding: try encoder.encode(snapshot), as: UTF8.self)
        try await check(history, headers: json, body: payload, expect: .success(snapshot))
        try await check(history, headers: html, body: payload, expect: .failure(.unsupported))
        try await check(history, headers: json, body: "{}", expect: .failure(.unsupported))
        try await check(history, headers: json, body: payload + String(repeating: " ", count: 32768),
                        expect: .failure(.unsupported))
    }

    private func check(_ reader: Reader, status: Int = 200, headers: [String: String] = [:], body: String = "",
                       expect: Result<Snapshot, ReadFailure>, file: StaticString = #filePath, line: UInt = #line) async throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: status, httpVersion: nil, headerFields: headers))
        let stream = AsyncStream<UInt8> { continuation in
            for byte in body.utf8 { continuation.yield(byte) }
            continuation.finish()
        }
        do {
            let result = try await reader.decode(stream, response: response)
            XCTAssertEqual(.success(result), expect, file: file, line: line)
        } catch let failure as ReadFailure {
            XCTAssertEqual(.failure(failure), expect, file: file, line: line)
        }
    }
}
