import Foundation

struct EngineReport: Decodable, Equatable, Sendable {
    let version, revision, frequency, zone, range: String
    let previousStart, start, end: Int64
    let evidence: ReportFigures
    let aboveInput, invalidCosts: Int
    let highlights: ReportHighlights?

    static func decode(_ data: Data, for report: ConsumptionReport, snapshot: Snapshot) throws -> Self {
        guard let result = try? JSONDecoder().decode(Self.self, from: data) else { throw ReportFailure.invalid }
        guard result.matches(report, snapshot: snapshot) else { throw ReportFailure.changed }
        return result
    }

    func matches(_ report: ConsumptionReport, snapshot: Snapshot) -> Bool {
        let earlier = report.period.interval(in: snapshot.historyCalendar, asOf: report.span.lowerBound)
        return snapshot.archiveScope?.wholeMatch(of: /[a-f0-9]{64}/) != nil && zone == snapshot.zone
            && frequency == report.period.rawValue && start == report.start
            && end == Int64(report.span.upperBound.timeIntervalSince1970)
            && previousStart == Int64(earlier.lowerBound.timeIntervalSince1970)
            && evidence.matches(report)
    }

    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        version = try fields.read("version")
        revision = try fields.read("revision")
        frequency = try fields.read("frequency")
        zone = try fields.read("zone")
        range = try fields.read("range")
        previousStart = try fields.read("previousStart")
        start = try fields.read("start")
        end = try fields.read("end")
        evidence = try fields.read("evidence")
        aboveInput = try fields.read("aboveInput")
        invalidCosts = try fields.read("invalidCosts")
        highlights = try fields.optional("highlights")
        let p = evidence.current
        guard fields.done, version == "consumption-v1", revision.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              let period = ReportPeriod(rawValue: frequency), TimeZone(identifier: zone) != nil,
              range == "rated" || range == "ideal", previousStart > 0, previousStart < start, start < end,
              end <= Int64(Date.now.timeIntervalSince1970) + 300,
              aboveInput >= 0, aboveInput <= min(p.addedCharges, p.gridCharges) - p.pairedCharges,
              invalidCosts >= 0, invalidCosts <= p.charges - p.pricedCharges,
              highlights?.valid(for: period) != false else { throw ReportFailure.invalid }
    }
}

struct ReportFigures: Decodable, Equatable, Sendable {
    let current, previous: ReportValues
    let comparableDriving: Bool
    let consumptionChangePercent, energyChangeKWh, distanceContributionKWh, rateContributionKWh: Double?

    init(local report: ConsumptionReport) {
        self.init(report, compare: report.comparable)
    }

    private init(_ report: ConsumptionReport, compare: Bool) {
        current = ReportValues(report.current, partial: report.partial)
        previous = ReportValues(report.previous, partial: report.previousPartial)
        if compare, let old = previous.consumptionWhKm, old > 0, let new = current.consumptionWhKm,
           let before = previous.estimatedDrivingKWh, let after = current.estimatedDrivingKWh {
            comparableDriving = true
            consumptionChangePercent = 100 * (new - old) / old
            energyChangeKWh = after - before
            distanceContributionKWh = (report.current.measuredKm - report.previous.measuredKm) * old / 1000
            rateContributionKWh = report.current.measuredKm * (new - old) / 1000
        } else {
            comparableDriving = false
            consumptionChangePercent = nil
            energyChangeKWh = nil
            distanceContributionKWh = nil
            rateContributionKWh = nil
        }
    }

    fileprivate func matches(_ report: ConsumptionReport) -> Bool {
        // The engine checks prior completed history. The offline copy also checks its last refresh time.
        let local = ReportFigures(report, compare: comparableDriving)
        return current.matches(local.current) && previous.matches(local.previous)
            && comparableDriving == local.comparableDriving
            && agrees(consumptionChangePercent, local.consumptionChangePercent)
            && agrees(energyChangeKWh, local.energyChangeKWh)
            && agrees(distanceContributionKWh, local.distanceContributionKWh)
            && agrees(rateContributionKWh, local.rateContributionKWh)
    }

    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        current = try fields.read("current")
        previous = try fields.read("previous")
        comparableDriving = try fields.read("comparableDriving")
        consumptionChangePercent = try fields.read("consumptionChangePercent")
        energyChangeKWh = try fields.read("energyChangeKWh")
        distanceContributionKWh = try fields.read("distanceContributionKWh")
        rateContributionKWh = try fields.read("rateContributionKWh")
        let changes = [consumptionChangePercent, energyChangeKWh, distanceContributionKWh, rateContributionKWh]
        guard fields.done, comparableDriving == (current.fullDriving && previous.fullDriving),
              changes.allSatisfy({ ($0 != nil) == comparableDriving && validPrecision($0) }),
              (consumptionChangePercent ?? 0) >= -100 else { throw ReportFailure.invalid }
    }
}

