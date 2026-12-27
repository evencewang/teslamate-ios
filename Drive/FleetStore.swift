import AuthenticationServices
import CryptoKit
import Foundation
import Observation

struct FleetRequest: Encodable, Sendable {
    let op: String
    let car: Int
    var action: String?
    var value: Int?
    var nonce: String?
    var state: String?
    var code: String?
    var purpose: String?
    var signature: String?

    // Reconstruct the exact local intent. The server supplies challenge fields, never bytes to sign.
    func approvalMessage(host: String, challenge: FleetReply) throws -> Data {
        guard let domain = challenge.domain, let key = challenge.keyID, let expires = challenge.expires,
              let nonce = challenge.nonce, nonce.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil
        else { throw FleetFailure.unavailable }
        var digest = "-"
        if op == "finish" {
            guard let state, let code else { throw FleetFailure.unavailable }
            digest = Data(SHA256.hash(data: Data((state + "\0" + code).utf8))).base64EncodedString()
        }
        let fields = ["Atrium Drive approval v1", host, domain, key, nonce, String(expires),
                      String(car), op, action ?? "", String(value ?? 0), digest]
        return Data(fields.joined(separator: "\n").utf8)
    }

    fileprivate func approvalReason() throws -> String {
        switch op {
        case "start": return "Start Tesla sign-in for vehicle controls."
        case "finish": return "Authorize Tesla controls on this server."
        case "disconnect": return "Remove Tesla controls from this server."
        case "command": break
        default: throw FleetFailure.unavailable
        }
        guard let action, let value else { throw FleetFailure.unavailable }
        if action == "temperature", (150...280).contains(value), value.isMultiple(of: 5) {
            let degrees = Measurement(value: Double(value) / 10, unit: UnitTemperature.celsius)
            let fahrenheit = degrees.converted(to: .fahrenheit)
            return "Set the cabin to \(quantity(degrees.value, unit: "°C")) (\(quantity(fahrenheit.value, unit: "°F")))."
        }
        if action == "chargeLimit", (50...100).contains(value) {
            return "Set the charge limit to \(value)%."
        }
        guard value == 0 else { throw FleetFailure.unavailable }
        switch action {
        case "wake": return "Wake the vehicle only. This won’t start climate."
        case "lock": return "Lock the doors."
        case "unlock": return "Unlock the doors."
        case "trunk": return "Open or close the rear trunk."
        case "frunk": return "Open the front trunk."
        case "ventWindows": return "Vent the windows."
        case "closeWindows": return "Close the windows."
        case "flashLights": return "Flash the lights."
        case "honk": return "Sound the horn."
        case "climateOn": return "Start cabin climate."
        case "climateOff": return "Stop cabin climate."
        case "chargeStart": return "Start charging."
        case "chargeStop": return "Stop charging."
        default: throw FleetFailure.unavailable
        }
    }
}

struct FleetReply: Decodable, Sendable {
    let linked: Bool
    var requiresPairing: Bool?
    var wakeSupported: Bool?
    var wakeRetryAfter: Int?
    var domain: String?
    var url: String?
    var keyID: String?
    var nonce: String?
    var expires: Int?
    var error: String?
    var retryAfter: Int?
}

enum FleetFailure: Error {
    case access, unavailable, cancelled, unconfirmed, connectionUnknown, enrollment, response(String, Int)
    case approvalInterrupted, approvalFailed, signInClosed, signInPresentation, signInDenied, invalidCallback, notSent
}

extension Reader {
    func controlRequest(_ call: FleetRequest, token: String) throws -> URLRequest {
        guard source == .history, (1...Int(Int32.max)).contains(call.car),
              let target = URL(string: "https://\(host)/mobile/v1/controls") else { throw FleetFailure.unavailable }
        var request = try request(token: token)
        request.url = target
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("1", forHTTPHeaderField: "X-Drive-Controls")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(call)
        return request
    }

    func controls(_ call: FleetRequest, token: String) async throws -> FleetReply {
        let request = try controlRequest(call, token: token)
        let result: FleetReply
        do {
            result = try await perform(request, token: token) { bytes, response in
                guard let http = response as? HTTPURLResponse, http.url == request.url else {
                    throw ReadFailure.unsupported
                }
                if [301, 302, 401, 403].contains(http.statusCode) { throw ReadFailure.signIn }
                guard [200, 402, 409, 429].contains(http.statusCode),
                      http.mimeType == "application/json", http.expectedContentLength <= 8192 else {
                    throw ReadFailure.unsupported
                }
                var data = Data()
                for try await byte in bytes {
                    guard data.count < 8192 else { throw ReadFailure.unsupported }
                    data.append(byte)
                }
                let reply = try JSONDecoder().decode(FleetReply.self, from: data)
                guard (http.statusCode == 200) == (reply.error == nil) else { throw ReadFailure.unsupported }
                return reply
            }
        } catch is MobileFailure {
            throw FleetFailure.notSent
        } catch ReadFailure.signIn {
            throw FleetFailure.access
        } catch {
            throw call.op == "command" ? FleetFailure.unconfirmed : FleetFailure.unavailable
        }
        return result
    }
}

