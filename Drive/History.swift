import Charts
import SwiftUI

struct History: View {
    let snapshot: Snapshot
    let charging: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            if let days = snapshot.week, !days.isEmpty {
                WeekChart(days: days, zone: snapshot.timeZone, unit: charging ? "kWh" : snapshot.unit) {
                    charging ? $0.kWh : snapshot.distance($0.km)
                }
                .id(charging)
            }

            LazyVStack(alignment: .leading, spacing: 0) {
                Text(charging ? "Recent charges" : "Recent trips")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 6)
                if charging {
                    let charges = snapshot.charges ?? []
                    if charges.isEmpty { empty }
                    ForEach(charges, id: \.key) { charge in
                        if charge.key != charges.first?.key { Divider().padding(.leading, 54) }
                        NavigationLink {
                            HistoryDetail(snapshot: snapshot, entry: .charge(charge))
                        } label: {
                            row(start: charge.start, minutes: charge.minutes,
                                amount: charge.kWh.map { quantity($0, unit: "kWh") },
                                from: charge.from, to: charge.to, cost: charge.cost)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("charge-row")
                    }
                } else {
                    let trips = snapshot.trips ?? []
                    if trips.isEmpty { empty }
                    ForEach(trips, id: \.key) { trip in
                        if trip.key != trips.first?.key { Divider().padding(.leading, 54) }
                        NavigationLink {
                            HistoryDetail(snapshot: snapshot, entry: .trip(trip))
                        } label: {
                            row(start: trip.start, minutes: trip.minutes,
                                amount: snapshot.tripDistance(trip))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("trip-row")
                    }
                }
            }
        }
        .padding(.vertical, 12)
    }

    private var empty: some View {
        Text(charging ? "No completed charges yet." : "No completed trips yet.")
            .foregroundStyle(Color.detailText).padding(.vertical, 12)
    }

    private func row(start: Date, minutes: Int, amount: String?, from: Int? = nil, to: Int? = nil,
                     cost: Double? = nil) -> some View {
        let local = Date.FormatStyle(timeZone: snapshot.timeZone)
        var calendar = Calendar.current
        calendar.timeZone = snapshot.timeZone
        let sameYear = calendar.isDate(start, equalTo: .now, toGranularity: .year)
        let date = local.month(.abbreviated).day()
        let day = start.formatted(sameYear ? date.weekday(.abbreviated) : date.year())
        let dateTime = "\(day) · \(start.formatted(local.hour().minute()))"
        let when = Text(dateTime)
            .foregroundStyle(Color.detailText).font(.footnote)
        let value = Text(amount ?? "Unavailable").font(.headline)
        let priceText = cost.map { snapshot.editCosts == true ? cad($0) : $0.formatted(.number.precision(.fractionLength(2...4))) }
        let price = Group {
            if let priceText {
                Label(priceText, systemImage: "tag").font(.footnote.weight(.medium)).foregroundStyle(Color.detailText)
            }
        }
        let time = Text(duration(minutes)).font(.subheadline.weight(.medium))
        let levels = Group {
            if let from, let to {
                Text("\(from)% → \(to)%").font(.footnote).foregroundStyle(Color.detailText)
            }
        }
        var details = [amount ?? "Unavailable", duration(minutes)]
        if let from, let to { details.append("\(from) to \(to) percent") }
        if let priceText { details.append("Cost \(priceText)") }
        return HStack(spacing: 12) {
            if charging {
                ChargeRing(from: from, to: to).frame(width: 42, height: 42)
            } else {
                let hour = calendar.component(.hour, from: start)
                let minute = calendar.component(.minute, from: start)
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.09))
                    Circle().strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1.5)
                    Capsule().frame(width: 2.5, height: 12).offset(y: -5)
                        .rotationEffect(.degrees(Double(hour % 12) * 30 + Double(minute) / 2))
                    Capsule().frame(width: 2, height: 17).offset(y: -7.5)
                        .rotationEffect(.degrees(Double(minute) * 6))
                    Circle().frame(width: 4)
                }
                .foregroundStyle(Color.accentColor)
                .frame(width: 42, height: 42).accessibilityHidden(true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) { value; price.fixedSize() }
                        when
                    }.fixedSize()
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 4) { time; levels }.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) { value; when; time; levels; price }
            }
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold)).foregroundStyle(Color.detailText).accessibilityHidden(true)
        }
        .padding(.vertical, 14)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(dateTime)
        .accessibilityValue(details.joined(separator: ", "))
    }
}

