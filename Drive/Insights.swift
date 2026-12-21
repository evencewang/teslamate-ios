import Foundation

extension Snapshot {
    var historyCalendar: Calendar { Calendar.reporting(in: timeZone) }
}

extension Calendar {
    static func reporting(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    func span(_ component: Component, containing date: Date, offset: Int = 0) -> Range<Date> {
        guard let shifted = self.date(byAdding: component, value: offset, to: date),
              let interval = dateInterval(of: component, for: shifted) else { return date..<date }
        return interval.start..<interval.end
    }

    func canCompare(_ first: Range<Date>, _ second: Range<Date>, since: Date?, through: Date) -> Bool {
        guard let since, !first.isEmpty, !second.isEmpty, !first.overlaps(second),
              min(first.lowerBound, second.lowerBound) >= since,
              max(first.upperBound, second.upperBound) <= through,
              [first.lowerBound, first.upperBound, second.lowerBound, second.upperBound].allSatisfy({
                  startOfDay(for: $0) == $0
              }) else { return false }
        let days = dateComponents([.day], from: first.lowerBound, to: first.upperBound).day
        if days == dateComponents([.day], from: second.lowerBound, to: second.upperBound).day { return true }
        return [Component.month, .year].contains {
            span($0, containing: first.lowerBound) == first && span($0, containing: second.lowerBound) == second
        }
    }
}

extension Trip {
    var hasConsumption: Bool {
        guard let km, let energyKWh else { return false }
        return km.isFinite && km > 0 && energyKWh.isFinite && energyKWh > 0
    }
}

extension Charge {
    var hasRange: Bool {
        guard let endRangeKm, let to else { return false }
        return endRangeKm.isFinite && endRangeKm > 0 && (50...100).contains(to)
    }

    var hasGridRate: Bool {
        guard let usedKWh, let cost else { return false }
        return usedKWh.isFinite && usedKWh > 0 && cost.isFinite
    }

    var hasEfficiency: Bool {
        guard let usedKWh, let kWh else { return false }
        return usedKWh.isFinite && usedKWh > 0 && (0...usedKWh).contains(kWh)
    }
}

struct Rollup: Sendable {
    private(set) var trips = 0, measuredTrips = 0, estimatedTrips = 0, consumptionTrips = 0
    private(set) var charges = 0, addedCharges = 0, gridCharges = 0, priced = 0
    private(set) var efficiencyCharges = 0, rateCharges = 0, rangeCharges = 0
    private(set) var measuredKm = 0.0
    private(set) var estimatedKm: Double?
    private(set) var energyKWh: Double?
    private(set) var cost: Double?
    private var duration = 0.0
    private(set) var consumptionKm = 0.0
    private(set) var added = 0.0, used = 0.0
    private var efficiencyAdded = 0.0, efficiencyUsed = 0.0
    private var gridCost = 0.0, pricedGrid = 0.0
    private var rangeKm = 0.0, rangeLevel = 0.0

    // Preserve the server's distinction between an empty period and an incomplete total.
    var km: Double? { measuredTrips == trips ? measuredKm : nil }
    var addedKWh: Double? { addedCharges == charges ? added : nil }
    var usedKWh: Double? { gridCharges == charges ? used : nil }
    var drivingSeconds: Int { Int(duration.rounded()) }
    var consumptionWhKm: Double? { energyKWh.map { 1000 * $0 / consumptionKm } }
    var efficiency: Double? { efficiencyUsed > 0 ? efficiencyAdded / efficiencyUsed : nil }
    var costPerKWh: Double? { pricedGrid > 0 ? gridCost / pricedGrid : nil }
    var projectedRangeKm: Double? { rangeLevel > 0 ? 100 * rangeKm / rangeLevel : nil }

    init(trips: [Trip] = [], charges: [Charge] = [], in span: Range<Date>? = nil) {
        for trip in trips where span?.contains(trip.end) != false { add(trip) }
        for charge in charges where span?.contains(charge.end) != false { add(charge) }
    }

    static func series(_ spans: [Range<Date>], trips: [Trip], charges: [Charge]) -> [Rollup] {
        guard let first = spans.first, let last = spans.last else { return [] }
        var values = Array(repeating: Rollup(), count: spans.count)
        func index(_ date: Date) -> Int? {
            guard first.lowerBound <= date, date < last.upperBound else { return nil }
            return spans.firstIndex { $0.contains(date) }
        }
        for trip in trips {
            if let i = index(trip.end) { values[i].add(trip) }
        }
        for charge in charges {
            if let i = index(charge.end) { values[i].add(charge) }
        }
        return values
    }

    func month(_ date: Date) -> Month {
        Month(month: date, trips: trips, charges: charges, km: km, addedKWh: addedKWh, usedKWh: usedKWh,
              cost: cost, priced: priced, consumptionWhKm: consumptionWhKm, projectedRangeKm: projectedRangeKm)
    }

    func totals(since: Date?) -> Totals {
        Totals(since: since, trips: trips, charges: charges, km: km, addedKWh: addedKWh, cost: cost, priced: priced)
    }

    mutating func add(_ trip: Trip) {
        trips += 1
        duration += trip.seconds ?? Double(trip.minutes) * 60
        if let km = trip.km, km.isFinite, km >= 0 {
            measuredTrips += 1
            measuredKm += km
            if trip.hasConsumption, let energy = trip.energyKWh {
                consumptionTrips += 1
                consumptionKm += km
                energyKWh = (energyKWh ?? 0) + energy
            }
        } else if let estimate = trip.estimatedKm, estimate.isFinite, estimate >= 0 {
            estimatedTrips += 1
            estimatedKm = (estimatedKm ?? 0) + estimate
        }
    }

    mutating func add(_ charge: Charge) {
        charges += 1
        if let battery = charge.kWh, battery.isFinite, battery >= 0 {
            added += battery
            addedCharges += 1
        }
        if let grid = charge.usedKWh, grid.isFinite, grid >= 0 {
            used += grid
            gridCharges += 1
            if charge.hasEfficiency, let battery = charge.kWh {
                efficiencyAdded += battery
                efficiencyUsed += grid
                efficiencyCharges += 1
            }
            if charge.hasGridRate, let price = charge.cost {
                gridCost += price
                pricedGrid += grid
                rateCharges += 1
            }
        }
        if let price = charge.cost, price.isFinite {
            cost = (cost ?? 0) + price
            priced += 1
        }
        if charge.hasRange, let km = charge.endRangeKm, let level = charge.to {
            rangeKm += km
            rangeLevel += Double(level)
            rangeCharges += 1
        }
    }
}

struct DrivingPatterns {
    static let temperatures = [0.0, 10, 20]
    static let distances = [10.0, 50, 100]
    private(set) var temperature = Array(repeating: Rollup(), count: temperatures.count + 1)
    private(set) var distance = Array(repeating: Rollup(), count: distances.count + 1)
    private(set) var weekday = Array(repeating: Rollup(), count: 7)

    init(trips: [Trip], calendar: Calendar) {
        for trip in trips {
            let day = calendar.component(.weekday, from: trip.end)
            weekday[(day - calendar.firstWeekday + 7) % 7].add(trip)
            guard trip.hasConsumption, let km = trip.km else { continue }
            distance[Self.distances.firstIndex { km < $0 } ?? Self.distances.count].add(trip)
            if let degrees = trip.outsideC, degrees.isFinite {
                temperature[Self.temperatures.firstIndex { degrees < $0 } ?? Self.temperatures.count].add(trip)
            }
        }
    }
}
