import Foundation

extension Trip {
    var end: Date { start.sessionEnd(seconds: seconds, minutes: minutes) }
}

extension Charge {
    func historyDetail(live: Snapshot?) -> (charge: Charge, editable: Bool) {
        guard var current = live?.charges?.first(where: { $0.key == key }) else { return (self, false) }
        if current.endRangeKm == nil { current.endRangeKm = endRangeKm }
        return (current, current.id != nil && live?.editCosts == true)
    }
}

extension Snapshot {
    var historyDays: Range<Date> {
        let calendar = historyCalendar
        let last = calendar.span(.day, containing: week?.last?.day ?? .now)
        let first = totals?.since.map { calendar.startOfDay(for: $0) } ?? last.lowerBound
        return min(first, last.lowerBound)..<last.upperBound
    }
}

enum HistoryPeriod: Hashable {
    case today, yesterday, week, month, lifetime, dates(Date, Date)

    // Calendar choices include both days. An exclusive end keeps midnight in exactly one period.
    func bounds(in calendar: Calendar, now: Date = .now) -> Range<Date>? {
        let today = calendar.span(.day, containing: now)
        switch self {
        case .today: return today
        case .yesterday: return calendar.span(.day, containing: now, offset: -1)
        case .week: return calendar.span(.day, containing: now, offset: -6).lowerBound..<today.upperBound
        case .month: return calendar.span(.month, containing: now).lowerBound..<today.upperBound
        case .lifetime: return nil
        case .dates(let a, let b):
            return calendar.startOfDay(for: min(a, b))..<calendar.span(.day, containing: max(a, b)).upperBound
        }
    }

    static func covering(_ span: Range<Date>, in calendar: Calendar) -> Self {
        .dates(span.lowerBound, calendar.startOfDay(for: span.upperBound.addingTimeInterval(-1)))
    }

    func label(in calendar: Calendar) -> String {
        switch self {
        case .today: return "Today"
        case .yesterday: return "Yesterday"
        case .week: return "Last 7 days"
        case .month: return "This month"
        case .lifetime: return "Lifetime"
        case .dates(let a, let b):
            let style = Date.FormatStyle(timeZone: calendar.timeZone).month(.abbreviated).day()
            func label(_ date: Date) -> String {
                date.formatted(calendar.isDate(date, equalTo: .now, toGranularity: .year) ? style : style.year())
            }
            if calendar.isDate(a, inSameDayAs: b) { return label(a) }
            return "\(label(min(a, b))) – \(label(max(a, b)))"
        }
    }
}

enum HistoryFocus: String {
    case all = "All"
    case consumption = "With consumption"
    case missingDistance = "Missing measured distance"
    case odometer = "Missing distance within odometer dates"
    case missingEnergy = "Missing energy estimate"
    case priced = "With cost"
    case unpriced = "Missing cost"
    case range = "With projected range"
    case gridRate = "With grid rate"
    case efficiency = "With efficiency"

    func matches(_ entry: HistoryEntry, odometer: Odometer? = nil) -> Bool {
        switch self {
        case .all: true
        case .consumption: entry.trip?.hasConsumption == true
        case .missingDistance: entry.trip.map { $0.km == nil } == true
        case .odometer:
            entry.trip.map { trip in
                trip.km == nil && (odometer.map { trip.start >= $0.firstAt && trip.end <= $0.latestAt } ?? true)
            } == true
        case .missingEnergy: entry.trip.map { $0.km != nil && !$0.hasConsumption } == true
        case .priced: entry.charge?.cost != nil
        case .unpriced: entry.charge.map { $0.cost == nil } == true
        case .range: entry.charge?.hasRange == true
        case .gridRate: entry.charge?.hasGridRate == true
        case .efficiency: entry.charge?.hasEfficiency == true
        }
    }
}

enum HistoryEntry {
    case trip(Trip), charge(Charge)

    var trip: Trip? { if case .trip(let trip) = self { return trip }; return nil }
    var charge: Charge? { if case .charge(let charge) = self { return charge }; return nil }
    var key: SessionKey { switch self { case .trip(let t): t.key; case .charge(let c): c.key } }
    var end: Date { switch self { case .trip(let t): t.end; case .charge(let c): c.end } }
    var minutes: Int { switch self { case .trip(let t): t.minutes; case .charge(let c): c.minutes } }
    var amount: Double? { trip?.km ?? charge?.kWh }
}

