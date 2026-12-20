import SwiftUI

extension Color {
    static let detailText = Color.primary.opacity(0.68)
}

struct Dashboard: View {
    let snapshot: Snapshot
    let checkedAt: Date
    @ScaledMetric(relativeTo: .largeTitle) private var readout = 42.0
    @Environment(\.dynamicTypeSize) private var size
    @State private var showTimestamps = false

    var body: some View {
        VStack(spacing: 10) {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                ViewThatFits(in: .horizontal) {
                    HStack { state.fixedSize(); Spacer(); timestamps(at: context.date).fixedSize() }
                    VStack(alignment: .leading, spacing: 0) { state; timestamps(at: context.date) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if snapshot.battery != nil || snapshot.rangeKm != nil {
                ViewThatFits(in: .horizontal) {
                    if !size.isAccessibilitySize {
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            battery.fixedSize()
                            Spacer(minLength: 0)
                            range.fixedSize()
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) { battery; range }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .monospacedDigit()
            } else {
                Text("No battery reading yet.").foregroundStyle(Color.detailText)
            }
            chargeMeter
            chargingDetails
            Image("DriveCar")
                .resizable().scaledToFit()
                .frame(maxWidth: 440)
                .accessibilityHidden(true)
            let status = snapshot.lastKnown
            if snapshot.status != nil || status.locked != nil || status.windowsOpen != nil || snapshot.controlsCarID != nil {
                VehicleStatusStrip(status: status, compact: true)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var state: some View {
        let (title, symbol) = switch snapshot.lastKnown.state {
        case "asleep": ("Asleep", "moon.fill")
        case "suspended", "falling asleep": ("Falling asleep", "moon")
        case "online": ("Awake", "car.fill")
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
        let isCharging = snapshot.state == "charging" && snapshot.lastKnown.state == "charging"
        if isCharging || snapshot.vehicle?.chargeLimit != nil {
            let power = isCharging ? snapshot.powerKW.map { quantity($0, unit: "kW") } : nil
            let added = isCharging ? snapshot.addedKWh.map { "+" + quantity($0, unit: "kWh") } : nil
            let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
            layout {
                if power != nil || added != nil {
                    Text([power, added].compactMap { $0 }.joined(separator: "  ·  "))
                }
                if size < .xxLarge { Spacer(minLength: 0) }
                if let limit = snapshot.vehicle?.chargeLimit {
                    Text("Limit \(limit)%").foregroundStyle(Color.detailText)
                }
            }
            .font(.subheadline.weight(.medium)).monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var battery: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(snapshot.battery.map(String.init) ?? "—")
                    .font(.system(size: readout, weight: .semibold))
                if snapshot.battery != nil {
                    Text("%").font(.title2.weight(.semibold))
                }
            }
            Text("Battery").font(.subheadline).foregroundStyle(Color.detailText)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery")
        .accessibilityValue(snapshot.battery.map { "\($0) percent" } ?? "Unavailable")
    }

    @ViewBuilder private var chargeMeter: some View {
        if let level = snapshot.battery {
            GeometryReader { box in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.11))
                    Capsule().fill(Color.accentColor)
                        .frame(width: box.size.width * CGFloat(level) / 100)
                    if let limit = snapshot.vehicle?.chargeLimit, (1...99).contains(limit) {
                        Capsule().fill(.primary).frame(width: 2, height: 12)
                            .offset(x: (box.size.width - 2) * CGFloat(limit) / 100)
                    }
                }
                .frame(height: 7)
            }
            .frame(height: 7)
            .padding(.vertical, 3)
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityHidden(true)
        }
    }

    private var range: some View {
        let title = (snapshot.rangeKind ?? "Rated") + " range"
        let distance = snapshot.distance(snapshot.rangeKm)
        return VStack(alignment: size.isAccessibilitySize ? .leading : .trailing, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(distance?.formatted(.number.precision(.fractionLength(0))) ?? "—")
                    .font(.system(size: readout, weight: .semibold))
                if distance != nil {
                    Text(snapshot.unit).font(.title2.weight(.semibold))
                }
            }
            .lineLimit(1).minimumScaleFactor(0.55)
            Text(title).font(.subheadline).foregroundStyle(Color.detailText)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(quantity(distance, unit: snapshot.unit, precision: 0))
    }

    private func timestamps(at now: Date) -> some View {
        let date = snapshot.recordedAt ?? checkedAt
        let age = abs(now.timeIntervalSince(date)) < 60
            ? "just now" : date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        let stale = snapshot.recordedAt.map { now.timeIntervalSince($0) > 30 * 60 } ?? false
        let title = stale ? "Stale reading · \(age)" : (snapshot.recordedAt == nil ? "Checked \(age)" : age)
        let format = Date.FormatStyle(timeZone: snapshot.timeZone)
            .month(.abbreviated).day().year().hour().minute().second().timeZone(.specificName(.short))
        return Button {
            showTimestamps = true
        } label: {
            Label(title, systemImage: stale ? "clock.badge.exclamationmark" : "clock")
                .font(.footnote.weight(stale ? .semibold : .regular))
                .foregroundStyle(stale ? Color.primary : Color.detailText)
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(snapshot.recordedAt != nil && !stale ? "Recorded \(age)" : title)
        .accessibilityHint("Shows recording and refresh times.")
        .accessibilityIdentifier("reading-time")
        .popover(isPresented: $showTimestamps) {
            let times = VStack(alignment: .leading, spacing: 14) {
                if let recorded = snapshot.recordedAt { timestamp("Recorded", recorded.formatted(format)) }
                timestamp("Checked", checkedAt.formatted(format))
            }
            .padding()
            if size.isAccessibilitySize {
                ScrollView { times }
                    .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
            } else {
                times.fixedSize(horizontal: false, vertical: true)
                    .presentationCompactAdaptation(.popover)
            }
        }
    }

    private func timestamp(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.caption).foregroundStyle(Color.detailText)
            Text(value).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name).accessibilityValue(value)
    }
}

struct WeekSummary: View {
    let snapshot: Snapshot
    let openTrips: () -> Void
    let openCharges: () -> Void
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        if let week = snapshot.week, !week.isEmpty {
            let layout = size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
            VStack(alignment: .leading, spacing: 10) {
                Text("Last 7 days").font(.headline).accessibilityAddTraits(.isHeader)
                layout {
                    Button(action: openTrips) {
                        summary("Driven", "road.lanes", week.map { snapshot.distance($0.km) }, snapshot.unit)
                    }
                    .accessibilityIdentifier("week-trips")
                    Button(action: openCharges) {
                        summary("Energy added", "bolt.fill", week.map(\.kWh), "kWh")
                    }
                    .accessibilityIdentifier("week-charges")
                }
            }
            .buttonStyle(.plain)
            .padding(.vertical, 8)
        }
    }

    private func summary(_ label: String, _ icon: String, _ days: [Double?], _ unit: String) -> some View {
        let values = days.compactMap { $0 }
        let total = values.count == days.count ? values.reduce(0, +) : nil
        let peak = values.max() ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(Color.accentColor)
                Text(label)
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward").font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium)).foregroundStyle(Color.detailText)
            Text(total == nil ? "—" : quantity(total, unit: unit))
                .font(.title3.weight(.semibold)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(days.indices, id: \.self) { index in
                    if let value = days[index] {
                        let height = peak > 0 ? 32 * value / peak : 0
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.accentColor.opacity(value == 0 ? 0.22 : 0.85))
                            .frame(height: max(2, height))
                    } else {
                        Image(systemName: "questionmark").font(.caption2).frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(height: 32, alignment: .bottom)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 16))
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(quantity(total, unit: unit))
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
    fileprivate var tireUnit: String { pressureUnit == "psi" ? "psi" : "bar" }

    fileprivate func tire(_ bar: Double?) -> String {
        guard let bar else { return "—" }
        let psi = pressureUnit == "psi"
        let pressure = Measurement(value: bar, unit: UnitPressure.bars)
        let value = psi ? pressure.converted(to: .poundsForcePerSquareInch).value : bar
        return value.formatted(.number.precision(.fractionLength(psi ? 1 : 2)))
    }

    func pressure(_ left: Double?, _ right: Double?) -> String? {
        guard left != nil || right != nil else { return nil }
        return tire(left) + " / " + tire(right) + " " + tireUnit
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
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let rows = metrics
        let hasTemperature = vehicle.insideC != nil || vehicle.outsideC != nil
        let front = vehicle.pressure(vehicle.frontLeftBar, vehicle.frontRightBar)
        let rear = vehicle.pressure(vehicle.rearLeftBar, vehicle.rearRightBar)
        if hasTemperature || front != nil || rear != nil || !rows.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack { heading.fixedSize(); Spacer(); sampleTime.fixedSize() }
                    VStack(alignment: .leading) { heading; sampleTime }
                }
                if hasTemperature {
                    let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout())
                    layout {
                        temperature(vehicle.insideC, "Cabin", "car.side")
                        temperature(vehicle.outsideC, "Outside", "thermometer.medium")
                    }
                }
                if front != nil || rear != nil {
                    if size.isAccessibilitySize {
                        if let front { metricRow("Front tires · L / R", front) }
                        if let rear { metricRow("Rear tires · L / R", rear) }
                    } else {
                        tires
                    }
                }
                if !rows.isEmpty {
                    DisclosureGroup {
                        VStack(spacing: 12) {
                            ForEach(rows, id: \.label) { row in metricRow(row.label, row.value) }
                        }
                        .font(.subheadline).padding(.vertical, 10)
                    } label: {
                        Label("Vehicle details", systemImage: "info.circle").frame(minHeight: 44)
                    }
                }
            }
        }
    }

    private var heading: some View {
        Text("Vehicle").font(.headline).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var sampleTime: some View {
        if let time = vehicle.sampledAt {
            Text(time.formatted(Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().hour().minute()))
                .font(.footnote).foregroundStyle(Color.detailText)
        }
    }

    @ViewBuilder private func temperature(_ degrees: Double?, _ title: String, _ icon: String) -> some View {
        if let degrees {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.title3).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.caption).foregroundStyle(Color.detailText)
                    Text(snapshot.temperature(degrees)).font(.headline).monospacedDigit()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore).accessibilityLabel(title)
            .accessibilityValue(snapshot.temperature(degrees))
        }
    }

    private var tires: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Tire pressure", systemImage: "tirepressure")
                Spacer()
                Text(vehicle.tireUnit)
            }
            .font(.subheadline.weight(.medium)).foregroundStyle(Color.detailText)
            ZStack {
                Image("DriveTop")
                    .resizable().scaledToFit().frame(height: 178).accessibilityHidden(true)
                VStack(spacing: 0) {
                    axle("Front tires · L / R", vehicle.frontLeftBar, vehicle.frontRightBar)
                    axle("Rear tires · L / R", vehicle.rearLeftBar, vehicle.rearRightBar)
                }
                .frame(height: 178)
                .environment(\.layoutDirection, .leftToRight)
            }
        }
        .padding(16)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
    }

    private func axle(_ label: String, _ left: Double?, _ right: Double?) -> some View {
        HStack(spacing: 94) {
            HStack(spacing: 8) { Text(vehicle.tire(left)); Rectangle().fill(.quaternary).frame(height: 1) }
            HStack(spacing: 8) { Rectangle().fill(.quaternary).frame(height: 1); Text(vehicle.tire(right)) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .font(.headline).monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(vehicle.pressure(left, right) ?? "Unavailable")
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
            ("Odometer", snapshot.odometer == nil ? snapshot.distance(vehicle.odometerKm).map { quantity($0, unit: snapshot.unit, precision: 0) } : nil),
            ("Software", vehicle.version)
        ]
        return rows.compactMap { label, value in value.map { (label, $0) } }
    }
}

