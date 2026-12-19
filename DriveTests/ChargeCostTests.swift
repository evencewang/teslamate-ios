import XCTest
@testable import Drive

final class ChargeCostTests: XCTestCase {
    func testExactCents() {
        for (text, cents) in [("0", 0), ("0.00", 0), ("0,01", 1), (".29", 29), (",5", 50),
                              ("12", 1200), ("12.3", 1230), ("12,30", 1230), ("9999.99", 999999)] {
            XCTAssertEqual(chargeCents(text), cents, text)
        }
        XCTAssertTrue(cad(12.3).contains("CAD"))
    }

    func testRejectsAmbiguousOrOutOfRangeTotalsWithoutRounding() {
        for text in ["", ".", "1.", "-0.01", "+2", "10000", "9999.999", "1,000", "1,200.00",
                     "1.234,56", "1 000", "1\n", "NaN", "1e2", "$3.00", "12,3.4"] {
            XCTAssertNil(chargeCents(text), text)
        }
    }

    func testGridFirstThenBatteryAndNoRateWithoutEnergy() {
        var charge = Charge(start: .now, minutes: 30, kWh: 12, from: 20, to: 40, usedKWh: 15)
        XCTAssertEqual(charge.pricingEnergy?.label, "Grid energy")
        XCTAssertEqual(charge.pricePerKWh(total: 3), 0.2)
        XCTAssertEqual(charge.pricePerKWh(total: 0), 0)
        charge.usedKWh = 10
        XCTAssertEqual(charge.pricePerKWh(total: 3), 0.3)
        for grid in [0, nil, -1, Double.infinity] {
            charge.usedKWh = grid
            XCTAssertEqual(charge.pricingEnergy?.label, "Battery energy")
            XCTAssertEqual(charge.pricePerKWh(total: 3), 0.25)
        }
        for battery in [0.0, nil] {
            let empty = Charge(start: .now, minutes: 0, kWh: battery, from: nil, to: nil)
            XCTAssertNil(empty.pricePerKWh(total: 3))
        }
    }
}