private struct ChargeRing: View {
    let from: Int?
    let to: Int?

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.09), lineWidth: 4)
            if let to {
                let end = CGFloat(to) / 100
                Circle().trim(from: 0, to: end)
                    .stroke(Color.accentColor.opacity(0.35), lineWidth: 4)
                let start = CGFloat(from ?? to) / 100
                Circle().trim(from: min(start, end), to: end)
                    .stroke(Color.accentColor, lineWidth: 4)
            }
        }
        .padding(2)
        .rotationEffect(.degrees(-90))
        .overlay {
            Image(systemName: "bolt.fill").resizable().scaledToFit().padding(12).foregroundStyle(Color.accentColor)
        }
        .accessibilityHidden(true)
    }
}

extension Snapshot {
    func tripDistance(_ trip: Trip) -> String? {
        if let measured = distance(trip.km) { return quantity(measured, unit: unit) }
        return distance(trip.estimatedKm).map { "Est. " + quantity($0, unit: unit) }
    }
}

private func duration(_ minutes: Int) -> String {
    minutes == 0 ? "<1 min" : Duration.seconds(60 * minutes)
        .formatted(.units(allowed: [.hours, .minutes], width: .narrow))
}

struct HistoryDetail: View {
    enum Entry { case trip(Trip), charge(Charge) }
    let snapshot: Snapshot
    let entry: Entry
    @Environment(DriveStore.self) private var store
    @Environment(\.dynamicTypeSize) private var size
    private typealias Metric = (label: String, value: String, symbol: String)

    var body: some View {
        switch entry {
        case .trip(let trip):
            details(start: trip.start, minutes: trip.minutes, metrics: tripMetrics(trip), trip: trip)
        case .charge(let original):
            let current = store.reading?.charges?.first { $0.key == original.key }
            let charge = current ?? original
            let editable = current?.id != nil && store.reading?.editCosts == true
            details(start: charge.start, minutes: charge.minutes, metrics: chargeMetrics(charge, editable: editable),
                    charge: charge, editable: editable)
        }
    }

