import AuthenticationServices
import CryptoKit
import LocalAuthentication
import XCTest
@testable import Drive

private let keyID = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
private let nonce = "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8"
private let state = String(repeating: "a", count: 43)
private let oauth = "https://auth.tesla.com/oauth2/v3/authorize?client_id=fixture&response_type=code&state=" + state +
    "&redirect_uri=https%3A%2F%2Fkeys.example.org%2Foauth%2Ftesla%2Fcallback" +
    "&scope=openid+offline_access+vehicle_cmds+vehicle_charging_cmds"

@MainActor private final class Fixture {
    var localID: String? = keyID
    var linked = true
    var calls = [FleetRequest]()
    var messages = [Data]()
    var reasons = [String]()
    var beforeSigning: (() async throws -> Void)?
    var edit: ((FleetRequest, inout FleetReply) -> Void)?
    var loseReply: String?
    var operations: [String] { calls.map(\.op) }
    private var challenge: FleetReply?

    func client(_ store: DriveStore) -> FleetStore {
        FleetStore(store, identifier: { self.localID }, provision: {
            self.localID = keyID
            return keyID
        }, sign: { message, reason in
            self.messages.append(message)
            self.reasons.append(reason)
            try await self.beforeSigning?()
            return Data([1, 2, 3])
        }) { reader, req, token in
            XCTAssertEqual(reader.host, "cars.example.org")
            XCTAssertEqual(token, "test")
            XCTAssertEqual(req.car, 7)
            self.calls.append(req)
            if req.op == "finish" { self.linked = true }
            if req.op == "disconnect" { self.linked = false }
            var reply = FleetReply(linked: self.linked, wakeSupported: true, domain: "keys.example.org", keyID: keyID)
            switch req.op {
            case "status":
                XCTAssertNil(req.signature)
            case "challenge":
                XCTAssertNil(req.state)
                XCTAssertNil(req.code)
                XCTAssertNil(req.nonce)
                XCTAssertNil(req.signature)
                if req.purpose != "command" {
                    XCTAssertNil(req.action)
                    XCTAssertNil(req.value)
                }
                reply.nonce = nonce
                reply.expires = Int(Date.now.timeIntervalSince1970) + 30
                self.challenge = reply
            case "start", "finish", "command", "disconnect":
                let previous = try XCTUnwrap(self.calls.dropLast().last)
                XCTAssertEqual(previous.purpose, req.op)
                XCTAssertEqual(previous.action, req.action)
                XCTAssertEqual(previous.value, req.value)
                XCTAssertNil(req.purpose)
                XCTAssertEqual(req.nonce, nonce)
                XCTAssertEqual(req.signature, "AQID")
                let ticket = try XCTUnwrap(self.challenge)
                XCTAssertEqual(self.messages.last, try req.approvalMessage(host: reader.host, challenge: ticket))
                self.challenge = nil
                if req.op == "start" { reply.url = oauth }
                if req.op == "finish" {
                    XCTAssertEqual(req.state, state)
                    XCTAssertEqual(req.code, "a+b")
                    reply.requiresPairing = true
                }
            default:
                XCTFail("Unexpected operation")
            }
            self.edit?(req, &reply)
            if self.loseReply == req.op { throw FleetFailure.unavailable }
            return reply
        }
    }
}

final class FleetStoreTests: XCTestCase {
    private let vault = Vault(account: UUID().uuidString)

    override func tearDownWithError() throws {
        try vault.delete()
    }

    @MainActor private func dashboard(car: @escaping () -> Int = { 7 }) async throws -> DriveStore {
        try vault.save(Connection(host: "cars.example.org", source: .history, token: "test", expires: .distantFuture))
        let store = DriveStore(vault: vault) { _, _ in Snapshot(unit: "km", state: "online", controlsCarID: car()) }
        await store.refresh()
        return store
    }

    @MainActor func testStatusRefreshIsReadOnlyAndBoundToCurrentVehicle() async throws {
        try vault.save(Connection(host: "cars.example.org", source: .history, token: "test", expires: .distantFuture))
        var attempts = 0
        let store = DriveStore(vault: vault) { reader, token in
            attempts += 1
            let request = try reader.request(token: token)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/mobile/v1/snapshot")
            if attempts == 3 { throw ReadFailure.offline }
            if attempts == 5 { throw ReadFailure.signIn }
            return Snapshot(unit: "km", state: "asleep", controlsCarID: attempts < 4 ? 7 : 8,
                            status: VehicleStatus(locked: attempts == 1))
        }
        await store.refresh()
        let first = try XCTUnwrap(store.fleet)
        XCTAssertTrue(store.controlsReading(for: first)?.lastKnown.locked == true)
        await store.refreshControls(for: first)
        XCTAssertEqual(store.controlsReading(for: first)?.lastKnown.locked, false)
        XCTAssertNil(try vault.load()?.summary?.status)
        let checked = store.checkedAt
        await store.refreshControls(for: first)
        XCTAssertNotNil(store.message)
        XCTAssertEqual(store.checkedAt, checked)
        await store.refreshControls(for: first)
        XCTAssertNil(store.controlsReading(for: first))
        await store.refreshControls(for: first)
        XCTAssertEqual(attempts, 4)
        let second = try XCTUnwrap(store.fleet)
        await store.refreshControls(for: second)
        XCTAssertTrue(store.needsSignIn)
        XCTAssertNil(store.controlsReading(for: second))
        XCTAssertNil(store.reading?.status)
        XCTAssertEqual(attempts, 5)
    }

