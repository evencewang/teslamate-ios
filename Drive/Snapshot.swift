import Foundation

struct Snapshot: Codable, Equatable, Sendable {
    var unit: String
    let state: String
    var recordedAt: Date?
    var battery: Int?
    var rangeKm: Double?
    var rangeKind: String?
    var powerKW: Double?
    var addedKWh: Double?
    var week: [Day]?
    var trips: [Trip]?
    var charges: [Charge]?
    var zone: String?
    var vehicle: Vehicle?
    var earlierTrips: [Trip]?
    var earlierCharges: [Charge]?
    var months: [Month]?
    var totals: Totals?
    var odometer: Odometer?
    var editCosts: Bool?
    var archiveScope: String?
    var hasArchive: Bool?
    var hasAdvice: Bool?
    var hasAnalysis: Bool?
    var canReanalyze: Bool?
    var hasReports: Bool?
    var hasSavedReports: Bool?
    var hasCurrentDrive: Bool?
    var currentDrive: CurrentDrive?
    var controlsCarID: Int?
    var status: VehicleStatus?

    var lastKnown: VehicleStatus {
        var result = status ?? VehicleStatus(locked: vehicle?.locked, windowsOpen: vehicle?.windowsOpen,
                                             pluggedIn: vehicle?.pluggedIn)
        // A retained state can outlast the broker connection. Prefer a known SQL state if the feed is quiet.
        let recent = result.feedAt.map { (-60...600).contains(-$0.timeIntervalSinceNow) } ?? false
        if result.state == nil || (!recent && state != "unknown") { result.state = state }
        return result
    }

    var timeZone: TimeZone { zone.flatMap(TimeZone.init(identifier:)) ?? .current }

    var summary: Snapshot {
        var result = self
        result.week = nil
        result.trips = nil
        result.charges = nil
        result.vehicle = nil
        result.earlierTrips = nil
        result.earlierCharges = nil
        result.months = nil
        result.totals = nil
        result.odometer = nil
        result.editCosts = nil
        result.archiveScope = nil
        result.hasArchive = nil
        result.hasAdvice = nil
        result.hasAnalysis = nil
        result.canReanalyze = nil
        result.hasReports = nil
        result.hasSavedReports = nil
        result.hasCurrentDrive = nil
        result.currentDrive = nil
        result.controlsCarID = nil
        result.status = nil
        return result
    }

    static func decode(_ data: Data) throws -> Snapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var snapshot = try decoder.decode(Self.self, from: data)
        let olderTrips = snapshot.earlierTrips ?? []
        let olderCharges = snapshot.earlierCharges ?? []
        let months = snapshot.months ?? []
        guard let week = snapshot.week, let trips = snapshot.trips, let charges = snapshot.charges,
              week.count == 7, trips.count <= 12, charges.count <= 12,
              olderTrips.count <= 28, olderCharges.count <= 28,
              months.count <= 12, months.allSatisfy(\.valid),
              zip(months, months.dropFirst()).allSatisfy({ $0.month < $1.month }),
              snapshot.totals?.valid != false, snapshot.vehicle?.valid != false,
              snapshot.odometer?.valid != false, snapshot.editCosts == nil,
              snapshot.currentDrive == nil, snapshot.hasCurrentDrive == nil,
              snapshot.hasArchive == nil, snapshot.hasAdvice == nil, snapshot.hasAnalysis == nil,
              snapshot.canReanalyze == nil, snapshot.hasReports == nil, snapshot.hasSavedReports == nil, snapshot.archiveScope == nil,
              (1...Int(Int32.max)).contains(snapshot.controlsCarID ?? 1),
              let zone = snapshot.zone, TimeZone(identifier: zone) != nil,
              ["km", "mi"].contains(snapshot.unit),
              ["charging", "driving", "online", "offline", "asleep", "unknown"].contains(snapshot.state),
              snapshot.rangeKind == nil,
              snapshot.battery.map({ (0...100).contains($0) }) ?? true,
              snapshot.rangeKm.map({ (0...5000).contains($0) }) ?? true,
              snapshot.powerKW.map({ (0...5000).contains($0) }) ?? true,
              snapshot.addedKWh.map({ (0...10000).contains($0) }) ?? true,
              snapshot.recordedAt.map({ $0.timeIntervalSince1970 > 0 && $0.timeIntervalSinceNow < 300 }) ?? true,
              zip(week, week.dropFirst()).allSatisfy({ $0.day < $1.day }),
              week.allSatisfy({ $0.day.timeIntervalSince1970 > 0 && $0.day.timeIntervalSinceNow < 300
                  && $0.km.validAmount && $0.kWh.validAmount }),
              (trips + olderTrips).allSatisfy(\.valid),
              (charges + olderCharges).allSatisfy(\.valid)
        else { throw CocoaError(.coderReadCorrupt) }
        // Standard-only icons cannot substitute for a car-bound history reading.
        snapshot.vehicle?.locked = nil
        snapshot.vehicle?.windowsOpen = nil
        if snapshot.controlsCarID == nil || snapshot.status?.valid == false { snapshot.status = nil }
        if let status = snapshot.status {
            snapshot.status?.windowsOpen = status.windowReading
        }
        snapshot.trips = trips + olderTrips
        snapshot.charges = charges + olderCharges
        snapshot.earlierTrips = nil
        snapshot.earlierCharges = nil
        return snapshot
    }
}

