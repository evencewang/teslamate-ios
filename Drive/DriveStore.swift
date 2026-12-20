import Foundation
import Observation

@MainActor @Observable
final class DriveStore {
    var address: String
    var source: Source
    var signInURL: URL?
    private(set) var connection: Connection?
    private(set) var reading: Snapshot?
    private(set) var checkedAt: Date?
    private(set) var isDemo = false
    private(set) var busy = false
    private(set) var message: String?
    private(set) var needsSignIn = false
    private(set) var fleet: FleetStore?
    private let vault: Vault
    private let fetch: (Reader, String?) async throws -> Snapshot
    private var lastAttempt: Date?

    init(vault: Vault = Vault(),
         fetch: @escaping (Reader, String?) async throws -> Snapshot = { try await $0.fetch(token: $1) }) {
        self.vault = vault
        self.fetch = fetch
        let settings = Bundle.main.infoDictionary
        address = settings?["DriveHost"] as? String ?? ""
        source = Source(rawValue: settings?["DriveSource"] as? String ?? "") ?? .standard
        #if DEBUG
        let process = ProcessInfo.processInfo
        if vault.account == "connection", process.environment["XCTestConfigurationFilePath"] != nil {
            address = ""
            source = .standard
            return
        }
        if let index = process.arguments.firstIndex(of: "-example"), index + 1 < process.arguments.count {
            address = ""
            source = .standard
            let example = process.arguments[index + 1]
            guard example != "welcome" else { return }
            demo()
            if example == "offline" {
                source = .history
                reading = reading?.summary
                reading?.recordedAt = .now.addingTimeInterval(-7200)
                checkedAt = .now.addingTimeInterval(-3600)
                message = "Offline. Showing your last reading."
            } else if example == "asleep" {
                reading?.status = VehicleStatus(state: "asleep", locked: true, windowsOpen: false,
                                                driverFront: false, driverRear: false, passengerFront: false, passengerRear: false,
                                                climateOn: false, pluggedIn: false, feedAt: .now)
            } else if example == "open" {
                reading?.status = VehicleStatus(state: "online", locked: false, windowsOpen: true,
                                                driverFront: true, passengerRear: true, trunkOpen: true, feedAt: .now)
            } else if example == "unreported" {
                reading?.recordedAt = .now.addingTimeInterval(-37 * 60)
                reading?.vehicle?.chargeLimit = nil
                reading?.status = VehicleStatus(state: "offline", feedAt: .now)
            } else if example == "empty" {
                reading = Snapshot(unit: "km", state: "unknown", week: [], trips: [], charges: [])
            }
            return
        }
        #endif
        do {
            if let saved = try vault.load() {
                connection = saved
                address = saved.host
                source = saved.source
                reading = saved.summary
                checkedAt = saved.checkedAt
            }
        } catch {
            message = "Couldn’t open the saved connection. Unlock your phone and try again."
        }
    }

    func demo() {
        guard connection == nil, !busy else { return }
        message = nil
        isDemo = true
        checkedAt = .now
        reading = .demo()
        reading?.editCosts = true
        fleet = FleetStore(self)
    }

    func disconnect() {
        guard !busy, fleet?.busy != true else { return }
        if !isDemo {
            do { try vault.delete() } catch {
                message = "Couldn’t remove the saved connection. Unlock your phone and try again."
                return
            }
            address = ""
            source = .standard
        }
        isDemo = false
        connection = nil
        fleet = nil
        reading = nil
        checkedAt = nil
        message = nil
        needsSignIn = false
        lastAttempt = nil
    }

    func resume() async {
        guard connection != nil, !needsSignIn, signInURL == nil, fleet?.busy != true,
              lastAttempt.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        await refresh()
    }

    func controlsReading(for target: FleetStore) -> Snapshot? {
        guard fleet === target, !needsSignIn,
              isDemo || (connection?.validToken != nil && reading?.controlsCarID == target.car) else { return nil }
        return reading
    }

    func refreshControls(for target: FleetStore) async {
        guard !isDemo, !target.busy, signInURL == nil, controlsReading(for: target) != nil else { return }
        await refresh()
    }

    private func expireSession() throws {
        guard var current = connection else { return }
        current.token = nil
        current.expires = nil
        connection = current
        needsSignIn = true
        message = "Sign in again to update your readings."
        reading = current.summary
        fleet = nil
        do { try vault.save(current) } catch {
            message = "Couldn’t clear the expired session. Disconnect and try again."
            throw error
        }
    }