    private func report(state: String = "online", locked: Bool? = nil, feedAt: Date? = nil) -> Snapshot {
        Snapshot(unit: "km", state: state, status: VehicleStatus(state: state, locked: locked, feedAt: feedAt))
    }

    @MainActor func testAcceptedCommandDoesNotInventAChange() async throws {
        try vault.save(Connection(host: "cars.example.org", source: .history, token: "test", expires: .distantFuture))
        let store = DriveStore(vault: vault) { _, _ in
            Snapshot(unit: "km", state: "online", controlsCarID: 7, status: VehicleStatus(locked: true))
        }
        await store.refresh()
        let server = Fixture()
        let fleet = server.client(store)
        await fleet.loadStatus()
        await fleet.send("unlock")
        XCTAssertEqual(store.reading?.lastKnown.locked, true)
        let sent = try XCTUnwrap(fleet.sentAt)
        await fleet.loadStatus()
        XCTAssertEqual(fleet.sentAt, sent)
        XCTAssertTrue(fleet.awaitingStatus)
        XCTAssertTrue(fleet.message?.contains("Waiting") == true)
        fleet.observe(report(locked: false, feedAt: sent.addingTimeInterval(-1)))
        XCTAssertTrue(fleet.message?.contains("Waiting") == true)
        fleet.observe(report(locked: true, feedAt: sent.addingTimeInterval(1)))
        XCTAssertTrue(fleet.message?.contains("Waiting") == true)
        fleet.observe(report(locked: false, feedAt: sent.addingTimeInterval(1)))
        XCTAssertNil(fleet.message)
        XCTAssertFalse(fleet.awaitingStatus)
        XCTAssertEqual(server.operations, ["status", "challenge", "command", "status"])
    }

    @MainActor func testCommandWaitEndsAndNeverResurfacesAfterUncertainty() async throws {
        try vault.save(Connection(host: "cars.example.org", source: .history, token: "test", expires: .distantFuture))
        let store = DriveStore(vault: vault) { _, _ in
            Snapshot(unit: "km", state: "online", controlsCarID: 7, status: VehicleStatus(locked: true))
        }
        await store.refresh()
        let server = Fixture()
        let fleet = server.client(store)
        await fleet.loadStatus()
        await fleet.send("unlock")
        let first = try XCTUnwrap(fleet.sentAt)
        fleet.finishCommandWait(sent: first.addingTimeInterval(-1))
        XCTAssertTrue(fleet.awaitingStatus)
        fleet.finishCommandWait(sent: first)
        XCTAssertFalse(fleet.awaitingStatus)
        XCTAssertTrue(fleet.message?.contains("No matching update") == true)
        XCTAssertEqual(store.reading?.lastKnown.locked, true)
        await fleet.send("unlock")
        XCTAssertTrue(fleet.awaitingStatus)
        server.loseReply = "command"
        await fleet.send("trunk")
        XCTAssertTrue(fleet.unconfirmed)
        XCTAssertNil(fleet.sentAt)
        let reopened = server.client(store)
        XCTAssertTrue(reopened.unconfirmed)
        reopened.acknowledge()
        XCTAssertNil(store.pendingControl)
        fleet.acknowledge()
        XCTAssertNil(fleet.message)
        XCTAssertNil(store.pendingControl)
        XCTAssertFalse(fleet.awaitingStatus)
        XCTAssertEqual(server.operations.filter { $0 == "command" }.count, 3)
    }

    @MainActor func testLostLinkRepliesRequireLocalStatusWithoutResubmission() async throws {
        let store = try await dashboard()
        let server = Fixture()
        server.linked = false
        let fleet = server.client(store)
        await fleet.loadStatus()
        server.loseReply = "finish"
        await fleet.connect { _ in
            try XCTUnwrap(URL(string: "atriumdrive://fleet/callback?state=" + state + "&code=a%2Bb"))
        }
        XCTAssertTrue(server.linked)
        XCTAssertFalse(fleet.deviceReady)
        XCTAssertTrue(fleet.message?.contains("Check connection") == true)
        await fleet.loadStatus()
        XCTAssertTrue(fleet.linked)
        server.loseReply = "disconnect"
        await fleet.disconnect()
        XCTAssertFalse(server.linked)
        XCTAssertFalse(fleet.deviceReady)
        await fleet.loadStatus()
        XCTAssertFalse(fleet.linked)
        XCTAssertTrue(fleet.deviceReady)
        XCTAssertEqual(server.operations, ["status", "challenge", "start", "challenge", "finish", "status",
                                           "challenge", "disconnect", "status"])
    }

