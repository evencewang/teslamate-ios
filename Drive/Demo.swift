import SwiftUI

extension Snapshot {
    static func demo(now: Date = .now) -> Snapshot {
        // Keep this fictional week in UTC regardless of the device's time zone or DST.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let today = calendar.startOfDay(for: now)
        func start(_ daysAgo: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
            today.addingTimeInterval(TimeInterval(((hour - daysAgo * 24) * 60 + minute) * 60))
        }

        let trips = [
            Trip(start: now.addingTimeInterval(-3 * 3600), minutes: 51, km: 61.2),
            Trip(start: start(1, 18, 9), minutes: 36, km: 36.4),
            Trip(start: start(1, 9, 21), minutes: 41, km: 36.7),
            Trip(start: start(2, 12, 33), minutes: 42, km: 38.2),
            Trip(start: start(2, 8, 15), minutes: 96, km: 122.8),
            Trip(start: start(3, 9, 10), minutes: 19, km: 12.8),
            Trip(start: start(5, 18, 15), minutes: 21, km: 14.8),
            Trip(start: start(5, 8, 30), minutes: 71, km: 79.6),
            Trip(start: start(6, 15, 26), minutes: 27, km: 21.6),
            Trip(start: start(6, 8, 5), minutes: 36, km: 23.2)
        ]
        let charges = [
            Charge(start: start(1, 12, 4), minutes: 85, kWh: 9.5, from: 69, to: 82),
            Charge(start: start(2, 14, 6), minutes: 32, kWh: 29.8, from: 36, to: 78),
            Charge(start: start(3, 21, 40), minutes: 28, kWh: 3.2, from: 73, to: 78),
            Charge(start: start(5, 20, 3), minutes: 135, kWh: 15.6, from: 55, to: 77),
            Charge(start: start(6, 18, 32), minutes: 77, kWh: 9.3, from: 66, to: 79)
        ]
        let week = (0...6).reversed().map { offset in
            let day = start(offset)
            func completed(_ date: Date, _ minutes: Int) -> Bool {
                calendar.isDate(date.addingTimeInterval(TimeInterval(minutes * 60)), inSameDayAs: day)
            }
            return Day(day: day,
                       km: trips.filter { completed($0.start, $0.minutes) }.compactMap(\.km).reduce(0, +),
                       kWh: charges.filter { completed($0.start, $0.minutes) }.compactMap(\.kWh).reduce(0, +))
        }
        return Snapshot(unit: "km", state: "charging", recordedAt: now.addingTimeInterval(-120),
                        battery: 74, rangeKm: 326, powerKW: 7.2, addedKWh: 12.8,
                        week: week, trips: trips, charges: charges, zone: "UTC")
    }
}

#Preview("Demo data") {
    NavigationStack {
        ScrollView {
            Dashboard(snapshot: .demo(), checkedAt: .now).padding(.horizontal, 20)
        }
        .navigationTitle("Demo data")
    }
}
