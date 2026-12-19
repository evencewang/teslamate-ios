import XCTest
@testable import Drive

final class DisplayUnitsTests: XCTestCase {
    private let original = Snapshot(unit: "km", state: "online", rangeKm: 160.9344,
                                    vehicle: Vehicle(insideC: 20, temperatureUnit: "C",
                                                     pressureUnit: "bar", frontLeftBar: 2.9))

    func testPreferencesChangeDisplayOnly() throws {
        let converted = original.displaying(distance: "mi", temperature: "F", pressure: "psi")
        XCTAssertEqual(try XCTUnwrap(converted.distance(converted.rangeKm)), 100, accuracy: 0.001)
        XCTAssertEqual(converted.temperature(20), quantity(68, unit: "°F"))
        XCTAssertEqual(converted.vehicle?.frontLeftBar, 2.9)
        XCTAssertEqual(converted.vehicle?.pressure(2.9, nil),
                       42.1.formatted(.number.precision(.fractionLength(1))) + " / — psi")
        XCTAssertEqual(converted.displaying(distance: "km", temperature: "C", pressure: "bar"), original)
        XCTAssertEqual(original.vehicle?.pressure(nil, 2.9),
                       "— / " + 2.9.formatted(.number.precision(.fractionLength(2))) + " bar")
        XCTAssertEqual(original.temperature(20), quantity(20, unit: "°C"))
    }

    func testPreferencesAreIndependentAndPreserveMissingReadings() {
        let inherited = original.displaying(distance: "", temperature: "", pressure: "")
        XCTAssertEqual(inherited, original)
        let tires = original.displaying(distance: "", temperature: "", pressure: "psi")
        XCTAssertEqual(tires.unit, "km")
        XCTAssertEqual(tires.vehicle?.temperatureUnit, "C")
        XCTAssertNil(tires.vehicle?.pressure(nil, nil))
        let offline = tires.summary.displaying(distance: "mi", temperature: "F", pressure: "psi")
        XCTAssertNil(offline.vehicle)
        XCTAssertNil(offline.distance(nil))
    }

    func testHistoryTemperatureWithoutAVehicleSample() {
        let history = Snapshot(unit: "km", state: "unknown", trips: [
            Trip(start: .now, minutes: 10, km: 2, outsideC: 0)
        ])
        let display = history.displaying(distance: "", temperature: "F", pressure: "")
        XCTAssertEqual(display.temperature(0), quantity(32, unit: "°F"))
        XCTAssertNil(history.vehicle)
    }
}
