import XCTest
import UserNotifications
@testable import Drive

final class ReportTests: XCTestCase {
    private let sample = Snapshot(unit: "km", state: "asleep", zone: "America/Halifax")

    func testClosedIntervalsFollowTheReportingZone() throws {
        let calendar = sample.historyCalendar
        let monday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 3, day: 10, hour: 8)))
        let week = ReportPeriod.week.interval(in: calendar, asOf: monday)
        XCTAssertEqual(calendar.component(.weekday, from: week.lowerBound), 2)
        XCTAssertEqual(week.upperBound, calendar.startOfDay(for: monday))
        XCTAssertEqual(week.upperBound.timeIntervalSince(week.lowerBound), 167 * 3600)
        let end = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 31)))
        let leap = ReportPeriod.month.interval(in: calendar, asOf: end)
        XCTAssertEqual(calendar.dateComponents([.day], from: leap.lowerBound, to: leap.upperBound).day, 29)
        let year = ReportPeriod.year.interval(in: calendar, asOf: monday)
        XCTAssertEqual(calendar.dateComponents([.day], from: year.lowerBound, to: year.upperBound).day, 366)
    }

    func testOnlyGenericLocalAlertsAndNoUserReportPayload() throws {
        let reader = try Reader(address: "cars.example.org", source: .history)
        XCTAssertEqual(Set(ReportPeriod.allCases.map(\.id)).count, 3)
        let scope = String(repeating: "c", count: 64)
        for period in ReportPeriod.allCases {
            let n = period.notification(in: sample.timeZone)
            let trigger = try XCTUnwrap(n.trigger as? UNCalendarNotificationTrigger)
            XCTAssertTrue(trigger.repeats)
            XCTAssertEqual(trigger.dateComponents.timeZone, sample.timeZone)
            XCTAssertTrue(n.content.userInfo.isEmpty)
            XCTAssertFalse(n.content.body.contains("kWh"))
            XCTAssertEqual(n.identifier, period.id)
            let next = try XCTUnwrap(trigger.nextTriggerDate())
            let calendar = sample.historyCalendar
            XCTAssertTrue(calendar.isDate(next, inSameDayAs: period.interval(in: calendar, asOf: next).upperBound))
            let request = try reader.reportRequest(period, token: "fixture", scope: scope)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Scope"), scope)
            XCTAssertEqual(request.url, reader.url)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Report"), period.rawValue)
        }
        XCTAssertThrowsError(try reader.reportRequest(.year, token: nil, scope: scope))
        XCTAssertThrowsError(try reader.reportRequest(.year, token: "fixture", scope: "wrong"))
        XCTAssertThrowsError(try Reader(address: reader.host, source: .standard).reportRequest(.month, token: "fixture", scope: scope))
    }

    @MainActor func testAnnualNotificationWaitsForSignInAndMatchingHistory() {
        let alerts = ReportAlerts()
        let link = ReportLink(period: .year, asOf: .now.addingTimeInterval(-86400))
        let scope = String(repeating: "e", count: 64)
        alerts.pending = link
        var saved = Connection(host: "cars.example.org", source: .history, reportScope: scope)
        XCTAssertNil(alerts.takeReport(connection: saved, historyScope: scope))
        saved.token = "fixture"
        XCTAssertNil(alerts.takeReport(connection: saved, historyScope: nil))
        XCTAssertNil(alerts.takeReport(connection: saved, historyScope: "other"))
        XCTAssertEqual(alerts.takeReport(connection: saved, historyScope: scope), link)
        XCTAssertNil(alerts.pending)
        alerts.pending = link
        XCTAssertNil(alerts.takeReport(connection: nil, historyScope: scope))
        XCTAssertNil(alerts.pending)
    }

    @MainActor func testRemindersSurviveExpiryButClearOnAccessOrZoneChangeAndDisconnect() async throws {
        let vault = Vault(account: UUID().uuidString)
        defer { try? vault.delete() }
        let host = "cars.example.org"
        try vault.save(Connection(host: host, source: .history, token: "old", expires: .now.addingTimeInterval(90),
                                  summary: sample.summary, checkedAt: .now))
        var cleared = 0
        var reading = sample
        reading.hasArchive = true
        reading.archiveScope = String(repeating: "b", count: 64)
        let store = DriveStore(clearAlerts: { cleared += 1 }, vault: vault) { _, _ in reading }
        store.rejectedSession("old")
        XCTAssertNil(store.connection?.token)
        XCTAssertEqual(cleared, 0)
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "CF_Authorization", .value: "new",
            .domain: host, .path: "/", .secure: "TRUE", .expires: Date.now.addingTimeInterval(3600)]))
        await store.refresh(cookie: cookie)
        XCTAssertEqual(store.connection?.validToken, "new")
        XCTAssertEqual(cleared, 0)
        store.rejectedSession("new")
        XCTAssertEqual(try vault.load()?.reportScope, reading.archiveScope)
        reading.archiveScope = String(repeating: "c", count: 64)
        await store.refresh(cookie: cookie)
        XCTAssertEqual(cleared, 1)
        reading.zone = "Europe/Paris"
        await store.refresh()
        XCTAssertEqual(cleared, 2)
        reading.hasArchive = nil
        reading.archiveScope = nil
        await store.refresh()
        XCTAssertEqual(cleared, 3)
        store.disconnect()
        XCTAssertEqual(cleared, 4)
    }

    func testPairedChangeAndCoverage() throws {
        var s = sample
        let now = Date()
        let this = ReportPeriod.week.interval(in: s.historyCalendar, asOf: now)
        let last = ReportPeriod.week.interval(in: s.historyCalendar, asOf: now, prior: 2)
        s.trips = [Trip(start: this.lowerBound, minutes: 10, km: 20, energyKWh: 6),
                   Trip(start: last.lowerBound, minutes: 10, km: 10, energyKWh: 2)]
        s.charges = [Charge(start: this.lowerBound, minutes: 1, kWh: 2, from: 10, to: 20, cost: 0)]
        s.totals = Rollup(trips: s.trips ?? []).totals(since: last.lowerBound)
        let complete = ConsumptionReport(s, period: .week, asOf: now, through: now)
        let delta = try XCTUnwrap(complete.energyChange)
        XCTAssertEqual(delta.distance, 2)
        XCTAssertEqual(delta.consumption, 2)
        XCTAssertFalse(complete.tasks.contains(.prices))
        s.charges?[0].cost = nil
        s.trips?.append(Trip(start: this.lowerBound, minutes: 1, km: 4))
        let incomplete = ConsumptionReport(s, period: .week, asOf: now, through: now)
        XCTAssertNil(incomplete.energyChange)
        XCTAssertEqual(incomplete.tasks, [.prices, .coverage])
        s.trips?.removeLast()
        XCTAssertTrue(ConsumptionReport(s, period: .week, asOf: now, through: this.lowerBound).partial)
        XCTAssertNil(ConsumptionReport(s, period: .week, asOf: now, through: this.lowerBound).energyChange)
    }
}
