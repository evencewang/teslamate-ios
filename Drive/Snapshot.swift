import Foundation

struct Snapshot: Codable, Equatable, Sendable {
    let unit: String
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

    var timeZone: TimeZone { zone.flatMap(TimeZone.init(identifier:)) ?? .current }

    var summary: Snapshot {
        var result = self
        result.week = nil
        result.trips = nil
        result.charges = nil
        return result
    }

    static func decode(_ data: Data) throws -> Snapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(Self.self, from: data)
        guard let week = snapshot.week, let trips = snapshot.trips, let charges = snapshot.charges,
              week.count == 7, trips.count <= 12, charges.count <= 12,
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
              trips.allSatisfy({ $0.start.validEvent && (0...525600).contains($0.minutes) && $0.km.validAmount }),
              charges.allSatisfy({ $0.start.validEvent && (0...525600).contains($0.minutes) && $0.kWh.validAmount
                  && (0...100).contains($0.from ?? 0) && (0...100).contains($0.to ?? 0) })
        else { throw CocoaError(.coderReadCorrupt) }
        return snapshot
    }
}

private extension Date {
    var validEvent: Bool { timeIntervalSince1970 > 0 && timeIntervalSinceNow < 300 }
}

private extension Optional where Wrapped == Double {
    var validAmount: Bool { (0...1_000_000).contains(self ?? 0) }
}

struct Day: Codable, Equatable, Sendable {
    let day: Date
    let km: Double?
    let kWh: Double?
}

struct Trip: Codable, Equatable, Sendable {
    let start: Date
    let minutes: Int
    let km: Double?
}

struct Charge: Codable, Equatable, Sendable {
    let start: Date
    let minutes: Int
    let kWh: Double?
    let from: Int?
    let to: Int?
}