    func signInFailed() {
        signInURL = nil
        message = "Sign-in didn’t finish. Check that your server uses Cloudflare email codes."
    }

    func saveCost(_ charge: Charge, cents: Int) async throws {
        guard !busy, (0...999_999).contains(cents), var current = reading, current.editCosts == true,
              charge.id != nil, let index = current.charges?.firstIndex(where: { $0.key == charge.key }),
              current.charges?[index].cost == charge.cost else { throw CostFailure.conflict }
        busy = true
        defer { busy = false }
        if !isDemo {
            guard let connection, connection.source == .history else { throw CostFailure.signIn }
            do {
                let reader = try Reader(address: connection.host, source: .history)
                try await reader.saveCost(charge, cents: cents, token: connection.validToken)
            } catch CostFailure.signIn {
                try? expireSession()
                throw CostFailure.signIn
            }
        }
        let total = Double(cents) / 100
        let difference = total - (charge.cost ?? 0)
        let priced = charge.cost == nil ? 1 : 0
        current.charges?[index].cost = total
        if var totals = current.totals {
            totals.cost = (totals.cost ?? 0) + difference
            totals.priced += priced
            current.totals = totals
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = current.timeZone
        if var months = current.months, let month = months.firstIndex(where: {
            calendar.isDate($0.month, equalTo: charge.end, toGranularity: .month)
        }) {
            months[month].cost = (months[month].cost ?? 0) + difference
            months[month].priced += priced
            current.months = months
        }
        reading = current
    }

    func refresh(interactive: Bool = false, cookie: HTTPCookie? = nil, switchingTo choice: Source? = nil) async {
        guard !isDemo, !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        lastAttempt = .now
        signInURL = nil
        do {
            let reader = try Reader(address: address.trimmingCharacters(in: .whitespacesAndNewlines), source: choice ?? source)
            var current = connection ?? Connection(host: reader.host, source: source)
            guard current.host == reader.host, current.source == source else { throw ReadFailure.address }
            current.source = reader.source
            if let cookie {
                guard [reader.host, "." + reader.host].contains(cookie.domain.lowercased()),
                      cookie.isSecure, cookie.name == "CF_Authorization", cookie.path == "/" else {
                    throw ReadFailure.signIn
                }
                current.token = cookie.value
                current.expires = cookie.isSessionOnly ? nil : cookie.expiresDate
            }
            if current.token != nil, current.validToken == nil {
                throw ReadFailure.signIn
            }

            let snapshot = try await fetch(reader, current.validToken)
            guard !Task.isCancelled else { return }
            let now = Date()
            current.update(with: snapshot, at: now)
            connection = current
            source = current.source
            reading = snapshot
            if current.source == .history, current.validToken != nil, let car = snapshot.controlsCarID {
                if fleet?.car != car { fleet = FleetStore(self) }
                fleet?.observe(snapshot)
            } else {
                fleet = nil
            }
            checkedAt = now
            needsSignIn = false
            try vault.save(current)
        } catch ReadFailure.signIn {
            do { try expireSession() } catch { return }
            if interactive && cookie == nil {
                signInURL = try? Reader(address: address.trimmingCharacters(in: .whitespacesAndNewlines),
                                        source: source).url
            } else {
                message = cookie == nil ? "Sign in again to update your readings." : "Access denied. Check your sign-in and try again."
                if choice != nil { message = "Sign in again, then switch sources." }
            }
        } catch ReadFailure.address {
            message = "Enter a hostname such as cars.example.com. Use HTTPS without a path or custom port."
        } catch ReadFailure.multipleVehicles {
            message = "This dashboard supports one enabled vehicle."
        } catch ReadFailure.unsupported {
            message = (choice ?? source) == .history
                ? "No compatible history add-on found. Check your server or use Standard."
                : "Couldn’t read the TeslaMate dashboard. Check the hostname and server version."
        } catch ReadFailure.offline {
            message = reading == nil ? "You’re offline. Reconnect and try again." : "Offline. Showing your last reading."
        } catch Vault.StorageError.unavailable {
            message = "Couldn’t save this reading securely. It’s available until you close the app."
        } catch {
            message = reading == nil ? "Couldn’t reach your server. Check the address and connection."
                                     : "Refresh failed. Showing your last reading."
        }
    }
}