enum FleetOAuth {
    static func authorize(_ reply: FleetReply) throws -> (URL, String) {
        guard let domain = reply.domain, try Reader(address: domain, source: .history).host == domain,
              let link = reply.url, let parts = URLComponents(string: link), let url = parts.url,
              parts.scheme == "https", parts.host == "auth.tesla.com", parts.port == nil, parts.user == nil,
              parts.password == nil, parts.fragment == nil, parts.percentEncodedPath == "/oauth2/v3/authorize",
              let items = parts.queryItems, Set(items.map(\.name)).count == items.count
        else { throw FleetFailure.unavailable }
        func field(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let scopes = field("scope")?.replacingOccurrences(of: "+", with: " ").split(separator: " ").map(String.init) ?? []
        guard Set(scopes) == ["openid", "offline_access", "vehicle_cmds", "vehicle_charging_cmds"],
              field("response_type") == "code", field("client_id")?.isEmpty == false,
              field("redirect_uri") == "https://\(domain)/oauth/tesla/callback",
              let state = field("state"), state.wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil
        else { throw FleetFailure.unavailable }
        return (url, state)
    }

    static func code(from callback: URL, state: String) throws -> String {
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme == "atriumdrive", parts.host == "fleet", parts.percentEncodedPath == "/callback",
              parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
              let fields = parts.queryItems, fields.count == 2,
              fields.first(where: { $0.name == "state" })?.value == state
        else { throw FleetFailure.invalidCallback }
        if fields.contains(where: { $0.name == "error" && $0.value == "cancelled" }) {
            throw FleetFailure.signInDenied
        }
        guard let code = fields.first(where: { $0.name == "code" })?.value,
              code.wholeMatch(of: /[!-~]{1,4096}/) != nil
        else { throw FleetFailure.invalidCallback }
        return code
    }
}

@Observable @MainActor
final class FleetStore {
    private weak var store: DriveStore?
    let car: Int
    private let host: String?
    private(set) var domain: String?
    private let identifier: () async -> String?
    private let provision: () async throws -> String
    private let sign: (Data, String) async throws -> Data
    private let post: (Reader, FleetRequest, String) async throws -> FleetReply
    let isDemo: Bool
    private(set) var phoneID: String?
    private(set) var deviceReady = false
    private(set) var needsSetup = false
    private(set) var linked: Bool
    enum KeyHint { case setup, rejected }
    private(set) var keyHint: KeyHint?
    private(set) var awaitingPhoneApproval = false
    private(set) var pairingURL: URL?
    private(set) var wakeSupported = false
    private(set) var wakeRetryAt: Date?
    private var wakeNotice: (since: Date, timedOut: Bool)?
    private var priorPowerState: String?
    var sleepFailure: Bool { wakeNotice?.timedOut == false }
    var offersWake: Bool { linked && (isDemo || (deviceReady && wakeSupported)) }
    var waitingForWake: Bool { awaiting == "wake" }
    private(set) var busy = false
    private var notice: String?
    var message: String? {
        if let notice { return notice }
        if let wakeNotice {
            return wakeNotice.timedOut ? "No new awake reading from TeslaMate. Check the car before waking it again."
                                       : Self.feedback("asleep")
        }
        if waitingForWake { return "Wake requested. Waiting for TeslaMate." }
        return awaiting == nil ? nil : "Command accepted. Waiting for TeslaMate."
    }

    var awaitingStatus: Bool { awaiting != nil }
    private(set) var unconfirmed = false
    private(set) var retryAt: Date?
    private(set) var sentAt: Date?
    private var awaiting: String?

    init(_ store: DriveStore,
         identifier: @escaping () async -> String? = PhoneApproval.identifier,
         provision: @escaping () async throws -> String = PhoneApproval.provision,
         sign: @escaping (Data, String) async throws -> Data = PhoneApproval.sign,
         post: @escaping (Reader, FleetRequest, String) async throws -> FleetReply = {
             try await $0.controls($1, token: $2)
         }) {
        self.store = store
        self.identifier = identifier
        self.provision = provision
        self.sign = sign
        self.post = post
        car = store.reading?.controlsCarID ?? 0
        host = store.connection?.host
        isDemo = store.isDemo
        linked = store.isDemo
        if !isDemo, let pending = store.pendingControl, pending.host == host, pending.car == car {
            unconfirmed = true
            notice = Self.feedback("unconfirmed")
        }
    }

