import XCTest

@MainActor final class DriveUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = false
    }

    func testConnectAndDemo() throws {
        app.launchArguments = ["-example", "welcome"]
        app.launch()
        XCTAssertTrue(app.buttons["Try demo"].waitForExistence(timeout: 10))
        app.buttons["Connect"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Enter a hostname'")).firstMatch
            .waitForExistence(timeout: 3))
        app.buttons["History add-on"].tap()
        app.buttons["Try demo"].tap()
        XCTAssertTrue(app.staticTexts["Demo data"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Battery"].exists)
        XCTAssertTrue(app.staticTexts["Rated range"].exists)
        XCTAssertTrue(app.staticTexts["Recent trips"].exists)
        app.buttons["Charges"].tap()
        XCTAssertTrue(app.staticTexts["Recent charges"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Try demo"].waitForExistence(timeout: 3))
    }

    func testAccessibility() throws {
        app.launchArguments = ["-example", "welcome"]
        app.launch()
        XCTAssertTrue(app.buttons["Try demo"].waitForExistence(timeout: 10))
        try app.performAccessibilityAudit(for: .elementDetection)
        try app.performAccessibilityAudit(for: .all.subtracting(.elementDetection))
    }

    func testHistoryAccessibility() throws {
        app.launchArguments = ["-example", "trips"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Recent trips"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.otherElements["Battery"].value as? String, "74 percent")
        XCTAssertEqual(app.otherElements["Rated range"].value as? String, "326 km")
        for unit in ["km", "kWh"] {
            if unit == "kWh" { app.buttons["Charges"].tap() }
            // Check the chart's actual accessibility data, including zero days, instead of axis OCR.
            let bars = app.otherElements.matching(identifier: "daily-reading").allElementsBoundByIndex
            XCTAssertEqual(bars.count, 7)
            XCTAssertEqual(Set(bars.map(\.label)).count, 7)
            for bar in bars {
                XCTAssertTrue((bar.value as? String)?.hasSuffix(" " + unit) == true)
            }
            try app.performAccessibilityAudit(for: [.contrast, .textClipped, .hitRegion,
                                                     .sufficientElementDescription, .trait])
        }
    }

    func testLargestAccessibilitySizeReflowsTheDashboard() {
        app.launchArguments = ["-example", "trips", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        app.launch()
        let battery = app.otherElements["Battery"]
        let range = app.otherElements["Rated range"]
        XCTAssertTrue(battery.waitForExistence(timeout: 10))
        let original = battery.frame.height
        app.launchArguments = ["-example", "trips", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(battery.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(battery.frame.height, original)
        XCTAssertGreaterThan(range.frame.minY, battery.frame.maxY)
        XCTAssertLessThanOrEqual(range.frame.maxX, app.frame.maxX)
        XCTAssertEqual(range.value as? String, "326 km")
    }

    func testStaleOfflineAndEmptyStates() {
        app.launchArguments = ["-example", "offline"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Demo data"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Stale reading'")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Offline'")).firstMatch.exists)
        XCTAssertFalse(app.buttons["Charges"].exists)
        app.launchArguments = ["-example", "empty"]
        app.launch()
        XCTAssertTrue(app.staticTexts["No completed trips yet."].waitForExistence(timeout: 8))
        app.buttons["Charges"].tap()
        XCTAssertTrue(app.staticTexts["No completed charges yet."].exists)
    }
}
