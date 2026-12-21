import XCTest
@testable import Drive

final class ExploreTests: XCTestCase {
    private let snapshot = Snapshot(unit: "km", state: "online", trips: [], zone: "America/Halifax")

    private func date(_ month: Int, _ day: Int, hour: Int = 0) -> Date {
        snapshot.historyCalendar.date(from: DateComponents(year: 2024, month: month, day: day, hour: hour))!
    }

    func testInclusivePeriodsAcrossClockChanges() throws {
        let calendar = snapshot.historyCalendar
        let now = date(3, 10, hour: 22)
        let today = try XCTUnwrap(HistoryPeriod.today.bounds(in: calendar, now: now))
        XCTAssertEqual(today, date(3, 10)..<date(3, 11))
        XCTAssertEqual(today.upperBound.timeIntervalSince(today.lowerBound), 23 * 3600)
        XCTAssertEqual(HistoryPeriod.yesterday.bounds(in: calendar, now: now), date(3, 9)..<date(3, 10))
        XCTAssertEqual(HistoryPeriod.week.bounds(in: calendar, now: now), date(3, 4)..<date(3, 11))
        XCTAssertEqual(HistoryPeriod.month.bounds(in: calendar, now: now), date(3, 1)..<date(3, 11))
        XCTAssertNil(HistoryPeriod.lifetime.bounds(in: calendar, now: now))
        let span = try XCTUnwrap(HistoryPeriod.dates(date(11, 3, hour: 18), date(11, 2, hour: 3)).bounds(in: calendar))
        XCTAssertEqual(span.upperBound.timeIntervalSince(span.lowerBound), 49 * 3600)
        XCTAssertEqual(HistoryPeriod.covering(span, in: calendar).bounds(in: calendar), span)
    }

    func testCompletionTimeOwnsMidnightAndSecondsOverrideRoundedMinutes() throws {
        let calendar = snapshot.historyCalendar
        let midnight = date(3, 10)
        let start = midnight.addingTimeInterval(-31)
        let trip = Trip(start: start, minutes: 1, km: 1, seconds: 30)
        let charge = Charge(start: start, minutes: 1, kWh: 2, from: nil, to: nil, seconds: 31)
        let today = try XCTUnwrap(HistoryPeriod.today.bounds(in: calendar, now: midnight))
        XCTAssertFalse(today.contains(trip.end))
        XCTAssertTrue(today.contains(charge.end))
        XCTAssertTrue(today.contains(Trip(start: start, minutes: 1, km: 2).end))
        XCTAssertFalse(today.contains(today.upperBound))
        XCTAssertEqual(HistoryQuery().select([.charge(charge)], in: today).count, 1)
        XCTAssertTrue(HistoryQuery().select([.trip(trip)], in: today).isEmpty)
        XCTAssertTrue(HistoryBin.chart([.charge(charge)], in: today, calendar: calendar).isEmpty)
    }

    func testFractionalStartPreservesCompletionAtMonthBoundary() {
        let midnight = date(3, 1)
        let start = Date(timeIntervalSince1970: midnight.timeIntervalSince1970 - 120.000003)
        for offset in [-0.000001, 0, 0.000001] {
            let seconds = 120.000003 + offset
            let trip = Trip(start: start, minutes: 2, km: 1, seconds: seconds)
            let charge = Charge(start: start, minutes: 2, kWh: 2, from: nil, to: nil, seconds: seconds)
            XCTAssertEqual(trip.end, midnight.addingTimeInterval(offset))
            XCTAssertEqual(charge.end, trip.end)
        }
    }