    private func session() throws -> String {
        guard !Task.isCancelled else { throw FleetFailure.cancelled }
        guard let store, !isDemo, !store.isDemo, let connection = store.connection,
              connection.source == .history, connection.host == host, store.reading?.controlsCarID == car,
              let token = connection.validToken else { throw FleetFailure.access }
        return token
    }

    private func call(_ req: FleetRequest, token: String) async throws -> FleetReply {
        if req.signature != nil {
            guard let phoneID, await identifier() == phoneID else { throw FleetFailure.enrollment }
        }
        guard let host, try session() == token else { throw FleetFailure.access }
        let reader = try Reader(address: host, source: .history)
        if req.op == "command", let store {
            // A new signed submission supersedes the previous wait, even if its response is lost.
            awaiting = nil
            sentAt = nil
            store.pendingControl = (host, car)
        }
        let reply: FleetReply
        do {
            reply = try await post(reader, req, token)
        } catch {
            if case FleetFailure.notSent = error { throw error }
            if case FleetFailure.access = error { throw error }
            if req.op == "command" { throw FleetFailure.unconfirmed }
            if req.op == "finish" || req.op == "disconnect" {
                clearReadiness()
                throw FleetFailure.connectionUnknown
            }
            throw error
        }
        do {
            guard try session() == token else { throw FleetFailure.access }
            guard let name = reply.domain, try Reader(address: name, source: .history).host == name,
                  domain == nil || name == domain, reply.keyID == phoneID else { throw FleetFailure.enrollment }
        } catch {
            if req.op == "command" {
                clearReadiness()
                throw FleetFailure.unconfirmed
            }
            throw error
        }
        if let error = reply.error {
            if (req.op == "finish" || req.op == "disconnect") && error == "unavailable" {
                clearReadiness()
                throw FleetFailure.connectionUnknown
            }
            throw FleetFailure.response(error, reply.retryAfter ?? 0)
        }
        return reply
    }

    private func approve(_ request: FleetRequest, token: String) async throws -> FleetReply {
        guard deviceReady, let host else { throw FleetFailure.enrollment }
        let reason = try request.approvalReason()
        let challenge = try await call(FleetRequest(op: "challenge", car: car, action: request.action,
                                                    value: request.value, purpose: request.op), token: token)
        guard challenge.linked == linked, let expires = challenge.expires,
              request.action != "wake" || challenge.wakeSupported == true else { throw FleetFailure.unavailable }
        let deadline = Date(timeIntervalSince1970: TimeInterval(expires))
        guard (0...35).contains(deadline.timeIntervalSinceNow) else { throw FleetFailure.response("expired", 0) }
        // Both account routes use the original enrollment host for the signed approval.
        var approvalHost = host
        if token.hasPrefix(AtriumLogin.prefix) {
            guard let hosts = AtriumHosts.configured, host == hosts.mobile else { throw FleetFailure.access }
            approvalHost = hosts.standard
        }
        let message = try request.approvalMessage(host: approvalHost, challenge: challenge)
        guard !Task.isCancelled else { throw FleetFailure.cancelled }
        let signature = try await sign(message, reason)
        guard !Task.isCancelled, !signature.isEmpty else { throw FleetFailure.cancelled }
        guard deadline > .now else { throw FleetFailure.response("expired", 0) }
        var signed = request
        signed.nonce = challenge.nonce
        signed.signature = signature.base64EncodedString()
        let result = try await call(signed, token: token)
        guard result.linked == (request.op == "command" || request.op == "finish") else {
            clearReadiness()
            throw request.op == "command" ? FleetFailure.unconfirmed : FleetFailure.unavailable
        }
        return result
    }

    func dismissKeyHint() {
        keyHint = nil
    }

    private func clearReadiness() {
        deviceReady = false
        linked = false
        keyHint = nil
        awaitingPhoneApproval = false
        pairingURL = nil
        wakeSupported = false
    }

    private func update(_ reply: FleetReply) {
        guard let domain = reply.domain else { return }
        linked = reply.linked
        wakeSupported = linked && reply.wakeSupported == true
        if let seconds = reply.wakeRetryAfter, seconds > 0 {
            wakeRetryAt = Date.now.addingTimeInterval(Double(min(seconds, 60)))
        }
        if !linked { awaiting = nil; sentAt = nil; wakeRetryAt = nil }
        // A server restart loses command history. A status reply cannot establish key pairing.
        keyHint = nil
        awaitingPhoneApproval = false
        pairingURL = linked ? URL(string: "https://www.tesla.com/_ak/" + domain) : nil
        setCooldown(reply.retryAfter ?? 0)
    }

