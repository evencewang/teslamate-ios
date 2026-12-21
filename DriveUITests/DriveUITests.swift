import XCTest

@MainActor final class DriveUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ example: String, size: String? = nil) {
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_CA", "-example", example]
        if let size { app.launchArguments += ["-UIPreferredContentSizeCategoryName", size] }
        app.launch()
    }

    func testConnectAndDemo() throws {
        launch("welcome")
        XCTAssertTrue(app.buttons["Try demo"].waitForExistence(timeout: 10))
        app.buttons["Connect"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Enter a hostname'")).firstMatch
            .waitForExistence(timeout: 3))
        app.buttons["History add-on"].tap()
        app.buttons["Try demo"].tap()
        XCTAssertTrue(app.staticTexts["Demo data"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Battery"].exists)
        XCTAssertTrue(app.staticTexts["Rated range"].exists)
        XCTAssertTrue(app.staticTexts["Vehicle"].exists)
        app.tabBars.buttons["Trips"].tap()
        XCTAssertTrue(app.staticTexts["history-count"].waitForExistence(timeout: 3))
        app.tabBars.buttons["Charges"].tap()
        XCTAssertTrue(app.staticTexts["history-count"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Try demo"].waitForExistence(timeout: 3))
    }

    func testAccessibility() throws {
        launch("welcome")
        XCTAssertTrue(app.buttons["Try demo"].waitForExistence(timeout: 10))
        try app.performAccessibilityAudit(for: .elementDetection)
        try app.performAccessibilityAudit(for: .all.subtracting(.elementDetection))
    }

    func testWeeklyShortcutReturnsToTheWeekAfterLeavingADetailOpen() throws {
        launch("trips")
        XCTAssertTrue(app.tabBars.buttons["Charges"].waitForExistence(timeout: 8))
        app.tabBars.buttons["Charges"].tap()
        let period = app.buttons["history-period"]
        period.tap()
        app.buttons["history-yesterday"].tap()
        XCTAssertEqual(app.buttons.matching(identifier: "charge-row").count, 1)
        app.buttons.matching(identifier: "charge-row").firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Charge details"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Overview"].tap()
        let shortcut = app.buttons["week-charges"]
        if !shortcut.isHittable { app.swipeUp() }
        shortcut.tap()
        XCTAssertTrue(app.staticTexts["history-count"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["67.4 kWh"].exists)
    }

    func testWeeklySummariesOpenHistoryAndDayPickerResets() throws {
        launch("trips")
        for kind in ["trips", "charges"] {
            let summary = app.buttons["week-" + kind]
            XCTAssertTrue(summary.waitForExistence(timeout: 6))
            if !summary.isHittable { app.swipeUp() }
            summary.tap()
            XCTAssertTrue(app.staticTexts["history-count"].waitForExistence(timeout: 5))
            let period = app.buttons["history-period"]
            let bars = app.otherElements.matching(identifier: "daily-reading")
            let rows = app.buttons.matching(identifier: kind == "trips" ? "trip-row" : "charge-row")
            let day = try XCTUnwrap(bars.allElementsBoundByIndex.last(where: { ($0.value as? String)?.hasPrefix("0 ") == false }))
            let reading = try XCTUnwrap(day.value as? String)
            day.tap()
            XCTAssertTrue(app.buttons["history-restore"].waitForExistence(timeout: 4))
            XCTAssertTrue(app.staticTexts[reading].waitForExistence(timeout: 3))
            XCTAssertGreaterThan(rows.count, 0)
            XCTAssertEqual(bars.count, 0)
            app.buttons["history-restore"].tap()
            XCTAssertEqual(bars.count, 7)
            period.tap()
            app.buttons["history-week"].tap()
            XCTAssertTrue(app.staticTexts[kind == "trips" ? "447.3 km" : "67.4 kWh"].waitForExistence(timeout: 3))
            app.tabBars.buttons["Overview"].tap()
        }
    }

    func testCurrentDriveStaysSeparateFromCompletedTrips() throws {
        launch("current-drive")
        let title = app.staticTexts["current-drive-title"]
        let readings = app.descendants(matching: .any)
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        XCTAssertEqual(title.label, "Drive in progress")
        XCTAssertTrue(readings["current-drive-age"].exists)
        XCTAssertEqual(readings["current-drive-distance"].value as? String, "12.4 km")
        XCTAssertEqual(readings["current-drive-speed"].value as? String, "0 km/h")
        let elapsed = try XCTUnwrap(readings["current-drive-elapsed"].value as? String)
        XCTAssertEqual(elapsed.filter(\.isNumber), "1810")
        XCTAssertEqual(readings["current-drive-battery"].value as? String, "4 pts")
        XCTAssertEqual(readings["current-drive-energy"].value as? String, "2.2 kWh")
        XCTAssertEqual(readings["current-drive-consumption"].value as? String, "177 Wh/km")
        XCTAssertTrue(app.buttons["last-trip"].exists)
        app.tabBars.buttons["Trips"].tap()
        let period = app.buttons["history-period"]
        XCTAssertTrue(period.waitForExistence(timeout: 5))
        XCTAssertTrue(title.exists)
        XCTAssertEqual(readings["current-drive-elapsed"].value as? String, elapsed)
        XCTAssertEqual(app.staticTexts["history-count"].label, "10 trips")
        XCTAssertTrue(app.staticTexts["447.3 km"].exists)
        let motion = app.buttons["current-drive-motion"]
        XCTAssertTrue(motion.isHittable)
        XCTAssertTrue((motion.value as? String)?.contains("0.55 kWh recovered") == true)
        motion.tap()
        XCTAssertTrue(app.staticTexts["Acceleration"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Braking"].exists)
        XCTAssertTrue(readings["Recovered share"].exists)
        motion.tap()
        try app.performAccessibilityAudit(for: [.textClipped, .sufficientElementDescription, .trait])
        period.tap()
        app.buttons["history-yesterday"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 4))
        period.tap()
        app.buttons["history-week"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 4))
        let filter = app.buttons["history-filter"]
        if !filter.isHittable { app.swipeUp() }
        filter.tap()
        let minimum = app.textFields["filter-min"]
        minimum.tap()
        minimum.typeText("50")
        app.navigationBars["Filter"].buttons["Apply"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 4))
        app.tabBars.buttons["Charges"].tap()
        XCTAssertTrue(app.staticTexts["history-count"].waitForExistence(timeout: 4))
        XCTAssertFalse(title.exists)
    }

    func testCurrentDriveWithholdsUnverifiedReadings() {
        for (example, text) in [("stale-drive", "Drive reading stale"), ("ambiguous-drive", "Drive status unclear"),
                                ("unknown-drive", "Drive data unavailable")] {
            launch(example)
            let title = app.staticTexts["current-drive-title"]
            XCTAssertTrue(title.waitForExistence(timeout: 8))
            XCTAssertEqual(title.label, text)
            XCTAssertEqual(app.staticTexts["current-drive-age"].exists, example == "stale-drive")
            XCTAssertFalse(app.buttons["reading-time"].label.hasPrefix("Driving"))
            XCTAssertFalse(app.descendants(matching: .any)["Speed"].exists)
            for name in ["distance", "elapsed", "speed", "battery", "energy", "consumption", "motion"] {
                XCTAssertFalse(app.descendants(matching: .any)["current-drive-" + name].exists)
            }
        }
    }

    func testCurrentDriveReflowsAtAccessibilitySize() {
        launch("current-drive", size: "UICTContentSizeCategoryAccessibilityXXXL")
        XCTAssertTrue(app.tabBars.buttons["Trips"].waitForExistence(timeout: 8))
        app.tabBars.buttons["Trips"].tap()
        XCTAssertTrue(app.staticTexts["history-count"].waitForExistence(timeout: 5))
        var bottom: CGFloat = 0
        for key in ["title", "age", "distance", "elapsed", "speed", "battery", "energy", "consumption"] {
            let reading = app.descendants(matching: .any)["current-drive-" + key]
            XCTAssertTrue(reading.exists)
            XCTAssertGreaterThanOrEqual(reading.frame.minY, bottom - 1)
            XCTAssertGreaterThanOrEqual(reading.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(reading.frame.maxX, app.frame.maxX)
            bottom = reading.frame.maxY
        }
    }

    func testCalendarFilterAndLifetime() throws {
        launch("trips")
        XCTAssertTrue(app.tabBars.buttons["Trips"].waitForExistence(timeout: 9))
        app.tabBars.buttons["Trips"].tap()
        let period = app.buttons["history-period"]
        let count = app.staticTexts["history-count"]
        let rows = app.buttons.matching(identifier: "trip-row")
        XCTAssertEqual(count.label, "10 trips")
        period.tap()
        app.buttons["Range"].tap()
        XCTAssertTrue(app.datePickers.firstMatch.exists)
        app.navigationBars["Dates"].buttons["Apply"].tap()
        XCTAssertEqual(count.label, "10 trips")
        let filter = app.buttons["history-filter"]
        filter.tap()
        let min = app.textFields["filter-min"]
        min.tap()
        min.typeText("50")
        app.navigationBars["Filter"].buttons["Apply"].tap()
        XCTAssertEqual(count.label, "3 trips")
        XCTAssertEqual(rows.count, 3)
        app.buttons["history-sort"].tap()
        app.buttons["Distance"].tap()
        XCTAssertTrue((rows.firstMatch.value as? String)?.contains("122.8 km") == true)
        app.buttons["history-clear-filter"].tap()
        XCTAssertEqual(count.label, "10 trips")
        period.tap()
        app.buttons["history-lifetime"].tap()
        let trips = Int(count.label.split(separator: " ").first.map(String.init) ?? "0") ?? 0
        XCTAssertGreaterThan(trips, 40)
        app.tabBars.buttons["Charges"].tap()
        filter.tap()
        app.buttons["Missing cost"].tap()
        XCTAssertEqual(count.label, "4 charges")
        XCTAssertEqual(app.buttons.matching(identifier: "charge-row").count, 4)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testHistorySettingsOpenFromEveryTab() {
        launch("history-settings")
        let bar = app.navigationBars["Settings"]
        for tab in ["Trends", "Trips", "Charges", "Overview"] {
            let button = app.tabBars.buttons[tab]
            XCTAssertTrue(button.waitForExistence(timeout: 6))
            button.tap()
            app.buttons["Settings"].tap()
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            let weekly = app.switches["Weekly"].firstMatch
            for _ in 0..<3 where !weekly.isHittable { app.swipeUp() }
            XCTAssertTrue(weekly.exists)
            XCTAssertTrue(weekly.isEnabled)
            bar.buttons["Done"].tap()
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            XCTAssertTrue(button.isSelected)
        }
    }

    func testExploreTrendsAndRecords() throws {
        launch("trips")
        XCTAssertTrue(app.tabBars.buttons["Trends"].waitForExistence(timeout: 9))
        app.tabBars.buttons["Trends"].tap()
        let trend = app.buttons["trend-reading"]
        XCTAssertTrue(trend.waitForExistence(timeout: 6))
        trend.tap()
        XCTAssertTrue(app.staticTexts["history-count"].waitForExistence(timeout: 5))
        app.navigationBars["Trips"].buttons.firstMatch.tap()
        for (key, name) in [("compare", "Compare dates"), ("patterns", "Driving patterns"), ("records", "Personal records")] {
            let link = app.buttons["trend-" + key]
            for _ in 0..<3 where !link.isHittable { app.swipeUp() }
            link.tap()
            let bar = app.navigationBars[name]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            if key == "compare" {
                app.buttons["trend-selected"].tap()
                app.buttons["history-today"].tap()
                XCTAssertTrue(app.staticTexts["trend-coverage-notice"].waitForExistence(timeout: 4))
            }
            if key == "records" {
                XCTAssertTrue(app.buttons.matching(identifier: "trend-record-trip").firstMatch.exists)
            }
            bar.buttons.firstMatch.tap()
        }
    }

    func testReportNavigationAndPeriods() throws {
        launch("trips")
        XCTAssertTrue(app.tabBars.buttons["Trends"].waitForExistence(timeout: 9))
        app.tabBars.buttons["Trends"].tap()
        app.buttons["consumption-reports"].tap()
        let dates = app.staticTexts["report-dates"]
        XCTAssertTrue(dates.waitForExistence(timeout: 5))
        let weekly = dates.label
        let spotlight = app.staticTexts["report-spotlight"]
        XCTAssertEqual(spotlight.label, "Driving and recovery")
        XCTAssertEqual(app.buttons["report-analyze"].label, "Preview analysis")
        XCTAssertFalse(app.staticTexts["report-takeaway"].exists)
        app.buttons["Previous report"].tap()
        XCTAssertNotEqual(dates.label, weekly)
        XCTAssertEqual(app.buttons["report-analyze"].label, "Preview analysis")
        app.buttons["Next report"].tap()
        XCTAssertEqual(dates.label, weekly)
        app.buttons["Monthly"].tap()
        XCTAssertNotEqual(dates.label, weekly)
        XCTAssertEqual(spotlight.label, "Charging mix")
        XCTAssertTrue(app.staticTexts["report-usage"].exists)
        app.buttons["Annual"].tap()
        XCTAssertEqual(spotlight.label, "Battery capacity")
        XCTAssertTrue(app.staticTexts["report-usage"].exists)
        app.buttons["View trips"].tap()
        XCTAssertTrue(app.staticTexts["history-count"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testAnalysisShowsTextEvenWhenTheChecksStayTheSame() throws {
        launch("trips")
        app.tabBars.buttons["Trends"].tap()
        app.buttons["consumption-reports"].tap()
        app.buttons["Monthly"].tap()
        let analyze = app.buttons["report-analyze"]
        XCTAssertTrue(analyze.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Sample explanation · No network request"].exists)
        XCTAssertFalse(app.staticTexts["report-focus-note"].exists)
        let dates = app.staticTexts["report-dates"].label
        analyze.tap()
        let bar = app.navigationBars["Report analysis"]
        let title = app.staticTexts["report-takeaway"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[dates].exists)
        let explanation = app.staticTexts["report-explanation"]
        XCTAssertTrue(explanation.exists)
        XCTAssertGreaterThan(explanation.label.count, 40)
        let charging = app.staticTexts["report-charging-note"]
        let focus = app.staticTexts["report-focus-note"]
        XCTAssertEqual(app.staticTexts["report-spotlight"].label, "Charging mix")
        XCTAssertFalse(charging.label.isEmpty)
        XCTAssertFalse(focus.label.isEmpty)
        XCTAssertEqual(Set([title.label, explanation.label, charging.label, focus.label]).count, 4)
        XCTAssertFalse(app.buttons["View trips"].exists)
        XCTAssertFalse(app.buttons["View charges"].exists)
        XCTAssertGreaterThanOrEqual(title.frame.minY, bar.frame.maxY - 2)
        try app.performAccessibilityAudit(for: [.textClipped, .hitRegion, .sufficientElementDescription, .trait])
        let value = title.label
        let check = app.buttons["report-check-prices"]
        for _ in 0..<3 where !check.isHittable { app.swipeUp() }
        check.tap()
        XCTAssertTrue(app.navigationBars["Charges"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["history-clear-filter"].exists)
        XCTAssertEqual(app.buttons["history-period"].label, dates)
        app.navigationBars["Charges"].buttons.firstMatch.tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        bar.buttons.firstMatch.tap()
        XCTAssertTrue(analyze.waitForExistence(timeout: 4))
        XCTAssertEqual(analyze.label, "View analysis")
        analyze.tap()
        XCTAssertEqual(title.label, value)
        bar.buttons.firstMatch.tap()
        app.buttons["Weekly"].tap()
        XCTAssertNotEqual(analyze.label, "View analysis")
        app.buttons["Monthly"].tap()
        XCTAssertEqual(analyze.label, "View analysis")
        app.navigationBars["Consumption reports"].buttons["Done"].tap()
        app.buttons["consumption-reports"].tap()
        app.buttons["Monthly"].tap()
        XCTAssertEqual(analyze.label, "View analysis")
    }

    func testSavedReportLibraryAndRegeneration() throws {
        launch("trips")
        app.tabBars.buttons["Trends"].tap()
        let library = app.buttons["saved-reports"]
        XCTAssertTrue(library.waitForExistence(timeout: 5))
        library.tap()
        let nav = app.navigationBars["Saved reports"]
        XCTAssertTrue(app.staticTexts["No saved reports"].waitForExistence(timeout: 5))
        nav.buttons["Done"].tap()
        app.buttons["consumption-reports"].tap()
        app.buttons["Previous report"].tap()
        let period = app.staticTexts["report-dates"].label
        app.buttons["report-analyze"].tap()
        let title = app.staticTexts["report-takeaway"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let text = title.label
        app.navigationBars["Report analysis"].buttons.firstMatch.tap()
        app.navigationBars["Consumption reports"].buttons["Done"].tap()
        library.tap()
        let rows = app.buttons.matching(identifier: "saved-report-row")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows.firstMatch.label.contains(period))
        try app.performAccessibilityAudit(for: [.textClipped, .hitRegion, .sufficientElementDescription, .trait])
        rows.firstMatch.tap()
        let summary = app.staticTexts["saved-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertEqual(summary.label, text)
        try app.performAccessibilityAudit(for: [.textClipped, .hitRegion, .sufficientElementDescription, .trait])
        let regenerate = app.buttons["reanalyze"]
        for _ in 0..<3 where !regenerate.isHittable { app.swipeUp() }
        regenerate.tap()
        app.alerts.firstMatch.buttons["Cancel"].tap()
        XCTAssertFalse(app.staticTexts["saved-success"].exists)
        regenerate.tap()
        app.alerts.firstMatch.buttons["Regenerate"].tap()
        XCTAssertTrue(app.staticTexts["saved-success"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["report-charging-note"].exists)
        XCTAssertTrue(app.staticTexts["report-focus-note"].exists)
        app.navigationBars["Saved report"].buttons.firstMatch.tap()
        XCTAssertTrue(nav.waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.element(boundBy: 1).label.contains("Earlier version"))
        rows.element(boundBy: 1).tap()
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertEqual(summary.label, text)
        XCTAssertFalse(app.staticTexts["saved-success"].exists)
    }

    func testAnalysisAfterSavingAMissingCost() throws {
        launch("report-edit")
        app.tabBars.buttons["Trends"].tap()
        app.buttons["consumption-reports"].tap()
        app.buttons["Monthly"].tap()
        let dates = app.staticTexts["report-dates"].label
        let analyze = app.buttons["report-analyze"]
        analyze.tap()
        let takeaway = app.staticTexts["report-takeaway"]
        XCTAssertTrue(takeaway.waitForExistence(timeout: 5))
        let coverage = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'charges priced'")).firstMatch
        let original = coverage.label
        let missing = app.buttons["report-check-prices"]
        for _ in 0..<3 where !missing.isHittable { app.swipeUp() }
        missing.tap()
        let row = app.buttons.matching(identifier: "charge-row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        for _ in 0..<2 where !row.isHittable { app.swipeUp() }
        row.tap()
        let add = app.buttons["Add cost"]
        for _ in 0..<2 where !add.isHittable { app.swipeUp() }
        add.tap()
        let input = app.textFields["charge-cost-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("7.83")
        app.buttons["Save"].tap()
        XCTAssertTrue(app.buttons["Edit cost"].waitForExistence(timeout: 5))
        app.navigationBars["Charge details"].buttons.firstMatch.tap()
        app.navigationBars["Charges"].buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["report-updated"].waitForExistence(timeout: 5))
        XCTAssertFalse(takeaway.exists)
        XCTAssertFalse(app.staticTexts["report-error"].exists)
        let updated = coverage.label
        XCTAssertNotEqual(updated, original)
        for _ in 0..<2 where !analyze.isHittable { app.swipeUp() }
        analyze.tap()
        XCTAssertTrue(takeaway.waitForExistence(timeout: 5))
        XCTAssertEqual(coverage.label, updated)
        app.navigationBars["Report analysis"].buttons.firstMatch.tap()
        XCTAssertEqual(app.staticTexts["report-dates"].label, dates)
        XCTAssertEqual(analyze.label, "View analysis")
        app.navigationBars["Consumption reports"].buttons["Done"].tap()
        app.buttons["saved-reports"].tap()
        let versions = app.buttons.matching(identifier: "saved-report-row")
        XCTAssertTrue(versions.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(versions.count, 2)
        versions.firstMatch.tap()
        XCTAssertTrue(coverage.waitForExistence(timeout: 5))
        XCTAssertEqual(coverage.label, updated)
        app.navigationBars["Saved report"].buttons.firstMatch.tap()
        versions.element(boundBy: 1).tap()
        XCTAssertTrue(coverage.waitForExistence(timeout: 5))
        XCTAssertEqual(coverage.label, original)
    }

    func testAnalysisErrorRetriesAtLargeTextSize() {
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_CA", "-example", "trips",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
                               "-reportFailure"]
        app.launch()
        app.tabBars.buttons["Trends"].tap()
        app.buttons["consumption-reports"].tap()
        let button = app.buttons["report-analyze"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        for _ in 0..<2 where !button.isHittable { app.swipeUp() }
        button.tap()
        XCTAssertTrue(app.staticTexts["report-error"].waitForExistence(timeout: 5))
        let retry = app.buttons["retry-analysis"]
        for _ in 0..<3 where !retry.isHittable { app.swipeUp() }
        retry.tap()
        let title = app.staticTexts["report-takeaway"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["report-error"].exists)
        XCTAssertGreaterThanOrEqual(title.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(title.frame.maxX, app.frame.maxX + 1)
        XCTAssertLessThanOrEqual(title.frame.maxY, app.staticTexts["report-explanation"].frame.minY)
    }

    func testVehicleProportionsOnOverviewAndCharging() throws {
        let initial = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = initial }
        launch("asleep", size: "UICTContentSizeCategoryL")
        let charge = app.buttons["quick-charging"]
        XCTAssertTrue(charge.waitForExistence(timeout: 8))
        func checkCar() throws {
            // In this fixture the paint is the only red area. Exclude the soft floor reflection.
            let image = try XCTUnwrap(app.screenshot().image.cgImage)
            let width = 360, height = width * image.height / image.width
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var bounds = CGRect.null
            for i in 0..<(width * height) {
                let r = Int(bytes[4 * i])
                if r > 76, r > 2 * Int(bytes[4 * i + 1]), r > 2 * Int(bytes[4 * i + 2]) {
                    bounds = bounds.union(CGRect(x: i % width, y: i / width, width: 1, height: 1))
                }
            }
            XCTAssertEqual(bounds.width, CGFloat(width) * 0.665, accuracy: 8)
            XCTAssertEqual(bounds.width / bounds.height, 1.75, accuracy: 0.06)
            XCTAssertEqual(bounds.midX, CGFloat(width) / 2, accuracy: 5)
        }
        try checkCar()
        charge.tap()
        XCTAssertTrue(app.navigationBars["Charging"].waitForExistence(timeout: 5))
        try checkCar()
    }

    func testOverviewShortcutsOpenOnlyTheSelectedDetail() {
        launch("trips")
        XCTAssertTrue(app.buttons["last-trip"].waitForExistence(timeout: 8))
        app.buttons["reading-time"].tap()
        XCTAssertTrue(app.otherElements["Recorded"].waitForExistence(timeout: 4))
        let recorded = app.otherElements["Recorded"]
        let checked = app.otherElements["Checked"]
        XCTAssertLessThan(recorded.frame.maxY, checked.frame.minY)
        XCTAssertNotEqual(recorded.value as? String, checked.value as? String)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.61)).tap()
        app.buttons["last-trip"].tap()
        XCTAssertTrue(app.buttons["trip-map-preview"].waitForExistence(timeout: 6))
        app.navigationBars["Trip details"].buttons.firstMatch.tap()
        app.buttons["last-charge"].tap()
        XCTAssertTrue(app.navigationBars["Charge details"].waitForExistence(timeout: 4))
        app.navigationBars["Charge details"].buttons.firstMatch.tap()
        app.buttons["vehicle-location"].tap()
        XCTAssertTrue(app.navigationBars["Demo map"].waitForExistence(timeout: 5))
        app.navigationBars["Demo map"].buttons["Done"].tap()
        XCTAssertTrue(app.buttons["vehicle-controls"].waitForExistence(timeout: 4))
    }

    func testHistoryAccessibility() throws {
        launch("trips")
        XCTAssertTrue(app.staticTexts["Battery"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["Battery"].value as? String, "74 percent")
        XCTAssertEqual(app.staticTexts["Rated range"].value as? String, "326 km")
        for unit in ["km", "kWh"] {
            app.tabBars.buttons[unit == "km" ? "Trips" : "Charges"].tap()
            // Check the chart's actual accessibility data, including zero days, instead of axis OCR.
            let bars = app.otherElements.matching(identifier: "daily-reading").allElementsBoundByIndex
            XCTAssertEqual(bars.count, 7)
            XCTAssertEqual(Set(bars.map(\.label)).count, 7)
            for bar in bars {
                XCTAssertTrue((bar.value as? String)?.hasSuffix(" " + unit) == true)
            }
            let rows = app.buttons.matching(identifier: unit == "km" ? "trip-row" : "charge-row")
            if unit == "kWh" {
                let firstCharge = try XCTUnwrap(rows.firstMatch.value as? String)
                XCTAssertTrue(firstCharge.contains("69 to 82 percent"))
                XCTAssertTrue(firstCharge.split(whereSeparator: \.isWhitespace).joined(separator: " ").contains("Cost CAD 2.28"))
            }
            // A row under a translucent bar must pass an audit while fully visible.
            var hidden = Set<String>(), verified = Set<String>()
            for pass in 0..<3 {
                let top = app.navigationBars.firstMatch.frame.maxY
                let bar = app.tabBars.firstMatch.frame
                let split = rows.allElementsBoundByIndex.first { $0.frame.intersects(bar) }
                let bottom = split?.frame.minY ?? bar.minY
                var obscured = Set<String>()
                if pass == 0 {
                    try app.performAccessibilityAudit(for: [.textClipped, .hitRegion, .sufficientElementDescription, .trait])
                }
                // Audit contrast separately so XCTest can identify labels beneath the system bars.
                try app.performAccessibilityAudit(for: .contrast) { issue in
                    guard issue.auditType == .contrast, let text = issue.element, text.elementType == .staticText,
                          text.frame.minY < top || text.frame.maxY >= bottom else { return false }
                    obscured.insert(text.label)
                    return true
                }
                if obscured.isEmpty && hidden.isEmpty { break }
                for text in app.staticTexts.allElementsBoundByIndex {
                    let frame = text.frame
                    if frame.minY >= top, frame.maxY <= bar.minY, !frame.isEmpty, !obscured.contains(text.label) {
                        verified.insert(text.label)
                    }
                }
                hidden.formUnion(obscured)
                hidden.subtract(verified)
                if hidden.isEmpty { break }
                if pass == 0 {
                    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                    let end = start.withOffset(CGVector(dx: 0, dy: -app.frame.height * 0.255))
                    start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
                } else if pass == 1 { app.swipeUp() }
            }
            XCTAssertTrue(hidden.isEmpty, "Missing full-visibility contrast checks for \(hidden)")
        }
    }

    func testLargestAccessibilitySizeReflowsTheDashboard() {
        launch("trips", size: "UICTContentSizeCategoryL")
        let battery = app.staticTexts["Battery"]
        let range = app.staticTexts["Rated range"]
        XCTAssertTrue(battery.waitForExistence(timeout: 10))
        let original = battery.frame.height
        launch("trips", size: "UICTContentSizeCategoryAccessibilityXXXL")
        XCTAssertTrue(battery.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(battery.frame.height, original)
        XCTAssertGreaterThan(range.frame.minY, battery.frame.maxY)
        let time = app.buttons["reading-time"]
        XCTAssertGreaterThanOrEqual(time.frame.minY, range.frame.maxY - 1)
        XCTAssertEqual(time.frame.minX, battery.frame.minX, accuracy: 1)
        XCTAssertLessThanOrEqual(time.frame.maxX, app.frame.maxX)
        XCTAssertLessThanOrEqual(range.frame.maxX, app.frame.maxX)
        XCTAssertEqual(range.value as? String, "326 km")
    }

    func testHistoryReflowAtAccessibilitySize() throws {
        launch("trips", size: "UICTContentSizeCategoryAccessibilityXXXL")
        for tab in ["Trips", "Charges"] {
            app.tabBars.buttons[tab].tap()
            let period = app.buttons["history-period"]
            XCTAssertTrue(period.waitForExistence(timeout: 5))
            XCTAssertTrue(period.isHittable)
            let filter = app.buttons["history-filter"]
            for _ in 0..<3 where !filter.isHittable { app.swipeUp() }
            XCTAssertTrue(filter.isHittable)
            let sort = app.buttons["history-sort"]
            XCTAssertFalse(sort.frame.intersects(filter.frame))
            for element in [period, sort, filter] {
                XCTAssertGreaterThanOrEqual(element.frame.minX, app.frame.minX)
                XCTAssertLessThanOrEqual(element.frame.maxX, app.frame.maxX)
                XCTAssertGreaterThanOrEqual(element.frame.height, 44)
            }
            filter.tap()
            let bar = app.navigationBars["Filter"]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            bar.buttons["Cancel"].tap()
        }
    }

    func testDetailsAndTrends() throws {
        launch("trips")
        XCTAssertTrue(app.tabBars.buttons["Trips"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Trips"].tap()
        app.buttons.matching(identifier: "trip-row").firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Trip details"].waitForExistence(timeout: 5))
        let preview = app.buttons["trip-map-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 6))
        preview.tap()
        XCTAssertTrue(app.buttons["Recenter"].waitForExistence(timeout: 6))
        app.buttons["Done"].firstMatch.tap()
        XCTAssertEqual(app.otherElements["Est. energy used"].value as? String, "10.2 kWh")
        app.tabBars.buttons["Charges"].tap()
        app.buttons.matching(identifier: "charge-row").firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Charge details"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Edit cost"].exists)
        app.tabBars.buttons["Trends"].tap()
        XCTAssertTrue(app.staticTexts["All time"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.otherElements.matching(identifier: "monthly-reading").count, 12)
        let change = app.descendants(matching: .any)["trend-change"]
        XCTAssertTrue(change.exists)
        XCTAssertTrue(change.label.contains("from") || change.label.hasPrefix("Similar"))
        XCTAssertTrue((change.value as? String)?.contains("km") == true)
        app.buttons["trend-metric"].tap()
        app.buttons["Est. full range"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Estimated range at 100%'"))
            .firstMatch.waitForExistence(timeout: 4))
    }

    func testCADPricePreviewAndDemoSave() {
        launch("trips")
        app.tabBars.buttons["Charges"].tap()
        app.buttons.matching(identifier: "charge-row").element(boundBy: 1).tap()
        app.buttons["Add cost"].tap()
        let field = app.textFields["charge-cost-input"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Save"].isEnabled)
        field.tap()
        field.typeText("14.90")
        XCTAssertTrue(app.descendants(matching: .any).containing(NSPredicate(
            format: "label CONTAINS '0.5 CAD/kWh' OR value CONTAINS '0.5 CAD/kWh'"
        )).firstMatch.exists)
        app.buttons["Save"].tap()
        XCTAssertTrue(app.buttons["Edit cost"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.otherElements["Cost per kWh"].value as? String, "0.5 CAD/kWh")
        XCTAssertFalse(app.buttons["Add cost"].exists)
        app.buttons["Edit cost"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "14.90")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(
            format: "value == '0.5 CAD/kWh' OR label CONTAINS '0.5 CAD/kWh'"
        )).firstMatch.exists)
        app.buttons["Cancel"].tap()
    }

    func testOdometerAndDisplayUnits() {
        launch("trips")
        XCTAssertTrue(app.staticTexts["Odometer"].waitForExistence(timeout: 6))
        XCTAssertEqual(app.otherElements["Gap"].value as? String, "71 km")
        XCTAssertEqual(app.otherElements["Est. distance in gaps"].value as? String, "14.8 km")
        app.buttons["Settings"].tap()
        func choose(_ name: String, _ value: String) {
            app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch.tap()
            app.buttons[value].tap()
        }
        choose("Tire pressure", "bar")
        choose("Distance", "mi")
        app.navigationBars["Settings"].buttons["Done"].tap()
        XCTAssertTrue((app.otherElements["Front tires · L / R"].value as? String)?.contains("2.84 / 2.88 bar") == true)
        XCTAssertEqual(app.staticTexts["Rated range"].value as? String, "203 mi")
        app.buttons["Settings"].tap()
        choose("Tire pressure", "Automatic (psi)")
        choose("Distance", "Automatic (km)")
        app.navigationBars["Settings"].buttons["Done"].tap()
        XCTAssertTrue((app.otherElements["Front tires · L / R"].value as? String)?.contains("psi") == true)
    }

    func testLargeVehicleStatusStacksAndStaysSeparateFromCommands() throws {
        launch("open", size: "UICTContentSizeCategoryAccessibilityXXXL")
        let entry = app.buttons["vehicle-controls"]
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        if !entry.isHittable { app.swipeUp() }
        entry.tap()
        XCTAssertTrue(app.navigationBars["Controls"].waitForExistence(timeout: 5))
        let locks = app.descendants(matching: .any)["status-locks"]
        let windows = app.descendants(matching: .any)["status-windows"]
        XCTAssertEqual(locks.value as? String, "Unlocked")
        XCTAssertGreaterThan(locks.frame.minY, app.descendants(matching: .any)["status-vehicle"].frame.maxY)
        XCTAssertGreaterThan(windows.frame.minY, locks.frame.maxY)
        XCTAssertLessThanOrEqual(windows.frame.maxX, app.frame.maxX)
        try app.performAccessibilityAudit(for: [.textClipped, .sufficientElementDescription, .trait])
    }

    func testOpenAndUnreportedVehicleStatus() throws {
        for example in ["open", "unreported"] {
            launch(example, size: example == "unreported" ? "UICTContentSizeCategoryM" : nil)
            let entry = app.buttons["vehicle-controls"]
            XCTAssertTrue(entry.waitForExistence(timeout: 8))
            let open = example == "open"
            let battery = app.staticTexts["Battery"].frame
            let range = app.staticTexts["Rated range"].frame
            let time = app.buttons["reading-time"]
            XCTAssertEqual(range.midY, battery.midY, accuracy: 1)
            XCTAssertGreaterThan(range.minX, battery.maxX)
            XCTAssertEqual(time.frame.minX, battery.minX, accuracy: 1)
            XCTAssertGreaterThanOrEqual(time.frame.minY, battery.maxY - 1)
            XCTAssertGreaterThanOrEqual(time.frame.height, 44)
            XCTAssertLessThanOrEqual(time.frame.maxX, app.frame.maxX)
            XCTAssertTrue(time.label.contains(open ? "Recorded" : "Stale reading"))
            XCTAssertEqual(app.descendants(matching: .any)["status-locks"].value as? String, open ? "Unlocked" : "Unknown")
            XCTAssertEqual(app.buttons["quick-locks"].value as? String, open ? "Last known. Unlocked" : "Last known. Unknown")
            XCTAssertEqual(app.buttons["quick-windows"].value as? String, open ? "Last known. Open or vented" : "Last known. Unknown")
            entry.tap()
            XCTAssertTrue(app.navigationBars["Controls"].waitForExistence(timeout: 5))
            let status = app.descendants(matching: .any)["status-vehicle"]
            XCTAssertEqual(status.value as? String, open ? "Awake" : "Offline")
            XCTAssertLessThan(status.frame.maxY, app.buttons["fleet-lock"].frame.minY)
            XCTAssertEqual(app.descendants(matching: .any)["status-windows"].value as? String, open ? "Open" : "Unknown")
            XCTAssertEqual(app.staticTexts["Open or vented · Driver front, Passenger rear"].exists, open)
            XCTAssertFalse(app.alerts.firstMatch.exists)
            try app.performAccessibilityAudit(for: [.hitRegion, .textClipped, .sufficientElementDescription, .trait])
        }
    }

    func testOverviewControlsOpenOnlyTheSelectedGroupAndRequireReview() throws {
        launch("trips")
        for (name, action, title) in [
            ("Locks", "unlock", "Unlock doors?"),
            ("Windows", "ventWindows", "Vent windows?"),
            ("Climate", "climateOn", "Start climate?"),
            ("Charging", "chargeStop", "Stop charging?"),
            ("Trunks", "frunk", "Open frunk?")
        ] {
            let entry = app.buttons["quick-" + name.lowercased()]
            XCTAssertTrue(entry.waitForExistence(timeout: 6))
            XCTAssertEqual(entry.label, name)
            XCTAssertGreaterThanOrEqual(entry.frame.height, 44)
            XCTAssertGreaterThanOrEqual(entry.frame.width, 44)
            entry.tap()
            let bar = app.navigationBars[name]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            XCTAssertFalse(app.alerts.firstMatch.exists)
            XCTAssertFalse(app.buttons["fleet-honk"].exists)
            let panel = app.scrollViews.containing(.button, identifier: "fleet-" + action).firstMatch
            XCTAssertEqual(panel.staticTexts["status-locks"].value as? String, "Locked")
            let command = panel.buttons["fleet-" + action]
            XCTAssertTrue(command.isHittable)
            command.tap()
            XCTAssertTrue(app.alerts[title].waitForExistence(timeout: 4))
            app.alerts.buttons["Cancel"].tap()
            XCTAssertFalse(app.staticTexts["Simulated. No command sent."].exists)
            bar.buttons["Done"].tap()
            XCTAssertTrue(bar.waitForNonExistence(timeout: 4))
        }
    }

    func testOverviewRowsOpenTheSameControlsWithoutSending() {
        launch("trips")
        for (name, action) in [("Climate", "climateOn"), ("Charging", "chargeStart")] {
            let row = app.buttons["row-" + name.lowercased()]
            XCTAssertTrue(row.waitForExistence(timeout: 8))
            if !row.isHittable { app.swipeUp() }
            row.tap()
            let bar = app.navigationBars[name]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            XCTAssertFalse(app.alerts.firstMatch.exists)
            let start = app.buttons["fleet-" + action]
            if !start.isHittable { app.swipeUp() }
            start.tap()
            XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 4))
            app.alerts.buttons["Cancel"].tap()
            XCTAssertFalse(app.staticTexts["Simulated. No command sent."].exists)
            bar.buttons["Done"].tap()
            XCTAssertTrue(bar.waitForNonExistence(timeout: 4))
        }
    }

    func testClimateArtworkLeavesTheWakeButtonAndSliderTouchable() throws {
        launch("asleep")
        let climate = app.buttons["quick-climate"]
        XCTAssertTrue(climate.waitForExistence(timeout: 6))
        climate.tap()
        let bar = app.navigationBars["Climate"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        let wake = app.buttons["fleet-wake"]
        XCTAssertTrue(wake.isHittable)
        wake.tap()
        XCTAssertTrue(app.alerts["Wake vehicle?"].waitForExistence(timeout: 4))
        app.alerts.buttons["Cancel"].tap()
        let target = app.sliders["fleet-temperature-stepper"]
        if !target.isHittable { app.swipeUp() }
        target.adjust(toNormalizedSliderPosition: 0.72)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let degrees = try XCTUnwrap(target.value as? String)
        let set = app.buttons["fleet-temperature"]
        XCTAssertEqual(set.label, "Set temperature to \(degrees)")
        set.tap()
        XCTAssertTrue(app.alerts["Set temperature to \(degrees)?"].waitForExistence(timeout: 4))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertFalse(app.staticTexts["Simulated. No command sent."].exists)
        bar.buttons["Done"].tap()
    }

    func testWakeButtonIsExplicitAndKeepsTheLastKnownReading() throws {
        launch("asleep")
        let entry = app.buttons["vehicle-controls"]
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        entry.tap()
        let wake = app.buttons["fleet-wake"]
        XCTAssertTrue(wake.waitForExistence(timeout: 5))
        XCTAssertTrue(wake.isHittable)
        XCTAssertGreaterThanOrEqual(wake.frame.height, 44)
        let state = app.descendants(matching: .any)["status-vehicle"]
        XCTAssertEqual(state.value as? String, "Asleep")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription, .textClipped, .trait])
        wake.tap()
        XCTAssertTrue(app.alerts["Wake vehicle?"].waitForExistence(timeout: 3))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertFalse(app.staticTexts["Simulated. No command sent."].exists)
        wake.tap()
        app.alerts.buttons["Simulate"].tap()
        XCTAssertTrue(app.staticTexts["Simulated. No command sent."].waitForExistence(timeout: 4))
        XCTAssertEqual(state.value as? String, "Asleep")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testVehicleControlsAreExplicitAndSimulatedInDemo() throws {
        launch("trips")
        let entry = app.buttons["vehicle-controls"]
        XCTAssertTrue(entry.waitForExistence(timeout: 6))
        entry.tap()
        XCTAssertTrue(app.navigationBars["Controls"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Demo only'")).firstMatch.exists)
        XCTAssertEqual(app.descendants(matching: .any)["status-vehicle"].value as? String, "Awake")
        XCTAssertEqual(app.descendants(matching: .any)["status-locks"].value as? String, "Locked")
        XCTAssertEqual(app.descendants(matching: .any)["status-windows"].value as? String, "Closed")
        XCTAssertFalse(app.buttons["fleet-connect"].exists)
        XCTAssertFalse(app.buttons["fleet-wake"].exists)
        XCTAssertFalse(app.buttons["fleet-pair"].exists)
        XCTAssertFalse(app.buttons["fleet-connection"].exists)
        XCTAssertFalse(app.buttons["fleet-disconnect"].exists)
        XCTAssertLessThan(app.buttons["fleet-frunk"].frame.midY, app.buttons["fleet-trunk"].frame.midY)
        XCTAssertTrue(app.buttons["fleet-lock"].isHittable)
        XCTAssertTrue(app.buttons["fleet-unlock"].isHittable)
        try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription, .textClipped, .trait])
        app.buttons["fleet-unlock"].tap()
        XCTAssertTrue(app.alerts["Unlock doors?"].waitForExistence(timeout: 3))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertFalse(app.staticTexts["Simulated. No command sent."].exists)
        app.buttons["fleet-lock"].tap()
        app.alerts.buttons["Simulate"].tap()
        XCTAssertTrue(app.staticTexts["Simulated. No command sent."].waitForExistence(timeout: 4))
        app.navigationBars["Controls"].buttons.firstMatch.tap()
        entry.tap()
        XCTAssertTrue(app.staticTexts["Simulated. No command sent."].waitForExistence(timeout: 4))
        let limit = app.buttons["fleet-chargeLimit"]
        if limit.frame.maxY >= app.staticTexts["Simulated. No command sent."].frame.minY || !limit.isHittable { app.swipeUp() }
        XCTAssertTrue(limit.isHittable)
        limit.tap()
        XCTAssertTrue(app.alerts["Set charge limit to 80%?"].waitForExistence(timeout: 3))
        app.alerts.buttons["Cancel"].tap()
        app.swipeUp()
        XCTAssertEqual(app.sliders["fleet-temperature-stepper"].label, "Target temperature")
        XCTAssertEqual(app.sliders["fleet-limit-stepper"].label, "Charge limit")
        XCTAssertEqual(app.buttons["fleet-climateOn"].label, "Start climate")
        XCTAssertEqual(app.buttons["fleet-chargeStop"].label, "Stop charging")
        let slider = app.sliders["fleet-limit-stepper"]
        XCTAssertTrue(slider.waitForExistence(timeout: 3))
        slider.adjust(toNormalizedSliderPosition: 0.25)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let selected = try XCTUnwrap(slider.value as? String)
        XCTAssertNotEqual(selected, "80%")
        XCTAssertEqual(limit.label, "Set charge limit to \(selected)")
        limit.tap()
        XCTAssertTrue(app.alerts["Set charge limit to \(selected)?"].waitForExistence(timeout: 3))
        app.alerts.buttons["Cancel"].tap()
        app.buttons["fleet-help"].tap()
        XCTAssertTrue(app.navigationBars["How controls work"].waitForExistence(timeout: 4))
        app.navigationBars["How controls work"].buttons["Done"].tap()
        for name in ["trunk","frunk","ventWindows","closeWindows","flashLights","honk"] {
            XCTAssertTrue(app.buttons["fleet-" + name].exists)
        }
        try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription, .textClipped, .trait])
    }

    func testStaleOfflineAndEmptyStates() {
        launch("offline")
        XCTAssertTrue(app.staticTexts["Demo data"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "label CONTAINS 'Stale reading'")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Offline'")).firstMatch.exists)
        app.tabBars.buttons["Charges"].tap()
        XCTAssertTrue(app.staticTexts["History unavailable"].waitForExistence(timeout: 3))
        launch("empty")
        XCTAssertTrue(app.tabBars.buttons["Trips"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["reading-time"].label.contains("Checked"))
        app.tabBars.buttons["Trips"].tap()
        XCTAssertEqual(app.staticTexts["history-count"].label, "0 trips")
        XCTAssertTrue(app.staticTexts["No matches. Try a different period or filter."].waitForExistence(timeout: 3))
        app.tabBars.buttons["Charges"].tap()
        XCTAssertEqual(app.staticTexts["history-count"].label, "0 charges")
        XCTAssertTrue(app.staticTexts["No matches. Try a different period or filter."].exists)
    }
}
