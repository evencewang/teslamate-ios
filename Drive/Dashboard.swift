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

            if snapshot.week != nil || snapshot.trips != nil || snapshot.charges != nil {
                Divider()
                History(snapshot: snapshot)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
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
    func distance(_ km: Double?) -> Double? {
        guard unit == "mi", let km else { return km }
        return Measurement(value: km, unit: UnitLength.kilometers).converted(to: .miles).value
    }
}

func quantity(_ value: Double?, unit: String, precision: Int = 1) -> String {
    guard let value else { return "Unavailable" }
    return value.formatted(.number.precision(.fractionLength(0...precision))) + " " + unit
}
