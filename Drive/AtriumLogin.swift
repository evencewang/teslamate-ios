import CryptoKit
import Foundation
import Security

// Only signed build settings may select the password and vehicle API hosts.
struct AtriumHosts: Sendable, Equatable {
    let standard: String
    let login: String
    let mobile: String

    init?(_ settings: [String: Any]?) {
        guard let standard = settings?["DriveHost"] as? String,
              let login = settings?["DriveLoginHost"] as? String,
              let mobile = settings?["DriveMobileHost"] as? String else { return nil }
        let names = Set([standard, login, mobile])
        guard names.count == 3, names.allSatisfy({ (try? Reader(address: $0, source: .history).host) == $0 })
        else { return nil }
        self.standard = standard
        self.login = login
        self.mobile = mobile
    }

    static let configured = AtriumHosts(Bundle.main.infoDictionary)
}

enum MobileFailure: Error { case rejected, notSent }

enum LoginFailure: Error {
    case unavailable, credentials, limited, expired, device, enrollment, cancelled, connection

    var message: String {
        switch self {
        case .credentials: "Check your Atrium username and password and make sure this iPhone is approved."
        case .limited: "Sign-in is temporarily limited. Try again in 15 minutes."
        case .expired: "Sign in again to reconnect this iPhone."
        case .device: "Unlock the approved iPhone and check its passcode and Face ID settings."
        case .enrollment: "Connect with Cloudflare first. Then open Controls and set up this iPhone for approval."
        case .cancelled: "Sign-in cancelled."
        case .connection: "Couldn’t connect to your dashboard. Check your connection and try again."
        case .unavailable: "Atrium sign-in is unavailable. Try again when you’re online."
        }
    }
}

struct AtriumGrant: Sendable {
    let access: String
    let expires: Date
    let until: Date
}

struct AtriumLogin: Sendable {
    typealias Exchange = @Sendable (URLRequest) async throws -> Data
    typealias Sign = @Sendable (Data) async throws -> Data
    let hosts: AtriumHosts
    var exchange: Exchange = send

    static func send(_ request: URLRequest) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: ReadDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw LoginFailure.unavailable }
        switch http.statusCode {
        case 401: throw LoginFailure.expired
        case 429: throw LoginFailure.limited
        case 204: return Data()
        case 200: break
        default: throw LoginFailure.unavailable
        }
        guard http.mimeType == "application/json", http.expectedContentLength <= 2048 else {
            throw LoginFailure.unavailable
        }
        var result = Data()
        for try await byte in bytes {
            guard result.count < 2048 else { throw LoginFailure.unavailable }
            result.append(byte)
        }
        return result
    }

    private func post(_ input: [String: String]) async throws -> Data {
        guard let endpoint = URL(string: "https://\(hosts.login)/mobile/v1/account") else {
            throw LoginFailure.unavailable
        }
        var r = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        r.httpMethod = "POST"
        r.httpShouldHandleCookies = false
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("1", forHTTPHeaderField: "X-Drive-Login")
        r.httpBody = try JSONEncoder().encode(input)
        try Task.checkCancellation()
        return try await exchange(r)
    }

    func proof(_ action: String, publicKey: Data, sign: Sign) async throws -> (fields: [String: String], message: Data) {
        struct Challenge: Decodable { let nonce: String }
        let key = publicKey.base64EncodedString()
        let data = try await post(["op": "challenge", "purpose": action, "key": key])
        let challenge = try JSONDecoder().decode(Challenge.self, from: data)
        guard challenge.nonce.wholeMatch(of: /[A-Z2-7]{26}/) != nil else { throw LoginFailure.unavailable }
        let message = Data(["Atrium Drive session v1", hosts.login, hosts.mobile, action, key, challenge.nonce]
            .joined(separator: "\n").utf8)
        let signature = try await sign(message)
        return (["op": action, "nonce": challenge.nonce, "key": key, "proof": signature.base64EncodedString()], message)
    }

    func issue(_ fields: [String: String]) async throws -> AtriumGrant {
        struct Result: Decodable { let access: String; let expires, until: Int64 }
        let data = try await post(fields)
        let grant = try JSONDecoder().decode(Result.self, from: data)
        let expires = Date(timeIntervalSince1970: Double(grant.expires))
        let until = Date(timeIntervalSince1970: Double(grant.until))
        guard (45...360).contains(expires.timeIntervalSinceNow), until > expires,
              until.timeIntervalSinceNow <= 180 * 86400 + 60,
              grant.access.utf8.count <= 1400,
              grant.access.wholeMatch(of: /[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+/) != nil else {
            throw LoginFailure.unavailable
        }
        return AtriumGrant(access: grant.access, expires: expires, until: until)
    }

    // The approval key requires user presence. A separate, non-exportable key renews this grant only.
    private typealias Key = SecureEnclave.P256.Signing.PrivateKey
    static let prefix = "atrium:"
    func enroll(username: String, password: String) async throws -> (String, AtriumGrant) {
        guard await PhoneApproval.identifier() != nil else { throw LoginFailure.enrollment }
        guard SecureEnclave.isAvailable,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           [.privateKeyUsage], nil),
              let key = try? Key(accessControl: access) else {
            throw LoginFailure.device
        }
        let (proof, message) = try await proof("login", publicKey: key.publicKey.x963Representation) {
            try key.signature(for: $0).derRepresentation
        }
        var fields = proof
        do {
            fields["approval"] = try await PhoneApproval.sign(message, reason: "Sign in to Atrium Drive on this iPhone.").base64EncodedString()
        } catch FleetFailure.cancelled { throw LoginFailure.cancelled }
        catch { throw LoginFailure.device }
        fields["username"] = username
        fields["password"] = password
        do {
            let grant = try await issue(fields)
            return (Self.prefix + key.dataRepresentation.base64EncodedString(), grant)
        } catch LoginFailure.expired { throw LoginFailure.credentials }
    }

    func renew(_ handle: String, logout: Bool = false) async throws -> AtriumGrant? {
        guard handle.hasPrefix(Self.prefix), let data = Data(base64Encoded: String(handle.dropFirst(Self.prefix.count))),
              let key = try? Key(dataRepresentation: data) else { throw LoginFailure.device }
        let request = try await proof(logout ? "logout" : "renew", publicKey: key.publicKey.x963Representation) {
            try key.signature(for: $0).derRepresentation
        }
        if logout { _ = try await post(request.fields); return nil }
        return try await issue(request.fields)
    }
}

