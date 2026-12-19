import XCTest
@testable import Drive

final class FleetStoreTests: XCTestCase {
    private let state = String(repeating: "a", count: 43)
    private var oauth: String {
        "https://auth.tesla.com/oauth2/v3/authorize?client_id=fixture&response_type=code&state=" + state +
        "&redirect_uri=https%3A%2F%2Fkeys.example.org%2Foauth%2Ftesla%2Fcallback" +
        "&scope=openid+offline_access+vehicle_cmds+vehicle_charging_cmds"
    }

    func testLoginAndCallbackValidateEveryTarget() throws {
        func start(_ url: String) throws -> (URL, String) {
            try FleetOAuth.authorize(FleetReply(linked: false, domain: "keys.example.org", url: url))
        }
        XCTAssertEqual(try start(oauth).1, state)
        for invalid in [oauth + "&state=" + state, oauth + "&client_id=other",
                        oauth.replacingOccurrences(of: "keys.example.org", with: "other.example.org"),
                        oauth.replacingOccurrences(of: "auth.tesla.com", with: "auth.tesla.com.example.org"),
                        oauth.replacingOccurrences(of: "vehicle_cmds", with: "vehicle_location"),
                        oauth.replacingOccurrences(of: "https://", with: "http://")] {
            XCTAssertThrowsError(try start(invalid))
        }
        let url = "atriumdrive://fleet/callback?state=" + state + "&code=sample%2Bcode"
        XCTAssertEqual(try FleetOAuth.code(from: XCTUnwrap(URL(string: url)), state: state), "sample+code")
        for invalid in [url + "&code=extra", url + "#more", url.replacingOccurrences(of: state, with: "wrong"),
                        url.replacingOccurrences(of: "fleet", with: "other"),
                        url.replacingOccurrences(of: "code=", with: "error=")] {
            XCTAssertThrowsError(try FleetOAuth.code(from: XCTUnwrap(URL(string: invalid)), state: state))
        }
    }