private extension Date {
    var validEvent: Bool { timeIntervalSince1970 > 0 && timeIntervalSinceNow < 300 }
}

private extension Optional where Wrapped == Double {
    var validAmount: Bool { (0...100_000_000).contains(self ?? 0) }
    var validTemperature: Bool { (-100...100).contains(self ?? 0) }
    var validCost: Bool { (-100_000_000...100_000_000).contains(self ?? 0) }
}

struct VehicleStatus: Codable, Equatable, Sendable {
    var state: String?
    var locked: Bool?
    var windowsOpen: Bool?
    var driverFront: Bool?
    var driverRear: Bool?
    var passengerFront: Bool?
    var passengerRear: Bool?
    var doorsOpen: Bool?
    var frunkOpen: Bool?
    var trunkOpen: Bool?
    var climateOn: Bool?
    var pluggedIn: Bool?
    var feedAt: Date?

    fileprivate var valid: Bool {
        feedAt?.validEvent != false &&
        ["online", "asleep", "offline", "driving", "charging", "suspended", "updating", "unavailable"].contains(state ?? "unavailable")
    }

    // A positive reading wins while the independent window topics catch up.
    var windowReading: Bool? {
        let signals = [windowsOpen, driverFront, driverRear, passengerFront, passengerRear]
        if signals.contains(true) { return true }
        return signals.allSatisfy { $0 == false } ? false : nil
    }

    func matches(_ action: String) -> Bool? {
        switch action {
        case "wake": state.map { ["online", "driving", "charging"].contains($0) }
        case "lock", "unlock": locked.map { $0 == (action == "lock") }
        case "ventWindows", "closeWindows": windowReading.map { $0 == (action == "ventWindows") }
        case "climateOn", "climateOff": climateOn.map { $0 == (action == "climateOn") }
        case "frunk": frunkOpen
        default: nil
        }
    }

    var openWindows: [String] {
        [(driverFront, "Driver front"), (driverRear, "Driver rear"),
         (passengerFront, "Passenger front"), (passengerRear, "Passenger rear")]
            .compactMap { $0.0 == true ? $0.1 : nil }
    }

    var powerState: String {
        switch state {
        case "online", "charging", "driving": "Awake"
        case "asleep": "Asleep"
        case "suspended", "falling asleep": "Falling asleep"
        case "offline": "Offline"
        case "updating": "Updating"
        default: "Unknown"
        }
    }
}

struct Vehicle: Codable, Equatable, Sendable {
    var odometerKm: Double?
    var estimatedRangeKm: Double?
    var insideC: Double?
    var outsideC: Double?
    var temperatureUnit: String?
    var chargeLimit: Int?
    var locked: Bool?
    var windowsOpen: Bool?
    var pluggedIn: Bool?
    var speedKmH: Double?
    var version: String?
    var finishAt: Date?
    var sampledAt: Date?
    var pressureUnit: String?
    var frontLeftBar: Double?
    var frontRightBar: Double?
    var rearLeftBar: Double?
    var rearRightBar: Double?

    fileprivate var valid: Bool {
        odometerKm.validAmount && (0...5000).contains(estimatedRangeKm ?? 0)
        && insideC.validTemperature && outsideC.validTemperature
        && ["C", "F"].contains(temperatureUnit ?? "C")
        && ["psi", "bar"].contains(pressureUnit ?? "bar")
        && [frontLeftBar, frontRightBar, rearLeftBar, rearRightBar].allSatisfy { (0...12).contains($0 ?? 0) }
        && (0...100).contains(chargeLimit ?? 0) && (0...500).contains(speedKmH ?? 0)
        && sampledAt?.validEvent != false && (version == nil || version?.wholeMatch(of: /20[0-9]{2}(?:\.[0-9]{1,4}){1,4}/) != nil)
        && (finishAt.map { abs($0.timeIntervalSinceNow) <= 7 * 86400 } ?? true)
    }
}