    func testDistanceSortKeepsEstimatesSeparateAndMissingLastBothWays() {
        let start = date(2, 1)
        let trips: [HistoryEntry] = [
            .trip(Trip(start: start, minutes: 10, km: nil, id: 1, estimatedKm: 300)),
            .trip(Trip(start: start, minutes: 12, km: 20, id: 2)),
            .trip(Trip(start: start, minutes: 15, km: 10, id: 3)),
            .trip(Trip(start: start, minutes: 12, km: 20, id: 4))
        ]
        var query = HistoryQuery(sort: .distance)
        XCTAssertEqual(query.select(trips, in: nil).compactMap(\.key.id), [4, 2, 3, 1])
        query.ascending = true
        XCTAssertEqual(query.select(trips, in: nil).compactMap(\.key.id), [3, 4, 2, 1])
        query.filter = .limits(.duration, min: 10, max: 12)
        XCTAssertEqual(query.select(trips, in: nil).compactMap(\.key.id), [4, 2, 1])
        query.filter = .focus(.missingDistance)
        XCTAssertEqual(query.select(trips, in: nil).compactMap(\.key.id), [1])
        query.filter = .focus(.missingEnergy)
        XCTAssertEqual(query.select(trips, in: nil).compactMap(\.key.id), [3, 4, 2])
        query.filter = .limits(.distance, min: 0, max: nil)
        XCTAssertEqual(query.select(trips, in: nil).compactMap(\.key.id), [3, 4, 2])
    }

    func testOdometerReviewRequiresBothEndpointsAndFallsBackWithoutBounds() {
        let start = date(2, 1)
        let odometer = Odometer(firstAt: start, firstKm: 100, latestAt: start.addingTimeInterval(60), latestKm: 101,
                                loggedKm: 0, missingTrips: 1, estimatedTrips: 1, estimatedKm: 1)
        let rows: [HistoryEntry] = [
            .trip(Trip(start: start, minutes: 1, km: nil, id: 1, estimatedKm: 1)),
            .trip(Trip(start: start.addingTimeInterval(-1), minutes: 1, km: nil, id: 2)),
            .trip(Trip(start: start, minutes: 2, km: nil, id: 3)),
            .trip(Trip(start: start, minutes: 1, km: 1, id: 4))
        ]
        let review = HistoryQuery(filter: .focus(.odometer))
        XCTAssertEqual(review.select(rows, in: nil, odometer: odometer).compactMap(\.key.id), [1])
        XCTAssertEqual(review.select(rows, in: nil).count, 3)
        let gaps = HistoryQuery(filter: .focus(.missingDistance))
        XCTAssertEqual(gaps.select(rows, in: nil, odometer: odometer).count, 3)
    }

    func testTripMetricsAndDisplayLimits() throws {
        let display = snapshot.displaying(distance: "mi", temperature: "F", pressure: "")
        let trip = HistoryEntry.trip(Trip(start: date(1, 1), minutes: 60, km: 10, energyKWh: 2, maxSpeedKmH: 50,
                                         ascentM: 100, descentM: 80, outsideC: -10, seconds: 3600))
        XCTAssertTrue(HistoryFocus.consumption.matches(trip))
        XCTAssertEqual(HistoryMetric.consumption.value(trip), 200)
        XCTAssertEqual(HistoryMetric.averageSpeed.value(trip), 10)
        XCTAssertEqual(HistoryMetric.topSpeed.value(trip), 50)
        XCTAssertEqual(HistoryMetric.ascent.value(trip), 100)
        XCTAssertEqual(HistoryMetric.descent.value(trip), 80)
        XCTAssertEqual(HistoryMetric.energy.value(trip), 2)
        XCTAssertEqual(HistoryMetric.temperature.display(-10, in: display), 14)
        XCTAssertEqual(HistoryMetric.consumption.display(200, in: display), 321.8688, accuracy: 0.001)
        XCTAssertEqual(HistoryMetric.ascent.display(100, in: display), 328.084, accuracy: 0.001)
        let filter = try XCTUnwrap(HistoryFilter.parse(.temperature, min: "14", max: "14", in: display))
        XCTAssertTrue(filter.matches(trip))
        XCTAssertEqual(filter, HistoryFilter.parse(.temperature, min: "-10", max: "-10", in: snapshot))
        XCTAssertEqual(HistoryFilter.parse(.distance, min: "6,1", max: "6.3", in: display)?.matches(trip), true)
        XCTAssertEqual(HistoryFilter.parse(.distance, min: "", max: "6", in: display)?.matches(trip), false)
        for (low, high) in [("", ""), ("one", "5"), ("3", "2"), ("0", "NaN"), ("-inf", ""), ("", "1e999")] {
            XCTAssertNil(HistoryFilter.parse(.distance, min: low, max: high, in: display))
        }
    }