enum HistoryMetric: String {
    case date = "Date", duration = "Duration", temperature = "Outside temperature"
    case distance = "Distance", estimatedDistance = "Est. distance", energy = "Est. energy used"
    case consumption = "Est. consumption", averageSpeed = "Average speed", topSpeed = "Top speed"
    case ascent = "Ascent", descent = "Descent"
    case added = "Energy added", grid = "Est. grid energy", power = "Avg. battery power"
    case efficiency = "Est. efficiency", cost = "Cost", rate = "Grid cost per kWh"
    case from = "Starting battery", to = "Ending battery", range = "Ending range", projected = "Projected range"

    static func metrics(charging: Bool) -> [Self] {
        charging ? [.added, .duration, .cost, .rate, .grid, .power, .efficiency, .from, .to, .range, .projected, .temperature]
                 : [.distance, .duration, .energy, .consumption, .averageSpeed, .topSpeed, .temperature,
                    .ascent, .descent, .estimatedDistance]
    }

    func value(_ entry: HistoryEntry) -> Double? {
        switch self {
        case .date: return entry.end.timeIntervalSinceReferenceDate
        case .duration: return (entry.trip?.seconds ?? entry.charge?.seconds).map { $0 / 60 } ?? Double(entry.minutes)
        case .temperature: return entry.trip?.outsideC ?? entry.charge?.outsideC
        case .distance: return entry.trip?.km
        case .estimatedDistance: return entry.trip?.estimatedKm
        case .energy: return entry.trip?.energyKWh
        case .consumption:
            guard let t = entry.trip, t.hasConsumption, let energy = t.energyKWh, let km = t.km else { return nil }
            return energy * 1000 / km
        case .averageSpeed: return entry.trip?.averageKmH
        case .topSpeed: return entry.trip?.maxSpeedKmH
        case .ascent: return entry.trip?.ascentM.map(Double.init)
        case .descent: return entry.trip?.descentM.map(Double.init)
        case .added: return entry.charge?.kWh
        case .grid: return entry.charge?.usedKWh
        case .power: return entry.charge?.averageKW
        case .efficiency:
            guard let c = entry.charge, c.hasEfficiency, let added = c.kWh, let grid = c.usedKWh else { return nil }
            return 100 * added / grid
        case .cost: return entry.charge?.cost
        case .rate:
            guard let c = entry.charge, c.hasGridRate, let cost = c.cost, let grid = c.usedKWh else { return nil }
            return cost / grid
        case .from: return entry.charge?.from.map(Double.init)
        case .to: return entry.charge?.to.map(Double.init)
        case .range: return entry.charge?.endRangeKm
        case .projected:
            guard let c = entry.charge, c.hasRange, let km = c.endRangeKm, let level = c.to else { return nil }
            return 100 * km / Double(level)
        }
    }

    func unit(_ snapshot: Snapshot) -> String {
        switch self {
        case .distance, .estimatedDistance, .range, .projected: snapshot.unit
        case .averageSpeed, .topSpeed: snapshot.unit == "mi" ? "mph" : "km/h"
        case .temperature: snapshot.vehicle?.temperatureUnit == "F" ? "°F" : "°C"
        case .ascent, .descent: snapshot.unit == "mi" ? "ft" : "m"
        case .consumption: "Wh/\(snapshot.unit)"
        case .energy, .added, .grid: "kWh"
        case .power: "kW"
        case .from, .to, .efficiency: "%"
        case .cost: snapshot.editCosts == true ? "CAD" : ""
        case .rate: snapshot.editCosts == true ? "CAD/kWh" : "per kWh"
        case .duration: "min"
        case .date: ""
        }
    }

    // Keep limits in source units so changing display preferences cannot change the matching rows.
    private func conversion(_ snapshot: Snapshot) -> (scale: Double, offset: Double) {
        switch self {
        case .distance, .estimatedDistance, .range, .projected, .averageSpeed, .topSpeed: (snapshot.distance(1) ?? 1, 0)
        case .consumption: (1 / (snapshot.distance(1) ?? 1), 0)
        case .ascent, .descent: (snapshot.unit == "mi" ? 1 / 0.3048 : 1, 0)
        case .temperature where snapshot.vehicle?.temperatureUnit == "F": (1.8, 32)
        default: (1, 0)
        }
    }

