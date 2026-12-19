import Foundation

enum StandardDashboard {
    enum Failure: Error { case unsupportedPage, multipleVehicles }

    // shortcut: reads TeslaMate 4.5's English summary, revisit when its table markup changes.
    static func decode(_ data: Data) throws -> Snapshot {
        guard data.count <= 1_048_576, let html = String(data: data, encoding: .utf8) else {
            throw Failure.unsupportedPage
        }
        let cards = html.matches(of: /<div\b[^<>]*\sclass=["']car\s+card["'][^<>]*>/)
        guard cards.count <= 1 else { throw Failure.multipleVehicles }
        guard let card = cards.first,
              let table = html[card.range.upperBound...].firstRange(of: /<table\b[^<>]*>/),
              let end = html[table.upperBound...].firstRange(of: "</table>") else {
            throw Failure.unsupportedPage
        }

        let labels = ["Status", "State of Charge", "Range (rated)", "Range (ideal)",
                      "Range (est.)", "Charger Power", "Charged"]
        var fields: [String: String] = [:]
        for row in html[table.upperBound..<end.lowerBound].components(separatedBy: "</tr>") {
            guard let cells = row.firstMatch(of: /(?s)<td\b[^<>]*>([^<]*)<\/td>\s*<td\b[^<>]*>(.*?)<\/td>/) else { continue }
            let label = cells.1.trimmingCharacters(in: .whitespacesAndNewlines)
            guard labels.contains(label) else { continue }
            guard fields[label] == nil else { throw Failure.unsupportedPage }
            fields[label] = cells.2.replacing(/<\/?span\b[^<>]*>/, with: "")
                .replacing(/&(?:nbsp|#160|#x[aA]0);/, with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let status = fields["Status"]?.lowercased() else { throw Failure.unsupportedPage }
        let states = ["online", "offline", "asleep", "driving", "charging", "updating", "falling asleep", "unavailable"]
        let state = states.first { status == $0 || status.hasPrefix($0 + " for ") } ?? "unknown"
        var battery: Int?
        if let soc = fields["State of Charge"]?.wholeMatch(of: /([0-9]{1,3})%(?:\s*\([0-9]{1,3}%\))?/),
           let percent = Int(soc.1), percent <= 100 {
            battery = percent
        }

        func reading(_ label: String, _ units: String...) -> (value: Double, unit: String)? {
            guard let match = fields[label]?.wholeMatch(of: /([0-9]+(?:\.[0-9]+)?)\s*([a-zA-Z]+)/),
                  units.contains(String(match.2)), let value = Double(match.1),
                  value <= (match.2 == "kWh" ? 10_000 : 5_000) else { return nil }
            return (value, String(match.2))
        }

        var unit = "km"
        var rangeKm: Double?
        var kind: String?
        for (label, name) in [("Range (rated)", nil), ("Range (ideal)", "Ideal"), ("Range (est.)", "Estimated")] {
            guard let range = reading(label, "km", "mi") else { continue }
            let km = range.value * (range.unit == "mi" ? 1.609344 : 1)
            guard km <= 5_000 else { continue }
            unit = range.unit
            rangeKm = km
            kind = name
            break
        }
        guard state != "unknown" || battery != nil || rangeKm != nil else { throw Failure.unsupportedPage }
        return Snapshot(unit: unit, state: state, battery: battery, rangeKm: rangeKm, rangeKind: kind,
                        powerKW: state == "charging" ? reading("Charger Power", "kW")?.value : nil,
                        addedKWh: state == "charging" ? reading("Charged", "kWh")?.value : nil)
    }
}