    private func details(start: Date, minutes: Int, metrics: [Metric], trip: Trip? = nil,
                         charge: Charge? = nil, editable: Bool = false) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(start.formatted(Date.FormatStyle(timeZone: snapshot.timeZone)
                    .month(.abbreviated).day().year().hour().minute()))
                    .font(.subheadline.weight(.medium)).foregroundStyle(Color.detailText)
                if let trip {
                    TripMapView(trip: trip).id(trip.key)
                    highlights(snapshot.tripDistance(trip), label: trip.estimatedKm == nil ? "Distance" : "Est. distance",
                               minutes: minutes)
                } else if let charge {
                    battery(charge)
                    highlights(charge.kWh.map { quantity($0, unit: "kWh", precision: 2) }, label: "Energy added",
                               minutes: minutes)
                    if editable { ChargeCost(charge: charge) }
                }
                if !metrics.isEmpty {
                    Divider()
                    let count = size >= .xxLarge ? 1 : 2
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: count),
                              alignment: .leading, spacing: 22) {
                        ForEach(metrics, id: \.label) { metric in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 5) {
                                    Image(systemName: metric.symbol).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                                    Text(metric.label).foregroundStyle(Color.detailText)
                                }
                                .font(.footnote)
                                Text(metric.value).font(.headline).monospacedDigit()
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(metric.label)
                            .accessibilityValue(metric.value)
                        }
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle(trip == nil ? "Charge details" : "Trip details")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func highlights(_ amount: String?, label: String, minutes: Int) -> some View {
        let value = amount.map {
            Text($0).font(.title.weight(.semibold)).accessibilityLabel(label).accessibilityValue($0)
        }
        let time = Label(duration(minutes), systemImage: "clock")
            .font(.title3.weight(.medium)).foregroundStyle(Color.detailText)
            .accessibilityLabel("Duration").accessibilityValue(duration(minutes))
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                if let value { value.fixedSize(); Spacer(minLength: 12) }
                time.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) { value; time }
        }
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func battery(_ charge: Charge) -> some View {
        if let from = charge.from, let to = charge.to {
            let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) :
                AnyLayout(HStackLayout(spacing: 18))
            layout {
                ChargeRing(from: from, to: to)
                    .frame(width: 72, height: 72)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text("\(from)%").foregroundStyle(Color.detailText)
                        Image(systemName: "arrow.right").font(.title3).foregroundStyle(Color.detailText)
                        Text("\(to)%")
                    }.fixedSize()
                    VStack(alignment: .leading) {
                        Text("\(from)%").foregroundStyle(Color.detailText)
                        Image(systemName: "arrow.down").font(.title3).foregroundStyle(Color.detailText)
                        Text("\(to)%")
                    }
                }
                .font(.largeTitle.weight(.semibold)).monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Battery")
            .accessibilityValue("\(from) to \(to) percent")
        } else if let from = charge.from { metricRow("Starting battery", "\(from)%") }
        else if let to = charge.to { metricRow("Ending battery", "\(to)%") }
    }

    private func tripMetrics(_ trip: Trip) -> [Metric] {
        let distance = snapshot.distance(trip.km)
        let speedUnit = snapshot.unit == "mi" ? "mph" : "km/h"
        var rows: [Metric] = []
        if let speed = snapshot.distance(trip.averageKmH) {
            rows.append(("Average speed", quantity(speed, unit: speedUnit), "speedometer"))
        }
        if let speed = snapshot.distance(trip.maxSpeedKmH) {
            rows.append(("Top speed", quantity(speed, unit: speedUnit, precision: 0), "gauge.with.dots.needle.100percent"))
        }
        if let energy = trip.energyKWh {
            rows.append(("Est. energy used", quantity(energy, unit: "kWh", precision: 2), "bolt.fill"))
            if let distance, distance > 0 {
                rows.append(("Est. consumption", quantity(energy * 1000 / distance, unit: "Wh/\(snapshot.unit)", precision: 0), "leaf"))
            }
        }
        if let up = trip.ascentM { rows.append(("Ascent", elevation(up), "arrow.up.right")) }
        if let down = trip.descentM { rows.append(("Descent", elevation(down), "arrow.down.right")) }
        if let outside = trip.outsideC { rows.append(("Outside", snapshot.temperature(outside), "thermometer.medium")) }
        return rows
    }

    private func chargeMetrics(_ charge: Charge, editable: Bool) -> [Metric] {
        var rows: [Metric] = []
        if let power = charge.averageKW {
            rows.append(("Avg. battery power", quantity(power, unit: "kW"), "bolt.fill"))
        }
        if let used = charge.usedKWh {
            rows.append(("Est. grid energy", quantity(used, unit: "kWh", precision: 2), "powerplug"))
            if let added = charge.kWh, used > 0, (0...used).contains(added) {
                rows.append(("Est. efficiency", (added / used).formatted(.percent.precision(.fractionLength(0...1))), "leaf"))
            }
        }
        if !editable, let cost = charge.cost { rows.append(("Cost", cost.formatted(.number.precision(.fractionLength(2...4))), "tag")) }
        if let outside = charge.outsideC { rows.append(("Outside", snapshot.temperature(outside), "thermometer.medium")) }
        return rows
    }

    private func elevation(_ meters: Int) -> String {
        let height = Measurement(value: Double(meters), unit: UnitLength.meters)
        let result = snapshot.unit == "mi" ? height.converted(to: .feet) : height
        return quantity(result.value, unit: result.unit.symbol, precision: 0)
    }

}

