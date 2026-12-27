import Foundation
import Observation

@MainActor @Observable
final class DriveStore {
    var address: String
    var source: Source
    var signInURL: URL?
    var showAtrium = false
    var atriumEnabled: Bool {
        guard !isDemo, let hosts = AtriumHosts.configured else { return false }
        return connection == nil || connection?.host == hosts.standard || connection?.host == hosts.mobile
    }
    var usesAtrium: Bool { connection != nil && connection?.host == AtriumHosts.configured?.mobile }
    private(set) var connection: Connection?
    private(set) var reading: Snapshot?
    private(set) var checkedAt: Date?
    private(set) var isDemo = false
    private(set) var busy = false
    private(set) var message: String?
    private(set) var needsSignIn = false
    private(set) var fleet: FleetStore?
    private(set) var archive: Archive?
    private(set) var history: Snapshot?
    private(set) var historyMessage: String?
    var sampleReports = [SavedReport]()
    private(set) var reportResults = [ReportPeriod: ReportResult]()
    private(set) var loadingHistory = false
    private let historyFile: HistoryFile
    private let clearAlerts: () -> Void
    private var historyGeneration = UUID()
    private var needsCompletedRefresh = false
    // Keep only the target of an unresolved submission through an automatic sign-in expiry.
    var pendingControl: (host: String, car: Int)?
    private(set) var sessionID = UUID()
    private let vault: Vault
    private let fetch: (Reader, String?) async throws -> Snapshot
    private var lastAttempt: Date?