struct OdometerDetails: View {
    let snapshot: Snapshot
    let reading: Odometer
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let date = Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().year()
        let comparing = reading.latestAt > reading.firstAt
        let stacked = size >= .xxLarge
        let columns = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        VStack(alignment: .leading, spacing: 14) {
            Divider()
            Text("Odometer").font(.headline).accessibilityAddTraits(.isHeader)
            columns {
                if comparing {
                    milestone("First logged", reading.firstKm, reading.firstAt.formatted(date), .leading)
                }
                milestone("Latest reading", reading.latestKm, reading.latestAt.formatted(date.hour().minute()),
                          !comparing || stacked ? .leading : .trailing)
            }
            if comparing {
                if reading.increase > 0 && reading.gap >= 0 {
                    ProgressView(value: reading.loggedKm, total: reading.increase)
                        .tint(Color.accentColor).accessibilityHidden(true)
                }
                metricRow("Since logging began", amount(reading.increase))
                metricRow("Logged trips", amount(reading.loggedKm))
                metricRow("Gap", amount(reading.gap))
                if reading.estimatedTrips > 0 {
                    Label("\(amount(reading.estimatedKm)) estimated between readings", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .foregroundStyle(Color.detailText)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Est. distance in gaps").accessibilityValue(amount(reading.estimatedKm))
                }
                if reading.missingTrips > reading.estimatedTrips {
                    Text("Some trips lack enough readings for an estimate.").foregroundStyle(Color.detailText)
                }
                if reading.gap < -0.01 {
                    Text("Logged trips exceed the odometer change. Check for overlapping records.")
                        .foregroundStyle(Color.detailText)
                }
            }
        }
        .font(.subheadline)
    }

    private func milestone(_ label: String, _ km: Double, _ date: String, _ edge: HorizontalAlignment) -> some View {
        VStack(alignment: edge, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(Color.detailText)
            Text(amount(km)).font(.headline).monospacedDigit()
            Text(date).font(.caption).foregroundStyle(Color.detailText)
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: edge, vertical: .top))
    }

    private func amount(_ km: Double) -> String {
        quantity(snapshot.distance(abs(km) < 0.005 ? 0 : km), unit: snapshot.unit, precision: 2)
    }
}