struct Day: Codable, Equatable, Sendable {
    let day: Date
    let km: Double?
    let kWh: Double?
}

struct SessionKey: Hashable {
    let id: Int?
    let start: Date
}

extension Date {
    func sessionEnd(seconds: Double?, minutes: Int) -> Date {
        guard let seconds else { return addingTimeInterval(Double(minutes) * 60) }
        // Preserve PostgreSQL microseconds so a fractional start cannot shift midnight into yesterday.
        let micros = (timeIntervalSince1970 * 1_000_000).rounded() + (seconds * 1_000_000).rounded()
        return Date(timeIntervalSince1970: micros / 1_000_000)
    }
}

struct Trip: Codable, Equatable, Sendable {
    let start: Date
    let minutes: Int
    let km: Double?
    var id: Int?
    var energyKWh: Double?
    var maxSpeedKmH: Double?
    var ascentM: Int?
    var descentM: Int?
    var outsideC: Double?
    var seconds: Double?
    var estimatedKm: Double?
    var key: SessionKey { SessionKey(id: id, start: start) }

    var averageKmH: Double? {
        guard let km, let seconds, seconds > 0 else { return nil }
        return km * 3600 / seconds
    }

    var valid: Bool {
        start.validEvent && (0...525600).contains(minutes) && km.validAmount
        && (1...Int(Int32.max)).contains(id ?? 1) && energyKWh.validAmount
        && (0...31_536_030).contains(seconds ?? 0) && estimatedKm.validAmount
        && (km == nil || estimatedKm == nil)
        && (0...500).contains(maxSpeedKmH ?? 0) && outsideC.validTemperature
        && (0...1_000_000).contains(ascentM ?? 0) && (0...1_000_000).contains(descentM ?? 0)
    }
}

struct Charge: Codable, Equatable, Sendable {
    let start: Date
    let minutes: Int
    let kWh: Double?
    let from: Int?
    let to: Int?
    var usedKWh: Double?
    var cost: Double?
    var outsideC: Double?
    var id: Int?
    var seconds: Double?
    var endRangeKm: Double?
    var key: SessionKey { SessionKey(id: id, start: start) }
    var end: Date { start.sessionEnd(seconds: seconds, minutes: minutes) }

    var averageKW: Double? {
        guard let kWh, let seconds, seconds > 0 else { return nil }
        return kWh * 3600 / seconds
    }

    var valid: Bool {
        start.validEvent && (0...525600).contains(minutes) && kWh.validAmount
        && (0...100).contains(from ?? 0) && (0...100).contains(to ?? 0)
        && usedKWh.validAmount && cost.validCost && outsideC.validTemperature && (0...5000).contains(endRangeKm ?? 0)
        && (1...Int(Int32.max)).contains(id ?? 1) && (0...31_536_030).contains(seconds ?? 0)
    }
}

struct Odometer: Codable, Equatable, Sendable {
    let firstAt: Date
    let firstKm: Double
    let latestAt: Date
    let latestKm: Double
    let loggedKm: Double
    let missingTrips: Int
    let estimatedTrips: Int
    let estimatedKm: Double

    var increase: Double { latestKm - firstKm }
    var gap: Double { increase - loggedKm }

    fileprivate var valid: Bool {
        firstAt.validEvent && latestAt.validEvent && firstAt <= latestAt && firstKm <= latestKm
        && [firstKm, latestKm, loggedKm, estimatedKm].allSatisfy { (0...100_000_000).contains($0) }
        && estimatedTrips >= 0 && estimatedTrips <= missingTrips
        && (estimatedTrips > 0 || estimatedKm == 0)
    }
}

struct Month: Codable, Equatable, Sendable {
    let month: Date
    let trips: Int
    let charges: Int
    let km: Double?
    let addedKWh: Double?
    let usedKWh: Double?
    var cost: Double?
    var priced: Int
    let consumptionWhKm: Double?
    let projectedRangeKm: Double?

    fileprivate var valid: Bool {
        month.validEvent && trips >= 0 && charges >= 0 && priced >= 0 && priced <= charges
        && km.validAmount && addedKWh.validAmount && usedKWh.validAmount && cost.validCost
        && consumptionWhKm.validAmount && (0...5000).contains(projectedRangeKm ?? 0)
    }
}

struct Totals: Codable, Equatable, Sendable {
    let since: Date?
    let trips: Int
    let charges: Int
    let km: Double?
    let addedKWh: Double?
    var cost: Double?
    var priced: Int

    fileprivate var valid: Bool {
        since?.validEvent != false && trips >= 0 && charges >= 0 && priced >= 0 && priced <= charges
        && km.validAmount && addedKWh.validAmount && cost.validCost
    }
}
