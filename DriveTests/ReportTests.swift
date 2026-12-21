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

    func testViewingHistoricalFiguresNeverRequestsAnalysis() throws {
        let reader = try Reader(address: "cars.example.org", source: .history)
        let scope = String(repeating: "b", count: 64)
        let revision = String(repeating: "a", count: 64)
        let now = Date()
        let report = ConsumptionReport(sample, period: .month, asOf: now, prior: 2, through: now)
        let read = try reader.consumptionRequest(report, token: "fixture", scope: scope, revision: revision)
        XCTAssertEqual(read.url, reader.url)
        XCTAssertEqual(read.httpMethod, "GET")
        XCTAssertNil(read.httpBody)
        XCTAssertFalse(read.httpShouldHandleCookies)
        XCTAssertEqual(read.value(forHTTPHeaderField: "Cookie"), "CF_Authorization=fixture")
        XCTAssertEqual(read.value(forHTTPHeaderField: "X-Drive-Scope"), scope)
        XCTAssertEqual(read.value(forHTTPHeaderField: "X-Drive-Revision"), revision)
        XCTAssertEqual(read.value(forHTTPHeaderField: "X-Drive-Consumption"), "month")
        XCTAssertEqual(read.value(forHTTPHeaderField: "X-Drive-Start"), String(report.start))
        for header in ["X-Drive-Report", "X-Drive-Analysis", "X-Drive-Reanalyze"] {
            XCTAssertNil(read.value(forHTTPHeaderField: header), header)
        }
        for token: String? in [nil, "", "bad token"] {
            XCTAssertThrowsError(try reader.consumptionRequest(report, token: token, scope: scope, revision: revision))
        }
        XCTAssertThrowsError(try reader.consumptionRequest(report, token: "fixture", scope: "bad", revision: revision))
        XCTAssertThrowsError(try reader.consumptionRequest(report, token: "fixture", scope: scope, revision: "bad"))
        let standard = try Reader(address: reader.host, source: .standard)
        XCTAssertThrowsError(try standard.consumptionRequest(report, token: "fixture", scope: scope, revision: revision))
    }

    func testReportAccessRequiresScopedHistoryAndDoesNotGrantAnalysis() async throws {
        let reader = try Reader(address: "cars.example.org", source: .history)
        let days = (1...7).map { Day(day: Date(timeIntervalSince1970: Double($0 * 86400)), km: 5, kWh: 0) }
        var snapshot = Snapshot(unit: "km", state: "asleep", week: days, trips: [], charges: [], zone: "UTC")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(snapshot)
        for scope in ["bad", String(repeating: "b", count: 64)] {
            let headers = ["Content-Type": "application/json", "X-Drive-Archive": "1",
                           "X-Drive-Consumption": "1", "X-Drive-Saved": "1", "X-Drive-Scope": scope]
            let response = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: 200, httpVersion: nil, headerFields: headers))
            let bytes = AsyncStream<UInt8> { stream in
                for byte in data { stream.yield(byte) }
                stream.finish()
            }
            let reading = try await reader.decode(bytes, response: response)
            XCTAssertEqual(reading.hasReports, scope == "bad" ? nil : true)
            XCTAssertEqual(reading.hasSavedReports, scope == "bad" ? nil : true)
            XCTAssertNil(reading.hasAdvice)
            XCTAssertNil(reading.hasAnalysis)
            XCTAssertNil(reading.canReanalyze)
            XCTAssertNil(reading.summary.hasReports)
            XCTAssertNil(reading.summary.hasSavedReports)
        }
        snapshot.hasReports = true
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(snapshot)))
        snapshot.hasReports = nil
        snapshot.hasSavedReports = true
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(snapshot)))
    }

    func testWrittenReportRequiresScopeStartAndRevision() throws {
        let reader = try Reader(address: "cars.example.org", source: .history)
        let scope = String(repeating: "b", count: 64)
        let version = String(repeating: "a", count: 64)
        let old = try reader.reportRequest(.month, token: "sample", scope: scope)
        XCTAssertNil(old.value(forHTTPHeaderField: "X-Drive-Analysis"))
        XCTAssertNil(old.value(forHTTPHeaderField: "X-Drive-Revision"))
        let write = try reader.reportRequest(.month, token: "sample", scope: scope, start: 123, revision: version)
        XCTAssertEqual(write.value(forHTTPHeaderField: "X-Drive-Analysis"), "123")
        XCTAssertEqual(write.value(forHTTPHeaderField: "X-Drive-Revision"), version)
        XCTAssertEqual(write.url, reader.url)
        XCTAssertNil(write.httpBody)
        XCTAssertNil(write.value(forHTTPHeaderField: "X-Drive-Reanalyze"))
        XCTAssertNil(write.value(forHTTPHeaderField: "X-Drive-Consumption"))
        let structured = try reader.reportRequest(.month, token: "sample", scope: scope, start: 123,
                                                  revision: version, structured: true)
        XCTAssertEqual(structured.url, reader.url)
        XCTAssertEqual(structured.httpMethod, "POST")
        XCTAssertEqual(structured.value(forHTTPHeaderField: "Cookie"), "CF_Authorization=sample")
        XCTAssertEqual(structured.value(forHTTPHeaderField: "X-Drive-Scope"), scope)
        XCTAssertEqual(structured.value(forHTTPHeaderField: "X-Drive-Revision"), version)
        XCTAssertEqual(structured.value(forHTTPHeaderField: "X-Drive-Report"), "month")
        XCTAssertEqual(structured.value(forHTTPHeaderField: "X-Drive-Analysis"), "123")
        XCTAssertEqual(structured.value(forHTTPHeaderField: "X-Drive-Consumption"), "1")
        XCTAssertNil(structured.value(forHTTPHeaderField: "X-Drive-Start"))
        XCTAssertNil(structured.value(forHTTPHeaderField: "X-Drive-Reanalyze"))
        XCTAssertNil(structured.httpBody)
        let saved = try reader.reportRequest(.month, token: "sample", scope: scope, start: 123,
                                             revision: version, reanalyze: true, structured: true, save: true)
        XCTAssertEqual(saved.value(forHTTPHeaderField: "X-Drive-Consumption"), "saved")
        XCTAssertEqual(saved.value(forHTTPHeaderField: "X-Drive-Reanalyze"), "1")
        XCTAssertThrowsError(try reader.reportRequest(.month, token: "sample", scope: scope, start: 123,
                                                      revision: version, save: true))
        XCTAssertThrowsError(try reader.reportRequest(.month, token: "sample", scope: scope, structured: true))
        let again = try reader.reportRequest(.month, token: "sample", scope: scope, start: 123, revision: version, reanalyze: true)
        XCTAssertEqual(again.value(forHTTPHeaderField: "X-Drive-Reanalyze"), "1")
        XCTAssertNil(again.httpBody)
        XCTAssertThrowsError(try reader.reportRequest(.month, token: "sample", scope: scope, reanalyze: true))
        for pair: (Int64?, String?) in [(nil, version), (123, nil), (0, version), (123, "invalid")] {
            XCTAssertThrowsError(try reader.reportRequest(.week, token: "sample", scope: scope,
                                                         start: pair.0, revision: pair.1))
        }
    }

    func testAnalysisRejectsWrongPeriodUnsafeTextAndUnsupportedChecks() throws {
        let now = Date()
        let date = ReportPeriod.week.interval(in: sample.historyCalendar, asOf: now).lowerBound
        var s = sample
        s.charges = [Charge(start: date, minutes: 2, kWh: 18, from: 45, to: 66)]
        let report = ConsumptionReport(s, period: .week, asOf: now, through: now)
        let original = "A missing price leaves your spending incomplete."
        func decode(_ summary: String = original, _ checks: [String] = ["prices"], start: Int64? = nil) throws -> ReportResult {
            let data = try JSONSerialization.data(withJSONObject: [
                "start": start ?? report.start, "tasks": checks, "summary": summary,
                "detail": "Review unpriced charges before comparing the cost of charging."
            ])
            return try ReportResult.decode(data, for: report, written: true)
        }
        XCTAssertEqual(try decode().summary, original)
        XCTAssertThrowsError(try decode(start: 1))
        for checks in [[], ["prices", "prices"], ["charging"], ["unlock"]] {
            XCTAssertThrowsError(try decode(original, checks))
        }
        for unsafe in ["", "Unlock the vehicle.", "See https://example.test.", "Your cost rose 90%.",
                       "Read this.\nClick here.", "Disable the alarm.", String(repeating: "a", count: 260) + "."] {
            XCTAssertThrowsError(try decode(unsafe))
        }
        let legacy = Data("{\"start\":\(report.start),\"tasks\":[\"prices\"]}".utf8)
        XCTAssertNil(try ReportResult.decode(legacy, for: report, written: false).summary)
        XCTAssertThrowsError(try ReportResult.decode(legacy, for: report, written: true))
        XCTAssertThrowsError(try ReportResult.decode(Data("{}".utf8), for: report, written: true)) {
            XCTAssertEqual($0 as? ReportFailure, .invalid)
        }
    }

    @MainActor func testAnalysisResultsClearAfterCostChangesAndDisconnect() async throws {
        let store = DriveStore(vault: Vault(account: UUID().uuidString))
        store.demo()
        let result = ReportResult(start: 1, summary: "Fixture", detail: "Detail", tasks: [.prices])
        store.remember(result, for: .week)
        store.remember(result, for: .month)
        XCTAssertEqual(store.reportResults.count, 2)
        let charge = try XCTUnwrap(store.reading?.charges?[1])
        try await store.saveCost(charge, cents: 0)
        XCTAssertTrue(store.reportResults.isEmpty)
        store.remember(result, for: .month)
        store.disconnect()
        XCTAssertTrue(store.reportResults.isEmpty)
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
