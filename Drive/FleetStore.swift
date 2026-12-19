import Foundation
import LocalAuthentication
import Observation

struct FleetRequest: Encodable, Sendable {
    let op: String
    let car: Int
    var action: String?
    var value: Int?
    var nonce: String?
    var state: String?
    var code: String?
}

struct FleetReply: Decodable, Sendable {
    let linked: Bool
    var requiresPairing: Bool?
    var domain: String?
    var url: String?
    var nonce: String?
    var error: String?
    var retryAfter: Int?
}

enum FleetFailure: Error {
    case access, unavailable, cancelled, unconfirmed, response(String, Int)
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
            result = try await perform(request) { bytes, response in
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
        } catch ReadFailure.signIn {
            throw FleetFailure.access
        } catch {
            throw call.op == "command" ? FleetFailure.unconfirmed : FleetFailure.unavailable
        }
        if let error = result.error { throw FleetFailure.response(error, result.retryAfter ?? 0) }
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
              fields.first(where: { $0.name == "state" })?.value == state,
              let code = fields.first(where: { $0.name == "code" })?.value,
              code.wholeMatch(of: /[!-~]{1,4096}/) != nil
        else { throw FleetFailure.cancelled }
        return code
    }
}

@Observable @MainActor
final class FleetStore {
    private weak var store: DriveStore?
    let car: Int
    private let host: String?
    private let post: (Reader, FleetRequest, String) async throws -> FleetReply
    let isDemo: Bool
    private(set) var linked: Bool
    private(set) var requiresPairing = false
    private(set) var pairingURL: URL?
    private(set) var busy = false
    private(set) var message: String?
    private(set) var unconfirmed = false
    private(set) var retryAt: Date?

    init(_ store: DriveStore,
         post: @escaping (Reader, FleetRequest, String) async throws -> FleetReply = {
             try await $0.controls($1, token: $2)
         }) {
        self.store = store
        self.post = post
        car = store.reading?.controlsCarID ?? 0
        host = store.connection?.host
        isDemo = store.isDemo
        linked = store.isDemo
    }

    private func call(_ req: FleetRequest) async throws -> FleetReply {
        guard let store, !isDemo, !store.isDemo, !Task.isCancelled, let connection = store.connection,
              connection.source == .history, connection.host == host, store.reading?.controlsCarID == car,
              let token = connection.validToken else { throw FleetFailure.access }
        let reader = try Reader(address: connection.host, source: .history)
        return try await post(reader, req, token)
    }

    private func update(_ reply: FleetReply) throws {
        guard let domain = reply.domain, try Reader(address: domain, source: .history).host == domain else {
            throw FleetFailure.unavailable
        }
        linked = reply.linked
        requiresPairing = reply.requiresPairing == true
        pairingURL = linked ? URL(string: "https://www.tesla.com/_ak/" + domain) : nil
        setCooldown(reply.retryAfter ?? 0)
    }

    private func setCooldown(_ seconds: Int) {
        retryAt = seconds > 0 ? Date.now.addingTimeInterval(Double(min(seconds, 31 * 86400))) : nil
    }

    func acknowledge() {
        guard unconfirmed else { return }
        unconfirmed = false
        message = nil
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !busy, !unconfirmed else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            try await operation()
        } catch FleetFailure.cancelled {
            message = "Cancelled. Nothing was sent to the vehicle."
        } catch FleetFailure.access {
            message = "Refresh Overview to sign in again."
        } catch FleetFailure.unconfirmed {
            unconfirmed = true
            message = Self.feedback("unconfirmed")
        } catch FleetFailure.response(let error, let delay) {
            if error == "unconfirmed" { unconfirmed = true }
            if error == "rateLimited" { setCooldown(delay > 0 ? delay : 60) }
            if error == "unpaired" { requiresPairing = true }
            message = Self.feedback(error)
        } catch {
            message = "Controls unavailable. Check the server and connection."
        }
    }

    func loadStatus() async {
        guard !isDemo else { return }
        await perform { try self.update(await self.call(FleetRequest(op: "status", car: self.car))) }
    }

    func connect(open: (URL) async throws -> URL) async {
        guard !isDemo, !linked else { return }
        await perform {
            let start = try await self.call(FleetRequest(op: "start", car: self.car))
            let (url, state) = try FleetOAuth.authorize(start)
            let callback: URL
            do { callback = try await open(url) } catch { throw FleetFailure.cancelled }
            let code = try FleetOAuth.code(from: callback, state: state)
            try self.update(await self.call(FleetRequest(op: "finish", car: self.car, state: state, code: code)))
        }
    }

    func disconnect() async {
        guard !isDemo else { return }
        await perform {
            try self.update(await self.call(FleetRequest(op: "disconnect", car: self.car)))
            self.message = "Tesla disconnected from this server."
        }
    }

    func send(_ action: String, value: Int = 0) async {
        guard linked, retryAt.map({ $0 <= .now }) ?? true else { return }
        await perform {
            if self.isDemo {
                self.message = "Simulated. No command sent."
                return
            }
            if ["unlock", "trunk", "frunk", "ventWindows", "closeWindows"].contains(action) {
                let context = LAContext()
                guard (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                         localizedReason: "Confirm access to your vehicle.")) == true else {
                    throw FleetFailure.cancelled
                }
            }
            let ready = try await self.call(FleetRequest(op: "prepare", car: self.car, action: action, value: value))
            guard ready.linked, let nonce = ready.nonce, nonce.wholeMatch(of: /[A-Za-z0-9_-]{20,100}/) != nil else {
                throw FleetFailure.unavailable
            }
            let sent = try await self.call(FleetRequest(op: "command", car: self.car, action: action, value: value, nonce: nonce))
            guard sent.linked, (try? self.update(sent)) != nil else { throw FleetFailure.unconfirmed }
            self.message = "Vehicle confirmed the command. Refresh Overview for the latest TeslaMate reading."
        }
    }

    static func feedback(_ code: String) -> String {
        switch code {
        case "billing": "Tesla’s billing limit or payment status is blocking commands. Check Billing & Usage. TeslaMate readings still work."
        case "rateLimited": "Tesla has paused commands. Nothing will retry automatically."
        case "unconfirmed": "No confirmation received. Check the vehicle before trying again."
        case "asleep": "The vehicle is asleep or unreachable. No wake request was sent."
        case "signIn": "Reconnect Tesla. If already linked, disconnect here first."
        case "unpaired": "Pair the virtual key in the Tesla app first."
        case "unsupported": "This vehicle doesn’t support that signed command."
        case "region": "Check your Tesla account region and vehicle permissions."
        case "expired": "The confirmation expired. Review the command again."
        case "busy": "Another request is in progress. Try again when it finishes."
        case "rejected": "The request was refused. Check vehicle conditions and permissions."
        default: "Tesla is unavailable. No automatic retry."
        }
    }
}
