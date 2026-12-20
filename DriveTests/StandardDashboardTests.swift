import XCTest
@testable import Drive

final class StandardDashboardTests: XCTestCase {
    private func card(_ rows: String, icons: String = "") -> String {
        """
        <div class="car card">
          <input id="position_1" value="private-placeholder" disabled>
          <div class="card-content">
            <p class="title"><span data-tooltip="private-placeholder">private-placeholder</span></p>
            <div class="icons ml-5">\(icons)</div>
            <table class="table is-narrow is-fullwidth thead-transparent">
              <thead><tr><th></th><th></th></tr></thead>
              <tbody style="font-variant-numeric: tabular-nums;">\(rows)</tbody>
            </table>
          </div>
        </div>
        """
    }

    func testAsleepUsesOnlyVisibleDataAndNeverGuessesReportTime() throws {
        let page = card("""
            <tr><td class="has-text-weight-medium">Status</td>
                <td>asleep for 2h<span class="duration-extended">,&nbsp;35m</span></td></tr>
            <tr><td>Range (est.)</td><td>187.4&nbsp;mi</td></tr>
            <tr><td> Range (rated) </td><td>200.5\u{a0}mi</td></tr>
            <tr><td>State of Charge</td>
              <td><span data-tooltip="≈ 310 mi at 100%">63% (65%)</span></td></tr>
            <tr><td>Charger Power</td><td>0 kW</td></tr>
            <tr><td>Version</td><td>private-placeholder</td></tr>
            """)
        let result = try StandardDashboard.decode(Data(page.utf8))
        XCTAssertEqual(result, Snapshot(unit: "mi", state: "asleep", battery: 63, rangeKm: 200.5 * 1.609344,
                                        vehicle: Vehicle(estimatedRangeKm: 187.4 * 1.609344)))
    }

    func testChargingDefaultsAndMeasurements() throws {
        let page = card("""
            <tr><td>Status</td><td>Charging for 15m</td></tr>
            <tr><td>Range (ideal)</td><td>209.3&#160;km</td></tr>
            <tr><td>Charger Power</td><td>11 kW</td></tr>
            <tr><td>Charged</td><td>4.25 kWh</td></tr>
            <tr><td>State of Charge</td><td>50%</td></tr>
            <tr><td>Charge Limit</td><td>80%</td></tr>
            <tr><td>Expected Finish Time</td><td>
                <span id="expected_finish_time_1" data-date="2030-01-01T00:00:00.000000Z"></span>
            </td></tr>
            """, icons: """
                <span class="mdi mdi-lock"></span><span class="mdi mdi-power-plug"></span>
            """)
        XCTAssertEqual(try StandardDashboard.decode(Data(page.utf8)),
                       Snapshot(unit: "km", state: "charging", battery: 50, rangeKm: 209.3,
                                rangeKind: "Ideal", powerKW: 11, addedKWh: 4.25,
                                vehicle: Vehicle(chargeLimit: 80, locked: true, pluggedIn: true,
                                                 finishAt: Date(timeIntervalSince1970: 1_893_456_000))))
    }

