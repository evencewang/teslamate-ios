import SwiftUI

struct ConsumptionReport {
    let period: ReportPeriod
    let span: Range<Date>
    let current: Rollup
    let previous: Rollup
    let comparable: Bool
    let partial: Bool

    init(_ snapshot: Snapshot, period: ReportPeriod, asOf: Date, prior: Int = 1, through: Date) {
        let calendar = snapshot.historyCalendar
        let range = period.interval(in: calendar, asOf: asOf, prior: prior)
        let earlier = period.interval(in: calendar, asOf: asOf, prior: prior + 1)
        let trips = snapshot.trips ?? [], charges = snapshot.charges ?? []
        self.period = period
        span = range
        current = Rollup(trips: trips, charges: charges, in: range)
        previous = Rollup(trips: trips, charges: charges, in: earlier)
        let since = snapshot.totals?.since
        partial = through < range.upperBound || (since ?? .distantFuture) > range.lowerBound
        comparable = calendar.canCompare(range, earlier, since: since, through: through)
            && current.trips > 0 && previous.trips > 0
            && current.consumptionTrips == current.trips && previous.consumptionTrips == previous.trips
    }

    // Account for distance first at the earlier rate, then change the rate at the new distance.
    var energyChange: (distance: Double, consumption: Double)? {
        guard comparable, let old = previous.consumptionWhKm, let new = current.consumptionWhKm else { return nil }
        return ((current.measuredKm - previous.measuredKm) * old / 1000, current.measuredKm * (new - old) / 1000)
    }

    var tasks: [ReportTask] {
        var items = [ReportTask]()
        if current.priced < current.charges { items.append(.prices) }
        if current.measuredTrips < current.trips { items.append(.distance) }
        if current.consumptionTrips < current.measuredTrips { items.append(.coverage) }
        if current.consumptionTrips > 1 { items.append(.usage) }
        if current.efficiencyCharges > 1 { items.append(.charging) }
        if current.rangeCharges > 1 { items.append(.range) }
        return items
    }
}

enum ReportTask: String, CaseIterable, Codable, Identifiable {
    case prices, distance, coverage, usage, charging, range
    var id: String { rawValue }

    var title: String {
        switch self {
        case .prices: "Review unpriced charges"
        case .distance: "Check gaps in trip distance"
        case .coverage: "Check trips missing energy estimates"
        case .usage: "Compare energy use across drives"
        case .charging: "Compare energy added with grid use"
        case .range: "Review full-range estimates"
        }
    }

    var focus: HistoryFocus {
        switch self {
        case .prices: .unpriced
        case .distance: .missingDistance
        case .coverage: .missingEnergy
        case .usage: .consumption
        case .charging: .efficiency
        case .range: .range
        }
    }

    var charging: Bool { self == .prices || self == .charging || self == .range }
}

extension Reader {
    func reportRequest(_ period: ReportPeriod, token: String?, scope: String) throws -> URLRequest {
        guard source == .history, let token else { throw ReadFailure.signIn }
        guard scope.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw ReadFailure.unsupported }
        var request = try request(token: token)
        request.setValue(scope, forHTTPHeaderField: "X-Drive-Scope")
        request.httpMethod = "POST"
        request.timeoutInterval = 23
        request.setValue(period.rawValue, forHTTPHeaderField: "X-Drive-Report")
        return request
    }

    func suggestions(_ period: ReportPeriod, token: String, scope: String, for span: Range<Date>) async throws -> [ReportTask] {
        struct Advice: Decodable { let start: Double; let tasks: [ReportTask] }
        return try await perform(reportRequest(period, token: token, scope: scope)) { bytes, response in
            let body = try await read(bytes, response: response, expected: url, type: "application/json", limit: 1024)
            let result = try JSONDecoder().decode(Advice.self, from: body)
            guard result.start == span.lowerBound.timeIntervalSince1970, (1...2).contains(result.tasks.count),
                  Set(result.tasks).count == result.tasks.count else { throw ReadFailure.unsupported }
            return result.tasks
        }
    }
}

