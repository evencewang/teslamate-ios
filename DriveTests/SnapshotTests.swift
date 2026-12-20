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

    func testSessionIdentityIncludesTheDatabaseIDWhenTimestampsMatch() {
        let date = Date()
        let trips = [1, 2].map { Trip(start: date, minutes: 1, km: 0.5, id: $0) }
        let charges = [1, 2].map { Charge(start: date, minutes: 1, kWh: 1, from: nil, to: nil, id: $0) }
        XCTAssertNotEqual(trips[0].key, trips[1].key)
        XCTAssertNotEqual(charges[0].key, charges[1].key)
        var corrected = charges[0]
        corrected.cost = 1.50
        XCTAssertEqual(charges[0].key, corrected.key)
    }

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

    func testStatusRequiresCarBindingAndUnanimousClosure() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
        func decoded(_ status: [String: Any]) throws -> Snapshot {
            object["status"] = status
            return try Snapshot.decode(JSONSerialization.data(withJSONObject: object))
        }
        var signal: [String: Any] = ["state": "online", "locked": false, "windowsOpen": false,
                                     "driverFront": false, "driverRear": false, "passengerFront": false]
        object["vehicle"] = ["locked": true, "windowsOpen": false]
        let noBinding = try decoded(signal)
        XCTAssertNil(noBinding.status)
        XCTAssertNil(noBinding.lastKnown.locked)
        XCTAssertNil(noBinding.lastKnown.windowsOpen)
        object["controlsCarID"] = 7
        let partial = try decoded(signal)
        XCTAssertEqual(partial.status?.locked, false)
        XCTAssertNil(partial.status?.windowsOpen)
        XCTAssertEqual(partial.lastKnown.powerState, "Asleep")
        signal["passengerRear"] = false
        signal["feedAt"] = Int(Date.now.timeIntervalSince1970)
        let closed = try decoded(signal)
        XCTAssertEqual(closed.lastKnown.powerState, "Awake")
        XCTAssertEqual(closed.status?.windowsOpen, false)
        XCTAssertNil(closed.summary.status)
        signal["driverRear"] = true
        let open = try decoded(signal)
        XCTAssertEqual(open.status?.windowsOpen, true)
        XCTAssertEqual(open.status?.openWindows, ["Driver rear"])
        signal["feedAt"] = 1
        XCTAssertEqual(try decoded(signal).lastKnown.powerState, "Asleep")
        signal["feedAt"] = Date.now.timeIntervalSince1970 + 3600
        XCTAssertNil(try decoded(signal).status)
        XCTAssertNil(try decoded(["state": "other"]).status)
        XCTAssertThrowsError(try decoded(["locked": "false"]))
    }

    func testVehicleStatesAreIndependentOfTheLockAndWindows() {
        for (raw, label) in ["asleep": "Asleep", "offline": "Offline", "driving": "Awake", "online": "Awake",
                             "charging": "Awake", "suspended": "Falling asleep", "falling asleep": "Falling asleep",
                             "updating": "Updating", "unavailable": "Unknown", "unknown": "Unknown"] {
            let status = VehicleStatus(state: raw)
            XCTAssertEqual(status.powerState, label)
            XCTAssertNil(status.matches("lock"))
            XCTAssertNil(status.matches("closeWindows"))
        }
        XCTAssertNil(VehicleStatus(windowsOpen: false).matches("closeWindows"))
        XCTAssertEqual(VehicleStatus(driverFront: true).matches("closeWindows"), false)
        XCTAssertEqual(VehicleStatus(locked: false).matches("unlock"), true)
        XCTAssertNil(VehicleStatus(locked: true).matches("trunk"))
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

    func testEnhancedSnapshotAndCacheBoundary() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let demo = Snapshot.demo()
        var extended = demo
        extended.earlierTrips = [Trip(start: Date(timeIntervalSince1970: 1_700_000_000), minutes: 10, km: 6, id: 1)]
        extended.earlierCharges = [Charge(start: Date(timeIntervalSince1970: 1_700_000_000), minutes: 60,
                                          kWh: 11, from: 55, to: 70, cost: 0)]
        let result = try Snapshot.decode(encoder.encode(extended))
        XCTAssertEqual(result.trips?.last?.id, 1)
        XCTAssertEqual(result.charges?.last?.cost, 0)
        XCTAssertEqual(result.months?.count, 12)
        XCTAssertEqual(result.vehicle?.odometerKm, 32682)
        XCTAssertEqual(result.odometer?.gap, 71)
        XCTAssertEqual(result.odometer?.estimatedKm, 14.8)
        XCTAssertNil(result.summary.odometer)
        XCTAssertNil(result.summary.vehicle)
        XCTAssertNil(result.summary.earlierTrips)
        XCTAssertNil(result.summary.earlierCharges)
        XCTAssertNil(result.summary.months)
        XCTAssertNil(result.summary.totals)
        extended.vehicle?.frontLeftBar = -1
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(extended)))
        extended = demo
        extended.trips?[0].id = -5
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(extended)))
        extended = demo
        extended.months?.reverse()
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(extended)))
    }

    func testInterpolationNeverReplacesMeasuredDistanceOrFeedsAverageSpeed() throws {
        var trip = Trip(start: .now, minutes: 1, km: 1, seconds: 89)
        XCTAssertEqual(try XCTUnwrap(trip.averageKmH), 40.4494, accuracy: 0.0001)
        trip.seconds = 0
        XCTAssertNil(trip.averageKmH)
        let charge = Charge(start: .now, minutes: 1, kWh: 0.1, from: nil, to: nil, seconds: 45)
        XCTAssertEqual(try XCTUnwrap(charge.averageKW), 8, accuracy: 0.0001)
        let estimated = Trip(start: .now, minutes: 10, km: nil, seconds: 605, estimatedKm: 5)
        XCTAssertNil(estimated.averageKmH)
        XCTAssertEqual(Snapshot.demo().tripDistance(estimated), "Est. 5 km")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        var demo = Snapshot.demo()
        demo.trips?[0].estimatedKm = 2
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(demo)))
        demo = .demo()
        demo.odometer = Odometer(firstAt: .now, firstKm: 500, latestAt: .now, latestKm: 10, loggedKm: 40,
                                  missingTrips: 0, estimatedTrips: 1, estimatedKm: 1)
        XCTAssertThrowsError(try Snapshot.decode(encoder.encode(demo)))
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