    func testDrivingConvertsUnitsAndKeepsOnlyNumericRelease() throws {
        let page = card("""
            <tr><td>Status</td><td>driving</td></tr>
            <tr><td>Speed</td><td>55&nbsp;mph</td></tr>
            <tr><td>Mileage</td><td>105200 mi</td></tr>
            <tr><td>Outside Temperature</td><td>14 °F</td></tr>
            <tr><td>Inside Temperature</td><td>68&#160;°F</td></tr>
            <tr><td>Version</td><td><a href="https://example.com/ignored">2025.8.11.2 a1b2c3</a></td></tr>
            """, icons: #"<span class="mdi mdi-lock-open-variant"></span>"#)
        let vehicle = Vehicle(odometerKm: 105200 * 1.609344, insideC: 20, outsideC: -10,
                              temperatureUnit: "F", locked: false, speedKmH: 55 * 1.609344, version: "2025.8.11.2")
        XCTAssertEqual(try StandardDashboard.decode(Data(page.utf8)),
                       Snapshot(unit: "mi", state: "driving", vehicle: vehicle))
    }

    func testMetricReadingsAndMissingIcons() throws {
        let page = card("""
            <tr><td>Status</td><td>driving</td></tr>
            <tr><td>Speed</td><td>90 km/h</td></tr>
            <tr><td>Mileage</td><td>92050 km</td></tr>
            <tr><td>Outside Temperature</td><td>-8.5 °C</td></tr>
            """)
        let vehicle = Vehicle(odometerKm: 92050, outsideC: -8.5, temperatureUnit: "C", speedKmH: 90)
        XCTAssertEqual(try StandardDashboard.decode(Data(page.utf8)),
                       Snapshot(unit: "km", state: "driving", vehicle: vehicle))
    }

    func testRejectsUnsafeVehicleFieldsAndAmbiguousIcons() throws {
        let page = card("""
            <tr><td>Status</td><td>charging</td></tr>
            <tr><td>Speed</td><td>55 mph</td></tr>
            <tr><td>Mileage</td><td>32000 rpm</td></tr>
            <tr><td>Outside Temperature</td><td>600 °C</td></tr>
            <tr><td>Inside Temperature</td><td>12</td></tr>
            <tr><td>Version</td><td><a href="https://example.com/2025.2">private-placeholder</a></td></tr>
            <tr><td>Charge Limit</td><td>101%</td></tr>
            <tr><td>Expected Finish Time</td><td><span data-date="private-placeholder"></span></td></tr>
            """, icons: """
                <span class="mdi mdi-lock"></span><span class="mdi mdi-lock-open-variant"></span>
                <span class="mdi mdi-power-plug-off"></span>
            """)
        XCTAssertEqual(try StandardDashboard.decode(Data(page.utf8)), Snapshot(unit: "km", state: "charging"))
    }

    func testWindowsRequireAnExplicitIconOnTheStandardDashboard() throws {
        let rows = "<tr><td>Status</td><td>online</td></tr>"
        let noIcon = try StandardDashboard.decode(Data(card(rows).utf8))
        XCTAssertNil(noIcon.lastKnown.windowsOpen)
        XCTAssertNil(noIcon.lastKnown.locked)
        let page = card(rows, icons: #"<span class="mdi mdi-window-open"></span>"#)
        let open = try StandardDashboard.decode(Data(page.utf8))
        XCTAssertEqual(open.lastKnown.windowsOpen, true)
        XCTAssertNil(open.summary.lastKnown.windowsOpen)
    }

    func testUnavailableValuesRemainMissing() throws {
        let page = card("<tr><td>Status</td><td>falling asleep for 5s</td></tr>")
        XCTAssertEqual(try StandardDashboard.decode(Data(page.utf8)), Snapshot(unit: "km", state: "falling asleep"))
        let malformed = card("""
            <tr><td>Status</td><td>charging</td></tr>
            <tr><td>State of Charge</td><td>101%</td></tr>
            <tr><td>Range (rated)</td><td>5000 mi</td></tr>
            <tr><td>Charged</td><td>NaN kWh</td></tr>
            <tr><td>Charger Power</td><td>32 kWh</td></tr>
            """)
        XCTAssertEqual(try StandardDashboard.decode(Data(malformed.utf8)), Snapshot(unit: "km", state: "charging"))
    }

    func testUnknownStateAndEstimatedOnly() throws {
        let page = card("""
            <tr><td>Status</td><td>private-placeholder</td></tr>
            <tr><td>Range (est.)</td><td>0 km</td></tr>
            <tr><td>State of Charge</td><td>0%</td></tr>
            """)
        XCTAssertEqual(try StandardDashboard.decode(Data(page.utf8)),
                       Snapshot(unit: "km", state: "unknown", battery: 0, rangeKm: 0, rangeKind: "Estimated"))
    }

    func testRefusesSignInPageDuplicateStatusAndMultipleCars() {
        let row = "<tr><td>Status</td><td>online</td></tr>"
        for badPage in ["<form>Sign in</form>", "<table>\(row)</table>", card(""), card(row + row)] {
            XCTAssertThrowsError(try StandardDashboard.decode(Data(badPage.utf8)))
        }
        XCTAssertThrowsError(try StandardDashboard.decode(Data((card(row) + card(row)).utf8))) {
            XCTAssertEqual($0 as? StandardDashboard.Failure, .multipleVehicles)
        }
    }
}