    func testRequestCannotTargetAnotherHostOrStandardSource() throws {
        let action = FleetRequest(op: "prepare", car: 1, action: "lock", value: 0)
        let reader = try Reader(address: "cars.example.org", source: .history)
        let request = try reader.controlRequest(action, token: "synthetic")
        XCTAssertEqual(request.url?.absoluteString, "https://cars.example.org/mobile/v1/controls")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "CF_Authorization=synthetic")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertThrowsError(try reader.controlRequest(action, token: "bad\r\n"))
        let standard = try Reader(address: reader.host, source: .standard)
        XCTAssertThrowsError(try standard.controlRequest(action, token: "synthetic"))
        XCTAssertNil(Snapshot(unit: "km", state: "online", controlsCarID: 1).summary.controlsCarID)
    }

    @MainActor func testDemoNeverContactsAService() async {
        let store = DriveStore(vault: Vault(account: UUID().uuidString))
        store.demo()
        let fleet = FleetStore(store) { _, _, _ in XCTFail("Demo contacted a service"); throw FleetFailure.unavailable }
        await fleet.loadStatus()
        await fleet.send("unlock")
        XCTAssertEqual(fleet.message, "Simulated. No command sent.")
    }

    @MainActor func testLinkPairingAndDisconnectionOnlyUseExplicitRequests() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        let snapshot = Snapshot(unit: "km", state: "online", controlsCarID: 7)
        try vault.save(Connection(host: "cars.example.org", source: .history, token: "test", expires: .distantFuture))
        let store = DriveStore(vault: vault) { _, _ in snapshot }
        await store.refresh()
        var calls = [String]()
        let nonce = String(repeating: "q", count: 26)
        let fleet = FleetStore(store) { _, req, _ in
            calls.append(req.op)
            XCTAssertEqual(req.car, 7)
            let host = "keys.example.org"
            switch req.op {
            case "start":
                return FleetReply(linked: false, domain: host, url: self.oauth)
            case "finish":
                XCTAssertEqual(req.code, "a+b")
                XCTAssertEqual(req.state, self.state)
                return FleetReply(linked: true, requiresPairing: true, domain: host)
            case "prepare", "command":
                XCTAssertEqual(req.action, "temperature")
                XCTAssertEqual(req.value, 215)
                XCTAssertEqual(req.nonce, req.op == "command" ? nonce : nil)
                return FleetReply(linked: true, domain: host, nonce: nonce)
            case "disconnect":
                return FleetReply(linked: false, domain: host)
            default:
                XCTFail("Unexpected request")
                throw FleetFailure.unavailable
            }
        }
        await fleet.send("temperature", value: 215)
        await fleet.connect { _ in throw FleetFailure.cancelled }
        XCTAssertFalse(fleet.linked)
        XCTAssertEqual(calls, ["start"])
        await fleet.connect { url in
            XCTAssertEqual(url.absoluteString, self.oauth)
            return try XCTUnwrap(URL(string: "atriumdrive://fleet/callback?state=" + self.state + "&code=a%2Bb"))
        }
        XCTAssertTrue(fleet.linked && fleet.requiresPairing)
        XCTAssertEqual(fleet.pairingURL?.absoluteString, "https://www.tesla.com/_ak/keys.example.org")
        XCTAssertEqual(calls, ["start", "start", "finish"])
        await fleet.send("temperature", value: 215)
        XCTAssertFalse(fleet.requiresPairing)
        await fleet.disconnect()
        await fleet.send("temperature", value: 215)
        XCTAssertFalse(fleet.linked)
        XCTAssertNil(fleet.pairingURL)
        XCTAssertEqual(calls, ["start", "start", "finish", "prepare", "command", "disconnect"])
        XCTAssertEqual(store.reading, snapshot)
    }

    @MainActor func testNoAutomaticRetryOrFleetReadAndLimitsLeaveDashboardIntact() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        var sample = Snapshot.demo()
        sample.controlsCarID = 1
        let connection = Connection(host: "cars.example.org", source: .history, token: "test",
                                    expires: .distantFuture, summary: sample.summary, checkedAt: .now)
        try vault.save(connection)
        let store = DriveStore(vault: vault) { _, _ in sample }
        await store.refresh()
        let shared = try XCTUnwrap(store.fleet)
        await store.refresh()
        XCTAssertTrue(store.fleet === shared)
        var calls = [String]()
        var issue = "billing"
        let fleet = FleetStore(store) { reader, req, token in
            XCTAssertEqual(reader.host, connection.host)
            XCTAssertEqual(token, "test")
            XCTAssertEqual(req.car, 1)
            calls.append(req.op)
            if req.op == "command" {
                XCTAssertEqual(req.action, "chargeStop")
                XCTAssertEqual(req.nonce, String(repeating: "x", count: 26))
                throw FleetFailure.response(issue, issue == "rateLimited" ? 90 : 0)
            }
            return FleetReply(linked: true, domain: "keys.example.org", nonce: String(repeating: "x", count: 26))
        }
        XCTAssertTrue(calls.isEmpty)
        await fleet.loadStatus()
        XCTAssertEqual(calls, ["status"])
        await fleet.send("chargeStop")
        XCTAssertEqual(fleet.message, FleetStore.feedback("billing"))
        issue = "unconfirmed"
        await fleet.send("chargeStop")
        await fleet.loadStatus()
        await fleet.send("chargeStop")
        XCTAssertTrue(fleet.unconfirmed)
        XCTAssertEqual(fleet.message, FleetStore.feedback("unconfirmed"))
        XCTAssertEqual(calls.count, 5)
        fleet.acknowledge()
        XCTAssertFalse(fleet.unconfirmed)
        issue = "rateLimited"
        await fleet.send("chargeStop")
        XCTAssertEqual(fleet.message, FleetStore.feedback("rateLimited"))
        XCTAssertGreaterThan(try XCTUnwrap(fleet.retryAt).timeIntervalSinceNow, 85)
        await fleet.send("chargeStop")
        XCTAssertEqual(calls, ["status","prepare","command","prepare","command","prepare","command"])
        XCTAssertEqual(store.reading, sample)
        XCTAssertNil(try vault.load()?.summary?.controlsCarID)
        store.disconnect()
        XCTAssertNil(store.fleet)
    }
}