    @MainActor func testExpiredSessionRetainsUncertainDeliveryOnlyForTheSameCar() async throws {
        for target in [7, 8] {
            var car = 7
            let store = try await dashboard { car }
            let server = Fixture()
            let fleet = server.client(store)
            await fleet.loadStatus()
            server.edit = { request, _ in
                if request.op == "command" { store.rejectedSession("test") }
            }
            await fleet.send("trunk")
            XCTAssertTrue(fleet.unconfirmed)
            XCTAssertNil(store.connection?.validToken)
            car = target
            let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "cars.example.org", .path: "/",
                .name: "CF_Authorization", .value: "replacement", .secure: "TRUE"]))
            await store.refresh(cookie: cookie)
            let restored = try XCTUnwrap(store.fleet)
            XCTAssertEqual(restored.unconfirmed, target == 7)
            if target == 7 {
                XCTAssertEqual(restored.message, FleetStore.feedback("unconfirmed"))
                restored.acknowledge()
                XCTAssertNil(store.pendingControl)
            }
            XCTAssertEqual(server.operations, ["status", "challenge", "command"])
            store.disconnect()
            XCTAssertNil(store.pendingControl)
        }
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
        let action = FleetRequest(op: "challenge", car: 1, action: "lock", value: 0, purpose: "command")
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

    func testCanonicalApprovalBytesAgreeWithServer() throws {
        let ticket = FleetReply(linked: false, domain: "keys.example.org", keyID: keyID, nonce: nonce, expires: 1_900_000_000)
        let finish = FleetRequest(op: "finish", car: 7, state: state, code: "a+b")
        let command = FleetRequest(op: "command", car: 7, action: "temperature", value: 215)
        let prefix = "Atrium Drive approval v1\ncars.example.org\nkeys.example.org\n\(keyID)\n\(nonce)\n1900000000\n7\n"
        let bytes = try finish.approvalMessage(host: "cars.example.org", challenge: ticket)
        XCTAssertEqual(bytes, Data((prefix + "finish\n\n0\nflBVpOZILnS9S5JfAE5m26YJCGgLMd9KtfbvmLflgKQ=").utf8))
        XCTAssertEqual(Data(SHA256.hash(data: bytes)).base64EncodedString(), "SZq87NLr9lzt5H+itfVq6AggVak7ujxwgM2O5pdx+9Y=")
        let action = try command.approvalMessage(host: "cars.example.org", challenge: ticket)
        XCTAssertEqual(action, Data((prefix + "command\ntemperature\n215\n-").utf8))
        XCTAssertEqual(Data(SHA256.hash(data: action)).base64EncodedString(), "zCLfG0hTBNTtBpojw3cE21l8i3mvyYCql0pp88mF45s=")
    }

    @MainActor func testDemoNeverContactsAServiceOrUsesAKey() async {
        let store = DriveStore(vault: vault)
        store.demo()
        let fleet = FleetStore(store, identifier: { XCTFail("Demo inspected the phone"); return nil },
                               provision: { XCTFail("Demo enrolled a phone"); throw FleetFailure.unavailable },
                               sign: { _, _ in XCTFail("Demo signed an action"); throw FleetFailure.unavailable }) {
            _, _, _ in XCTFail("Demo contacted a service"); throw FleetFailure.unavailable
        }
        await fleet.loadStatus()
        await fleet.setupPhone()
        await fleet.send("unlock")
        XCTAssertEqual(fleet.message, "Simulated. No command sent.")
    }

    @MainActor func testSetupIsLocalAndOnlyMatchingStatusEnablesControls() async throws {
        let store = try await dashboard()
        let server = Fixture()
        server.localID = nil
        let fleet = server.client(store)
        await fleet.loadStatus()
        XCTAssertTrue(fleet.needsSetup)
        XCTAssertNil(fleet.phoneID)
        await fleet.setupPhone()
        XCTAssertEqual(fleet.phoneID, keyID)
        XCTAssertTrue(fleet.awaitingPhoneApproval)
        XCTAssertFalse(fleet.needsSetup || fleet.deviceReady)
        await fleet.connect { _ in XCTFail(); throw FleetFailure.cancelled }
        await fleet.send("lock")
        await fleet.disconnect()
        XCTAssertTrue(server.calls.isEmpty)
        for id in [nil, Data(repeating: 9, count: 32).base64EncodedString()] {
            server.edit = { _, result in result.keyID = id }
            await fleet.loadStatus()
            XCTAssertFalse(fleet.deviceReady || fleet.linked)
        }
        server.edit = { _, result in result.domain = "https://invalid.example.org/path" }
        await fleet.loadStatus()
        XCTAssertFalse(fleet.deviceReady)
        server.edit = nil
        await fleet.loadStatus()
        XCTAssertTrue(fleet.deviceReady && fleet.linked)
        server.edit = { _, result in result.domain = "different.example.org" }
        await fleet.loadStatus()
        XCTAssertFalse(fleet.deviceReady || fleet.linked)
        XCTAssertNil(fleet.pairingURL)
        XCTAssertTrue(server.messages.isEmpty)
    }

    @MainActor func testUnreachableServiceKeepsTheLocalFingerprintAvailableWithoutGrantingAccess() async throws {
        let store = try await dashboard()
        var id: String?
        var available = false
        var requests: [String] = []
        let fleet = FleetStore(store, identifier: { id }, provision: {
            id = keyID
            return keyID
        }, sign: { _, _ in XCTFail("Must not approve commands"); throw FleetFailure.unavailable }) { _, req, _ in
            requests.append(req.op)
            if !available { throw FleetFailure.unavailable }
            return FleetReply(linked: true, requiresPairing: true, domain: "keys.example.org", keyID: keyID)
        }
        await fleet.loadStatus()
        await fleet.setupPhone()
        XCTAssertTrue(fleet.awaitingPhoneApproval)
        await fleet.loadStatus()
        XCTAssertEqual(fleet.phoneID, keyID)
        XCTAssertFalse(fleet.deviceReady || fleet.linked)
        XCTAssertNil(fleet.pairingURL)
        await fleet.send("unlock")
        available = true
        await fleet.loadStatus()
        XCTAssertTrue(fleet.deviceReady && fleet.linked)
        XCTAssertFalse(fleet.awaitingPhoneApproval)
        XCTAssertNil(fleet.keyHint)
        XCTAssertEqual(requests, ["status", "status"])
    }

    @MainActor func testLinkPairingAndDisconnectionOnlyUseExplicitRequests() async throws {
        let store = try await dashboard()
        let snapshot = store.reading
        let server = Fixture()
        server.linked = false
        let fleet = server.client(store)
        await fleet.loadStatus()
        await fleet.send("temperature", value: 215)
        await fleet.connect { _ in throw FleetFailure.cancelled }
        XCTAssertFalse(fleet.linked)
        XCTAssertEqual(server.operations, ["status", "challenge", "start"])
        await fleet.connect { url in
            XCTAssertEqual(url.absoluteString, oauth)
            return try XCTUnwrap(URL(string: "atriumdrive://fleet/callback?state=" + state + "&code=a%2Bb"))
        }
        XCTAssertTrue(fleet.linked)
        XCTAssertEqual(fleet.keyHint, .setup)
        XCTAssertEqual(fleet.pairingURL?.absoluteString, "https://www.tesla.com/_ak/keys.example.org")
        await fleet.send("temperature", value: 215)
        XCTAssertNil(fleet.keyHint)
        await fleet.disconnect()
        await fleet.send("temperature", value: 215)
        XCTAssertFalse(fleet.linked)
        XCTAssertNil(fleet.pairingURL)
        XCTAssertEqual(server.operations, ["status", "challenge", "start", "challenge", "start", "challenge", "finish",
                                           "challenge", "command", "challenge", "disconnect"])
        XCTAssertEqual(server.messages.count, 5)
        XCTAssertEqual(store.reading, snapshot)
    }

    @MainActor func testRestartCannotRePromptForPairingAndOnlyRejectionOffersRecovery() async throws {
        let store = try await dashboard()
        let server = Fixture()
        var rejected = true
        server.edit = { request, reply in
            if request.op == "status" { reply.requiresPairing = true }
            if request.op == "command", rejected { reply.error = "unpaired" }
        }
        let fleet = server.client(store)
        await fleet.loadStatus()
        await fleet.loadStatus()
        XCTAssertEqual(server.operations, ["status", "status"])
        XCTAssertTrue(server.messages.isEmpty)
        XCTAssertTrue(fleet.linked && fleet.deviceReady)
        XCTAssertFalse(fleet.awaitingPhoneApproval)
        XCTAssertNil(fleet.keyHint)
        XCTAssertNotNil(fleet.pairingURL)

        await fleet.send("lock")
        XCTAssertEqual(fleet.keyHint, .rejected)
        XCTAssertNil(fleet.message)
        fleet.dismissKeyHint()
        XCTAssertNil(fleet.keyHint)
        XCTAssertNotNil(fleet.pairingURL)
        XCTAssertEqual(server.operations, ["status", "status", "challenge", "command"])
        await fleet.loadStatus()
        XCTAssertNil(fleet.keyHint)
        await fleet.send("lock")
        XCTAssertEqual(fleet.keyHint, .rejected)
        rejected = false
        await fleet.send("lock")
        XCTAssertNil(fleet.keyHint)
        await fleet.loadStatus()
        XCTAssertNil(fleet.keyHint)
        XCTAssertEqual(server.operations.filter { $0 == "command" }.count, 3)
        await fleet.disconnect()
        XCTAssertNil(fleet.pairingURL)
        XCTAssertNil(fleet.keyHint)
    }

    @MainActor func testSignInWaitsForTheWindowAndStopsOnTimeoutOrCancellation() async throws {
        var checks = 0
        try await TeslaSignIn.waitForWindow {
            checks += 1
            return checks == 2
        }
        XCTAssertEqual(checks, 2)
        do {
            try await TeslaSignIn.waitForWindow(timeout: .zero) { false }
            XCTFail("Presented sign-in when the app had no active window")
        } catch FleetFailure.signInPresentation {}
        let waiting = Task {
            try await TeslaSignIn.waitForWindow {
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }
        }
        do {
            try await waiting.value
            XCTFail("The sign-in outlived Controls")
        } catch is CancellationError {}
    }

    @MainActor func testDeviceAuthenticationErrorsDoNotStartTeslaSignIn() async throws {
        let store = try await dashboard()
        let server = Fixture()
        server.linked = false
        let fleet = server.client(store)
        await fleet.loadStatus()
        for (code, expected) in [
            (LAError.Code.userCancel, "Tesla sign-in was interrupted"),
            (.systemCancel, "interrupted"), (.appCancel, "interrupted"), (.notInteractive, "interrupted"),
            (.authenticationFailed, "verify your identity")
        ] {
            server.beforeSigning = {
                throw PhoneApproval.authenticationFailure(NSError(domain: LAError.errorDomain, code: code.rawValue))
            }
            await fleet.connect { _ in XCTFail("Browser opened without approval"); throw FleetFailure.cancelled }
            XCTAssertTrue(fleet.message?.contains(expected) == true)
        }
        XCTAssertEqual(server.operations, ["status"] + Array(repeating: "challenge", count: 5))
    }

    @MainActor func testTeslaBrowserErrorsAreDistinctAndNeverSendFinish() async throws {
        let store = try await dashboard()
        let server = Fixture()
        server.linked = false
        let fleet = server.client(store)
        await fleet.loadStatus()
        for code in [ASWebAuthenticationSessionError.Code.presentationContextInvalid, .presentationContextNotProvided, .canceledLogin] {
            await fleet.connect { _ in
                throw NSError(domain: ASWebAuthenticationSessionError.errorDomain, code: code.rawValue,
                              userInfo: [NSLocalizedDescriptionKey: "private callback data"])
            }
            let message = try XCTUnwrap(fleet.message)
            XCTAssertTrue(message.contains(code == .canceledLogin ? "sign-in closed" : "open Tesla sign-in"))
            XCTAssertFalse(message.contains("private callback data"))
            XCTAssertFalse(fleet.linked || fleet.busy)
        }
        await fleet.connect { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertTrue(fleet.message?.contains("open Tesla sign-in") == true)
        await fleet.connect { _ in throw CancellationError() }
        XCTAssertTrue(fleet.message?.contains("sign-in was interrupted") == true)
        await fleet.connect { _ in throw FleetFailure.approvalInterrupted }
        XCTAssertTrue(fleet.message?.contains("iPhone approval was interrupted") == true)
        XCTAssertEqual(server.operations.filter { $0 == "start" }.count, 6)
        XCTAssertFalse(server.operations.contains("finish"))
    }

    @MainActor func testRejectedAndInvalidTeslaCallbacksNeverRequestApprovalToFinish() async throws {
        let store = try await dashboard()
        let server = Fixture()
        server.linked = false
        let fleet = server.client(store)
        await fleet.loadStatus()
        for (reply, expected) in [
            ("state=\(state)&error=cancelled", "returned without access"),
            ("state=wrong&error=cancelled", "verify"),
            ("state=wrong&code=synthetic", "verify"),
            ("state=\(state)&code=one&code=two", "verify")
        ] {
            await fleet.connect { _ in try XCTUnwrap(URL(string: "atriumdrive://fleet/callback?" + reply)) }
            XCTAssertTrue(fleet.message?.contains(expected) == true)
        }
        XCTAssertEqual(server.messages.count, 4)
        XCTAssertFalse(server.operations.contains("finish"))
    }

    @MainActor func testWakeIsOptInAndRequiresExplicitSeparateApproval() async throws {
        try vault.save(Connection(host: "cars.example.org", source: .history, token: "test", expires: .distantFuture))
        let store = DriveStore(vault: vault) { _, _ in
            Snapshot(unit: "km", state: "asleep", controlsCarID: 7, status: VehicleStatus(state: "asleep"))
        }
        await store.refresh()
        let server = Fixture()
        let fleet = server.client(store)
        server.edit = { _, reply in reply.wakeSupported = nil }
        await fleet.loadStatus()
        XCTAssertFalse(fleet.offersWake)
        await fleet.send("wake")
        XCTAssertEqual(server.operations, ["status"])

        server.edit = { req, reply in
            reply.wakeSupported = true
            if req.action == "climateOn" && req.op == "command" { reply.error = "asleep" }
        }
        await fleet.loadStatus()
        XCTAssertTrue(fleet.offersWake)
        await fleet.send("climateOn")
        XCTAssertTrue(fleet.sleepFailure)
        XCTAssertEqual(server.operations, ["status", "status", "challenge", "command"])
        XCTAssertEqual(server.calls.last?.action, "climateOn")

        fleet.observe(report(state: "online", feedAt: .distantPast))
        XCTAssertTrue(fleet.sleepFailure)
        fleet.observe(report(state: "online", feedAt: .now))
        XCTAssertFalse(fleet.sleepFailure)
        XCTAssertNil(fleet.message)
        await fleet.send("wake", value: 1)
        XCTAssertEqual(server.calls.count, 4)
        server.beforeSigning = { throw FleetFailure.cancelled }
        await fleet.send("wake")
        XCTAssertEqual(server.calls.last?.op, "challenge")
        XCTAssertNil(fleet.wakeRetryAt)
        server.beforeSigning = nil
        await fleet.send("wake")
        XCTAssertTrue(fleet.waitingForWake)
        XCTAssertEqual(server.calls.last?.action, "wake")
        XCTAssertEqual(server.calls.last?.value, 0)
        XCTAssertTrue(server.reasons.last?.contains("Wake the vehicle") == true)
        XCTAssertTrue(String(decoding: try XCTUnwrap(server.messages.last), as: UTF8.self).hasSuffix("\ncommand\nwake\n0\n-"))
        XCTAssertNil(fleet.keyHint)
        let sent = try XCTUnwrap(fleet.sentAt)
        let until = try XCTUnwrap(fleet.wakeRetryAt)
        XCTAssertGreaterThan(until.timeIntervalSince(sent), 59)
        XCTAssertNil(fleet.retryAt)
        await fleet.loadStatus()
        await fleet.send("wake")
        XCTAssertTrue(fleet.waitingForWake)
        XCTAssertEqual(store.reading?.lastKnown.powerState, "Asleep")
        XCTAssertEqual(server.calls.compactMap { $0.op == "command" ? $0.action : nil }, ["climateOn", "wake"])
        fleet.observe(report(state: "online", feedAt: sent.addingTimeInterval(-1)))
        fleet.observe(report(state: "asleep", feedAt: sent.addingTimeInterval(10)))
        fleet.observe(report(state: "online"))
        XCTAssertTrue(fleet.waitingForWake)
        fleet.observe(report(state: "online", feedAt: sent.addingTimeInterval(15)))
        XCTAssertFalse(fleet.awaitingStatus)
        XCTAssertNil(fleet.message)
        await fleet.send("wake")
        XCTAssertEqual(server.calls.last?.op, "status")
        server.edit = nil
        await fleet.send("climateOn")
        XCTAssertEqual(server.calls.compactMap { $0.op == "command" ? $0.action : nil }, ["climateOn", "wake", "climateOn"])
    }

    @MainActor func testRetainedAwakeAndANewHeartbeatCannotConfirmWake() async throws {
        try vault.save(Connection(host: "cars.example.org", source: .history, token: "test", expires: .distantFuture))
        let retained = Snapshot(unit: "km", state: "asleep", recordedAt: .distantPast, controlsCarID: 7,
                                status: VehicleStatus(state: "online"))
        let store = DriveStore(vault: vault) { _, _ in retained }
        await store.refresh()
        XCTAssertEqual(store.reading?.lastKnown.powerState, "Asleep")
        let server = Fixture()
        let fleet = server.client(store)
        await fleet.loadStatus()
        server.edit = { req, reply in
            if req.action == "climateOn" && req.op == "command" { reply.error = "asleep" }
        }
        await fleet.send("climateOn")
        var heartbeat = retained
        heartbeat.status?.feedAt = .now
        fleet.observe(heartbeat)
        XCTAssertTrue(fleet.sleepFailure)

        await fleet.send("wake")
        let sent = try XCTUnwrap(fleet.sentAt)
        let later = sent.addingTimeInterval(15)
        heartbeat.status?.feedAt = later
        fleet.observe(heartbeat)
        XCTAssertTrue(fleet.waitingForWake)
        fleet.observe(Snapshot(unit: "km", state: "online", recordedAt: later))
        XCTAssertFalse(fleet.waitingForWake)
        XCTAssertNil(fleet.message)
        XCTAssertEqual(server.operations, ["status", "challenge", "command", "challenge", "command"])
    }

    @MainActor func testUnconfirmedWakeAndTimeoutNeverRetryOrChangeVehicleState() async throws {
        let store = try await dashboard()
        let server = Fixture()
        let fleet = server.client(store)
        await fleet.loadStatus()
        await fleet.send("wake")
        let end = try XCTUnwrap(fleet.wakeRetryAt)
        fleet.finishWakeWait(at: end.addingTimeInterval(-1))
        XCTAssertTrue(fleet.waitingForWake)
        fleet.finishWakeWait(at: end)
        XCTAssertFalse(fleet.awaitingStatus)
        XCTAssertTrue(fleet.message?.contains("No new awake reading") == true)
        XCTAssertNil(fleet.wakeRetryAt)
        fleet.observe(report(state: "online", feedAt: end.addingTimeInterval(1)))
        XCTAssertNotNil(fleet.message)
        fleet.observe(report(state: "asleep", feedAt: end.addingTimeInterval(2)))
        fleet.observe(report(state: "online", feedAt: end.addingTimeInterval(3)))
        XCTAssertNil(fleet.message)
        XCTAssertEqual(server.operations, ["status", "challenge", "command"])

        for failure in ["unconfirmed", "billing", "rateLimited", "wakePending"] {
            let other = Fixture()
            let client = other.client(store)
            other.edit = { request, reply in
                if request.op == (failure == "wakePending" ? "challenge" : "command") {
                    reply.error = failure
                    reply.retryAfter = 36
                }
            }
            await client.loadStatus()
            await client.send("wake")
            XCTAssertEqual(client.message, FleetStore.feedback(failure))
            XCTAssertEqual(client.unconfirmed, failure == "unconfirmed")
            XCTAssertEqual(client.retryAt != nil, failure == "rateLimited")
            XCTAssertEqual(client.wakeRetryAt != nil, ["wakePending", "unconfirmed"].contains(failure))
            client.finishWakeWait(at: .distantFuture)
            XCTAssertNil(client.wakeRetryAt)
            XCTAssertEqual(client.message, FleetStore.feedback(failure))
            XCTAssertNil(client.sentAt)
            XCTAssertNil(client.keyHint)
            XCTAssertEqual(other.operations, failure == "wakePending" ? ["status", "challenge"] : ["status", "challenge", "command"])
            client.acknowledge()
        }
    }

    @MainActor func testEveryActionRequiresFreshApprovalOfTheSelectedValue() async throws {
        let store = try await dashboard()
        let server = Fixture()
        let fleet = server.client(store)
        await fleet.loadStatus()
        for action in ["lock", "unlock", "trunk", "frunk", "ventWindows", "closeWindows", "flashLights", "honk",
                       "climateOn", "climateOff", "chargeStart", "chargeStop"] {
            await fleet.send(action)
        }
        await fleet.send("chargeLimit", value: 90)
        await fleet.send("temperature", value: 215)
        await fleet.send("wake")
        await fleet.send("wake_up")
        await fleet.send("chargeLimit", value: 101)
        await fleet.send("temperature", value: 214)
        await fleet.send("unlock", value: 1)
        XCTAssertEqual(server.messages.count, 15)
        XCTAssertEqual(Set(server.reasons).count, 15)
        XCTAssertTrue(server.reasons[12].contains("90%"))
        XCTAssertTrue(server.reasons[13].contains(quantity(21.5, unit: "°C")))
        XCTAssertTrue(server.reasons[13].contains(quantity(70.7, unit: "°F")))
        XCTAssertEqual(server.operations.filter { $0 == "command" }.count, 15)
    }

    @MainActor func testBadChallengesCannotPromptOrSend() async throws {
        let store = try await dashboard()
        let edits: [(inout FleetReply) -> Void] = [
            { $0.keyID = nil }, { $0.keyID = "wrong" }, { $0.domain = "different.example.org" },
            { $0.expires = nil }, { $0.expires = Int(Date.now.timeIntervalSince1970) - 1 },
            { $0.expires = Int(Date.now.timeIntervalSince1970) + 300 },
            { $0.nonce = nil }, { $0.nonce = "short" }, { $0.nonce = "\n" + nonce.dropFirst() }
        ]
        for edit in edits {
            let server = Fixture()
            server.edit = { req, reply in if req.op == "challenge" { edit(&reply) } }
            let fleet = server.client(store)
            await fleet.loadStatus()
            await fleet.send("unlock")
            XCTAssertTrue(server.messages.isEmpty)
            XCTAssertEqual(server.operations, ["status", "challenge"])
        }
    }

    @MainActor func testCancelledAndFailedApprovalsNeverSubmit() async throws {
        let store = try await dashboard()
        let server = Fixture()
        let fleet = server.client(store)
        await fleet.loadStatus()
        server.beforeSigning = { throw FleetFailure.cancelled }
        await fleet.send("chargeStop")
        await fleet.disconnect()
        server.linked = false
        await fleet.loadStatus()
        await fleet.connect { _ in XCTFail(); throw FleetFailure.cancelled }
        server.beforeSigning = nil
        await fleet.connect { _ in
            server.beforeSigning = { throw FleetFailure.unavailable }
            return try XCTUnwrap(URL(string: "atriumdrive://fleet/callback?state=" + state + "&code=a%2Bb"))
        }
        XCTAssertEqual(server.operations, ["status", "challenge", "challenge", "status", "challenge",
                                           "challenge", "start", "challenge"])
        XCTAssertFalse(fleet.linked)
    }

    @MainActor func testLeavingControlsCancelsApprovalAndPreservesUncertainDelivery() async throws {
        for point in ["challenge", "sign", "command"] {
            let store = try await dashboard()
            let server = Fixture()
            let fleet = server.client(store)
            await fleet.loadStatus()
            server.edit = { request, _ in
                if request.op == point { withUnsafeCurrentTask { $0?.cancel() } }
            }
            if point == "sign" {
                server.beforeSigning = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            await Task { await fleet.send("unlock") }.value
            XCTAssertEqual(server.messages.count, point == "challenge" ? 0 : 1)
            XCTAssertEqual(server.operations, point == "command" ? ["status", "challenge", "command"] : ["status", "challenge"])
            XCTAssertEqual(fleet.unconfirmed, point == "command")
            XCTAssertFalse(fleet.busy)
        }
    }

    @MainActor func testSessionCarAndKeyChangesDuringApprovalStopTheRequest() async throws {
        for change in ["session", "car", "key"] {
            var car = 7
            let store = try await dashboard { car }
            let server = Fixture()
            let fleet = server.client(store)
            await fleet.loadStatus()
            server.beforeSigning = {
                switch change {
                case "session":
                    let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "cars.example.org", .path: "/",
                        .name: "CF_Authorization", .value: "replacement", .secure: "TRUE"]))
                    await store.refresh(cookie: cookie)
                case "car":
                    car = 8
                    await store.refresh()
                default: server.localID = nil
                }
            }
            await fleet.send("lock")
            server.beforeSigning = nil
            XCTAssertEqual(server.messages.count, 1)
            XCTAssertEqual(server.operations, ["status", "challenge"])
            XCTAssertFalse(fleet.deviceReady)
        }
    }

    @MainActor func testUntrustedCommandResultRequiresAcknowledgementAndNewStatus() async throws {
        let store = try await dashboard()
        let server = Fixture()
        server.edit = { req, result in if req.op == "command" { result.keyID = nil } }
        let fleet = server.client(store)
        await fleet.loadStatus()
        await fleet.send("trunk")
        XCTAssertTrue(fleet.unconfirmed)
        XCTAssertFalse(fleet.deviceReady)
        await fleet.loadStatus()
        fleet.acknowledge()
        await fleet.send("trunk")
        XCTAssertEqual(server.operations, ["status", "challenge", "command"])
    }

    @MainActor func testNoAutomaticRetryOrFleetReadAndLimitsLeaveDashboardIntact() async throws {
        let store = try await dashboard()
        let sample = store.reading
        let shared = try XCTUnwrap(store.fleet)
        await store.refresh()
        XCTAssertTrue(store.fleet === shared)
        let server = Fixture()
        var issue = "billing"
        server.edit = { req, result in
            if req.op == "command" {
                result.error = issue
                result.retryAfter = issue == "rateLimited" ? 90 : 0
            }
        }
        let fleet = server.client(store)
        XCTAssertTrue(server.calls.isEmpty)
        await fleet.loadStatus()
        XCTAssertEqual(server.operations, ["status"])
        await fleet.send("chargeStop")
        XCTAssertEqual(fleet.message, FleetStore.feedback("billing"))
        issue = "unconfirmed"
        await fleet.send("chargeStop")
        await fleet.loadStatus()
        await fleet.send("chargeStop")
        XCTAssertTrue(fleet.unconfirmed)
        XCTAssertEqual(fleet.message, FleetStore.feedback("unconfirmed"))
        XCTAssertEqual(server.calls.count, 5)
        fleet.acknowledge()
        XCTAssertFalse(fleet.unconfirmed)
        issue = "rateLimited"
        await fleet.send("chargeStop")
        XCTAssertEqual(fleet.message, FleetStore.feedback("rateLimited"))
        XCTAssertGreaterThan(try XCTUnwrap(fleet.retryAt).timeIntervalSinceNow, 85)
        await fleet.send("chargeStop")
        XCTAssertEqual(server.operations, ["status", "challenge", "command", "challenge", "command", "challenge", "command"])
        await fleet.disconnect()
        XCTAssertFalse(fleet.linked)
        XCTAssertEqual(server.operations.suffix(2), ["challenge", "disconnect"])
        XCTAssertEqual(store.reading, sample)
        XCTAssertNil(try vault.load()?.summary?.controlsCarID)
        store.disconnect()
        XCTAssertNil(store.fleet)
    }
}
