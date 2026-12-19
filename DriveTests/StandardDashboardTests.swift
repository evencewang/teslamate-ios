import XCTest
@testable import Drive

final class StandardDashboardTests: XCTestCase {
    private func card(_ rows: String) -> String {
        """
        <div class="car card">
          <input id="position_1" value="private-placeholder" disabled>
          <div class="card-content">
            <p class="title"><span data-tooltip="private-placeholder">private-placeholder</span></p>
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
        XCTAssertEqual(result, Snapshot(unit: "mi", state: "asleep", battery: 63, rangeKm: 200.5 * 1.609344))
    }

    func testChargingDefaultsAndMeasurements() throws {
        let page = card("""
            <tr><td>Status</td><td>Charging for 15m</td></tr>
            <tr><td>Range (ideal)</td><td>209.3&#160;km</td></tr>
            <tr><td>Charger Power</td><td>11 kW</td></tr>
            <tr><td>Charged</td><td>4.25 kWh</td></tr>
            <tr><td>State of Charge</td><td>50%</td></tr>
            """)
        XCTAssertEqual(try StandardDashboard.decode(Data(page.utf8)),
                       Snapshot(unit: "km", state: "charging", battery: 50, rangeKm: 209.3,
                                rangeKind: "Ideal", powerKW: 11, addedKWh: 4.25))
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
