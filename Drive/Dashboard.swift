import SwiftUI

extension Color {
    static let detailText = Color.primary.opacity(0.68)
}

struct Dashboard: View {
    let snapshot: Snapshot
    let checkedAt: Date
    @ScaledMetric(relativeTo: .largeTitle) private var readout = 54.0

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 16) {
                ViewThatFits(in: .horizontal) {
                    HStack { state.fixedSize(); Spacer(); chargingDetails.fixedSize() }
                    VStack(alignment: .leading, spacing: 6) { state; chargingDetails }
                }

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .lastTextBaseline, spacing: 16) {
                        battery.fixedSize()
                        Spacer(minLength: 0)
                        range(alignment: .trailing).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        battery
                        range(alignment: .leading)
                    }
                }
                .monospacedDigit()

                if let battery = snapshot.battery {
                    ProgressView(value: Double(battery), total: 100)
                        .tint(Color.accentColor)
                        .accessibilityHidden(true)
                } else if snapshot.rangeKm == nil {
                    Text("No battery reading yet.").foregroundStyle(Color.detailText)
                }
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    timestamps(at: context.date)
                }
            }

            if let week = snapshot.week, !week.isEmpty {
                let km = week.compactMap(\.km)
                let energy = week.compactMap(\.kWh)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text("Last 7 days").font(.headline).accessibilityAddTraits(.isHeader)
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            weekly("Driven", snapshot.distance(km.count == week.count ? km.reduce(0,+) : nil), snapshot.unit).fixedSize()
                            Spacer(minLength: 20)
                            weekly("Energy added", energy.count == week.count ? energy.reduce(0,+) : nil, "kWh").fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            weekly("Driven", snapshot.distance(km.count == week.count ? km.reduce(0,+) : nil), snapshot.unit)
                            weekly("Energy added", energy.count == week.count ? energy.reduce(0,+) : nil, "kWh")
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private func weekly(_ label: String, _ number: Double?, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(Color.detailText)
            Text(quantity(number, unit: unit)).font(.title2.weight(.medium)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var state: some View {
        let (title, symbol) = switch snapshot.state {
        case "asleep": ("Asleep", "moon.fill")
        case "falling asleep": ("Falling asleep", "moon")
        case "online": ("Online", "car.fill")
        case "offline": ("Vehicle offline", "wifi.slash")
        case "driving": ("Driving", "road.lanes")
        case "charging": ("Charging", "bolt.fill")
        case "updating": ("Updating", "arrow.down.circle")
        default: ("Status unavailable", "questionmark.circle")
        }
        return Label {
            Text(title)
        } icon: {
            Image(systemName: symbol).foregroundStyle(Color.accentColor)
        }
        .font(.headline)
    }

    @ViewBuilder private var chargingDetails: some View {
        if snapshot.state == "charging" {
            let power = snapshot.powerKW.map { quantity($0, unit: "kW") }
            let added = snapshot.addedKWh.map { quantity($0, unit: "kWh") + " added" }
            if power != nil || added != nil {
                Text([power, added].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
            }
        }
    }

    private var battery: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Battery").font(.subheadline).foregroundStyle(Color.detailText)
            Text(snapshot.battery.map { "\($0)%" } ?? "—")
                .font(.system(size: readout, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery")
        .accessibilityValue(snapshot.battery.map { "\($0) percent" } ?? "Unavailable")
    }

    private func range(alignment: HorizontalAlignment) -> some View {
        let title = (snapshot.rangeKind ?? "Rated") + " range"
        let distance = snapshot.distance(snapshot.rangeKm)
        return VStack(alignment: alignment, spacing: 2) {
            Text(title).font(.subheadline).foregroundStyle(Color.detailText)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(distance?.formatted(.number.precision(.fractionLength(0))) ?? "—")
                    .font(.system(size: readout, weight: .medium))
                if distance != nil {
                    Text(snapshot.unit).font(.title2.weight(.medium))
                }
            }
            .lineLimit(1).minimumScaleFactor(0.6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(quantity(distance, unit: snapshot.unit, precision: 0))
    }

    private func timestamps(at now: Date) -> some View {
        func age(_ date: Date) -> String {
            if abs(now.timeIntervalSince(date)) < 60 { return "just now" }
            return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        }
        let checked = Text("Checked \(age(checkedAt))")
        return Group {
            if let time = snapshot.recordedAt {
                let stale = now.timeIntervalSince(time) > 30 * 60
                let reading = (stale ? Text("Stale reading · \(age(time))") : Text("Recorded \(age(time))"))
                    .fontWeight(stale ? .semibold : .regular)
                    .foregroundStyle(stale ? Color.primary : Color.detailText)
                ViewThatFits(in: .horizontal) {
                    HStack { reading.fixedSize(); Spacer(); checked.fixedSize() }
                    VStack(alignment: .leading, spacing: 4) { reading; checked }
                }
            } else {
                checked
            }
        }
        .font(.footnote).foregroundStyle(Color.detailText)
    }
}

extension Snapshot {
    func displaying(distance: String, temperature: String, pressure: String) -> Snapshot {
        var result = self
        if distance == "km" || distance == "mi" { result.unit = distance }
        if temperature == "C" || temperature == "F" {
            // Trips can have outside temperatures before a full vehicle sample is available.
            if result.vehicle == nil, trips != nil || charges != nil { result.vehicle = Vehicle() }
            result.vehicle?.temperatureUnit = temperature
        }
        if pressure == "bar" || pressure == "psi" { result.vehicle?.pressureUnit = pressure }
        return result
    }

    func distance(_ km: Double?) -> Double? {
        guard unit == "mi", let km else { return km }
        return Measurement(value: km, unit: UnitLength.kilometers).converted(to: .miles).value
    }

    func temperature(_ celsius: Double) -> String {
        let degrees = Measurement(value: celsius, unit: UnitTemperature.celsius)
        let reading = vehicle?.temperatureUnit == "F" ? degrees.converted(to: .fahrenheit) : degrees
        return quantity(reading.value, unit: reading.unit.symbol)
    }
}

extension Vehicle {
    func pressure(_ left: Double?, _ right: Double?) -> String? {
        guard left != nil || right != nil else { return nil }
        let psi = pressureUnit == "psi"
        func tire(_ bar: Double?) -> String {
            guard let bar else { return "—" }
            let pressure = Measurement(value: bar, unit: UnitPressure.bars)
            let value = psi ? pressure.converted(to: .poundsForcePerSquareInch).value : bar
            return value.formatted(.number.precision(.fractionLength(psi ? 1 : 2)))
        }
        return tire(left) + " / " + tire(right) + (psi ? " psi" : " bar")
    }
}

func quantity(_ value: Double?, unit: String, precision: Int = 1) -> String {
    guard let value else { return "Unavailable" }
    return value.formatted(.number.precision(.fractionLength(0...precision))) + " " + unit
}

func metricRow(_ title: String, _ reading: String) -> some View {
    let label = Text(title).foregroundStyle(Color.detailText)
    let value = Text(reading).fontWeight(.medium).monospacedDigit().foregroundStyle(.primary)
    return ViewThatFits(in: .horizontal) {
        LabeledContent { value.fixedSize() } label: { label.fixedSize() }
        VStack(alignment: .leading, spacing: 3) { label; value }
    }
    .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(reading)
}

struct VehicleDetails: View {
    let snapshot: Snapshot
    let vehicle: Vehicle

    var body: some View {
        let rows = metrics
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                Divider().padding(.bottom, 6)
                Text("Vehicle").font(.headline).accessibilityAddTraits(.isHeader)
                if let time = vehicle.sampledAt {
                    Text(time.formatted(Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().hour().minute()))
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                ForEach(rows, id: \.label) { row in
                    metricRow(row.label, row.value)
                }
            }
            .font(.subheadline)
        }
    }

    private var metrics: [(label: String, value: String)] {
        let range = snapshot.rangeKind == "Estimated" ? nil : vehicle.estimatedRangeKm
        let speedUnit = snapshot.unit == "mi" ? "mph" : "km/h"
        let finish = Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().hour().minute()
        let rows: [(String, String?)] = [
            ("Estimated range", snapshot.distance(range).map { quantity($0, unit: snapshot.unit, precision: 0) }),
            ("Speed", snapshot.distance(vehicle.speedKmH).map { quantity($0, unit: speedUnit, precision: 0) }),
            ("Charge limit", vehicle.chargeLimit.map { "\($0)%" }),
            ("Expected finish", vehicle.finishAt?.formatted(finish)),
            ("Charge cable", vehicle.pluggedIn.map { $0 ? "Connected" : "Disconnected" }),
            ("Doors", vehicle.locked.map { $0 ? "Locked" : "Unlocked" }),
            ("Cabin", vehicle.insideC.map(snapshot.temperature)),
            ("Outside", vehicle.outsideC.map(snapshot.temperature)),
            ("Odometer", snapshot.odometer == nil ? snapshot.distance(vehicle.odometerKm).map { quantity($0, unit: snapshot.unit, precision: 0) } : nil),
            ("Software", vehicle.version),
            ("Front tires · L / R", vehicle.pressure(vehicle.frontLeftBar, vehicle.frontRightBar)),
            ("Rear tires · L / R", vehicle.pressure(vehicle.rearLeftBar, vehicle.rearRightBar))
        ]
        return rows.compactMap { label, value in value.map { (label, $0) } }
    }
}

struct OdometerDetails: View {
    let snapshot: Snapshot
    let reading: Odometer

    var body: some View {
        let date = Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().year()
        VStack(alignment: .leading, spacing: 9) {
            Divider().padding(.bottom, 6)
            Text("Odometer").font(.headline).accessibilityAddTraits(.isHeader)
            Text(reading.latestAt.formatted(date.hour().minute()))
                .font(.footnote).foregroundStyle(Color.detailText)
            line("Latest reading", reading.latestKm)
            line("First logged · " + reading.firstAt.formatted(date), reading.firstKm)
            if reading.latestAt > reading.firstAt {
                line("Since logging began", reading.increase)
                line("Logged trips", reading.loggedKm)
                line("Gap", reading.gap)
                if reading.estimatedTrips > 0 {
                    line("Est. distance in gaps", reading.estimatedKm)
                    Text("Estimated from readings before and after each missing distance. Logged trips exclude these estimates.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                if reading.missingTrips > reading.estimatedTrips {
                    Text("Some trips lack enough readings for an estimate.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                if reading.gap < -0.01 {
                    Text("Logged trips exceed the odometer change. Check for overlapping records.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
            }
        }
        .font(.subheadline)
    }

    private func line(_ title: String, _ km: Double) -> some View {
        let amount = quantity(snapshot.distance(abs(km) < 0.005 ? 0 : km), unit: snapshot.unit, precision: 2)
        return metricRow(title, amount)
    }
}