@MainActor
final class AtriumSession {
    typealias Renew = @Sendable (String) async throws -> AtriumGrant
    static let shared = AtriumSession { handle in
        guard let hosts = AtriumHosts.configured,
              let grant = try await AtriumLogin(hosts: hosts).renew(handle) else { throw LoginFailure.unavailable }
        return grant
    }

    private let renew: Renew
    private var handle: String?
    private var grant: AtriumGrant?
    private var onRenewal: ((String, Date) -> Void)?
    private var pending: Task<AtriumGrant, Error>?
    init(renew: @escaping Renew) { self.renew = renew }

    func activate(_ value: String?, grant: AtriumGrant? = nil, onRenewal: ((String, Date) -> Void)? = nil) {
        pending?.cancel()
        pending = nil
        handle = value
        self.grant = grant
        self.onRenewal = onRenewal
    }

    func expiry(_ value: String) -> Date? { value == handle ? grant?.until : nil }

    private func discard(_ bearer: String, for value: String) {
        if handle == value && grant?.access == bearer { grant = nil }
    }

    // Only an idempotent read may be repeated after the temporary bearer expires.
    nonisolated func authorized<T>(_ request: URLRequest, handle: String, host: String?,
                                   send: (URLRequest) async throws -> T) async throws -> T {
        guard let host, let url = request.url, url.scheme == "https", url.host() == host,
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil,
              request.value(forHTTPHeaderField: "Authorization") == nil else { throw MobileFailure.notSent }
        for attempt in 0...1 {
            let bearer: String
            do {
                bearer = try await access(handle)
                try Task.checkCancellation()
            } catch ReadFailure.signIn { throw ReadFailure.signIn }
            catch { throw MobileFailure.notSent }
            var signed = request
            signed.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
            do { return try await send(signed) }
            catch MobileFailure.rejected {
                await discard(bearer, for: handle)
                guard attempt == 0, request.httpMethod == "GET", request.httpBody == nil else {
                    throw MobileFailure.notSent
                }
            } catch ReadFailure.signIn { throw ReadFailure.unavailable }
            catch CostFailure.signIn { throw CostFailure.unavailable }
        }
        throw ReadFailure.unavailable
    }

    func access(_ value: String) async throws -> String {
        guard handle == value else { throw ReadFailure.signIn }
        if let grant, grant.expires.timeIntervalSinceNow > 40 { return grant.access }
        if pending == nil { pending = Task { try await renew(value) } }
        guard let task = pending else { throw ReadFailure.unavailable }
        defer { if pending == task { pending = nil } }
        do {
            let next = try await task.value
            guard handle == value, !task.isCancelled else { throw CancellationError() }
            if pending == task {
                grant = next
                onRenewal?(value, next.until)
            }
            return next.access
        } catch LoginFailure.expired {
            guard handle == value, !task.isCancelled else { throw CancellationError() }
            activate(nil)
            throw ReadFailure.signIn
        } catch { throw ReadFailure.unavailable }
    }
}