    func display(_ value: Double, in snapshot: Snapshot) -> Double {
        let (scale, offset) = conversion(snapshot)
        return value * scale + offset
    }

    func source(_ value: Double, in snapshot: Snapshot) -> Double {
        let (scale, offset) = conversion(snapshot)
        return (value - offset) / scale
    }
}

enum HistoryFilter: Equatable {
    case focus(HistoryFocus)
    case limits(HistoryMetric, min: Double?, max: Double?)

    var metric: HistoryMetric? {
        switch self {
        case .limits(let metric, _, _): metric
        case .focus(.consumption): .consumption
        case .focus(.range): .projected
        case .focus(.efficiency): .efficiency
        case .focus(.gridRate): .rate
        default: nil
        }
    }

    func matches(_ entry: HistoryEntry, odometer: Odometer? = nil) -> Bool {
        switch self {
        case .focus(let focus): return focus.matches(entry, odometer: odometer)
        case .limits(let metric, let min, let max):
            guard let value = metric.value(entry), value.isFinite else { return false }
            // Subtracting the Fahrenheit offset can leave rounding noise even near zero Celsius.
            let scale = metric == .temperature ? 32.0 : 1.0
            let tolerance = 4 * Swift.max(value.ulp, scale.ulp)
            return value >= (min ?? -.infinity) - tolerance && value <= (max ?? .infinity) + tolerance
        }
    }

    static func parse(_ metric: HistoryMetric, min: String, max: String, in snapshot: Snapshot) -> Self? {
        func number(_ text: String) -> Double? {
            guard let value = Double(text.replacingOccurrences(of: ",", with: ".")),
                  value.isFinite else { return nil }
            let result = metric.source(value, in: snapshot)
            return result.isFinite ? result : nil
        }
        let lower = number(min), upper = number(max)
        guard lower != nil || upper != nil, min.isEmpty || lower != nil, max.isEmpty || upper != nil,
              (lower ?? -.infinity) <= (upper ?? .infinity) else { return nil }
        return .limits(metric, min: lower, max: upper)
    }
}

struct HistoryQuery {
    var sort: HistoryMetric = .date
    var ascending = false
    var filter: HistoryFilter = .focus(.all)

    func select(_ entries: [HistoryEntry], in span: Range<Date>?, odometer: Odometer? = nil) -> [HistoryEntry] {
        let rows = entries.filter { (span?.contains($0.end) ?? true) && filter.matches($0, odometer: odometer) }
        // Compute derived metrics once and move indices instead of full lifetime records.
        let values = rows.map(sort.value)
        return rows.indices.sorted { a, b in
            let x = values[a], y = values[b]
            if x != y {
                guard let x else { return false }
                guard let y else { return true }
                return ascending ? x < y : x > y
            }
            if rows[a].end != rows[b].end { return rows[a].end > rows[b].end }
            return (rows[a].key.id ?? 0) > (rows[b].key.id ?? 0)
        }.map { rows[$0] }
    }
}

struct HistoryBin {
    let span: Range<Date>
    let component: Calendar.Component
    var count = 0
    var missing = 0
    var sum = 0.0
    var value: Double? { count > 0 && count == missing ? nil : sum }

    func reading(in days: Range<Date>) -> (amount: Double?, partial: Bool) {
        let partial = span.clamped(to: days) != span
        return (partial && count == 0 ? nil : value, partial)
    }

    static func chart(_ entries: [HistoryEntry], in span: Range<Date>, calendar: Calendar) -> [Self] {
        let days = calendar.dateComponents([.day], from: span.lowerBound, to: span.upperBound).day ?? 0
        guard days > 1, !entries.isEmpty else { return [] }
        let unit: Calendar.Component = days <= 14 ? .day : days <= 91 ? .weekOfYear : days <= 550 ? .month : .year
        var bins: [Self] = []
        var start = span.lowerBound
        while start < span.upperBound, let interval = calendar.dateInterval(of: unit, for: start) {
            let end = min(interval.end, span.upperBound)
            bins.append(Self(span: start..<end, component: unit))
            start = end
        }
        for entry in entries {
            let date = entry.end
            guard let index = bins.firstIndex(where: { $0.span.contains(date) }) else { continue }
            bins[index].count += 1
            if let value = entry.amount { bins[index].sum += value }
            else { bins[index].missing += 1 }
        }
        return bins
    }
}