    func testInclusiveLimitsAllowArithmeticNoiseOnly() throws {
        var charge = Charge(start: date(1, 1), minutes: 10, kWh: 2.5, from: 30, to: 35, usedKWh: 3, cost: 1.20)
        let rate = try XCTUnwrap(HistoryFilter.parse(.rate, min: "0.40", max: "0.40", in: snapshot))
        XCTAssertTrue(rate.matches(.charge(charge)))
        charge.cost = 1.19999999
        XCTAssertFalse(rate.matches(.charge(charge)))
        charge.cost = 1.20000001
        XCTAssertFalse(rate.matches(.charge(charge)))

        let fahrenheit = snapshot.displaying(distance: "", temperature: "F", pressure: "")
        for (celsius, limit) in [(-4.0, "24.8"), (1.0, "33.8"), (1.5, "34.7")] {
            let temperature = try XCTUnwrap(HistoryFilter.parse(.temperature, min: limit, max: limit, in: fahrenheit))
            var trip = Trip(start: date(1, 1), minutes: 10, km: 3, outsideC: celsius)
            XCTAssertTrue(temperature.matches(.trip(trip)))
            trip.outsideC = celsius - 0.00000001
            XCTAssertFalse(temperature.matches(.trip(trip)))
            trip.outsideC = celsius + 0.00000001
            XCTAssertFalse(temperature.matches(.trip(trip)))
        }
    }

    func testChargeDetailPreservesRangeButUsesLiveCostAndEligibility() {
        let archived = Charge(start: date(1, 1), minutes: 20, kWh: 12, from: 40, to: 60,
                              cost: 4, id: 7, endRangeKm: 225)
        var recent = archived
        recent.endRangeKm = nil
        recent.cost = nil
        var live = Snapshot(unit: "km", state: "online", charges: [recent], editCosts: true)
        let detail = archived.historyDetail(live: live)
        XCTAssertTrue(detail.editable)
        XCTAssertNil(detail.charge.cost)
        XCTAssertEqual(detail.charge.endRangeKm, 225)
        XCTAssertEqual(HistoryMetric.projected.value(.charge(detail.charge)), 375)
        live.charges?[0].cost = 0
        live.charges?[0].endRangeKm = 232
        live.editCosts = false
        let updated = archived.historyDetail(live: live)
        XCTAssertFalse(updated.editable)
        XCTAssertEqual(updated.charge.cost, 0)
        XCTAssertEqual(updated.charge.endRangeKm, 232)
        live.charges?[0].id = 8
        live.editCosts = true
        XCTAssertFalse(recent.historyDetail(live: live).editable)
        XCTAssertNil(recent.historyDetail(live: live).charge.cost)
        live.charges?[0].id = nil
        recent.id = nil
        XCTAssertFalse(recent.historyDetail(live: live).editable)
        XCTAssertFalse(archived.historyDetail(live: nil).editable)
    }

    func testFreeChargeIsPricedAndMissingCostsStayLast() {
        let start = date(1, 1)
        var charge = Charge(start: start, minutes: 60, kWh: 8, from: 40, to: 60, usedKWh: 10, cost: 0,
                            outsideC: 3, id: 1, seconds: 3600, endRangeKm: 225)
        let free = HistoryEntry.charge(charge)
        XCTAssertTrue(HistoryFocus.priced.matches(free))
        XCTAssertTrue(HistoryFocus.gridRate.matches(free))
        XCTAssertTrue(HistoryFocus.range.matches(free))
        XCTAssertTrue(HistoryFocus.efficiency.matches(free))
        XCTAssertEqual(HistoryMetric.efficiency.value(free), 80)
        XCTAssertEqual(HistoryMetric.power.value(free), 8)
        XCTAssertEqual(HistoryMetric.rate.value(free), 0)
        XCTAssertEqual(HistoryMetric.range.value(free), 225)
        XCTAssertEqual(HistoryFilter.focus(.range).metric?.value(free), 375)
        XCTAssertTrue(HistoryFilter.limits(.cost, min: 0, max: 0).matches(free))
        charge.id = 2
        charge.cost = 2
        let paid = HistoryEntry.charge(charge)
        XCTAssertEqual(HistoryMetric.rate.value(paid), 0.2)
        charge.id = 3
        charge.cost = nil
        charge.usedKWh = 0
        let unknown = HistoryEntry.charge(charge)
        XCTAssertTrue(HistoryFocus.unpriced.matches(unknown))
        XCTAssertNil(HistoryMetric.efficiency.value(unknown))
        XCTAssertNil(HistoryMetric.rate.value(unknown))
        let all = [unknown, paid, free]
        XCTAssertEqual(HistoryQuery(sort: .cost).select(all, in: nil).compactMap(\.key.id), [2, 1, 3])
        XCTAssertEqual(HistoryQuery(sort: .cost, ascending: true).select(all, in: nil).compactMap(\.key.id), [1, 2, 3])
    }

