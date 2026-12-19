import XCTest
@testable import Drive

final class SnapshotTests: XCTestCase {
    private let response = """
    {
      "zone":"UTC","unit":"mi","state":"asleep","recordedAt":1704592800.125000,
      "battery":61,"rangeKm":254.9,"powerKW":null,"addedKWh":null,
      "week":[
        {"day":1704067200,"km":12.7,"kWh":0},
        {"day":1704153600,"km":0,"kWh":null},
        {"day":1704240000,"km":0,"kWh":0},
        {"day":1704326400,"km":null,"kWh":0},
        {"day":1704412800,"km":0,"kWh":0},
        {"day":1704499200,"km":0,"kWh":0},
        {"day":1704585600,"km":0,"kWh":8.4}
      ],
      "trips":[{"start":1704096000.500000,"minutes":21,"km":12.7}],
      "charges":[{"start":1704582000,"minutes":90,"kWh":8.4,"from":49,"to":61}]
    }
    """

    func testPostgresSnapshot() throws {
        let snapshot = try Snapshot.decode(Data(response.utf8))
        XCTAssertEqual(snapshot.recordedAt?.timeIntervalSince1970, 1_704_592_800.125)
        XCTAssertEqual(snapshot.trips?.first?.start.timeIntervalSince1970, 1_704_096_000.5)
        XCTAssertEqual(snapshot.charges?.first?.from, 49)
        XCTAssertEqual(snapshot.charges?.first?.to, 61)
        XCTAssertEqual(snapshot.week?.last?.kWh, 8.4)
        XCTAssertNil(snapshot.week?[1].kWh)
        XCTAssertNil(snapshot.week?[3].km)
        XCTAssertEqual(snapshot.summary, Snapshot(unit: "mi", state: "asleep", recordedAt: snapshot.recordedAt,
                                                  battery: 61, rangeKm: 254.9, zone: "UTC"))
    }

    func testEmptyHistoryAndMissingReadings() throws {
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        data["trips"] = []
        data["charges"] = []
        for key in ["battery", "recordedAt", "rangeKm"] { data[key] = NSNull() }
        let snapshot = try Snapshot.decode(JSONSerialization.data(withJSONObject: data))
        XCTAssertEqual(snapshot.trips, [])
        XCTAssertEqual(snapshot.charges, [])
        XCTAssertNil(snapshot.battery)
        XCTAssertNil(snapshot.recordedAt)
        XCTAssertNil(snapshot.rangeKm)
    }

    func testRejectsInvalidReadingsAndUnorderedDays() {
        for (value, invalid) in [("254.9", "-1"), ("1704153600", "1704067200"),
                                 ("UTC", "Unknown/Zone"), ("asleep", "other"),
                                 (#""battery":61"#, #""battery":101"#), (#""minutes":21"#, #""minutes":-1"#)] {
            let data = Data(response.replacingOccurrences(of: value, with: invalid).utf8)
            XCTAssertThrowsError(try Snapshot.decode(data), value)
        }
    }

    func testDemoUsesCompletionDaysEvenAtMidnight() throws {
        // Spring and fall clock changes, in a fixed UTC calendar.
        for epoch in [1_710_028_800, 1_730_592_000] {
            let midnight = Date(timeIntervalSince1970: TimeInterval(epoch))
            for hour in [0, 1, 2, 3, 12, 23] {
                let now = midnight.addingTimeInterval(TimeInterval(hour * 3600))
                let demo = Snapshot.demo(now: now)
                let days = try XCTUnwrap(demo.week)
                let trips = try XCTUnwrap(demo.trips)
                let charges = try XCTUnwrap(demo.charges)
                XCTAssertEqual(days.count, 7)
                XCTAssertEqual(days.last?.day, midnight)
                XCTAssertTrue(days.contains { $0.km == 0 && $0.kWh == 0 })
                XCTAssertEqual(days.last?.km, hour < 3 ? 0 : 61.2)
                XCTAssertEqual(days.compactMap(\.km).reduce(0, +), trips.compactMap(\.km).reduce(0, +), accuracy: 0.001)
                XCTAssertEqual(days.compactMap(\.kWh).reduce(0, +), charges.compactMap(\.kWh).reduce(0, +), accuracy: 0.001)
                XCTAssertTrue(trips.allSatisfy { $0.start.addingTimeInterval(Double($0.minutes * 60)) <= now })
                XCTAssertTrue(charges.allSatisfy { $0.start.addingTimeInterval(Double($0.minutes * 60)) <= now })
                XCTAssertNil(demo.summary.trips)
                XCTAssertNil(demo.summary.charges)
                XCTAssertNil(demo.summary.week)
            }
        }
    }
}