struct Reports: View {
    let snapshot: Snapshot
    let checked: Date
    let anchor: Date
    @Environment(DriveStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var period: ReportPeriod
    @State private var prior = 1
    @State private var advice = [ReportTask]()
    @State private var waiting = false
    @State private var failed = false

    init(snapshot: Snapshot, checked: Date, link: ReportLink) {
        self.snapshot = snapshot
        self.checked = checked
        anchor = link.asOf
        _period = State(initialValue: link.period)
    }

    var body: some View {
        let report = ConsumptionReport(snapshot, period: period, asOf: anchor, prior: prior, through: checked)
        let selection = HistoryPeriod.covering(report.span, in: snapshot.historyCalendar)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Picker("Frequency", selection: $period) {
                        ForEach(ReportPeriod.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("report-period")
                    .disabled(waiting)
                    .onChange(of: period) { prior = 1; resetAdvice() }
                    HStack {
                        Button { prior += 1; resetAdvice() } label: {
                            Image(systemName: "chevron.left").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Previous report")
                        .disabled(waiting || report.span.lowerBound <= (snapshot.totals?.since ?? .distantFuture))
                        Spacer(minLength: 3)
                        Text(selection.label(in: snapshot.historyCalendar))
                            .font(.headline).multilineTextAlignment(.center)
                            .accessibilityIdentifier("report-dates")
                        Spacer(minLength: 3)
                        Button { prior -= 1; resetAdvice() } label: {
                            Image(systemName: "chevron.right").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Next report")
                        .disabled(waiting || prior == 1)
                    }
                    if report.partial {
                        Label("Partial period. History doesn’t cover all these dates.", systemImage: "clock")
                            .font(.subheadline).foregroundStyle(Color.detailText)
                    }
                    let r = report.current
                    if r.trips == 0 && r.charges == 0 {
                        ContentUnavailableView("No recorded sessions", systemImage: "calendar",
                            description: Text("Choose a different report to see recorded activity."))
                    } else {
                        driving(report, selection)
                        charging(r, selection)
                        if !report.tasks.isEmpty { suggestions(report, selection) }
                    }
                    Text("Completed sessions in \(snapshot.timeZone.identifier). Driving energy is estimated from range change. Missing measurements are excluded and can affect the results.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
            .background(Color.driveCanvas.ignoresSafeArea())
            .navigationTitle("Consumption reports").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func sessions(_ name: String, _ selection: HistoryPeriod, charging: Bool = false,
                          focus: HistoryFocus = .all) -> some View {
        NavigationLink {
            ScrollView {
                History(snapshot: snapshot, charging: charging, complete: true, initialPeriod: selection, focus: focus)
                    .padding(.horizontal, 20)
            }
            .navigationTitle(charging ? "Charges" : "Trips")
        } label: {
            HStack {
                Text(name).multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote)
            }
            .frame(minHeight: 44).contentShape(.rect)
        }
    }

    @ViewBuilder private func driving(_ report: ConsumptionReport, _ selection: HistoryPeriod) -> some View {
        let r = report.current
        if r.trips > 0 {
            VStack(alignment: .leading, spacing: 10) {
                Text("Est. consumption").foregroundStyle(Color.detailText)
                let rate = r.consumptionWhKm.map { $0 * (snapshot.unit == "mi" ? 1.609344 : 1) }
                Text(quantity(rate, unit: "Wh/\(snapshot.unit)", precision: 0))
                    .font(.largeTitle.weight(.semibold)).monospacedDigit().accessibilityIdentifier("report-usage")
                Text("Estimated for \(r.consumptionTrips) of \(r.trips) trips")
                    .font(.footnote).foregroundStyle(Color.detailText)
                metricRow(r.measuredTrips == r.trips ? "Distance" : "Measured distance",
                          quantity(snapshot.distance(r.measuredTrips > 0 ? r.measuredKm : nil), unit: snapshot.unit))
                metricRow("Driving time", Duration.seconds(r.drivingSeconds).formatted(.units(allowed: [.hours,.minutes], width: .narrow)))
                metricRow("Est. driving energy", quantity(r.energyKWh, unit: "kWh"))
                if let change = report.energyChange, let old = report.previous.energyKWh, let new = r.energyKWh {
                    Divider().padding(.vertical, 3)
                    Text("Compared with the previous \(period.rawValue)").font(.headline)
                    metricRow("Est. energy change", delta(new - old))
                    metricRow("From distance", delta(change.distance))
                    metricRow("From consumption", delta(change.consumption))
                    Text("Distance uses the previous rate. The rest reflects energy per \(snapshot.unit). Values are rounded.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                } else if !report.partial {
                    Text("Comparison needs two full periods with energy estimates for every drive.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                sessions("View trips", selection)
            }
        }
    }

    private func delta(_ change: Double) -> String {
        let value = abs(change) < 0.05 ? 0 : change
        return (value > 0 ? "+" : "") + quantity(value, unit: "kWh")
    }

    @ViewBuilder private func charging(_ r: Rollup, _ selection: HistoryPeriod) -> some View {
        if r.charges > 0 {
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text("Charging").font(.headline)
                metricRow("Energy added", quantity(r.addedCharges > 0 ? r.added : nil, unit: "kWh"))
                metricRow("Est. grid energy", quantity(r.gridCharges > 0 ? r.used : nil, unit: "kWh"))
                if r.addedCharges < r.charges || r.gridCharges < r.charges {
                    Text("Partial totals · Battery \(r.addedCharges) of \(r.charges) · Grid \(r.gridCharges) of \(r.charges)")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                if let ratio = r.efficiency {
                    metricRow("Est. efficiency", ratio.formatted(.percent.precision(.fractionLength(1))))
                    Text("\(r.efficiencyCharges) of \(r.charges) with paired readings")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                let priced = r.cost.map { snapshot.editCosts == true ? cad($0) : $0.formatted(.number.precision(.fractionLength(2))) }
                metricRow("Known cost", priced ?? "Unavailable")
                if let rate = r.costPerKWh {
                    metricRow("Weighted grid price", quantity(rate, unit: snapshot.editCosts == true ? "CAD/kWh" : "per kWh", precision: 4))
                }
                Text("\(r.priced) of \(r.charges) priced · \(r.rateCharges) with grid prices")
                    .font(.footnote).foregroundStyle(Color.detailText)
                sessions("View charges", selection, charging: true)
            }
        }
    }

    @ViewBuilder private func suggestions(_ report: ConsumptionReport, _ selection: HistoryPeriod) -> some View {
        Divider()
        VStack(alignment: .leading, spacing: 4) {
            Text(advice.isEmpty ? "Suggested checks" : "Prioritized by Bedrock").font(.headline)
            ForEach(advice.isEmpty ? Array(report.tasks.prefix(2)) : advice) { task in
                sessions(task.title, selection, charging: task.charging, focus: task.focus)
            }
            if snapshot.hasAdvice == true, !store.isDemo, store.reading?.hasAdvice == true,
               report.span == period.interval(in: snapshot.historyCalendar, asOf: .now) {
                if advice.isEmpty {
                    Button("Prioritize with Bedrock") {
                        waiting = true
                        Task { await prioritize(report) }
                    }
                    .frame(minHeight: 44)
                    .disabled(waiting || failed)
                    if waiting { ProgressView() }
                    Text(failed ? "Suggestions unavailable. Showing local checks." : "Sends anonymous counts to Amazon Bedrock. An API charge may apply.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
            }
        }
    }

    private func resetAdvice() { advice = []; failed = false }

    private func prioritize(_ report: ConsumptionReport) async {
        defer { waiting = false }
        guard let connection = store.connection, let token = connection.validToken,
              let scope = snapshot.archiveScope, scope == store.reading?.archiveScope else { failed = true; return }
        do {
            let result = try await Reader(address: connection.host, source: connection.source)
                .suggestions(report.period, token: token, scope: scope, for: report.span)
            guard store.connection?.validToken == token, scope == store.reading?.archiveScope,
                  result.allSatisfy(report.tasks.contains) else {
                failed = true
                return
            }
            advice = result
        } catch ReadFailure.signIn {
            store.rejectedSession(token)
            failed = true
        } catch { failed = true }
    }
}
