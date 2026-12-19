import Charts
import SwiftUI

struct History: View {
    let snapshot: Snapshot
    @State private var charging = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            let picker = Picker("Activity", selection: $charging) {
                Text("Trips").tag(false)
                Text("Charges").tag(true)
            }
            if typeSize.isAccessibilitySize { picker.pickerStyle(.menu) }
            else { picker.pickerStyle(.segmented) }

            if let days = snapshot.week, !days.isEmpty {
                WeekChart(days: days, zone: snapshot.timeZone, unit: charging ? "kWh" : snapshot.unit) {
                    charging ? $0.kWh : snapshot.distance($0.km)
                }
                .id(charging)
            }

            VStack(alignment: .leading, spacing: 0) {
                Text(charging ? "Recent charges" : "Recent trips")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 6)
                if charging {
                    let charges = snapshot.charges ?? []
                    if charges.isEmpty { empty }
                    ForEach(charges.indices, id: \.self) { i in
                        let charge = charges[i]
                        if i > 0 { Divider() }
                        row(start: charge.start, minutes: charge.minutes, amount: quantity(charge.kWh, unit: "kWh"),
                            from: charge.from, to: charge.to)
                    }
                } else {
                    let trips = snapshot.trips ?? []
                    if trips.isEmpty { empty }
                    ForEach(trips.indices, id: \.self) { i in
                        let trip = trips[i]
                        if i > 0 { Divider() }
                        row(start: trip.start, minutes: trip.minutes,
                            amount: quantity(snapshot.distance(trip.km), unit: snapshot.unit))
                    }
                }
            }
        }
    }

    private var empty: some View {
        Text(charging ? "No completed charges yet." : "No completed trips yet.")
            .foregroundStyle(Color.detailText).padding(.vertical, 12)
    }

    private func row(start: Date, minutes: Int, amount: String, from: Int? = nil, to: Int? = nil) -> some View {
        let duration = minutes == 0 ? "<1 min" : Duration.seconds(60 * minutes)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        let when = VStack(alignment: .leading, spacing: 4) {
            Text(start.formatted(Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().year()))
            Text("\(start.formatted(Date.FormatStyle(timeZone: snapshot.timeZone).hour().minute())) · \(duration)")
                .foregroundStyle(Color.detailText).font(.subheadline)
        }
        let value = Text(amount).fontWeight(.medium).monospacedDigit()
        let levels = Group {
            if let from, let to {
                Text("\(from)% → \(to)%").font(.subheadline).foregroundStyle(Color.detailText)
                    .accessibilityHidden(true)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                when.fixedSize()
                Spacer()
                VStack(alignment: .trailing, spacing: 4) { value; levels }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) { when; value; levels }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityValue(from.flatMap { a in to.map { b in "\(a) to \(b) percent" } } ?? "")
    }
}

private struct WeekChart: View {
    let days: [Day]
    let zone: TimeZone
    let unit: String
    let amount: (Day) -> Double?
    @State private var selection: String?
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let selected = selection.flatMap { key in days.first { label($0) == key } }
        let values = days.compactMap(amount)
        let total = values.count == days.count ? values.reduce(0, +) : nil
        let title = selected.map { label($0) } ?? "Last 7 days"
        let reading = quantity(selected.map(amount) ?? total, unit: unit)
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    Text(reading).fixedSize()
                    Spacer()
                    Text(title).font(.subheadline).foregroundStyle(Color.detailText).fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(reading)
                    Text(title).font(.subheadline).foregroundStyle(Color.detailText)
                }
            }
            .font(.title2.weight(.semibold)).monospacedDigit()
            .accessibilityElement(children: .combine)

            if values.contains(where: { $0 > 0 }) {
                Chart(days, id: \.day) { day in
                    let name = label(day)
                    let value = amount(day)
                    BarMark(x: .value("Day", name), y: .value(unit, value ?? 0), width: .ratio(0.65))
                        .cornerRadius(4)
                        .foregroundStyle(Color.accentColor.opacity(selected == nil || selection == name ? 1 : 0.3))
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
                        AxisGridLine()
                        AxisValueLabel().foregroundStyle(Color.detailText)
                    }
                }
                .chartGesture { proxy in
                    SpatialTapGesture().onEnded { tap in
                        let key = proxy.value(atX: tap.location.x, as: String.self)
                        selection = selection == key ? nil : key
                    }
                }
                .frame(height: 132)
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
