import SwiftUI

extension Snapshot {
    static func demo(now: Date = .now, driving: Bool = false) -> Snapshot {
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
                              temperatureUnit: "C", chargeLimit: 80, pluggedIn: !driving,
                              version: "2026.32.4", finishAt: driving ? nil : now.addingTimeInterval(2100),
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
        return Snapshot(unit: "km", state: driving ? "driving" : "charging", recordedAt: now.addingTimeInterval(driving ? -3 : -120),
                        battery: 74, rangeKm: 326, powerKW: driving ? nil : 7.2, addedKWh: driving ? nil : 12.8,
                        week: week, trips: trips, charges: charges, zone: "UTC",
                        vehicle: vehicle, months: months, totals: totals, odometer: odometer,
                        status: VehicleStatus(state: driving ? "driving" : "charging", locked: true, windowsOpen: false,
                                              driverFront: false, driverRear: false, passengerFront: false, passengerRear: false,
                                              doorsOpen: false, frunkOpen: false, trunkOpen: false,
                                              climateOn: false, pluggedIn: !driving, feedAt: now))
    }
}

extension Archive {
    static func sample(_ recent: Snapshot, now: Date = .now) -> Archive {
        let calendar = recent.historyCalendar
        var trips = recent.trips ?? []
        var charges = recent.charges ?? []
        for i in trips.indices.dropFirst() {
            let wh = Double(145 + (i * 21) % 95)
            trips[i].energyKWh = trips[i].km.map { $0 * wh / 1000 }
            trips[i].seconds = Double(trips[i].minutes * 60)
        }
        for index in 7...790 where index % 7 != 0 {
            let day = calendar.startOfDay(for: now).addingTimeInterval(-Double(index) * 86400)
            if index == 400 {
                trips.append(Trip(start: day.addingTimeInterval(8 * 3600), minutes: 15, km: nil,
                                  id: 1000 + index, seconds: 900, estimatedKm: 14.8))
                continue
            }
            let month = calendar.component(.month, from: day)
            let outside = 10 - 16 * cos(Double(month - 1) * .pi / 6) + Double(index % 5)
            let km = Double((index * 17) % 107 + 3)
            let wh = 157 + max(0, 12 - outside) * 2 + (km < 10 ? 34 : 0)
            let minutes = Int(km) + 5
            trips.append(Trip(start: day.addingTimeInterval(8 * 3600), minutes: minutes, km: km,
                              id: 1000 + index, energyKWh: wh * km / 1000, maxSpeedKmH: min(110, km + 47),
                              ascentM: Int(km * 2), descentM: Int(km * 3), outsideC: outside, seconds: Double(minutes * 60)))
            if index.isMultiple(of: 3) {
                let added = Double(22 + index % 12)
                charges.append(Charge(start: day.addingTimeInterval(16 * 3600), minutes: 180, kWh: added,
                                      from: 80 - Int(added), to: 80, usedKWh: added / 0.92,
                                      cost: index.isMultiple(of: 12) ? nil : (added * 19).rounded() / 100,
                                      outsideC: outside, id: 1000 + index, seconds: 10800,
                                      endRangeKm: 347 + Double(index % 10)))
            }
        }
        return Archive(zone: "UTC", scope: "demo", checked: now, cad: true, trips: trips, charges: charges)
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
