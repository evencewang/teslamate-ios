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