struct ReportValues: Decodable, Equatable, Sendable {
    let partial: Bool
    let trips, measuredTrips, energyTrips, charges, addedCharges, gridCharges: Int
    let pricedCharges, pairedCharges, rateCharges, rangeCharges: Int
    let measuredKm, energyTripKm, estimatedDrivingKWh, consumptionWhKm: Double?
    let addedKWh, gridKWh, efficiencyPercent, knownCost, gridPricePerKWh: Double?

    fileprivate var fullDriving: Bool { !partial && trips > 0 && energyTrips == trips }

    fileprivate init(_ r: Rollup, partial: Bool) {
        self.partial = partial
        trips = r.trips
        measuredTrips = r.measuredTrips
        energyTrips = r.consumptionTrips
        charges = r.charges
        addedCharges = r.addedCharges
        gridCharges = r.gridCharges
        pricedCharges = r.priced
        pairedCharges = r.efficiencyCharges
        rateCharges = r.rateCharges
        rangeCharges = r.rangeCharges
        measuredKm = measuredTrips > 0 ? r.measuredKm : nil
        energyTripKm = energyTrips > 0 ? r.consumptionKm : nil
        estimatedDrivingKWh = r.energyKWh
        consumptionWhKm = r.consumptionWhKm
        addedKWh = addedCharges > 0 ? r.added : nil
        gridKWh = gridCharges > 0 ? r.used : nil
        efficiencyPercent = r.efficiency.map { $0 * 100 }
        knownCost = r.cost
        gridPricePerKWh = r.costPerKWh
    }

    fileprivate func matches(_ local: Self) -> Bool {
        trips == local.trips && measuredTrips == local.measuredTrips && energyTrips == local.energyTrips
            && charges == local.charges && addedCharges == local.addedCharges && gridCharges == local.gridCharges
            && pricedCharges == local.pricedCharges && pairedCharges == local.pairedCharges
            && rateCharges == local.rateCharges && rangeCharges == local.rangeCharges
            && agrees(measuredKm, local.measuredKm) && agrees(energyTripKm, local.energyTripKm)
            && agrees(estimatedDrivingKWh, local.estimatedDrivingKWh) && agrees(consumptionWhKm, local.consumptionWhKm)
            && agrees(addedKWh, local.addedKWh) && agrees(gridKWh, local.gridKWh)
            && agrees(efficiencyPercent, local.efficiencyPercent)
            && agrees(knownCost, local.knownCost, tolerance: 0.005)
            && agrees(gridPricePerKWh, local.gridPricePerKWh, tolerance: 0.00005)
    }

    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        partial = try fields.read("partial")
        trips = try fields.read("trips")
        measuredTrips = try fields.read("measuredTrips")
        energyTrips = try fields.read("energyTrips")
        charges = try fields.read("charges")
        addedCharges = try fields.read("addedCharges")
        gridCharges = try fields.read("gridCharges")
        pricedCharges = try fields.read("pricedCharges")
        pairedCharges = try fields.read("pairedCharges")
        rateCharges = try fields.read("rateCharges")
        rangeCharges = try fields.read("rangeCharges")
        measuredKm = try fields.read("measuredKm")
        energyTripKm = try fields.read("energyTripKm")
        estimatedDrivingKWh = try fields.read("estimatedDrivingKWh")
        consumptionWhKm = try fields.read("consumptionWhKm")
        addedKWh = try fields.read("addedKWh")
        gridKWh = try fields.read("gridKWh")
        efficiencyPercent = try fields.read("efficiencyPercent")
        knownCost = try fields.read("knownCost")
        gridPricePerKWh = try fields.read("gridPricePerKWh")
        func measured(_ value: Double?, _ count: Int) -> Bool {
            (value != nil) == (count > 0) && (value ?? 0) >= 0 && validPrecision(value)
        }
        guard fields.done, trips >= 0, trips <= Int32.max, energyTrips >= 0, energyTrips <= measuredTrips, measuredTrips <= trips,
              charges >= 0, charges <= Int32.max,
              [addedCharges, gridCharges, pricedCharges, rangeCharges].allSatisfy({ $0 >= 0 && $0 <= charges }),
              pairedCharges >= 0, pairedCharges <= min(addedCharges, gridCharges),
              rateCharges >= 0, rateCharges <= min(pricedCharges, gridCharges),
              measured(measuredKm, measuredTrips), measured(energyTripKm, energyTrips),
              (energyTripKm ?? 0) <= (measuredKm ?? 0), measured(estimatedDrivingKWh, energyTrips),
              measured(consumptionWhKm, energyTrips), measured(addedKWh, addedCharges), measured(gridKWh, gridCharges),
              measured(efficiencyPercent, pairedCharges), (efficiencyPercent ?? 0) <= 100,
              (knownCost != nil) == (pricedCharges > 0), (gridPricePerKWh != nil) == (rateCharges > 0),
              validPrecision(knownCost, scale: 100), validPrecision(gridPricePerKWh, scale: 10_000)
        else { throw ReportFailure.invalid }
    }
}

