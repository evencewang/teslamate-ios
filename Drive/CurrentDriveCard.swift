import SwiftUI

// Age the observation locally. A timer must never increase the recorded trip duration.
struct DriveReadingSchedule: TimelineSchedule {
    let drive: CurrentDrive?

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> some Sequence<Date> {
        sequence(first: startDate) { date in
            guard let drive, drive.status(at: date) == .active, let observed = drive.observedAt else {
                return date.addingTimeInterval(60)
            }
            return min(observed.addingTimeInterval(60), date.addingTimeInterval(mode == .lowFrequency ? 60 : 1))
        }
    }
}

struct CurrentDriveCard: View {
    let drive: CurrentDrive
    let snapshot: Snapshot
    @State private var expanded = false

    var body: some View {
        TimelineView(DriveReadingSchedule(drive: drive)) { clock in
            let state = drive.status(at: clock.date)
            VStack(alignment: .leading, spacing: 12) {
                heading(state, at: clock.date)
                switch state {
                case .active:
                    readings
                    if drive.acceleration != nil || drive.regen != nil { motion }
                case .stale: EmptyView()
                case .ambiguous: note("TeslaMate has conflicting readings.")
                case .unknown: note("Waiting for a matching drive reading.")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 12))
        }
    }

    private func heading(_ state: CurrentDrive.Status, at now: Date) -> some View {
        let title = switch state {
        case .active: "Drive in progress"
        case .stale: "Drive reading stale"
        case .ambiguous: "Drive status unclear"
        case .unknown: "Drive data unavailable"
        }
        let heading = Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("current-drive-title")
        return Group {
            if state == .active || state == .stale, let seconds = drive.age(at: now) {
                let age = Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds],
                                                                  width: .narrow, maximumUnitCount: 1))
                let stamp = Text(seconds == 0 ? "Just now" : "\(age) ago")
                    .font(.footnote).monospacedDigit().foregroundStyle(Color.detailText)
                    .accessibilityHint("Time since the last drive reading.")
                    .accessibilityIdentifier("current-drive-age")
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) { heading.fixedSize(); Spacer(minLength: 8); stamp.fixedSize() }
                    VStack(alignment: .leading, spacing: 3) { heading; stamp }
                }
            } else {
                heading
            }
        }
    }

    @ViewBuilder private var readings: some View {
        let duration = drive.elapsedSeconds.map { Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)) }
        let distance = snapshot.distance(drive.distanceKm).map { quantity($0, unit: snapshot.unit) }
        let speed = snapshot.distance(drive.speedKmH).map { quantity($0, unit: snapshot.unit == "mi" ? "mph" : "km/h", precision: 0) }
        if distance == nil && duration == nil && speed == nil {
            note("Waiting for more readings.")
        } else {
            metrics([("distance", "Distance", distance), ("elapsed", "Elapsed", duration), ("speed", "Speed", speed)])
        }
        if drive.batteryDrop != nil || drive.energyKWh != nil || drive.consumptionWhKm != nil {
            Divider()
            let battery = drive.batteryDrop.map { "\(abs($0)) \(abs($0) == 1 ? "pt" : "pts")" }
            metrics([("battery", (drive.batteryDrop ?? 0) < 0 ? "Battery gain" : "Battery drop", battery),
                     ("energy", "Net energy", drive.energyKWh.map { quantity($0, unit: "kWh", precision: 3) }),
                     ("consumption", "Est. usage", drive.consumptionWhKm.map { TrendMetric.usage.display($0, in: snapshot) })])
            if drive.energySource == "power", drive.energyDistanceKm == nil {
                note("Net energy covers recorded power intervals only.")
            } else if let covered = drive.energyDistanceKm, let km = drive.distanceKm, covered < km - 0.05 {
                note("Energy estimated over \(quantity(snapshot.distance(covered), unit: snapshot.unit)).")
            }
        }
    }

    private var motion: some View {
        let recovered = drive.regen.map {
            $0.energyKWh > 0 && $0.energyKWh < 0.001 ? "<0.001 kWh" : quantity($0.energyKWh, unit: "kWh", precision: 3)
        }
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    if let recovered {
                        Image(systemName: "arrow.triangle.2.circlepath").accessibilityHidden(true)
                        Text("\(recovered) recovered")
                    } else {
                        Text("Acceleration and braking")
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.footnote)
                        .accessibilityHidden(true)
                }
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .accessibilityIdentifier("current-drive-motion")
            .accessibilityLabel("Motion details")
            .accessibilityValue([recovered.map { "\($0) recovered" }, expanded ? "Expanded" : "Collapsed"]
                .compactMap { $0 }.joined(separator: ", "))
            if expanded {
                if let regen = drive.regen {
                    metricRow("Discharged", quantity(regen.dischargeKWh, unit: "kWh", precision: 3))
                    if let share = regen.sharePercent { metricRow("Recovered share", percent(share)) }
                    note("Power readings cover \(percent(regen.coveragePercent)) of the trip. Net energy already includes recovery.")
                }
                if let acceleration = drive.acceleration, let braking = drive.braking, let coverage = drive.accelerationCoverage {
                    direction("Acceleration", acceleration)
                    direction("Braking", braking)
                    note("Speed changes cover \(percent(coverage)) of the trip. Figures can change until the drive ends.")
                }
            }
        }
    }

    private func percent(_ value: Double) -> String {
        (value / 100).formatted(.percent.precision(.fractionLength(0...2)))
    }

    @ViewBuilder private func direction(_ title: String, _ movement: CurrentDrive.Motion) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).padding(.top, 4).accessibilityAddTraits(.isHeader)
        metricRow("Hard events", String(movement.hardEvents))
        if let mean = movement.meanMps2, let peak = movement.peakMps2 {
            metricRow("Average", quantity(mean, unit: "m/s²", precision: 2))
            if let p95 = movement.p95Mps2 { metricRow("95th percentile", quantity(p95, unit: "m/s²", precision: 2)) }
            metricRow("Peak", quantity(peak, unit: "m/s²", precision: 2))
        }
    }

    private func metrics(_ fields: [(String, String, String?)]) -> some View {
        let values = fields.compactMap { id, title, reading in reading.map { (id: id, title: title, value: $0) } }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                ForEach(values, id: \.id) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        note(item.title)
                        Text(item.value).font(.body.weight(.semibold)).monospacedDigit()
                    }
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(item.title).accessibilityValue(item.value)
                    .accessibilityIdentifier("current-drive-" + item.id)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(values, id: \.id) { item in
                    metricRow(item.title, item.value).accessibilityIdentifier("current-drive-" + item.id)
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(Color.detailText)
    }
}