    func testOfflineChartKeepsSavedReadingsAndDistinguishesUncoveredDays() throws {
        var saved = snapshot
        let calendar = saved.historyCalendar
        let trip = Trip(start: date(3, 10, hour: 9), minutes: 5, km: 8)
        saved.week = [Day(day: date(3, 10), km: 8, kWh: 0)]
        saved.totals = Rollup(trips: [trip]).totals(since: date(3, 8, hour: 11))
        let days = saved.historyDays
        XCTAssertEqual(days, date(3, 8)..<date(3, 11))
        let now = date(3, 13)
        for period in [HistoryPeriod.today, .yesterday] {
            let span = try XCTUnwrap(period.bounds(in: calendar, now: now))
            XCTAssertFalse(span.overlaps(days))
        }
        let week = try XCTUnwrap(HistoryPeriod.week.bounds(in: calendar, now: now))
        let daily = HistoryBin.chart([.trip(trip)], in: week, calendar: calendar)
        XCTAssertEqual(daily.map { $0.reading(in: days).amount }, [nil, 0, 0, 8, nil, nil, nil])
        let monthly = HistoryBin.chart([.trip(trip)], in: date(3, 1)..<date(4, 1), calendar: calendar)
        let reading = try XCTUnwrap(monthly.first { $0.count > 0 }).reading(in: days)
        XCTAssertTrue(reading.partial)
        XCTAssertEqual(reading.amount, 8)
        let charge = Charge(start: now, minutes: 1, kWh: 4, from: nil, to: nil)
        let newer = HistoryBin.chart([.charge(charge)], in: week, calendar: calendar)
        XCTAssertEqual(newer.last?.reading(in: days).amount, 4)
    }

    func testChartDrillInClipsEdgesAndKeepsEmptyAndUnknownDaysDistinct() throws {
        let calendar = snapshot.historyCalendar
        let rows: [HistoryEntry] = [
            .trip(Trip(start: date(3, 13), minutes: 1, km: 12)),
            .trip(Trip(start: date(3, 8), minutes: 1, km: nil, estimatedKm: 1)),
            .trip(Trip(start: date(3, 8), minutes: 2, km: 3)),
            .trip(Trip(start: date(3, 7), minutes: 1, km: nil))
        ]
        let week = try XCTUnwrap(HistoryPeriod.week.bounds(in: calendar, now: date(3, 13)))
        let daily = HistoryBin.chart(rows, in: week, calendar: calendar)
        XCTAssertEqual(daily.map(\.value), [nil, 3, 0, 0, 0, 0, 12])
        XCTAssertEqual(daily[1].missing, 1)
        for end in [date(3, 29), date(10, 21), date(12, 31).addingTimeInterval(365 * 86400)] {
            let span = date(3, 7)..<end
            let bins = HistoryBin.chart(rows, in: span, calendar: calendar)
            XCTAssertEqual(bins.first?.span.lowerBound, span.lowerBound)
            XCTAssertEqual(bins.last?.span.upperBound, span.upperBound)
            XCTAssertEqual(bins.reduce(0) { $0 + $1.count }, rows.count)
            XCTAssertEqual(bins.reduce(0) { $0 + $1.sum }, 15)
            for bin in bins {
                let drilled = HistoryPeriod.covering(bin.span, in: calendar).bounds(in: calendar)
                XCTAssertEqual(drilled, bin.span)
                XCTAssertEqual(HistoryQuery().select(rows, in: drilled).count, bin.count)
            }
        }
    }
}
