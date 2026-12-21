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

    func testOnlyCompletedHistoryPricesCanBeSubmittedInIntegerCents() throws {
        let reader = try Reader(address: "cars.example.org", source: .history)
        let standard = try Reader(address: reader.host, source: .standard)
        var charge = Charge(start: Date(timeIntervalSince1970: 1_704_067_200.123456), minutes: 30,
                            kWh: 12, from: 10, to: 40, id: 7, seconds: 1800)
        let request = try reader.costRequest(charge, cents: 1099, token: "fake")
        XCTAssertEqual(request.url, reader.url)
        XCTAssertEqual(request.httpMethod, "PATCH")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Cost"), "CAD")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "CF_Authorization=fake")
        XCTAssertFalse(request.httpShouldHandleCookies)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? NSDictionary)
        XCTAssertEqual(fields, ["chargeID": 7, "startMicros": 1_704_067_200_123456,
                                "previousCents": NSNull(), "totalCents": 1099] as NSDictionary)
        XCTAssertThrowsError(try standard.costRequest(charge, cents: 0, token: "fake"))
        XCTAssertThrowsError(try reader.costRequest(charge, cents: 10, token: nil))
        XCTAssertThrowsError(try reader.costRequest(charge, cents: -1, token: "fake"))
        XCTAssertThrowsError(try reader.costRequest(charge, cents: 1_000_000, token: "fake"))
        charge.cost = 2.29
        let update = try reader.costRequest(charge, cents: 0, token: "fake")
        let edit = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(update.httpBody)) as? [String: Int])
        XCTAssertEqual(edit["previousCents"], 229)
        XCTAssertEqual(edit["totalCents"], 0)
        XCTAssertTrue(charge.hasWholeCentCost)
        charge.cost = 1.234
        XCTAssertFalse(charge.hasWholeCentCost)
        XCTAssertThrowsError(try reader.costRequest(charge, cents: 123, token: "fake"))
        charge.cost = 2.29
        charge.id = nil
        XCTAssertThrowsError(try reader.costRequest(charge, cents: 10, token: "fake"))
    }

    func testOnlyTheApprovedResponseConfirmsSave() throws {
        let reader = try Reader(address: "cars.example.org", source: .history)
        func response(_ status: Int) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: status, httpVersion: nil, headerFields: [:]))
        }
        XCTAssertNoThrow(try reader.confirmCost(response(204)))
        for (code, error) in [(409, CostFailure.conflict), (302, .signIn), (403, .signIn),
                              (200, .unconfirmed), (503, .unconfirmed), (405, .unavailable)] {
            XCTAssertThrowsError(try reader.confirmCost(response(code))) { XCTAssertEqual($0 as? CostFailure, error) }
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
        var owner = snapshot
        owner.editCosts = true
        try await check(history, headers: ["Content-Type": "application/json", "X-Drive-Cost": "CAD"],
                        body: payload, expect: .success(owner))
        XCTAssertNil(owner.summary.editCosts)
        let scope = String(repeating: "a", count: 64)
        var archive = snapshot
        archive.hasArchive = true
        archive.archiveScope = scope
        archive.hasAdvice = true
        try await check(history, headers: ["Content-Type": "application/json", "X-Drive-Archive": "1",
                                           "X-Drive-Scope": scope, "X-Drive-Advice": "1"], body: payload, expect: .success(archive))
        XCTAssertNil(archive.summary.archiveScope)
        XCTAssertNil(archive.summary.hasAdvice)
        let legacy = archive
        archive.hasAnalysis = true
        try await check(history, headers: ["Content-Type": "application/json", "X-Drive-Archive": "1",
                                           "X-Drive-Scope": scope, "X-Drive-Advice": "1", "X-Drive-Analysis": "1"],
                        body: payload, expect: .success(archive))
        XCTAssertNil(archive.summary.hasAnalysis)
        try await check(history, headers: ["Content-Type": "application/json", "X-Drive-Archive": "1",
                                           "X-Drive-Scope": scope, "X-Drive-Advice": "1", "X-Drive-Reanalyze": "1"],
                        body: payload, expect: .success(legacy))
        archive.canReanalyze = true
        try await check(history, headers: ["Content-Type": "application/json", "X-Drive-Archive": "1",
                                           "X-Drive-Scope": scope, "X-Drive-Advice": "1", "X-Drive-Analysis": "1",
                                           "X-Drive-Reanalyze": "1"], body: payload, expect: .success(archive))
        XCTAssertNil(archive.summary.canReanalyze)
        try await check(history, headers: ["Content-Type": "application/json", "X-Drive-Analysis": "1"],
                        body: payload, expect: .success(snapshot))
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(archive)))
        try await check(history, headers: ["Content-Type": "application/json", "X-Drive-Archive": "1",
                                           "X-Drive-Scope": "bad", "X-Drive-Advice": "1"], body: payload, expect: .success(snapshot))
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(owner)))
        try await check(history, headers: html, body: payload, expect: .failure(.unsupported))
        try await check(history, headers: json, body: "{}", expect: .failure(.unsupported))
        try await check(history, headers: json, body: payload + String(repeating: " ", count: 32768),
                        expect: .failure(.unsupported))
    }

    func testRouteRequestsStayOnTheProtectedOrigin() async throws {
        let history = try Reader(address: "car.example.org", source: .history)
        let request = try history.request(token: "sample.test", tripID: 7)
        XCTAssertEqual(request.url?.absoluteString, "https://car.example.org/drive/7/gpx")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "CF_Authorization=sample.test")
        XCTAssertNil(request.httpBody)
        for id in [-1, 0, Int.max] {
            XCTAssertThrowsError(try history.request(token: "sample", tripID: id))
        }
        XCTAssertThrowsError(try history.request(token: "bad; name=value", tripID: 7))
        let standard = try Reader(address: "car.example.org", source: .standard)
        XCTAssertThrowsError(try standard.request(token: "sample", tripID: 7))
        await fails(.signIn) { try await history.route(tripID: 7, token: nil) }
        await fails(.signIn) { try await standard.lastPosition(token: nil) }
    }

    func testGPXKeepsOnlyTrackCoordinatesInOrder() async throws {
        let points = try await route("""
            <?xml version="1.0"?>
            <gpx xmlns="http://www.topografix.com/GPX/1/1" version="1.1" creator="TeslaMate">
              <trk><name>2030-01-01T00:00:00Z</name><trkseg>
                <trkpt lat="0" lon="-0.25"><ele>12</ele><time>2030-01-01T00:00:00Z</time></trkpt>
                <trkpt lat="0.5" lon="0"><time>2030-01-01T00:05:00Z</time></trkpt>
              </trkseg></trk>
            </gpx>
            """)
        XCTAssertEqual(points, [TrackPoint(latitude: 0, longitude: -0.25), TrackPoint(latitude: 0.5, longitude: 0)])
        let empty = try await route("<gpx><trk><trkseg/></trk></gpx>")
        XCTAssertTrue(empty.isEmpty)
    }

    func testLongGPXRetainsEndpointsAndSharpBend() async throws {
        let track = (0...4096).map { i in
            #"<trkpt lat="\#(i == 2050 ? 1 : 0)" lon="\#(Double(i) / 4096)"/>"#
        }.joined()
        let points = try await route("<gpx><trk><trkseg>\(track)</trkseg></trk></gpx>")
        XCTAssertLessThanOrEqual(points.count, 2048)
        XCTAssertEqual(points.first, TrackPoint(latitude: 0, longitude: 0))
        XCTAssertEqual(points.last, TrackPoint(latitude: 0, longitude: 1))
        XCTAssertTrue(points.contains { $0.latitude == 1 })
    }

    func testRejectsUnsafeAndMalformedRoutes() async {
        for bad in ["<script/>", "<trkpt lat='nan' lon='0'/>", "<trkpt lat='0' lon='inf'/>",
                    "<trkpt lat='-91' lon='0'/>", "<trkpt lat='0' lon='181'/>", "<trkpt lat='1'/>",
                    "<trkpt", "</trkseg><trkseg>", "<?xml-stylesheet href='ignored'?>"] {
            await fails(.unsupported) { try await route("<gpx><trk><trkseg>\(bad)</trkseg></trk></gpx>") }
        }
        let xml = "<gpx><trk><trkseg/></trk></gpx>"
        await fails(.unsupported) { try await route("<!DOCTYPE gpx SYSTEM 'https://example.invalid/'>\(xml)") }
        await fails(.unsupported) { try await route(xml, host: "other.example.org") }
        await fails(.unsupported) { try await route(xml, headers: ["Content-Type": "text/html"]) }
        await fails(.unsupported) { try await route(xml, headers: ["Content-Length": "16777217"]) }
        for code in [401, 403] { await fails(.signIn) { try await route("", status: code) } }
        let login = "https://demo.cloudflareaccess.com/cdn-cgi/access/login/car.example.org"
        await fails(.signIn) { try await route("", status: 302, headers: ["Location": login]) }
        await fails(.unsupported) { try await route("", status: 302, headers: ["Location": "https://other.example.org"]) }
    }

    func testPositionIsOnlyReadExplicitlyFromOneDashboard() async throws {
        let reader = try Reader(address: "car.example.org", source: .standard)
        let headers = ["Content-Type": "text/html"]
        let response = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: 200, httpVersion: nil, headerFields: headers))
        func page(_ value: String) -> String {
            """
            <div class="car card"><input id="position_1" type="text" value="\(value)" class="is-hidden" disabled>
            <table><tr><td>Status</td><td>asleep</td></tr></table></div>
            """
        }
        let body = page("-0.5,0.75,180")
        try await check(reader, headers: headers, body: body, expect: .success(Snapshot(unit: "km", state: "asleep")))
        let point = try await reader.decodePosition(bytes(body), response: response)
        XCTAssertEqual(point, TrackPoint(latitude: -0.5, longitude: 0.75))
        let missing = try await reader.decodePosition(bytes(page(",,")), response: response)
        XCTAssertNil(missing)
        for invalid in ["90.1,0,0", "0,-181,0", "nan,0,0", "0,0", "0,,"] {
            await fails(.unsupported) { try await reader.decodePosition(bytes(page(invalid)), response: response) }
        }
        await fails(.multipleVehicles) { try await reader.decodePosition(bytes(body + body), response: response) }
    }

    private func route(_ body: String, host: String = "car.example.org", status: Int = 200,
                       headers: [String: String] = [:]) async throws -> [TrackPoint] {
        let reader = try Reader(address: "car.example.org", source: .history)
        let url = try XCTUnwrap(URL(string: "https://\(host)/drive/7/gpx"))
        let fields = headers.merging(["Content-Type": "application/xml; charset=utf-8"]) { first, _ in first }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields))
        return try await reader.decodeRoute(bytes(body), response: response, tripID: 7)
    }

    private func fails<T>(_ expected: ReadFailure, file: StaticString = #filePath, line: UInt = #line,
                          _ read: () async throws -> T) async {
        do {
            _ = try await read()
            XCTFail("Expected request to fail", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ReadFailure, expected, file: file, line: line)
        }
    }

    private func bytes(_ body: String) -> AsyncStream<UInt8> {
        AsyncStream { continuation in
            for byte in body.utf8 { continuation.yield(byte) }
            continuation.finish()
        }
    }

    private func check(_ reader: Reader, status: Int = 200, headers: [String: String] = [:], body: String = "",
                       expect: Result<Snapshot, ReadFailure>, file: StaticString = #filePath, line: UInt = #line) async throws {
        let response = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: status, httpVersion: nil, headerFields: headers))
        do {
            let result = try await reader.decode(bytes(body), response: response)
            XCTAssertEqual(.success(result), expect, file: file, line: line)
        } catch let failure as ReadFailure {
            XCTAssertEqual(.failure(failure), expect, file: file, line: line)
        }
    }
}
