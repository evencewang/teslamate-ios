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

        let labels = ["Status", "State of Charge", "Range (rated)", "Range (ideal)", "Range (est.)",
                      "Charger Power", "Charged", "Charge Limit", "Expected Finish Time", "Mileage",
                      "Speed", "Version", "Inside Temperature", "Outside Temperature"]
        var fields: [String: String] = [:]
        for row in html[table.upperBound..<end.lowerBound].components(separatedBy: "</tr>") {
            guard let cells = row.firstMatch(of: /(?s)<td\b[^<>]*>([^<]*)<\/td>\s*<td\b[^<>]*>(.*?)<\/td>/) else { continue }
            let label = cells.1.trimmingCharacters(in: .whitespacesAndNewlines)
            guard labels.contains(label) else { continue }
            guard fields[label] == nil else { throw Failure.unsupportedPage }
            if label == "Expected Finish Time" {
                let date = cells.2.firstMatch(of: /<span\b[^<>]*\sdata-date=["'](20[0-9T:Z.+-]{17,33})["']/)
                fields[label] = date.map { String($0.1) } ?? ""
                continue
            }
            fields[label] = cells.2.replacing(/<\/?(?:span|a)\b[^<>]*>/, with: "")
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

        func reading(_ label: String, _ units: String..., limit: Double = 5_000) -> (value: Double, unit: String)? {
            guard let match = fields[label]?.wholeMatch(of: /([0-9]+(?:\.[0-9]+)?)\s*([a-zA-Z\/]+)/),
                  units.contains(String(match.2)), let value = Double(match.1), value <= limit else { return nil }
            return (value, String(match.2))
        }

        func distance(_ label: String, limit: Double = 5_000) -> (km: Double, unit: String)? {
            guard let value = reading(label, "km", "mi", limit: limit) else { return nil }
            let km = value.value * (value.unit == "mi" ? 1.609344 : 1)
            return km <= limit ? (km, value.unit) : nil
        }

        func temperature(_ label: String) -> (celsius: Double, unit: String)? {
            guard let match = fields[label]?.wholeMatch(of: /(-?[0-9]+(?:\.[0-9]+)?)\s*(?:°|&deg;|&#176;)([CF])/),
                  let degrees = Double(match.1) else { return nil }
            let celsius = match.2 == "F" ? (degrees - 32) * 5 / 9 : degrees
            return (-100...100).contains(celsius) ? (celsius, String(match.2)) : nil
        }

        let rated = distance("Range (rated)")
        let ideal = distance("Range (ideal)")
        let estimated = distance("Range (est.)")
        let range = rated ?? ideal ?? estimated
        let kind = rated != nil || range == nil ? nil : (ideal != nil ? "Ideal" : "Estimated")
        let mileage = distance("Mileage", limit: 10_000_000)
        let speed = state == "driving" ? reading("Speed", "km/h", "mph", limit: 500) : nil
        let unit = range?.unit ?? mileage?.unit ?? (speed?.unit == "mph" ? "mi" : "km")
        let inside = temperature("Inside Temperature")
        let outside = temperature("Outside Temperature")
        var vehicle = Vehicle(odometerKm: mileage?.km, estimatedRangeKm: kind == "Estimated" ? nil : estimated?.km,
                              insideC: inside?.celsius, outsideC: outside?.celsius,
                              temperatureUnit: inside?.unit ?? outside?.unit)
        if let speed {
            let kmh = speed.value * (speed.unit == "mph" ? 1.609344 : 1)
            if kmh <= 500 { vehicle.speedKmH = kmh }
        }
        if let limit = fields["Charge Limit"]?.wholeMatch(of: /([0-9]{1,3})%/),
           let percent = Int(limit.1), percent <= 100 { vehicle.chargeLimit = percent }
        if let version = fields["Version"]?.prefixMatch(of: /(20[0-9]{2}(?:\.[0-9]{1,4}){1,4})(?:$|[\s+-])/) {
            vehicle.version = String(version.1)
        }
        if state == "charging", let finish = fields["Expected Finish Time"], !finish.isEmpty {
            vehicle.finishAt = try? Date.ISO8601FormatStyle(includingFractionalSeconds: finish.contains(".")).parse(finish)
        }
        let header = html[card.range.upperBound..<table.lowerBound]
        let icons = header.matches(of: /<span\b[^<>]*\sclass=["']mdi\s+(mdi-lock|mdi-lock-open-variant|mdi-window-open|mdi-power-plug)["']/)
            .map { $0.1 }
        let locked = icons.contains("mdi-lock")
        if locked != icons.contains("mdi-lock-open-variant") { vehicle.locked = locked }
        // The dashboard omits the icon for both closed and unreported windows.
        if icons.contains("mdi-window-open") { vehicle.windowsOpen = true }
        if icons.contains("mdi-power-plug") { vehicle.pluggedIn = true }

        guard state != "unknown" || battery != nil || range != nil || vehicle != Vehicle() else {
            throw Failure.unsupportedPage
        }
        return Snapshot(unit: unit, state: state, battery: battery, rangeKm: range?.km, rangeKind: kind,
                        powerKW: state == "charging" ? reading("Charger Power", "kW")?.value : nil,
                        addedKWh: state == "charging" ? reading("Charged", "kWh", limit: 10_000)?.value : nil,
                        vehicle: vehicle == Vehicle() ? nil : vehicle)
    }
}