private func validPrecision(_ value: Double?, scale: Double = 10) -> Bool {
    guard let value else { return true }
    return value.isFinite && (value * scale).rounded() / scale == value
}

// Compare with the unrounded archive totals, including half-step ties and floating-point summation noise.
private func agrees(_ value: Double?, _ local: Double?, tolerance: Double = 0.05) -> Bool {
    guard let value, let local else { return value == local }
    return abs(value - local) <= tolerance + 1e-8
}

struct ReportHighlights: Decodable, Equatable, Sendable {
    struct Week: Decodable, Equatable, Sendable {
        let drives, observedDrives: Int
        let motionCoverage, powerCoverage, hardAccelerations, hardBraking, recoveredKWh, regenPercent: Double?
    }
    struct Month: Decodable, Equatable, Sendable {
        let sessions, fast, other, unknown, heating, heatingKnown: Int
    }
    struct Year: Decodable, Equatable, Sendable {
        let samples, recentSamples: Int
        let confidence: String
        let usableKWh, belowPeakPercent: Double?
    }
    let week: Week?
    let month: Month?
    let year: Year?

    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        week = try fields.optional("week", keys: ["drives", "observedDrives", "motionCoverage", "powerCoverage",
                                                "hardAccelerations", "hardBraking", "recoveredKWh", "regenPercent"])
        month = try fields.optional("month", keys: ["sessions", "fast", "other", "unknown", "heating", "heatingKnown"])
        year = try fields.optional("year", keys: ["samples", "recentSamples", "confidence", "usableKWh", "belowPeakPercent"])
        guard fields.done else { throw ReportFailure.invalid }
    }

    fileprivate func valid(for period: ReportPeriod) -> Bool {
        func bounded(_ value: Double?, _ limit: Double) -> Bool { (0...limit).contains(value ?? 0) }
        switch (period, week, month, year) {
        case let (.week, w?, nil, nil):
            return (1...4000).contains(w.drives) && (0...w.drives).contains(w.observedDrives)
                && bounded(w.motionCoverage, 100) && bounded(w.powerCoverage, 100)
                && bounded(w.hardAccelerations, 1e7) && bounded(w.hardBraking, 1e7)
                && bounded(w.recoveredKWh, 1e6) && bounded(w.regenPercent, 1e6)
        case let (.month, nil, m?, nil):
            return (1...100_000).contains(m.sessions) && (0...m.sessions).contains(m.fast)
                && (0...m.sessions).contains(m.other) && m.unknown >= 0 && m.unknown == m.sessions - m.fast - m.other
                && (0...m.fast).contains(m.heatingKnown) && (0...m.heatingKnown).contains(m.heating)
        case let (.year, nil, nil, y?):
            return (0...1_000_000).contains(y.samples) && (0...min(10, y.samples)).contains(y.recentSamples)
                && ["none", "limited", "supported"].contains(y.confidence)
                && bounded(y.usableKWh, 1000) && bounded(y.belowPeakPercent, 100)
                && (y.confidence == "supported" ? y.recentSamples == 10 && y.usableKWh != nil && y.belowPeakPercent != nil
                                                : y.belowPeakPercent == nil)
        default: return false
        }
    }
}

// Require explicit nulls for missing measurements and reject unrelated fields, including identifiers.
struct ReportFields {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
    private let values: KeyedDecodingContainer<Key>
    private var remaining: Set<String>
    var done: Bool { remaining.isEmpty }

    init(_ decoder: Decoder) throws {
        values = try decoder.container(keyedBy: Key.self)
        remaining = Set(values.allKeys.map(\.stringValue))
    }

    mutating func read<T: Decodable>(_ key: String) throws -> T {
        remaining.remove(key)
        return try values.decode(T.self, forKey: Key(stringValue: key))
    }

    mutating func optional<T: Decodable>(_ key: String, keys: Set<String>? = nil) throws -> T? {
        remaining.remove(key)
        let field = Key(stringValue: key)
        guard let value = try values.decodeIfPresent(T.self, forKey: field) else { return nil }
        if let keys {
            let nested = try values.nestedContainer(keyedBy: Key.self, forKey: field)
            guard Set(nested.allKeys.map(\.stringValue)) == keys else { throw ReportFailure.invalid }
        }
        return value
    }
}