    init(clearAlerts: (() -> Void)? = nil, vault: Vault = Vault(), historyFile: HistoryFile = HistoryFile(),
         fetch: @escaping (Reader, String?) async throws -> Snapshot = { try await $0.fetch(token: $1) }) {
        self.vault = vault
        self.historyFile = historyFile
        self.fetch = fetch
        self.clearAlerts = clearAlerts ?? { if vault.account == "connection" { ReportAlerts.clear() } }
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
            let driving = ["current-drive", "stale-drive", "ambiguous-drive", "unknown-drive"].contains(example)
            demo(driving: driving)
            if example == "history-settings" {
                // Exercise owner-only Settings sections without credentials or a live reader.
                source = .history
                connection = Connection(host: "cars.example.test", source: .history)
                reading?.hasArchive = true
            } else if example == "report-edit" {
                // Make the monthly fixture editable regardless of the current day.
                reading?.charges = archive?.charges
            } else if driving {
                reading?.hasCurrentDrive = true
                switch example {
                case "current-drive":
                    reading?.currentDrive = CurrentDrive(reported: .active, sampleAge: 3, elapsedSeconds: 1090,
                        distanceKm: 12.4, speedKmH: 0, batteryDrop: 4, energyKWh: 2.2,
                        consumptionWhKm: 177.4, energyDistanceKm: 12.4, energySource: "rated",
                        regen: .init(energyKWh: 0.55, dischargeKWh: 2.75, sharePercent: 20, coveragePercent: 100),
                        acceleration: .init(hardEvents: 1, meanMps2: 0.69, peakMps2: 3.17, p95Mps2: 1.92),
                        braking: .init(hardEvents: 0, meanMps2: 0.82, peakMps2: 2.56, p95Mps2: 2.05),
                        accelerationCoverage: 98.4)
                case "stale-drive": reading?.currentDrive = CurrentDrive(reported: .stale, sampleAge: 135)
                case "ambiguous-drive": reading?.currentDrive = CurrentDrive(reported: .ambiguous)
                default: reading?.currentDrive = CurrentDrive(reported: .unknown)
                }
            } else if example == "offline" {
                source = .history
                clearArchive()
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
                clearArchive()
                reading = Snapshot(unit: "km", state: "unknown", week: [], trips: [], charges: [])
            }
            return
        }
        #endif
        do {
            if let saved = try vault.load() {
                connection = saved
                if let token = saved.validToken, token.hasPrefix(AtriumLogin.prefix),
                   saved.host == AtriumHosts.configured?.mobile {
                    activateAtrium(token)
                }
                address = saved.host
                source = saved.source
                reading = saved.summary
                checkedAt = saved.checkedAt
                if saved.source == .history, saved.validToken != nil, let key = saved.historyKey,
                   let summary = saved.summary, let copy = try? historyFile.load(key: key),
                   summary.zone == copy.zone {
                    archive = copy
                    history = copy.applying(to: summary)
                }
            }
        } catch {
            message = "Couldn’t open the saved connection. Unlock your phone and try again."
        }
    }

    func demo(driving: Bool = false) {
        guard connection == nil, !busy else { return }
        message = nil
        isDemo = true
        checkedAt = .now
        reading = .demo(driving: driving)
        reading?.editCosts = true
        if var sample = reading {
            let copy = Archive.sample(sample)
            let logged = Rollup(trips: copy.trips).measuredKm
            if let odometer = sample.odometer, let first = copy.trips.last?.start {
                let latest = odometer.firstKm + logged + 71
                sample.odometer = Odometer(firstAt: first, firstKm: odometer.firstKm, latestAt: odometer.latestAt,
                                          latestKm: latest, loggedKm: logged, missingTrips: 1, estimatedTrips: 1, estimatedKm: 14.8)
                sample.vehicle?.odometerKm = latest
            }
            reading = sample
            install(copy, on: sample)
        }
        fleet = FleetStore(self)
    }

    func disconnect() {
        guard !busy, fleet?.busy != true else { return }
        if !isDemo {
            do { try vault.delete() } catch {
                message = "Couldn’t remove the saved connection. Unlock your phone and try again."
                return
            }
            if usesAtrium, let token = connection?.token, let hosts = AtriumHosts.configured {
                AtriumSession.shared.activate(nil)
                Task { _ = try? await AtriumLogin(hosts: hosts).renew(token, logout: true) }
            }
            address = AtriumHosts.configured?.standard ?? ""
            source = .standard
            clearAlerts()
        }
        clearArchive()
        isDemo = false
        pendingControl = nil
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

    func refreshProgress(using load: (Reader, String, String) async throws -> CurrentDrive? = {
        try await $0.currentDrive(token: $1, scope: $2)
    }) async {
        guard !isDemo, !needsSignIn, !busy, fleet?.busy != true, signInURL == nil,
              reading?.hasCurrentDrive == true, let scope = reading?.archiveScope,
              let connection, connection.source == .history, let token = connection.validToken else { return }
        let session = sessionID
        let checked = checkedAt
        func stillCurrent() -> Bool {
            !Task.isCancelled && sessionID == session && checkedAt == checked && !busy &&
                self.connection?.validToken == token && reading?.archiveScope == scope &&
                reading?.hasCurrentDrive == true
        }
        do {
            let reader = try Reader(address: connection.host, source: .history)
            let next = try await load(reader, token, scope)
            guard stillCurrent() else { return }
            if reading?.currentDrive != nil && next == nil { needsCompletedRefresh = true }
            reading?.currentDrive = next
            // A failed closure refresh must not lose the only transition to idle.
            if needsCompletedRefresh, next == nil, fleet?.busy != true, signInURL == nil { await refresh() }
        } catch ReadFailure.signIn {
            if stillCurrent() { rejectedSession(token) }
        } catch ReadFailure.progressDisabled {
            guard stillCurrent() else { return }
            // The ordinary snapshot decides whether the session and its saved history are still valid.
            reading?.currentDrive = nil
            if fleet?.busy != true && signInURL == nil { await refresh() }
            if sessionID == session, self.connection?.validToken == token, reading?.archiveScope == scope {
                reading?.hasCurrentDrive = nil
            }
        } catch ReadFailure.unsupported {
            if stillCurrent() {
                reading?.currentDrive = CurrentDrive(reported: .unknown)
            }
        } catch {
            // A connection failure is not proof of closure. The card ages out from its last observation.
        }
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
        if usesAtrium { AtriumSession.shared.activate(nil) }
        current.token = nil
        current.expires = nil
        current.historyKey = nil
        clearArchive()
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

    private func cancelHistoryLoad() {
        historyGeneration = UUID()
        loadingHistory = false
    }

    private func clearArchive() {
        cancelHistoryLoad()
        needsCompletedRefresh = false
        sessionID = UUID()
        reportResults.removeAll()
        sampleReports.removeAll()
        archive = nil
        history = nil
        historyMessage = nil
        if connection?.historyKey != nil { historyFile.remove() }
    }

    func rejectedSession(_ token: String) {
        if connection?.token == token { try? expireSession() }
    }

    func expireIfNeeded() {
        if let expires = connection?.expires, expires <= .now {
            try? expireSession()
        }
    }

    func keepOffline(_ enabled: Bool) {
        guard var current = connection, current.source == .history else { return }
        do {
            if enabled {
                guard let archive, current.validToken != nil, current.expires != nil else { return }
                let key = Archive.newKey()
                try historyFile.save(archive, key: key)
                current.historyKey = key
            } else {
                current.historyKey = nil
                historyFile.remove()
            }
            try vault.save(current)
            connection = current
            historyMessage = nil
        } catch {
            historyFile.remove()
            historyMessage = "Couldn’t change offline storage. Unlock your iPhone and try again."
        }
    }

    func remember(_ result: ReportResult?, for period: ReportPeriod) {
        reportResults[period] = result
    }

    private func install(_ copy: Archive, on snapshot: Snapshot) {
        var copy = copy
        copy.temperatureUnit = snapshot.vehicle?.temperatureUnit ?? copy.temperatureUnit
        if copy.version == nil || copy.version != archive?.version || copy.scope != archive?.scope {
            reportResults.removeAll()
        }
        archive = copy
        history = copy.applying(to: snapshot)
        if let key = connection?.historyKey {
            do { try historyFile.save(copy, key: key) }
            catch {
                historyFile.remove()
                historyMessage = "Couldn’t save the offline copy. The current history is still available."
            }
        }
    }

    @discardableResult
    func loadHistory(force: Bool = false) async -> Bool {
        guard !isDemo, !needsSignIn, let current = connection, current.source == .history,
              let snapshot = reading, let scope = snapshot.archiveScope, let zone = snapshot.zone, let checkedAt
        else { return false }
        guard let token = current.validToken else { try? expireSession(); return false }
        // A confirmed price edit invalidates the revision without changing the dashboard timestamp.
        if !force, archive?.version != nil, archive?.checked == checkedAt { return true }
        cancelHistoryLoad()
        let generation = historyGeneration
        loadingHistory = true
        historyMessage = nil
        defer { if historyGeneration == generation { loadingHistory = false } }
        do {
            let reader = try Reader(address: current.host, source: .history)
            let copy = try await Archive.load(zone: zone, scope: scope, cad: snapshot.editCosts == true,
                                              checked: checkedAt, previous: archive) { offset in
                guard await self.isCurrent(generation, token, checkedAt) else { throw CancellationError() }
                return try await reader.historyPage(offset: offset, token: token)
            }
            try Task.checkCancellation()
            guard isCurrent(generation, token, checkedAt) else { return false }
            install(copy, on: snapshot)
            return true
        } catch ReadFailure.signIn {
            if historyGeneration == generation { try? expireSession() }
        } catch {
            guard historyGeneration == generation, !Task.isCancelled else { return false }
            historyMessage = archive == nil ? "Couldn’t load lifetime history. Only recent records are available."
                                            : "Couldn’t update lifetime history. Showing the last complete copy."
        }
        return false
    }

    private func isCurrent(_ generation: UUID, _ token: String, _ checked: Date) -> Bool {
        historyGeneration == generation && connection?.validToken == token && checkedAt == checked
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
            let session = sessionID
            do {
                let reader = try Reader(address: connection.host, source: .history)
                try await reader.saveCost(charge, cents: cents, token: connection.validToken)
                expireIfNeeded()
                guard sessionID == session, self.connection?.validToken != nil else { return }
            } catch CostFailure.signIn {
                if sessionID == session { try? expireSession() }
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
        cancelHistoryLoad()
        reportResults.removeAll()
        if var copy = archive {
            if let i = copy.charges.firstIndex(where: { $0.key == charge.key }) { copy.charges[i].cost = total }
            copy.version = nil
            install(copy, on: current)
        }
    }

    private func activateAtrium(_ handle: String, grant: AtriumGrant? = nil) {
        AtriumSession.shared.activate(handle, grant: grant) { [weak self] value, until in
            guard let self, var current = connection, current.token == value else { return }
            current.expires = until
            connection = current
            do { try vault.save(current) }
            catch { message = "Couldn’t save the renewed sign-in. Unlock your iPhone and refresh." }
        }
    }

    func signInToAtrium(username: String, password: String) async throws {
        guard atriumEnabled, let hosts = AtriumHosts.configured, !busy, fleet?.busy != true else {
            throw LoginFailure.unavailable
        }
        busy = true
        defer { busy = false }
        let (handle, grant) = try await AtriumLogin(hosts: hosts).enroll(username: username, password: password)
        try await installAtrium(handle: handle, grant: grant, hosts: hosts)
    }

    func installAtrium(handle: String, grant: AtriumGrant, hosts: AtriumHosts,
                       verify: (Reader, AtriumGrant) async throws -> Snapshot = { try await $0.trialSnapshot($1) }) async throws {
        let reader = try Reader(address: hosts.mobile, source: .history)
        let session = sessionID
        do {
            let snapshot = try await verify(reader, grant)
            guard sessionID == session, !Task.isCancelled, snapshot.hasArchive == true,
                  let scope = snapshot.archiveScope, let car = snapshot.controlsCarID,
                  reading?.controlsCarID == nil || reading?.controlsCarID == car,
                  connection?.reportScope == nil || connection?.reportScope == scope else {
                throw LoginFailure.connection
            }
            let now = Date()
            var current = Connection(host: hosts.mobile, source: .history, token: handle, expires: grant.until)
            current.update(with: snapshot, at: now)
            let keep = archive?.scope == scope && archive?.zone == snapshot.zone
            if keep { current.historyKey = connection?.historyKey }
            try vault.save(current)
            activateAtrium(handle, grant: grant)
            if reading?.zone != nil, reading?.zone != snapshot.zone { clearAlerts() }
            if keep {
                cancelHistoryLoad()
                sessionID = UUID()
                reportResults.removeAll()
            } else { clearArchive() }
            if let pendingControl, pendingControl.host == hosts.standard, pendingControl.car == car {
                self.pendingControl = (hosts.mobile, car)
            }
            address = current.host
            source = .history
            connection = current
            reading = snapshot
            checkedAt = now
            lastAttempt = now
            needsCompletedRefresh = false
            message = nil
            needsSignIn = false
            fleet = FleetStore(self)
            fleet?.observe(snapshot)
        } catch { throw LoginFailure.connection }
    }

    func refresh(interactive: Bool = false, cookie: HTTPCookie? = nil, switchingTo choice: Source? = nil) async {
        guard !isDemo, !busy else { return }
        if usesAtrium && (needsSignIn || connection?.validToken == nil) {
            if !needsSignIn { try? expireSession() }
            if interactive { showAtrium = true }
            return
        }
        busy = true
        defer { busy = false }
        message = nil
        lastAttempt = .now
        let session = sessionID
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
            guard !Task.isCancelled, sessionID == session else { return }
            if let token = current.token, token.hasPrefix(AtriumLogin.prefix),
               let until = AtriumSession.shared.expiry(token) { current.expires = until }
            if current.token != nil && current.validToken == nil { throw ReadFailure.signIn }
            cancelHistoryLoad()
            let now = Date()
            let changed = current.source != source ||
                (current.reportScope != nil && current.reportScope != snapshot.archiveScope) ||
                (reading?.zone != nil && reading?.zone != snapshot.zone) ||
                (archive != nil && (archive?.zone != snapshot.zone || archive?.scope != snapshot.archiveScope))
            let revoked = current.source == .history && snapshot.hasArchive != true
            // Generic reminders survive session expiry. A new login still invalidates all private history.
            if changed || revoked { clearAlerts() }
            if changed || cookie != nil || (current.historyKey != nil && revoked) {
                clearArchive()
                current.historyKey = nil
            }
            if snapshot.hasAdvice != true || snapshot.hasAnalysis != reading?.hasAnalysis ||
                snapshot.hasReports != reading?.hasReports || snapshot.hasSavedReports != reading?.hasSavedReports {
                reportResults.removeAll()
            }
            current.update(with: snapshot, at: now)
            needsCompletedRefresh = false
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
            if interactive && usesAtrium {
                showAtrium = true
            } else if interactive && cookie == nil {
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
