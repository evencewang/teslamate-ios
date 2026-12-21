import SwiftUI

extension Color {
    static let detailText = Color.primary.opacity(0.68)
    static let driveCanvas = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark ? UIColor(white: 0.093, alpha: 1) : UIColor(white: 0.985, alpha: 1)
    })
    static let vehicleWarning = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark ? .systemOrange : UIColor(red: 0.60, green: 0.26, blue: 0.02, alpha: 1)
    })
    static let charging = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark ? UIColor(red: 0.36, green: 0.84, blue: 0.52, alpha: 1)
                                         : UIColor(red: 0.05, green: 0.43, blue: 0.23, alpha: 1)
    })
}

struct VehiclePortrait: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        Canvas { context, size in
            let car = context.resolve(Image("DriveCar"))
            let width = size.width * 0.79
            let height = width * car.size.height / car.size.width
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)

            context.drawLayer { floor in
                floor.translateBy(x: size.width / 2, y: size.height * 0.59)
                floor.scaleBy(x: 1, y: 0.40)
                let radius = size.width * 0.50
                let light = dark ? Color(red: 0.52, green: 0.55, blue: 0.61) : Color.black
                floor.fill(Path(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)),
                           with: .radialGradient(Gradient(colors: [light.opacity(dark ? 0.42 : 0.13), light.opacity(0)]),
                                                 center: .zero, startRadius: 0, endRadius: radius))
            }

            // Align the wheel contact line with the floor. Only the reflection is inverted.
            context.translateBy(x: size.width * 0.492, y: size.height * 0.43)
            context.rotate(by: .degrees(-3.5))
            context.translateBy(x: -width / 2, y: -height / 2)
            context.drawLayer { reflection in
                reflection.opacity = dark ? 0.22 : 0.07
                reflection.clipToLayer { mask in
                    mask.fill(Path(CGRect(x: 0, y: 0, width: width, height: height * 1.6)),
                              with: .linearGradient(Gradient(colors: [.black, .clear]),
                                                    startPoint: CGPoint(x: 0, y: height * 0.64),
                                                    endPoint: CGPoint(x: 0, y: height * 1.07)))
                }
                reflection.addFilter(.blur(radius: 1.2))
                reflection.concatenate(CGAffineTransform(a: 1, b: -0.75, c: 0, d: -1, tx: 0, ty: height * 2.4))
                reflection.draw(car, in: bounds)
            }
            context.addFilter(.shadow(color: .black.opacity(dark ? 0.72 : 0.32), radius: 6, x: 0, y: 6))
            context.draw(car, in: bounds)
        }
        .aspectRatio(1.95, contentMode: .fit)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct Dashboard: View {
    let snapshot: Snapshot
    let checkedAt: Date
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var showTimestamps = false

    private var charging: Bool {
        snapshot.lastKnown.state == "charging" && snapshot.currentDrive == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TimelineView(DriveReadingSchedule(drive: snapshot.currentDrive)) { context in
                VStack(alignment: .leading, spacing: 0) {
                    readings
                    timestamps(at: context.date)
                }
            }
            .font(.subheadline.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(Color.detailText)
            .padding(.horizontal, 6)
            VehiclePortrait()
                .frame(maxWidth: heightClass == .compact ? 312 : 500)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, heightClass == .compact ? 0 : -20)
            if let drive = snapshot.currentDrive {
                CurrentDriveCard(drive: drive, snapshot: snapshot).padding(.vertical, 8)
            }
            if charging && snapshot.state == "charging" { ChargeProgress(snapshot: snapshot) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var readings: some View {
        if snapshot.battery != nil || snapshot.rangeKm != nil {
            ViewThatFits(in: .horizontal) {
                if !size.isAccessibilitySize {
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        battery
                        Text("·").accessibilityHidden(true)
                        range
                    }
                    .fixedSize()
                }
                VStack(alignment: .leading, spacing: 5) { battery; range }
            }
        } else {
            Text("No battery reading yet.")
        }
    }

    private func state(at now: Date) -> String {
        if let drive = snapshot.currentDrive, drive.reported == .active || drive.reported == .stale {
            return drive.status(at: now) == .active ? "Driving" : "Last reported driving"
        }
        let status = snapshot.lastKnown
        let title = switch status.state {
        case "asleep": "Asleep"
        case "suspended", "falling asleep": "Falling asleep"
        case "online": "Awake"
        case "offline": "Vehicle offline"
        case "driving": "Last reported driving"
        case "charging": "Charging"
        case "updating": "Updating"
        default: "Status unavailable"
        }
        let active = charging && snapshot.state == "charging"
        let power = active ? snapshot.powerKW.map { quantity($0, unit: "kW") } : nil
        let plugged = !charging && status.pluggedIn == true ? "Plugged in" : nil
        let limit = !active ? snapshot.vehicle?.chargeLimit.map { "Limit \($0)%" } : nil
        return [title, power, plugged, limit].compactMap { $0 }.joined(separator: " · ")
    }

    private var battery: some View {
        HStack(spacing: 8) {
            if let level = snapshot.battery {
                HStack(spacing: 2) {
                    GeometryReader { box in
                        RoundedRectangle(cornerRadius: 2.5)
                            .fill(Color.primary.opacity(0.18))
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(charging ? Color.charging : Color.primary.opacity(0.8))
                                    .frame(width: box.size.width * CGFloat(level) / 100)
                            }
                    }
                    .frame(width: 29, height: 14)
                    Capsule().fill(Color.secondary).frame(width: 2.5, height: 6)
                }
                .environment(\.layoutDirection, .leftToRight)
                Text("\(level)%")
            } else {
                Text("Battery —")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("Battery")
        .accessibilityValue(snapshot.battery.map { "\($0) percent" } ?? "Unavailable")
    }

    private var range: some View {
        let kind = snapshot.rangeKind ?? "Rated"
        let distance = snapshot.distance(snapshot.rangeKm)
        let value = quantity(distance, unit: snapshot.unit, precision: 0)
        return Text(distance == nil ? value : "\(value) \(kind.lowercased())")
            .accessibilityLabel("\(kind) range")
            .accessibilityValue(value)
    }

    private func timestamps(at now: Date) -> some View {
        let date = snapshot.recordedAt ?? checkedAt
        let age = abs(now.timeIntervalSince(date)) < 60
            ? "just now" : date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        let stale = snapshot.recordedAt.map { now.timeIntervalSince($0) > 30 * 60 } ?? false
        let title = stale ? "Stale · \(age)" : (snapshot.recordedAt == nil ? "Checked \(age)" : age)
        let spokenTime = stale ? "Stale reading, \(age)" : (snapshot.recordedAt == nil ? title : "Recorded \(age)")
        let reading = state(at: now)
        let status = Text(reading).foregroundStyle(charging ? Color.charging : Color.detailText)
        let time = Label {
            Text(title)
        } icon: {
            Image(systemName: stale ? "clock.badge.exclamationmark" : "clock")
                .foregroundStyle(stale ? Color.vehicleWarning : Color.detailText)
        }
        let format = Date.FormatStyle(timeZone: snapshot.timeZone)
            .month(.abbreviated).day().year().hour().minute().second().timeZone(.specificName(.short))
        return Button {
            showTimestamps = true
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 14) { status; time }.fixedSize()
                VStack(alignment: .leading, spacing: 5) { status; time }
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 5)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(reading). \(spokenTime)")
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

struct ChargeProgress: View {
    let snapshot: Snapshot
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let active = snapshot.lastKnown.state == "charging" && snapshot.state == "charging"
        let added = active ? snapshot.addedKWh.map { "+" + quantity($0, unit: "kWh") } : nil
        let limit = snapshot.vehicle?.chargeLimit.map { "Limit \($0)%" }
        if added != nil || limit != nil {
            VStack(spacing: 9) {
                if let level = snapshot.battery {
                    GeometryReader { bar in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.11))
                            Capsule().fill(active ? Color.charging : Color.primary.opacity(0.75)).frame(width: bar.size.width * CGFloat(level) / 100)
                            if let stop = snapshot.vehicle?.chargeLimit, (1...99).contains(stop) {
                                Capsule().frame(width: 2, height: 9)
                                    .offset(x: (bar.size.width - 2) * CGFloat(stop) / 100)
                            }
                        }
                        .frame(height: 4)
                    }
                    .frame(height: 4)
                    .environment(\.layoutDirection, .leftToRight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                let layout = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
                layout {
                    if let added { Text(added) }
                    if size < .xxLarge { Spacer(minLength: 4) }
                    if let limit { Text(limit) }
                }
                .font(.footnote.weight(.medium)).foregroundStyle(Color.detailText).monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 10)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([added, limit].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(.isStaticText)
        }
    }
}

struct WeekSummary: View {
    let snapshot: Snapshot
    let openTrips: () -> Void
    let openCharges: () -> Void
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        if let week = snapshot.week, !week.isEmpty {
            let layout = size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 26))
            VStack(alignment: .leading, spacing: 10) {
                Divider().padding(.bottom, 8)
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
                Image(systemName: icon).foregroundStyle(unit == "kWh" ? Color.charging : Color.accentColor)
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
                        RoundedRectangle(cornerRadius: 2)
                            .fill((unit == "kWh" ? Color.charging : Color.accentColor).opacity(value == 0 ? 0.22 : 0.85))
                            .frame(height: max(2, height))
                    } else {
                        Image(systemName: "questionmark").font(.caption2).frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(height: 32, alignment: .bottom)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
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
            ("Speed", snapshot.hasCurrentDrive == true ? nil : snapshot.distance(vehicle.speedKmH).map { quantity($0, unit: speedUnit, precision: 0) }),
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
