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
            Trip(start: now.addingTimeInterval(-3 * 3600), minutes: 51, km: 61.2,
                 id: 12, energyKWh: 10.2, maxSpeedKmH: 104, ascentM: 112, descentM: 93, outsideC: 12.7, seconds: 3060),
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
            Charge(start: start(1, 12, 4), minutes: 85, kWh: 9.5, from: 69, to: 82,
                   usedKWh: 10.4, cost: 2.28, outsideC: 14.2, id: 5, seconds: 5100),
            Charge(start: start(2, 14, 6), minutes: 32, kWh: 29.8, from: 36, to: 78, id: 4, seconds: 1920),
            Charge(start: start(3, 21, 40), minutes: 28, kWh: 3.2, from: 73, to: 78, id: 3, seconds: 1680),
            Charge(start: start(5, 20, 3), minutes: 135, kWh: 15.6, from: 55, to: 77, id: 2, seconds: 8100),
            Charge(start: start(6, 18, 32), minutes: 77, kWh: 9.3, from: 66, to: 79, id: 1, seconds: 4620)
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
        let vehicle = Vehicle(odometerKm: 32682, estimatedRangeKm: 295, insideC: 21.5, outsideC: 13.6,
                              temperatureUnit: "C", chargeLimit: 80, pluggedIn: true,
                              version: "2026.32.4", finishAt: now.addingTimeInterval(2100),
                              sampledAt: now.addingTimeInterval(-150), pressureUnit: "psi",
                              frontLeftBar: 2.84, frontRightBar: 2.88, rearLeftBar: 2.86, rearRightBar: 2.83)
        let monthlyKm: [Double] = [1382, 978, 1581, 1908, 1239, 1492, 1623, 1891, 1460, 1391, 1128, 953]
        let efficiency: [Double] = [190, 182, 177, 162, 158, 166, 170, 179, 162, 167, 175, 180]
        let first = calendar.date(from: calendar.dateComponents([.year, .month], from: today))!
        let months = monthlyKm.enumerated().map { index, km in
            let energy = (km * efficiency[index] / 1000).rounded()
            let count = Int(km / 105)
            let month = calendar.date(byAdding: .month, value: index - 11, to: first)!
            let missing = charges.filter { $0.cost == nil && calendar.isDate($0.end, equalTo: month, toGranularity: .month) }
            return Month(month: month,
                         trips: Int(km / 22), charges: count, km: km, addedKWh: energy,
                         usedKWh: (energy * 1.09).rounded(), cost: energy * 0.21, priced: count - missing.count,
                         consumptionWhKm: efficiency[index], projectedRangeKm: 453 - Double(index))
        }
        let totals = Totals(since: start(620), trips: 1622, charges: 321, km: 30791,
                            addedKWh: 5761, cost: 1209.81, priced: 291)
        let odometer = Odometer(firstAt: start(620), firstKm: 1820, latestAt: now.addingTimeInterval(-150),
                                latestKm: 32682, loggedKm: 30791, missingTrips: 1, estimatedTrips: 1, estimatedKm: 14.8)
        return Snapshot(unit: "km", state: "charging", recordedAt: now.addingTimeInterval(-120),
                        battery: 74, rangeKm: 326, powerKW: 7.2, addedKWh: 12.8,
                        week: week, trips: trips, charges: charges, zone: "UTC",
                        vehicle: vehicle, months: months, totals: totals, odometer: odometer,
                        status: VehicleStatus(state: "charging", locked: true, windowsOpen: false,
                                              driverFront: false, driverRear: false, passengerFront: false, passengerRear: false,
                                              doorsOpen: false, frunkOpen: false, trunkOpen: false,
                                              climateOn: false, pluggedIn: true, feedAt: now))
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
