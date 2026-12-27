import CryptoKit
import Foundation

struct HistoryPage: Decodable, Sendable {
    let zone: String
    let scope: String
    let version: String
    let total: Int
    let offset: Int
    let next: Int?
    let trips: [Trip]
    let charges: [Charge]

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let page = try? decoder.decode(Self.self, from: data),
              page.scope.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              page.version.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              TimeZone(identifier: page.zone) != nil else { throw ReadFailure.unsupported }
        return page
    }
}

extension Reader {
    func historyRequest(offset: Int, token: String?) throws -> URLRequest {
        guard source == .history, let token else { throw ReadFailure.signIn }
        guard offset >= 0, offset.isMultiple(of: 256) else { throw ReadFailure.unsupported }
        var request = try request(token: token)
        request.setValue(String(offset), forHTTPHeaderField: "X-Drive-Archive")
        return request
    }

    func historyPage(offset: Int, token: String) async throws -> HistoryPage {
        try await perform(historyRequest(offset: offset, token: token), token: token) { bytes, response in
            let data = try await read(bytes, response: response, expected: url,
                                      type: "application/json", limit: 131_072)
            return try HistoryPage.decode(data)
        }
    }
}

struct Archive: Codable, Sendable {
    let zone: String
    let scope: String
    var checked: Date
    var version: String?
    let cad: Bool
    let trips: [Trip]
    var charges: [Charge]
    var temperatureUnit: String?

    static func newKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    // Commit a single complete revision. Never rank a partially downloaded history.
    static func load(zone: String, scope: String, cad: Bool, checked: Date, previous: Archive? = nil,
                     page: @Sendable (Int) async throws -> HistoryPage) async throws -> Self {
        var trips: [Trip] = [], charges: [Charge] = []
        var tripIDs = Set<Int>(), chargeIDs = Set<Int>()
        var offset = 0
        var version: String?
        var total: Int?
        while true {
            try Task.checkCancellation()
            let result = try await page(offset)
            let count = result.trips.count + result.charges.count
            // Reject implausible payloads rather than allocating unbounded memory for an untrusted host.
            let budget = 128 * 1024 * 1024 / max(MemoryLayout<Trip>.stride, MemoryLayout<Charge>.stride)
            guard result.zone == zone, result.scope == scope, result.offset == offset, result.total <= budget,
                  version == nil || version == result.version,
                  total == nil || total == result.total, result.total >= offset,
                  count == min(256, result.total - offset),
                  result.next == (offset + count < result.total ? offset + count : nil)
            else { throw ReadFailure.unavailable }
            // The server's version covers every projected row, the vehicle and reporting zone.
            if offset == 0, var previous, previous.zone == zone, previous.scope == scope, previous.cad == cad,
               previous.version == result.version, previous.trips.count + previous.charges.count == result.total {
                previous.checked = checked
                return previous
            }
            total = result.total
            version = result.version
            for trip in result.trips {
                guard let id = trip.id, trip.valid, trip.seconds != nil,
                      trip.end.timeIntervalSinceNow < 300, tripIDs.insert(id).inserted
                else { throw ReadFailure.unsupported }
                trips.append(trip)
            }
            for charge in result.charges {
                guard let id = charge.id, charge.valid, charge.seconds != nil,
                      charge.end.timeIntervalSinceNow < 300, chargeIDs.insert(id).inserted
                else { throw ReadFailure.unsupported }
                charges.append(charge)
            }
            guard let next = result.next else { break }
            offset = next
        }
        return Archive(zone: zone, scope: scope, checked: checked, version: version, cad: cad, trips: trips, charges: charges)
    }

    func applying(to base: Snapshot) -> Snapshot {
        var snapshot = base
        if snapshot.vehicle == nil, let temperatureUnit, ["C", "F"].contains(temperatureUnit) {
            snapshot.vehicle = Vehicle(temperatureUnit: temperatureUnit)
        }
        snapshot.hasCurrentDrive = nil
        snapshot.currentDrive = nil
        snapshot.trips = trips
        snapshot.charges = charges
        snapshot.zone = zone
        // Currency only. Save still requires the independently authorized live snapshot.
        snapshot.editCosts = cad ? true : nil
        let calendar = snapshot.historyCalendar
        let start = min(trips.lazy.map(\.start).min() ?? .distantFuture,
                        charges.lazy.map(\.start).min() ?? .distantFuture)
        let since = min(base.totals?.since ?? .distantFuture, start)
        snapshot.totals = Rollup(trips: trips, charges: charges).totals(since: since == .distantFuture ? nil : since)
        let months = (-11...0).map { calendar.span(.month, containing: checked, offset: $0) }
        let days = (-6...0).map { calendar.span(.day, containing: checked, offset: $0) }
        snapshot.months = zip(months, Rollup.series(months, trips: trips, charges: charges)).map {
            $1.month($0.lowerBound)
        }
        snapshot.week = zip(days, Rollup.series(days, trips: trips, charges: charges)).map {
            Day(day: $0.lowerBound, km: $1.km, kWh: $1.addedKWh)
        }
        return snapshot
    }
}

// Opt-in offline copy. Only session summaries enter this file. The key stays in the device-only Keychain.
struct HistoryFile: Sendable {
    let directory: URL
    private var url: URL { directory.appendingPathComponent("sessions") }

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("Offline", isDirectory: true)) {
        self.directory = directory
    }

    func save(_ archive: Archive, key: Data) throws {
        guard key.count == 32 else { throw ReadFailure.unsupported }
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        let box = try AES.GCM.seal(JSONEncoder().encode(archive), using: SymmetricKey(data: key))
        guard let data = box.combined else { throw ReadFailure.unavailable }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    func load(key: Data) throws -> Archive {
        guard key.count == 32 else { throw ReadFailure.unsupported }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url, options: .mappedIfSafe))
        let data = try AES.GCM.open(box, using: SymmetricKey(data: key))
        return try JSONDecoder().decode(Archive.self, from: data)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
