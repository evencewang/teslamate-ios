import SwiftUI

struct ReportSections: View {
    let snapshot: Snapshot
    let period: ReportPeriod
    let report: ConsumptionReport?
    let figures: ReportFigures
    let source: String
    let detail: Bool
    var chargingNote: String?
    @State private var selectedPeriod = HistoryPeriod.week
    @State private var showingPeriod = false

    var body: some View {
        VStack(alignment: .leading, spacing: detail ? 10 : 16) {
            driving
            Divider()
            comparison
            if !detail, let report { activity(report) }
            Divider()
            charging
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var driving: some View {
        let r = figures.current
        let usage = TrendMetric.usage.display(r.consumptionWhKm, in: snapshot)
        return VStack(alignment: .leading, spacing: 8) {
            if detail {
                Text("Driving · \(source)").font(.headline).accessibilityAddTraits(.isHeader)
                metricRow("Est. consumption", usage)
            } else {
                Text("Estimated consumption · \(source)").font(.subheadline).foregroundStyle(Color.detailText)
                    .accessibilityAddTraits(.isHeader)
                Text(usage).font(.largeTitle.weight(.semibold)).monospacedDigit()
                    .accessibilityIdentifier("report-usage")
            }
            if r.trips > 0 {
                note("Energy estimates for \(r.energyTrips) of \(r.trips) \(r.trips == 1 ? "trip" : "trips")")
                metricRow("Measured distance", quantity(snapshot.distance(r.measuredKm), unit: snapshot.unit))
                if r.measuredTrips < r.trips {
                    note("Distance recorded for \(r.measuredTrips) of \(r.trips) trips")
                }
                metricRow("Est. driving energy", quantity(r.estimatedDrivingKWh, unit: "kWh"))
                if r.energyTrips < r.measuredTrips, let km = r.energyTripKm {
                    note("Distance with energy estimates · \(quantity(snapshot.distance(km), unit: snapshot.unit))")
                }
                if !detail, let report { link(report, charging: false) }
            } else {
                note("No completed trips recorded.")
            }
        }
    }

    private var comparison: some View {
        let previous = figures.previous
        return VStack(alignment: .leading, spacing: 8) {
            Text("Compared with the previous \(period.rawValue)")
                .font(.headline).accessibilityAddTraits(.isHeader)
            if figures.comparableDriving {
                metricRow("Previous distance", quantity(snapshot.distance(previous.measuredKm), unit: snapshot.unit))
                metricRow("Previous consumption", TrendMetric.usage.display(previous.consumptionWhKm, in: snapshot))
                metricRow("Consumption change", change(figures.consumptionChangePercent, percent: true))
                metricRow("Est. energy change", change(figures.energyChangeKWh))
                metricRow("From distance", change(figures.distanceContributionKWh))
                metricRow("From consumption", change(figures.rateContributionKWh))
                if previous.trips == 1 { note("The previous \(period.rawValue) had one recorded trip.") }
                if !detail {
                    note("Distance uses the previous rate. The rest reflects energy per \(snapshot.unit). Figures are rounded separately.")
                }
            } else if figures.current.partial || previous.partial {
                note(previous.partial ? "History doesn’t cover the full previous \(period.rawValue)."
                                      : "History covers only part of this \(period.rawValue).")
            } else if figures.current.trips == 0 || previous.trips == 0 {
                note("Comparison needs recorded trips in both periods.")
            } else {
                note("Comparison needs an energy estimate for every trip. The previous \(period.rawValue) has estimates for \(previous.energyTrips) of \(previous.trips) trips.")
            }
        }
    }

    private func change(_ amount: Double?, percent: Bool = false) -> String {
        guard let amount else { return "Unavailable" }
        let value = abs(amount) < 0.05 ? 0 : amount
        let reading = percent ? (value / 100).formatted(.percent.precision(.fractionLength(0...1)))
                              : quantity(value, unit: "kWh")
        return (value > 0 ? "+" : "") + reading
    }

    private var charging: some View {
        let r = figures.current
        let previous = figures.previous
        return VStack(alignment: .leading, spacing: 8) {
            Text("Charging").font(.headline).accessibilityAddTraits(.isHeader)
            if let chargingNote { Text(verbatim: chargingNote).accessibilityIdentifier("report-charging-note") }
            if r.charges > 0 {
                metricRow("Energy added", quantity(r.addedKWh, unit: "kWh"))
                metricRow("Est. grid energy", quantity(r.gridKWh, unit: "kWh"))
                if r.addedCharges < r.charges || r.gridCharges < r.charges {
                    note("Partial totals · Battery \(r.addedCharges) of \(r.charges) · Grid \(r.gridCharges) of \(r.charges)")
                }
                metricRow("Est. efficiency", TrendMetric.efficiency.display(r.efficiencyPercent.map { $0 / 100 }, in: snapshot))
                note("\(r.pairedCharges) of \(r.charges) charges with paired readings")
                metricRow("Known cost", r.knownCost.map(snapshot.historyCost) ?? "Unavailable")
                if !r.partial, !previous.partial, previous.charges > 0,
                   r.pricedCharges == r.charges, previous.pricedCharges == previous.charges,
                   let cost = r.knownCost, let prior = previous.knownCost {
                    metricRow("Previous \(period.rawValue) cost", snapshot.historyCost(prior))
                    let difference = cost - prior
                    let amount = snapshot.historyCost(abs(difference))
                    let sign = amount == snapshot.historyCost(0) ? "" : difference > 0 ? "+" : "−"
                    metricRow("Total cost change", sign + amount)
                }
                metricRow("Weighted grid price", TrendMetric.rate.display(r.gridPricePerKWh, in: snapshot))
                note("\(r.pricedCharges) of \(r.charges) charges priced · \(r.rateCharges) with grid prices")
                if r.pricedCharges < r.charges { note("Known cost excludes unpriced charges.") }
                if !detail, let report { link(report, charging: true) }
            } else {
                note("No completed charges recorded.")
            }
        }
    }

    @ViewBuilder private func activity(_ report: ConsumptionReport) -> some View {
        let charging = report.current.measuredTrips == 0
        let rows = charging
            ? (snapshot.charges ?? []).filter { report.span.contains($0.end) }.map(HistoryEntry.charge)
            : (snapshot.trips ?? []).filter { report.span.contains($0.end) }.map(HistoryEntry.trip)
        let bins = HistoryBin.chart(rows, in: report.span, calendar: snapshot.historyCalendar)
        if bins.contains(where: { $0.sum > 0 }) {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                let metric = charging ? "Energy added" : "Distance"
                let interval = switch period { case .week: "day"; case .month: "week"; case .year: "month" }
                Text("\(metric) by \(interval) (\(charging ? "kWh" : snapshot.unit))")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                if charging {
                    note("Local history")
                } else {
                    let time = Duration.seconds(report.current.drivingSeconds).formatted(.units(allowed: [.hours, .minutes], width: .narrow))
                    note("Local history · \(time) driving")
                }
                HistoryChart(bins: bins, snapshot: snapshot, charging: charging) { bin in
                    selectedPeriod = .covering(bin.span, in: snapshot.historyCalendar)
                    showingPeriod = true
                }
                .id(report.span)
                .navigationDestination(isPresented: $showingPeriod) { history(selectedPeriod, charging: charging) }
                if report.partial { note("Blank intervals may fall outside recorded history.") }
                if bins.contains(where: { $0.missing > 0 }) { note("A dash marks missing readings.") }
            }
        }
    }

    private func link(_ report: ConsumptionReport, charging: Bool) -> some View {
        NavigationLink {
            history(.covering(report.span, in: snapshot.historyCalendar), charging: charging)
        } label: {
            HStack {
                Text(charging ? "View charges" : "View trips")
                Spacer()
                Image(systemName: "chevron.right").font(.footnote)
            }
            .frame(minHeight: 44).contentShape(.rect)
        }
    }

    private func history(_ period: HistoryPeriod, charging: Bool) -> some View {
        ScrollView {
            History(snapshot: snapshot, charging: charging, complete: true, initialPeriod: period)
                .padding(.horizontal, 20)
        }
        .navigationTitle(charging ? "Charges" : "Trips")
    }
}

struct ReportSpotlight: View {
    let snapshot: Snapshot
    let period: ReportPeriod
    let report: ConsumptionReport?
    let highlights: ReportHighlights?
    var commentary: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider().padding(.bottom, 6)
            let title = switch period {
            case .week: "Driving and recovery"
            case .month: "Charging mix"
            case .year: "Battery capacity"
            }
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("report-spotlight")
            if let commentary { Text(verbatim: commentary).accessibilityIdentifier("report-focus-note") }
            switch period {
            case .week: driving
            case .month: charging
            case .year: capacity
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var driving: some View {
        if let week = highlights?.week, week.drives > 0 {
            note("By trip start · Readings for \(week.observedDrives) of \(week.drives) \(week.drives == 1 ? "trip" : "trips")")
            if week.observedDrives > 0 {
                let scale = snapshot.unit == "mi" ? 1.609344 : 1
                let unit = "per 100 \(snapshot.unit)"
                metricRow("Hard accelerations", quantity(week.hardAccelerations.map { $0 * scale }, unit: unit, precision: 2))
                metricRow("Hard braking events", quantity(week.hardBraking.map { $0 * scale }, unit: unit, precision: 2))
                metricRow("Est. energy recovered", quantity(week.recoveredKWh, unit: "kWh"))
                metricRow("Recovered share of discharge", percent(week.regenPercent))
                note("Driving time covered · Motion \(percent(week.motionCoverage)) · Power \(percent(week.powerCoverage))")
            }
        } else if let report, snapshot.trips?.contains(where: { report.span.contains($0.start) }) == false {
            note("No recorded trips started during the selected week.")
        } else {
            note("Motion and power readings are unavailable for trips starting during the selected week.")
        }
    }

    @ViewBuilder private var charging: some View {
        if let month = highlights?.month, month.sessions > 0 {
            note("By start time · \(month.sessions) \(month.sessions == 1 ? "charge" : "charges")")
            metricRow("Fast charges", String(month.fast))
            metricRow("Other charges", String(month.other))
            metricRow("Unknown type", String(month.unknown))
            if month.heatingKnown > 0 {
                metricRow("Battery heating detected", "\(month.heating) of \(month.heatingKnown)")
                note("Heater readings cover \(month.heatingKnown) of \(month.fast) fast charges. Heating on the preceding drive within 30 minutes of charging doesn’t confirm preconditioning.")
            } else if month.fast > 0 {
                note("No heater readings on the preceding drive within 30 minutes of fast charging.")
            }
        } else if let report, snapshot.charges?.contains(where: { report.span.contains($0.start) }) == false {
            note("No recorded charges started during the selected month.")
        } else {
            note("Charger types are unavailable for charges starting during the selected month.")
        }
    }

    @ViewBuilder private var capacity: some View {
        if let year = highlights?.year, year.recentSamples > 0, let usable = year.usableKWh {
            metricRow("Est. usable capacity", quantity(usable, unit: "kWh"))
            if year.confidence == "supported", let difference = year.belowPeakPercent {
                metricRow("Below observed peak", percent(difference))
            } else if year.confidence == "limited" {
                note("Evidence is limited for a comparison with the historical peak.")
            } else {
                note("No comparison with an observed peak is available.")
            }
            note("Readings used · \(year.recentSamples) of \(year.samples) for the year. The estimate averages valid readings from up to ten of the latest qualifying charges ending that year.")
        } else if report?.current.charges == 0 {
            note("No recorded charges ended during the selected year.")
        } else {
            note("No usable capacity estimate for charges ending during the selected year.")
        }
    }

    private func percent(_ value: Double?) -> String {
        value.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0...1))) } ?? "Unavailable"
    }
}

private func note(_ text: String) -> some View {
    Text(text).font(.footnote).foregroundStyle(Color.detailText)
}
