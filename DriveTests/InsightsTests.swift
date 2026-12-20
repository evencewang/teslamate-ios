import XCTest
@testable import Drive

final class InsightsTests: XCTestCase {
    private let calendar = Snapshot(unit: "km", state: "online", zone: "America/Halifax").historyCalendar

    private func day(_ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2024, month: month, day: day))!
    }

    func testServerCalendarIncludesMidnightExactlyOnceAndKeepsLocalDays() {
        let spring = calendar.span(.day, containing: day(3, 10))
        let fall = calendar.span(.day, containing: day(11, 3))
        XCTAssertEqual(spring.upperBound.timeIntervalSince(spring.lowerBound), 23 * 3600)
        XCTAssertEqual(fall.upperBound.timeIntervalSince(fall.lowerBound), 25 * 3600)
        XCTAssertEqual(calendar.span(.weekOfYear, containing: day(3, 10)), day(3, 4)..<day(3, 11))
        let trips = [Trip(start: day(3, 10).addingTimeInterval(-30), minutes: 1, km: 2, seconds: 29),
                     Trip(start: day(3, 10).addingTimeInterval(-30), minutes: 0, km: 4, seconds: 30)]
        let charges = [Charge(start: day(3, 11).addingTimeInterval(-20), minutes: 0, kWh: 1, from: nil, to: nil,
                              seconds: 20)]
        let total = Rollup(trips: trips, charges: charges, in: spring)
        XCTAssertEqual(total.trips, 1)
        XCTAssertEqual(total.drivingSeconds, 30)
        XCTAssertEqual(total.km, 4)
        XCTAssertEqual(total.charges, 0)
        XCTAssertEqual(total.addedKWh, 0)
        XCTAssertNil(total.cost)
        XCTAssertNil(total.efficiency)
        XCTAssertEqual(Rollup(charges: charges, in: calendar.span(.day, containing: day(3, 11))).addedKWh, 1)
    }

    func testOnlyComparableCompletePeriodsCanShowChange() {
        let march = day(3, 1)..<day(4, 1), february = day(2, 1)..<day(3, 1)
        XCTAssertTrue(calendar.canCompare(march, february, since: day(1, 1), through: day(4, 1)))
        XCTAssertTrue(calendar.canCompare(day(3, 10)..<day(3, 11), day(3, 9)..<day(3, 10),
                                          since: day(1, 1), through: day(4, 1)))
        XCTAssertFalse(calendar.canCompare(march, february, since: day(2, 2), through: day(4, 1)))
        XCTAssertFalse(calendar.canCompare(march, february, since: day(1, 1), through: day(3, 31)))
        XCTAssertFalse(calendar.canCompare(march, march, since: day(1, 1), through: day(4, 1)))
        XCTAssertFalse(calendar.canCompare(march, day(2, 2)..<day(3, 1), since: day(1, 1), through: day(4, 1)))
        let hour = day(1, 1)..<day(1, 1).addingTimeInterval(3600)
        let later = day(1, 2)..<day(1, 2).addingTimeInterval(3600)
        XCTAssertFalse(calendar.canCompare(hour, later, since: day(1, 1), through: day(4, 1)))
    }

    func testSavedSundayCannotStandInForWednesday() throws {
        let sunday = day(3, 10), wednesday = day(3, 13).addingTimeInterval(3600)
        let trips = [Trip(start: sunday, minutes: 2, km: 8)]
        let saved = Snapshot(unit: "km", state: "online", week: [Day(day: sunday, km: 8, kWh: 0)],
                             trips: trips, zone: calendar.timeZone.identifier,
                             totals: Rollup(trips: trips).totals(since: day(2, 1)))
        let saturday = HistoryPeriod.dates(day(3, 9), day(3, 9))
        for period in [HistoryPeriod.today, .yesterday, .week, .month, .dates(day(3, 7), day(3, 11))] {
            let result = TrendComparison(snapshot: saved, selected: period, baseline: saturday, now: wednesday)
            XCTAssertNil(result.values)
            XCTAssertNotNil(result.notice)
            XCTAssertFalse(result.comparable)
        }
        let partial = TrendComparison(snapshot: saved, selected: .dates(sunday, sunday), baseline: saturday, now: wednesday)
        XCTAssertEqual(partial.values?.selected.km, 8)
        XCTAssertFalse(partial.comparable)
        XCTAssertNotNil(partial.notice)
        let covered = TrendComparison(snapshot: saved, selected: saturday, baseline: .dates(day(3, 8), day(3, 8)), now: wednesday)
        XCTAssertTrue(covered.comparable)
        XCTAssertEqual(try XCTUnwrap(covered.values).selected.km, 0)
        XCTAssertNil(covered.notice)
    }

    func testChartSeriesMatchesUnderlyingSessionsAcrossMonthBoundaries() {
        let spans = (-2...0).map { calendar.span(.month, containing: day(3, 31), offset: $0) }
        let trips = [Trip(start: day(2, 29), minutes: 1440, km: 40),
                     Trip(start: day(1, 1), minutes: 0, km: 4),
                     Trip(start: day(4, 1), minutes: 0, km: 5)]
        let charges = [Charge(start: day(2, 1), minutes: 1, kWh: 3, from: 10, to: 20)]
        let chart = Rollup.series(spans, trips: trips, charges: charges)
        XCTAssertEqual(chart.map(\.km), [4, 0, 40])
        XCTAssertEqual(chart.map(\.addedKWh), [0, 3, 0])
        for (span, bucket) in zip(spans, chart) {
            let details = Rollup(trips: trips, charges: charges, in: span)
            XCTAssertEqual(bucket.month(span.lowerBound), details.month(span.lowerBound))
        }
    }

    func testChartKeepsMeasuredSubtotalsSeparateFromFullTotals() {
        let date = day(1, 1)
        let missing = Trip(start: date, minutes: 3, km: nil, estimatedKm: 18)
        let partial = Rollup(trips: [missing, Trip(start: date, minutes: 2, km: 9)],
                             charges: [Charge(start: date, minutes: 1, kWh: 4, from: 10, to: 20),
                                       Charge(start: date, minutes: 1, kWh: nil, from: nil, to: nil)])
        XCTAssertNil(partial.km)
        XCTAssertNil(partial.addedKWh)
        XCTAssertEqual(TrendMetric.distance.value(partial), 9)
        XCTAssertEqual(TrendMetric.charging.value(partial), 4)
        XCTAssertFalse(TrendMetric.distance.covered(partial))
        XCTAssertFalse(TrendMetric.charging.covered(partial))
        XCTAssertNil(TrendMetric.distance.value(Rollup(trips: [missing])))
        XCTAssertEqual(TrendMetric.distance.value(Rollup()), 0)
    }

    func testDistanceCoverageAndWeightedConsumption() throws {
        let date = day(1, 2)
        let total = Rollup(trips: [
            Trip(start: date, minutes: 1, km: 10, energyKWh: 1, seconds: 80),
            Trip(start: date, minutes: 1, km: 90, energyKWh: 18),
            Trip(start: date, minutes: 1, km: 5),
            Trip(start: date, minutes: 1, km: 0, energyKWh: 4),
            Trip(start: date, minutes: 1, km: nil, energyKWh: 9, estimatedKm: 12)
        ])
        XCTAssertEqual(total.trips, 5)
        XCTAssertEqual(total.measuredTrips, 4)
        XCTAssertEqual(total.measuredKm, 105)
        XCTAssertEqual(total.estimatedKm, 12)
        XCTAssertNil(total.km)
        XCTAssertEqual(total.drivingSeconds, 320)
        XCTAssertEqual(total.consumptionTrips, 2)
        XCTAssertEqual(total.energyKWh, 19)
        XCTAssertEqual(try XCTUnwrap(total.month(date).consumptionWhKm), 190, accuracy: 0.001)
    }

    func testWeightedChargeMetricsUseIndependentPairs() throws {
        let date = day(2, 12)
        func charge(_ added: Double?, _ grid: Double?, _ cost: Double?, _ level: Int?, _ range: Double?) -> Charge {
            Charge(start: date, minutes: 1, kWh: added, from: nil, to: level, usedKWh: grid, cost: cost, endRangeKm: range)
        }
        let total = Rollup(charges: [
            charge(9, 10, 0, 50, 200), charge(24, 30, 12, 100, 500),
            charge(5, nil, 25, 49, 150), charge(4, 2, nil, 60, nil), charge(nil, 0, nil, nil, 200)
        ])
        XCTAssertEqual(total.totals(since: date).cost, 37)
        XCTAssertEqual(total.priced, 3)
        XCTAssertEqual(total.rateCharges, 2)
        XCTAssertEqual(total.efficiencyCharges, 2)
        XCTAssertEqual(total.rangeCharges, 2)
        XCTAssertNil(total.addedKWh)
        XCTAssertNil(total.usedKWh)
        XCTAssertEqual(try XCTUnwrap(total.efficiency), 33.0 / 40, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(total.costPerKWh), 0.30, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(total.projectedRangeKm), 700.0 / 1.5, accuracy: 0.0001)
    }

    func testPatternsUseCompletionWeekdayAndOnlyValidConsumptionSamples() {
        let monday = day(1, 8)
        let patterns = DrivingPatterns(trips: [
            Trip(start: monday.addingTimeInterval(-60), minutes: 1, km: 10, energyKWh: 2, outsideC: 0),
            Trip(start: monday, minutes: 1, km: 101, energyKWh: 20),
            Trip(start: monday, minutes: 1, km: 3, outsideC: 21)
        ], calendar: calendar)
        XCTAssertEqual(patterns.weekday.map(\.trips), [3, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(patterns.temperature.map(\.trips), [0, 1, 0, 0])
        XCTAssertEqual(patterns.distance.map(\.trips), [0, 1, 0, 1])
    }
}
