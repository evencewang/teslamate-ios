import XCTest
@testable import Drive

final class ReportFiguresTests: XCTestCase {
    private func fixture() throws -> (Snapshot, ConsumptionReport, String) {
        var snapshot = Snapshot(unit: "km", state: "asleep", zone: "America/Halifax",
                                archiveScope: String(repeating: "a", count: 64))
        let calendar = snapshot.historyCalendar
        let anchor = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 5, day: 10)))
        let march = ReportPeriod.month.interval(in: calendar, asOf: anchor, prior: 2)
        let february = ReportPeriod.month.interval(in: calendar, asOf: anchor, prior: 3)
        snapshot.trips = [
            Trip(start: march.lowerBound.addingTimeInterval(-60), minutes: 1, km: 10, energyKWh: 1.234),
            Trip(start: february.lowerBound, minutes: 1, km: 5, energyKWh: 1)
        ]
        snapshot.charges = [
            Charge(start: march.lowerBound, minutes: 5, kWh: 0, from: 10, to: 10, usedKWh: 2, cost: 0),
            Charge(start: march.lowerBound, minutes: 10, kWh: nil, from: 30, to: 40),
            Charge(start: february.lowerBound, minutes: 15, kWh: 4, from: 30, to: 50, usedKWh: 5, cost: 1.20)
        ]
        snapshot.totals = Rollup(trips: snapshot.trips ?? [], charges: snapshot.charges ?? []).totals(since: february.lowerBound)
        let report = ConsumptionReport(snapshot, period: .month, asOf: anchor, prior: 2, through: anchor)
        let json = #"""
        {
          "version":"consumption-v1","revision":"\#(String(repeating: "b", count: 64))",
          "frequency":"month","zone":"America/Halifax","range":"ideal",
          "previousStart":\#(Int(february.lowerBound.timeIntervalSince1970)),
          "start":\#(report.start),"end":\#(Int(march.upperBound.timeIntervalSince1970)),
          "aboveInput":0,"invalidCosts":0,
          "highlights":{"month":{"sessions":2,"fast":1,"other":0,"unknown":1,"heating":0,"heatingKnown":1}},
          "evidence":{
            "current":{
              "partial":false,"trips":1,"measuredTrips":1,"energyTrips":1,"measuredKm":10,"energyTripKm":10,
              "estimatedDrivingKWh":1.2,"consumptionWhKm":123.4,"charges":2,"addedCharges":1,"gridCharges":1,
              "pricedCharges":1,"pairedCharges":1,"rateCharges":1,"rangeCharges":0,
              "addedKWh":0,"gridKWh":2,"efficiencyPercent":0,"knownCost":0,"gridPricePerKWh":0
            },
            "previous":{
              "partial":false,"trips":1,"measuredTrips":1,"energyTrips":1,"measuredKm":5,"energyTripKm":5,
              "estimatedDrivingKWh":1,"consumptionWhKm":200,"charges":1,"addedCharges":1,"gridCharges":1,
              "pricedCharges":1,"pairedCharges":1,"rateCharges":1,"rangeCharges":0,
              "addedKWh":4,"gridKWh":5,"efficiencyPercent":80,"knownCost":1.20,"gridPricePerKWh":0.24
            },
            "comparableDriving":true,"consumptionChangePercent":-38.3,"energyChangeKWh":0.2,
            "distanceContributionKWh":1,"rateContributionKWh":-0.8
          }
        }
        """#
        return (snapshot, report, json)
    }

    func testHistoricalMonthAcrossDSTAndPreviousPriceEdit() throws {
        var (snapshot, report, json) = try fixture()
        let r = try EngineReport.decode(Data(json.utf8), for: report, snapshot: snapshot)
        XCTAssertEqual(r.end - r.start, (31 * 24 - 1) * 3600)
        XCTAssertEqual(r.highlights?.month?.fast, 1)
        XCTAssertEqual(r.evidence.current.knownCost, 0)
        XCTAssertEqual(r.evidence.current.efficiencyPercent, 0)
        XCTAssertEqual(r.evidence.current.addedCharges, 1)
        XCTAssertEqual(r.evidence.current.charges, 2)
        XCTAssertEqual(r.evidence.rateContributionKWh, -0.8)
        let local = ReportFigures(local: report)
        XCTAssertEqual(local.previous.efficiencyPercent, 80)
        XCTAssertEqual(local.current.estimatedDrivingKWh, 1.234)
        snapshot.charges?[2].cost = 1.21
        report = ConsumptionReport(snapshot, period: .month, asOf: report.span.upperBound, through: report.span.upperBound)
        XCTAssertFalse(r.matches(report, snapshot: snapshot))
        XCTAssertThrowsError(try EngineReport.decode(Data(json.utf8), for: report, snapshot: snapshot)) {
            XCTAssertEqual($0 as? ReportFailure, .changed)
        }
    }

    func testStructuredAnalysisNeedsFourDistinctSectionsAndMatchingFigures() throws {
        let (base, report, json) = try fixture()
        var snapshot = base
        snapshot.hasReports = true
        let reply: [String: Any] = [
            "start": report.start, "tasks": ["prices"],
            "summary": "Estimated driving energy increased slightly.",
            "detail": "You drove farther while using less energy per kilometre.",
            "charging": "Missing prices leave the charging total incomplete.",
            "focus": "Some charger types could not be identified.",
            "report": try JSONSerialization.jsonObject(with: Data(json.utf8))
        ]
        func decode(_ fields: [String: Any]) throws -> ReportResult {
            try ReportResult.decode(JSONSerialization.data(withJSONObject: fields), for: report, written: true, snapshot: snapshot)
        }
        let valid = try decode(reply)
        XCTAssertEqual(valid.report?.highlights?.month?.unknown, 1)
        XCTAssertEqual(valid.tasks, [.prices])
        XCTAssertEqual(valid.focus, reply["focus"] as? String)
        XCTAssertEqual(valid.charging, reply["charging"] as? String)
        for key in ["summary", "detail", "charging", "focus", "report"] {
            var missing = reply
            missing[key] = nil
            XCTAssertThrowsError(try decode(missing), key) { XCTAssertEqual($0 as? ReportFailure, .invalid) }
        }
        for (key, value) in [
            ("charging", "SOME CHARGER TYPES COULD NOT BE IDENTIFIED."),
            ("focus", "Your efficiency was 90%."),
            ("charging", "Visit https://example.test."),
            ("focus", String(repeating: "a", count: 385) + "."),
            ("extra", "Unrequested text.")
        ] {
            var malformed = reply
            malformed[key] = value
            XCTAssertThrowsError(try decode(malformed), key) { XCTAssertEqual($0 as? ReportFailure, .invalid) }
        }
        var stale = reply
        stale["report"] = try JSONSerialization.jsonObject(with: Data(json.replacingOccurrences(of: "America/Halifax", with: "UTC").utf8))
        XCTAssertThrowsError(try decode(stale)) { XCTAssertEqual($0 as? ReportFailure, .changed) }
        let bytes = try JSONSerialization.data(withJSONObject: reply)
        XCTAssertThrowsError(try ReportResult.decode(bytes, for: report, written: true, snapshot: base))
        XCTAssertThrowsError(try ReportResult.decode(bytes, for: report, written: false, snapshot: snapshot))
    }

    func testStrictEvidenceAndScope() throws {
        let (snapshot, report, json) = try fixture()
        for (from, to) in [
            ("consumption-v1", "consumption-v2"), (#""aboveInput":0"#, #""aboveInput":1"#),
            (#""pairedCharges":1"#, #""pairedCharges":2"#), (#""energyTrips":1"#, #""energyTrips":-1"#),
            (#""knownCost":0"#, #""knownCost":0.004"#), (#""measuredKm":10"#, #""measuredKm":10.03"#),
            (#""knownCost":0"#, #""knownCost":null"#), (#""rateContributionKWh":-0.8"#, #""rateContributionKWh":null"#),
            (#""range":"ideal""#, #""range":"rated","carId":9"#), (#""fast":1"#, #""fast":1,"sessionId":4"#),
            (#""unknown":1"#, #""unknown":3"#)
        ] {
            let data = Data(json.replacingOccurrences(of: from, with: to).utf8)
            XCTAssertThrowsError(try EngineReport.decode(data, for: report, snapshot: snapshot), from) {
                XCTAssertEqual($0 as? ReportFailure, .invalid)
            }
        }
        for (from, to) in [
            ("America/Halifax", "UTC"), (#""knownCost":1.20"#, #""knownCost":1.21"#),
            (#""gridPricePerKWh":0.24"#, #""gridPricePerKWh":0.2401"#),
            (#""consumptionWhKm":123.4"#, #""consumptionWhKm":123.5"#),
            (#""rangeCharges":0"#, #""rangeCharges":1"#), (#""energyChangeKWh":0.2"#, #""energyChangeKWh":0.4"#)
        ] {
            let data = Data(json.replacingOccurrences(of: from, with: to).utf8)
            XCTAssertThrowsError(try EngineReport.decode(data, for: report, snapshot: snapshot), from) {
                XCTAssertEqual($0 as? ReportFailure, .changed)
            }
        }
        var changed = snapshot
        changed.archiveScope = nil
        let r = try EngineReport.decode(Data(json.utf8), for: report, snapshot: snapshot)
        XCTAssertFalse(r.matches(report, snapshot: changed))
    }

    func testWireDistinguishesMeasuredZeroFromMissingEnergy() throws {
        let (base, selected, json) = try fixture()
        var snapshot = base
        snapshot.trips?[0] = Trip(start: selected.span.lowerBound, minutes: 1, km: 0)
        let report = ConsumptionReport(snapshot, period: .month, asOf: selected.span.upperBound, through: selected.span.upperBound)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        var evidence = try XCTUnwrap(root["evidence"] as? [String: Any])
        var current = try XCTUnwrap(evidence["current"] as? [String: Any])
        var previous = try XCTUnwrap(evidence["previous"] as? [String: Any])
        current["measuredKm"] = 0
        current["energyTrips"] = 0
        for key in ["estimatedDrivingKWh", "energyTripKm", "consumptionWhKm"] { current[key] = NSNull() }
        previous["partial"] = true
        evidence["current"] = current
        evidence["previous"] = previous
        evidence["comparableDriving"] = false
        for key in ["energyChangeKWh", "consumptionChangePercent", "distanceContributionKWh", "rateContributionKWh"] {
            evidence[key] = NSNull()
        }
        root["evidence"] = evidence
        let data = try JSONSerialization.data(withJSONObject: root)
        let r = try EngineReport.decode(data, for: report, snapshot: snapshot)
        XCTAssertEqual(r.evidence.current.measuredKm, 0)
        XCTAssertNil(r.evidence.current.energyTripKm)
        XCTAssertNil(r.evidence.current.consumptionWhKm)
        XCTAssertNil(r.evidence.energyChangeKWh)
        XCTAssertFalse(report.previousPartial)
        XCTAssertTrue(r.evidence.previous.partial)
    }

    func testOfflineMeasuredZeroAndUnknown() throws {
        let (base, selected, _) = try fixture()
        var snapshot = base
        snapshot.trips = [Trip(start: selected.span.lowerBound, minutes: 5, km: 0)]
        snapshot.charges = [Charge(start: selected.span.lowerBound, minutes: 5, kWh: nil, from: 20, to: 21)]
        let report = ConsumptionReport(snapshot, period: .month, asOf: selected.span.upperBound, through: selected.span.upperBound)
        let r = ReportFigures(local: report)
        XCTAssertEqual(r.current.measuredKm, 0)
        XCTAssertNil(r.current.energyTripKm)
        XCTAssertNil(r.current.estimatedDrivingKWh)
        XCTAssertNil(r.current.knownCost)
        XCTAssertNil(r.current.gridKWh)
        XCTAssertNil(r.current.addedKWh)
        XCTAssertNil(r.previous.measuredKm)
        XCTAssertFalse(r.comparableDriving)
        XCTAssertNil(r.energyChangeKWh)
    }
}

extension ReportFiguresTests {
    func testSavedVersionsUseTheirOwnDatesFiguresAndProse() throws {
        let (base, report, json) = try fixture()
        let first = "1735689600000000000"
        let second = "1735689600000000001"
        let reply: [String: Any] = [
            "start": report.start, "tasks": ["prices"],
            "summary": "Estimated driving energy increased slightly.",
            "detail": "You drove farther while using less energy per kilometre.",
            "charging": "Missing prices leave the charging total incomplete.",
            "focus": "Some charger types could not be identified.",
            "report": try JSONSerialization.jsonObject(with: Data(json.utf8))
        ]
        func decode(_ data: [String: Any], _ stamp: String = first) throws -> SavedReport {
            let object: [String: Any] = ["id": stamp, "result": data]
            return try JSONDecoder().decode(SavedReport.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let saved = try decode(reply)
        XCTAssertEqual(saved.span, report.span)
        XCTAssertEqual(saved.period, .month)
        XCTAssertEqual(saved.zone, base.timeZone)
        XCTAssertEqual(saved.answer.charging, reply["charging"] as? String)
        var edited = base
        edited.charges?[0].cost = 3
        let now = ConsumptionReport(edited, period: .month, asOf: report.span.upperBound, through: .now)
        XCTAssertFalse(try XCTUnwrap(saved.answer.report).matches(now, snapshot: edited))
        XCTAssertEqual(saved.figures.current.knownCost, 0)
        var legacy = reply
        legacy["charging"] = nil
        XCTAssertThrowsError(try decode(legacy))
        legacy["focus"] = nil
        XCTAssertEqual(try decode(legacy).answer.detail, saved.answer.detail)
        for stamp in ["0", "../saved", "9223372036854775808", "1609459200000000000"] {
            XCTAssertThrowsError(try decode(reply, stamp))
        }
        for (key, value) in [("tasks", ["range"] as Any), ("tasks", ["prices", "prices"]),
                             ("summary", "See https://example.test."), ("start", 42), ("vin", "private")] {
            var changed = reply
            changed[key] = value
            XCTAssertThrowsError(try decode(changed))
        }
        func page(_ keys: [String], more: Bool = false) throws -> SavedPage {
            let body: [String: Any] = ["items": keys.map { ["id": $0, "result": reply] as [String: Any] }, "more": more]
            return try JSONDecoder().decode(SavedPage.self, from: JSONSerialization.data(withJSONObject: body))
        }
        XCTAssertEqual(try page([second, first]).items.map(\.id), [second, first])
        XCTAssertThrowsError(try page([first, second]))
        XCTAssertThrowsError(try page([first, first]))
        XCTAssertThrowsError(try page([], more: true))
    }

    func testLibraryReadHasNoAnalysisHeadersAndChecksOwnerScope() async throws {
        let reader = try Reader(address: "cars.example.org", source: .history)
        let scope = String(repeating: "c", count: 64)
        let cursor = "1735689600000000000"
        let first = try reader.savedRequest(token: "token", scope: scope, before: nil)
        XCTAssertEqual(first.value(forHTTPHeaderField: "X-Drive-Saved"), "first")
        let request = try reader.savedRequest(token: "token", scope: scope, before: cursor)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Saved"), cursor)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Drive-Scope"), scope)
        XCTAssertNil(request.httpBody)
        for header in ["Analysis", "Report", "Reanalyze", "Consumption", "Archive", "Revision"] {
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Drive-\(header)"))
        }
        XCTAssertThrowsError(try reader.savedRequest(token: nil, scope: scope, before: nil))
        XCTAssertThrowsError(try reader.savedRequest(token: "token", scope: "no", before: nil))
        XCTAssertThrowsError(try reader.savedRequest(token: "token", scope: scope, before: "../test"))
        let standard = try Reader(address: reader.host, source: .standard)
        XCTAssertThrowsError(try standard.savedRequest(token: "token", scope: scope, before: nil))
        for value in [scope, "", String(repeating: "b", count: 64)] {
            let headers = ["Content-Type": "application/json", "X-Drive-Saved": "1", "X-Drive-Scope": value]
            let response = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: 200, httpVersion: nil, headerFields: headers))
            let bytes = AsyncStream<UInt8> { stream in
                for byte in #"{"items":[],"more":false}"#.utf8 { stream.yield(byte) }
                stream.finish()
            }
            do {
                let result = try await reader.decodeSaved(bytes, response: response, scope: scope, before: nil)
                XCTAssertEqual(value, scope)
                XCTAssertTrue(result.items.isEmpty)
            } catch ReportFailure.invalid { XCTAssertNotEqual(scope, value) }
        }
        let conflict = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: 409, httpVersion: nil, headerFields: nil))
        do {
            _ = try await reader.decodeSaved(AsyncStream<UInt8> { $0.finish() }, response: conflict, scope: scope, before: nil)
            XCTFail("A different car cannot keep the library open")
        } catch ReportFailure.changed {}
    }

    @MainActor func testReportDenialRechecksSessionWithoutLosingValidOfflineHistory() async throws {
        let vault = Vault(account: UUID().uuidString)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? vault.delete(); try? FileManager.default.removeItem(at: directory) }
        let file = HistoryFile(directory: directory)
        let key = Archive.newKey()
        let scope = String(repeating: "a", count: 64)
        let reader = try Reader(address: "cars.example.org", source: .history)
        var snapshot = Snapshot.demo()
        snapshot.hasArchive = true
        snapshot.archiveScope = scope
        let copy = Archive(zone: try XCTUnwrap(snapshot.zone), scope: scope, checked: .now, cad: true,
                           trips: snapshot.trips ?? [], charges: snapshot.charges ?? [])
        try file.save(copy, key: key)
        try vault.save(Connection(host: reader.host, source: .history, token: "fixture",
                                  expires: .now.addingTimeInterval(500), summary: snapshot.summary, checkedAt: .now,
                                  historyKey: key, reportScope: scope))
        var calls = 0
        let store = DriveStore(vault: vault, historyFile: file) { _, _ in
            calls += 1
            if calls == 2 { throw ReadFailure.signIn }
            return snapshot
        }
        XCTAssertNotNil(store.history)
        let denied = try XCTUnwrap(HTTPURLResponse(url: reader.url, statusCode: 403, httpVersion: nil, headerFields: nil))
        for _ in 1...2 {
            do {
                _ = try await reader.decodeSaved(AsyncStream<UInt8> { $0.finish() }, response: denied, scope: scope, before: nil)
                XCTFail("Denied library response")
            } catch {
                XCTAssertEqual(error as? ReportFailure, .denied)
                await store.handleReportFailure(error, token: "fixture")
            }
            if calls == 1 {
                XCTAssertEqual(store.connection?.validToken, "fixture")
                XCTAssertEqual(try vault.load()?.historyKey, key)
                XCTAssertNotNil(store.history)
                XCTAssertFalse(store.needsSignIn)
            }
        }
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(store.needsSignIn)
        XCTAssertNil(store.history)
        XCTAssertNil(try vault.load()?.historyKey)
        XCTAssertThrowsError(try file.load(key: key))
    }

    func testPastPeriodNeedsLibraryAndACompleteCalendarWindow() throws {
        var (s, report, _) = try fixture()
        s.hasAdvice = true
        s.hasAnalysis = true
        s.hasReports = true
        let now = report.span.upperBound.addingTimeInterval(75 * 86400)
        XCTAssertFalse(s.canAnalyze(.month, span: report.span, now: now))
        s.hasSavedReports = true
        XCTAssertTrue(s.canAnalyze(.month, span: report.span, now: now))
        XCTAssertFalse(s.canAnalyze(.month, span: report.span, now: report.span.lowerBound))
        XCTAssertFalse(s.canAnalyze(.week, span: report.span, now: now))
        XCTAssertFalse(s.canAnalyze(.month, span: report.span.lowerBound.addingTimeInterval(1)..<report.span.upperBound, now: now))
        s.hasAdvice = nil
        XCTAssertFalse(s.canAnalyze(.month, span: report.span, now: now))
    }

    func testSavedReceiptMustBeFreshAndZoneUsesTheServerName() throws {
        let (initial, report, wire) = try fixture()
        var snapshot = initial
        snapshot.zone = "UTC"
        snapshot.hasReports = true
        snapshot.hasAnalysis = true
        snapshot.hasAdvice = true
        snapshot.hasSavedReports = true
        snapshot.canReanalyze = true
        let calendar = snapshot.historyCalendar
        let span = calendar.span(.month, containing: report.span.lowerBound)
        let previous = ReportPeriod.month.interval(in: calendar, asOf: span.lowerBound)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
        payload["zone"] = "UTC"
        payload["start"] = Int64(span.lowerBound.timeIntervalSince1970)
        payload["end"] = Int64(span.upperBound.timeIntervalSince1970)
        payload["previousStart"] = Int64(previous.lowerBound.timeIntervalSince1970)
        let engine = try JSONDecoder().decode(EngineReport.self, from: JSONSerialization.data(withJSONObject: payload))
        let answer = ReportResult(start: engine.start, summary: "There are missing prices.",
                                  detail: "Check the recorded costs.", tasks: [.prices], report: engine)
        let id = "1735689600000000000"
        let saved = try SavedReport(id: id, answer: answer)
        XCTAssertTrue(saved.canRegenerate(with: snapshot))
        snapshot.zone = "America/Halifax"
        XCTAssertFalse(saved.canRegenerate(with: snapshot))
        XCTAssertNoThrow(try SavedReport.checkReceipt("1735689600000000001", end: span.upperBound, after: id))
        for invalid in [nil, id, "1735689599999999999", "xyz"] {
            XCTAssertThrowsError(try SavedReport.checkReceipt(invalid, end: span.upperBound, after: id))
        }
        XCTAssertThrowsError(try SavedReport.checkReceipt("1609459200000000000", end: span.upperBound, after: nil))
    }
}