extension View {
    // Native menu pickers can clip a wrapped date at accessibility text sizes.
    @ViewBuilder func chartPicker(_ title: String, large: Bool) -> some View {
        if large {
            Menu {
                self.pickerStyle(.inline)
            } label: {
                HStack {
                    Text(title)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44).contentShape(.rect)
            }
        } else {
            self.pickerStyle(.menu).frame(minHeight: 44)
        }
    }

    @ViewBuilder func roomForLabels(large: Bool, start: String) -> some View {
        if large {
            self.chartScrollableAxes(.horizontal)
                .chartXVisibleDomain(length: 4)
                .chartScrollPosition(initialX: start)
        } else {
            self
        }
    }
}

private struct WeekChart: View {
    let days: [Day]
    let zone: TimeZone
    let unit: String
    let amount: (Day) -> Double?
    @State private var selection: Date?
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let selected = days.first { $0.day == selection }
        let values = days.compactMap(amount)
        let total = values.count == days.count ? values.reduce(0, +) : nil
        let reading = Text(quantity(selected.map(amount) ?? total, unit: unit))
            .font(.largeTitle.weight(.semibold)).monospacedDigit()
        let picker = Picker("Period", selection: Binding(
            get: { selected?.day }, set: { selection = $0 }
        )) {
            Text("Last 7 days").tag(Date?.none)
            ForEach(days.reversed(), id: \.day) { day in
                Text(label(day)).tag(Optional(day.day))
            }
        }
        let period = picker.chartPicker(selected.map(label) ?? "Last 7 days", large: size.isAccessibilitySize)
            .font(.subheadline.weight(.medium))
            .accessibilityIdentifier("history-period")
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    reading.fixedSize()
                    Spacer(minLength: 8)
                    period.fixedSize()
                }
                VStack(alignment: .leading, spacing: 0) { reading; period }
            }

            if values.contains(where: { $0 > 0 }) {
                Chart(days, id: \.day) { day in
                    let name = label(day)
                    let value = amount(day)
                    BarMark(x: .value("Day", name), y: .value(unit, value ?? 0), width: .ratio(0.56))
                        .cornerRadius(6)
                        .foregroundStyle(Color.accentColor.opacity(selected == nil || selection == day.day ? 1 : 0.35))
                        .annotation(position: .top) {
                            if value == nil { Text("—").font(.caption).accessibilityHidden(true) }
                        }
                        .accessibilityLabel(name)
                        .accessibilityIdentifier("daily-reading")
                        .accessibilityValue(quantity(value, unit: unit))
                }
                .chartXAxis {
                    AxisMarks(values: days.map(label)) { mark in
                        if let name = mark.as(String.self), let day = days.first(where: { label($0) == name }) {
                            AxisValueLabel {
                                Text(day.day.formatted(Date.FormatStyle(timeZone: zone)
                                    .weekday(size >= .xLarge ? .narrow : .abbreviated))).foregroundStyle(Color.detailText)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) {
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))
                        AxisValueLabel().foregroundStyle(Color.detailText)
                    }
                }
                .chartGesture { proxy in
                    SpatialTapGesture().onEnded { tap in
                        let key = proxy.value(atX: tap.location.x, as: String.self)
                        let tapped = days.first { label($0) == key }?.day
                        selection = selection == tapped ? nil : tapped
                    }
                }
                .roomForLabels(large: size.isAccessibilitySize, start: label(days[max(0, days.count - 4)]))
                .frame(height: size.isAccessibilitySize ? 268 : 152)
            }
            if values.count != days.count {
                Text("Some days have missing readings.")
                    .font(.footnote).foregroundStyle(Color.detailText)
            }
        }
    }

    private func label(_ day: Day) -> String {
        day.day.formatted(Date.FormatStyle(timeZone: zone).weekday(.wide).month(.abbreviated).day())
    }
}
