import Charts
import SwiftUI

struct History: View {
    let snapshot: Snapshot
    let charging: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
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
                        if charge.key != charges.first?.key { Divider() }
                        NavigationLink {
                            HistoryDetail(snapshot: snapshot, entry: .charge(charge))
                        } label: {
                            row(start: charge.start, minutes: charge.minutes,
                                amount: charge.kWh.map { quantity($0, unit: "kWh") },
                                from: charge.from, to: charge.to)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("charge-row")
                    }
                } else {
                    let trips = snapshot.trips ?? []
                    if trips.isEmpty { empty }
                    ForEach(trips, id: \.key) { trip in
                        if trip.key != trips.first?.key { Divider() }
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

    private func row(start: Date, minutes: Int, amount: String?, from: Int? = nil, to: Int? = nil) -> some View {
        let when = VStack(alignment: .leading, spacing: 4) {
            Text(start.formatted(Date.FormatStyle(timeZone: snapshot.timeZone).month(.abbreviated).day().year()))
            Text("\(start.formatted(Date.FormatStyle(timeZone: snapshot.timeZone).hour().minute())) · \(duration(minutes))")
                .foregroundStyle(Color.detailText).font(.subheadline)
        }
        let value = Group {
            if let amount { Text(amount).fontWeight(.medium).monospacedDigit() }
        }
        let levels = Group {
            if let from, let to {
                Text("\(from)% → \(to)%").font(.subheadline).foregroundStyle(Color.detailText)
                    .accessibilityHidden(true)
            }
        }
        return HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    when.fixedSize()
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) { value; levels }.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) { when; value; levels }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold)).foregroundStyle(Color.detailText).accessibilityHidden(true)
        }
        .padding(.vertical, 12)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityValue(from.flatMap { a in to.map { b in "\(a) to \(b) percent" } } ?? "")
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
        .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
}

struct HistoryDetail: View {
    enum Entry { case trip(Trip), charge(Charge) }
    let snapshot: Snapshot
    let entry: Entry
    @Environment(DriveStore.self) private var store
    private typealias Metric = (label: String, value: String)

    var body: some View {
        switch entry {
        case .trip(let trip):
            details(start: trip.start, metrics: tripMetrics(trip), trip: trip)
        case .charge(let original):
            let current = store.reading?.charges?.first { $0.key == original.key }
            let charge = current ?? original
            let editable = current?.id != nil && store.reading?.editCosts == true
            details(start: charge.start, metrics: chargeMetrics(charge, editable: editable), charge: editable ? charge : nil)
        }
    }

    private func details(start: Date, metrics: [Metric], trip: Trip? = nil, charge: Charge? = nil) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(start.formatted(Date.FormatStyle(timeZone: snapshot.timeZone)
                    .month(.abbreviated).day().year().hour().minute()))
                    .font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let trip { TripMapView(trip: trip).id(trip.key) }
                Divider()
                ForEach(metrics, id: \.label) { metric in
                    metricRow(metric.label, metric.value)
                }
                if let charge { ChargeCost(charge: charge) }
            }
            .padding(20)
        }
        .navigationTitle(trip == nil ? "Charge details" : "Trip details")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func tripMetrics(_ trip: Trip) -> [Metric] {
        let distance = snapshot.distance(trip.km)
        let speedUnit = snapshot.unit == "mi" ? "mph" : "km/h"
        var rows: [Metric] = []
        if let distance { rows.append(("Distance", quantity(distance, unit: snapshot.unit))) }
        else if let estimate = snapshot.distance(trip.estimatedKm) {
            rows.append(("Est. distance", quantity(estimate, unit: snapshot.unit)))
        }
        rows.append(("Duration", duration(trip.minutes)))
        if let speed = snapshot.distance(trip.averageKmH) {
            rows.append(("Average speed", quantity(speed, unit: speedUnit)))
        }
        if let speed = snapshot.distance(trip.maxSpeedKmH) {
            rows.append(("Top speed", quantity(speed, unit: speedUnit, precision: 0)))
        }
        if let energy = trip.energyKWh {
            rows.append(("Est. energy used", quantity(energy, unit: "kWh", precision: 2)))
            if let distance, distance > 0 {
                rows.append(("Est. consumption", quantity(energy * 1000 / distance, unit: "Wh/\(snapshot.unit)", precision: 0)))
            }
        }
        if let up = trip.ascentM { rows.append(("Ascent", elevation(up))) }
        if let down = trip.descentM { rows.append(("Descent", elevation(down))) }
        if let outside = trip.outsideC { rows.append(("Outside", snapshot.temperature(outside))) }
        return rows
    }

    private func chargeMetrics(_ charge: Charge, editable: Bool) -> [Metric] {
        var rows: [Metric] = []
        if let added = charge.kWh { rows.append(("Energy added", quantity(added, unit: "kWh", precision: 2))) }
        rows.append(("Duration", duration(charge.minutes)))
        if let from = charge.from { rows.append(("Starting battery", "\(from)%")) }
        if let to = charge.to { rows.append(("Ending battery", "\(to)%")) }
        if let power = charge.averageKW {
            rows.append(("Avg. battery power", quantity(power, unit: "kW")))
        }
        if let used = charge.usedKWh {
            rows.append(("Est. grid energy", quantity(used, unit: "kWh", precision: 2)))
            if let added = charge.kWh, used > 0, (0...used).contains(added) {
                rows.append(("Est. efficiency", (added / used).formatted(.percent.precision(.fractionLength(0...1)))))
            }
        }
        if !editable, let cost = charge.cost { rows.append(("Cost", cost.formatted(.number.precision(.fractionLength(2...4))))) }
        if let outside = charge.outsideC { rows.append(("Outside", snapshot.temperature(outside))) }
        return rows
    }

    private func elevation(_ meters: Int) -> String {
        let height = Measurement(value: Double(meters), unit: UnitLength.meters)
        let result = snapshot.unit == "mi" ? height.converted(to: .feet) : height
        return quantity(result.value, unit: result.unit.symbol, precision: 0)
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
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Color.detailText).fixedSize()
                    Spacer()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(reading)
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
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