    private func setCooldown(_ seconds: Int) {
        retryAt = seconds > 0 ? Date.now.addingTimeInterval(Double(min(seconds, 31 * 86400))) : nil
    }

    func acknowledge() {
        guard unconfirmed else { return }
        if store?.pendingControl?.car == car, store?.pendingControl?.host == host { store?.pendingControl = nil }
        unconfirmed = false
        notice = nil
    }

    private func perform(cancellation: String = "Cancelled. Nothing was sent to the vehicle.",
                         _ operation: () async throws -> Void) async {
        guard !busy, !unconfirmed else { return }
        busy = true
        wakeNotice = nil
        notice = nil
        defer { busy = false }
        do {
            try await operation()
        } catch FleetFailure.cancelled {
            notice = cancellation
        } catch FleetFailure.approvalInterrupted {
            notice = "iPhone approval was interrupted. Keep Atrium Drive open and try again."
        } catch FleetFailure.approvalFailed {
            notice = "Couldn’t verify your identity. Try Face ID or your passcode again."
        } catch FleetFailure.signInClosed {
            notice = "Tesla sign-in closed before it finished."
        } catch FleetFailure.signInPresentation {
            notice = "Couldn’t open Tesla sign-in. Keep Atrium Drive open and try again."
        } catch FleetFailure.signInDenied {
            notice = "Tesla sign-in returned without access. Review the permissions and try again."
        } catch FleetFailure.invalidCallback {
            notice = "Couldn’t verify Tesla’s sign-in response. Start again from Controls."
        } catch FleetFailure.enrollment {
            clearReadiness()
            phoneID = await identifier()
            needsSetup = phoneID == nil
            awaitingPhoneApproval = phoneID != nil
            notice = awaitingPhoneApproval ? nil : "Set up this iPhone to authorize controls."
        } catch FleetFailure.notSent {
            notice = "Couldn’t verify your sign-in. No command was sent."
        } catch FleetFailure.access {
            clearReadiness()
            notice = "Refresh Overview to sign in again."
        } catch FleetFailure.unconfirmed {
            unconfirmed = true
            notice = Self.feedback("unconfirmed")
        } catch FleetFailure.connectionUnknown {
            notice = "Couldn’t confirm the Tesla connection. Tap Check connection before trying again."
        } catch FleetFailure.response(let error, let delay) {
            if error == "asleep" {
                priorPowerState = store?.reading?.status?.state
                wakeNotice = (.now, false)
                return
            }
            if error == "wakePending" { wakeRetryAt = Date.now.addingTimeInterval(Double(min(max(1, delay), 60))) }
            if error == "unconfirmed" { unconfirmed = true }
            if error == "rateLimited" { setCooldown(delay > 0 ? delay : 60) }
            if error == "unpaired", linked, pairingURL != nil {
                keyHint = .rejected
            } else {
                notice = Self.feedback(error)
            }
        } catch {
            notice = "Controls unavailable. Check the server and connection."
        }
    }

    func loadStatus() async {
        guard !isDemo else { return }
        await perform {
            self.clearReadiness()
            self.phoneID = await self.identifier()
            self.needsSetup = self.phoneID == nil
            guard let id = self.phoneID else { return }
            guard let idBytes = Data(base64Encoded: id), idBytes.count == 32, idBytes.base64EncodedString() == id
            else { throw FleetFailure.enrollment }
            let status = try await self.call(FleetRequest(op: "status", car: self.car), token: self.session())
            self.domain = status.domain
            self.deviceReady = true
            self.update(status)
        }
    }

    func setupPhone() async {
        guard !isDemo, !deviceReady else { return }
        await perform {
            let id = try await self.provision()
            guard await self.identifier() == id, !Task.isCancelled else { throw FleetFailure.enrollment }
            self.phoneID = id
            self.needsSetup = false
            self.awaitingPhoneApproval = true
        }
    }

    func connect(open: @MainActor (URL) async throws -> URL) async {
        guard !isDemo, deviceReady, !linked, retryAt.map({ $0 <= .now }) ?? true else { return }
        await perform(cancellation: "Tesla sign-in was interrupted. Try again from Controls.") {
            let token = try self.session()
            let start = try await self.approve(FleetRequest(op: "start", car: self.car), token: token)
            let (url, state) = try FleetOAuth.authorize(start)
            let callback: URL
            do {
                callback = try await open(url)
            } catch let failure as FleetFailure {
                throw failure
            } catch is CancellationError {
                throw FleetFailure.cancelled
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                throw FleetFailure.signInClosed
            } catch {
                throw FleetFailure.signInPresentation
            }
            let code = try FleetOAuth.code(from: callback, state: state)
            let finish = FleetRequest(op: "finish", car: self.car, state: state, code: code)
            let result = try await self.approve(finish, token: token)
            self.update(result)
            if result.requiresPairing == true { self.keyHint = .setup }
        }
    }

    func disconnect() async {
        guard !isDemo, deviceReady, linked else { return }
        await perform {
            let request = FleetRequest(op: "disconnect", car: self.car)
            self.update(try await self.approve(request, token: self.session()))
            self.notice = "Tesla disconnected from this server."
        }
    }

    func send(_ action: String, value: Int = 0) async {
        guard linked, !busy, !unconfirmed, retryAt.map({ $0 <= .now }) ?? true else { return }
        if action == "wake" {
            guard offersWake, value == 0, wakeRetryAt.map({ $0 <= .now }) ?? true else { return }
        }
        await perform {
            if self.isDemo {
                self.notice = "Simulated. No command sent."
                return
            }
            let command = FleetRequest(op: "command", car: self.car, action: action, value: value)
            self.update(try await self.approve(command, token: self.session()))
            self.sentAt = .now
            self.awaiting = nil
            if action == "wake" {
                self.priorPowerState = self.store?.reading?.status?.state
                self.wakeRetryAt = Date.now.addingTimeInterval(60)
                self.awaiting = action
            } else if self.store?.reading?.status?.matches(action) == false {
                self.awaiting = action
            } else {
                self.notice = "Command accepted. TeslaMate readings can lag."
            }
        }
        if !unconfirmed, store?.pendingControl?.car == car, store?.pendingControl?.host == host {
            store?.pendingControl = nil
        }
        if action == "wake", unconfirmed { wakeRetryAt = Date.now.addingTimeInterval(60) }
    }

    func finishCommandWait(sent: Date) {
        guard sentAt == sent, !waitingForWake else { return }
        if awaiting != nil && notice == nil {
            notice = "No matching update from TeslaMate. Check the car before repeating the command."
        }
        awaiting = nil
        sentAt = nil
    }

    func finishWakeWait(at date: Date) {
        guard let wakeRetryAt, date >= wakeRetryAt else { return }
        self.wakeRetryAt = nil
        guard waitingForWake, let sentAt else { return }
        if notice == nil { wakeNotice = (sentAt, true) }
        awaiting = nil
        self.sentAt = nil
    }

    func observe(_ snapshot: Snapshot) {
        let status = snapshot.status
        let feedAt = status?.feedAt ?? .distantPast
        if let since = wakeNotice?.since ?? (waitingForWake ? sentAt : nil) {
            // A fresh logger heartbeat can accompany an old, retained Awake state.
            if feedAt >= since, status?.matches("wake") == false { priorPowerState = status?.state }
            let changed = feedAt >= since && priorPowerState != nil && status?.state != priorPowerState
                && status?.matches("wake") == true
            let sampled = (snapshot.recordedAt ?? .distantPast) >= since && snapshot.lastKnown.matches("wake") == true
            if changed || sampled {
                wakeNotice = nil
                if waitingForWake { awaiting = nil; sentAt = nil }
            }
        }
        guard let awaiting, awaiting != "wake", let sentAt, feedAt >= sentAt,
              status?.matches(awaiting) == true else { return }
        self.awaiting = nil
        self.sentAt = nil
    }

    static func feedback(_ code: String) -> String {
        switch code {
        case "billing": "Tesla’s billing limit or payment status is blocking commands. Check Billing & Usage. TeslaMate readings still work."
        case "rateLimited": "Tesla has paused commands. Nothing will retry automatically."
        case "unconfirmed": "No confirmation received. Check the vehicle before trying again."
        case "asleep": "The car is asleep or unreachable."
        case "wakePending": "A wake was already requested. Give the car a minute to connect."
        case "signIn": "Reconnect Tesla. If already linked, disconnect here first."
        case "unpaired": "Tesla didn’t recognize the virtual key."
        case "unsupported": "This vehicle doesn’t support that signed command."
        case "region": "Check your Tesla account region and vehicle permissions."
        case "expired": "The confirmation expired. Review the command again."
        case "busy": "Another request is in progress. Try again when it finishes."
        case "rejected": "The request was refused. Check vehicle conditions and permissions."
        default: "Tesla is unavailable. No automatic retry."
        }
    }
}
