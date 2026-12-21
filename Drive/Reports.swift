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

struct ReportResult: Decodable, Equatable, Sendable {
    let start: Int64
    let summary: String?
    let detail: String?
    let tasks: [ReportTask]

    static func decode(_ data: Data, for report: ConsumptionReport, written: Bool) throws -> Self {
        guard let result = try? JSONDecoder().decode(Self.self, from: data),
              result.tasks.count <= 2, !result.tasks.isEmpty || (written && report.tasks.isEmpty),
              Set(result.tasks).count == result.tasks.count else { throw ReportFailure.invalid }
        guard result.start == report.start,
              result.tasks.allSatisfy(report.tasks.contains) else { throw ReportFailure.changed }
        if written {
            guard let summary = result.summary, let detail = result.detail,
                  valid(summary, limit: 256), valid(detail, limit: 512), summary.lowercased() != detail.lowercased()
            else { throw ReportFailure.invalid }
        } else if result.summary != nil || result.detail != nil { throw ReportFailure.invalid }
        return result
    }

    private static func valid(_ text: String, limit: Int) -> Bool {
        (12...limit).contains(text.utf8.count)
        && text.wholeMatch(of: /[A-Za-z][A-Za-z ,.'’()–—-]+[.!?]/) != nil
        && text.firstMatch(of: /(?i:[a-z]\.[a-z]|https?|www|ABSK|unlock|passcode|password|vehicle command|api key|sign in|\b(?:disable|enable|alarm|lock|drive faster|brake|steer|start charging|stop charging|wake|autopilot|send|click|navigate|install|safety|accelerate|ignore|reset)\b)/) == nil
    }
}

extension ConsumptionReport {
    var start: Int64 { Int64(span.lowerBound.timeIntervalSince1970) }

    func explanation(_ task: ReportTask) -> String {
        let r = current
        switch task {
        case .prices:
            return "\(r.charges - r.priced) of \(r.charges) charges have no price. Your recorded spending excludes them."
        case .distance:
            return "\(r.trips - r.measuredTrips) of \(r.trips) trips lack a measured distance. Estimated distances stay separate."
        case .coverage:
            return "\(r.measuredTrips - r.consumptionTrips) measured trips lack a usable energy estimate. They’re excluded from consumption."
        case .usage:
            return "Compare \(r.consumptionTrips) drives with energy estimates. Filter by distance to compare trips of similar length."
        case .charging:
            return "\(r.efficiencyCharges) charges include both battery and grid readings. Compare their efficiency."
        case .range:
            return "Review \(r.rangeCharges) charges ending at or above 50%. Each has a full-range estimate."
        }
    }
}

enum ReportFailure: Error, Equatable {
    case invalid, offline, unavailable, changed, history, limited(Int)

    var message: String {
        switch self {
        case .invalid: "The reply was incomplete. Your original report is still available."
        case .offline: "You’re offline. Reconnect to run the analysis."
        case .unavailable: "Bedrock couldn’t finish the request. You can still use the report and local checks."
        case .changed: "The readings changed. Refresh this report to analyze the latest figures."
        case .history: "Couldn’t refresh this report. Check your connection and try again. No analysis was requested."
        case .limited(let seconds):
            "To limit charges, try again in about \(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide)))."
        }
    }
}

extension Reader {
    func reportRequest(_ period: ReportPeriod, token: String?, scope: String,
                       start: Int64? = nil, revision: String? = nil, reanalyze: Bool = false) throws -> URLRequest {
        guard source == .history, let token else { throw ReadFailure.signIn }
        guard scope.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw ReadFailure.unsupported }
        var request = try request(token: token)
        request.setValue(scope, forHTTPHeaderField: "X-Drive-Scope")
        request.httpMethod = "POST"
        request.timeoutInterval = 23
        request.setValue(period.rawValue, forHTTPHeaderField: "X-Drive-Report")
        guard (start == nil) == (revision == nil), !reanalyze || start != nil else { throw ReadFailure.unsupported }
        if let start, let revision {
            guard start > 0, revision.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw ReadFailure.unsupported }
            request.setValue(revision, forHTTPHeaderField: "X-Drive-Revision")
            request.setValue(String(start), forHTTPHeaderField: "X-Drive-Analysis")
            if reanalyze { request.setValue("1", forHTTPHeaderField: "X-Drive-Reanalyze") }
        }
        return request
    }

    func suggestions(_ report: ConsumptionReport, token: String, scope: String,
                     written: Bool, revision: String, reanalyze: Bool = false) async throws -> ReportResult {
        let request = try reportRequest(report.period, token: token, scope: scope,
                                        start: written ? report.start : nil, revision: written ? revision : nil,
                                        reanalyze: reanalyze)
        return try await perform(request) { bytes, response in
            if let http = response as? HTTPURLResponse, http.url == url {
                if http.statusCode == 409 { throw ReportFailure.changed }
                if http.statusCode == 429 || (http.statusCode == 503 && http.value(forHTTPHeaderField: "Retry-After") != nil) {
                    let seconds = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 3600
                    throw ReportFailure.limited(max(1, min(3600, seconds)))
                }
            }
            let body = try await read(bytes, response: response, expected: url, type: "application/json", limit: 2048)
            return try ReportResult.decode(body, for: report, written: written)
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
    @State private var showAnalysis = false
    @State private var request: Task<Void, Never>?
    @State private var failure: ReportFailure?
    @State private var demoRetry = false
    @Environment(\.scenePhase) private var scenePhase

    private var waiting: Bool { request != nil }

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
                    .onChange(of: period) { prior = 1; failure = nil }
                    HStack {
                        Button { prior += 1; failure = nil } label: {
                            Image(systemName: "chevron.left").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Previous report")
                        .disabled(waiting || report.span.lowerBound <= (snapshot.totals?.since ?? .distantFuture))
                        Spacer(minLength: 3)
                        Text(selection.label(in: snapshot.historyCalendar))
                            .font(.headline).multilineTextAlignment(.center)
                            .accessibilityIdentifier("report-dates")
                        Spacer(minLength: 3)
                        Button { prior -= 1; failure = nil } label: {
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
                        analysisButton(report)
                        driving(report, selection)
                        charging(r, selection)
                        if !report.tasks.isEmpty {
                            Divider()
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Suggested checks").font(.headline)
                                ForEach(report.tasks.prefix(2)) { task in
                                    sessions(task.title, selection, charging: task.charging, focus: task.focus)
                                }
                            }
                        }
                    }
                    Text("Completed sessions in \(snapshot.timeZone.identifier). Driving energy is estimated from range change. Missing measurements are excluded and can affect the results.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
            .background(Color.driveCanvas.ignoresSafeArea())
            .navigationTitle("Consumption reports").navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showAnalysis) { analysisPage(report, selection) }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onDisappear { request?.cancel() }
        .onChange(of: store.archive?.version) { _, version in
            // A save clears the revision. Our own reload can install a verified
            // revision and finish the analysis before SwiftUI delivers this change.
            if version == nil { invalidate() }
        }
        .onChange(of: store.reading?.hasAnalysis) { invalidate() }
        .onChange(of: store.reading?.hasAdvice) { invalidate() }
        .onChange(of: store.reading?.canReanalyze) { invalidate() }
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

    private var written: Bool { store.isDemo || (snapshot.hasAnalysis == true && store.reading?.hasAnalysis == true) }

    private func result(_ report: ConsumptionReport) -> ReportResult? {
        guard let value = store.reportResults[report.period], value.start == report.start,
              (value.summary != nil) == written else { return nil }
        return value
    }

    @ViewBuilder private func analysisButton(_ report: ConsumptionReport) -> some View {
        let authorized = snapshot.hasAdvice == true && store.reading?.hasAdvice == true
        if (store.isDemo || authorized), written || !report.tasks.isEmpty,
           report.span == report.period.interval(in: snapshot.historyCalendar, asOf: .now) {
            let ready = result(report) != nil
            let title = ready ? (written ? "View analysis" : "View priorities")
                : store.isDemo ? "Preview analysis" : written ? "Analyze with Bedrock" : "Prioritize checks"
            VStack(alignment: .leading, spacing: 7) {
                Button {
                    showAnalysis = true
                    if !ready && !waiting { run(report) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: ready ? "checkmark.circle" : "text.magnifyingglass")
                        Text(waiting ? "Analyzing…" : title).font(.body.weight(.semibold))
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").font(.footnote.weight(.medium))
                    }
                    .padding(.horizontal, 14).frame(minHeight: 50)
                    .background(Color.accentColor.opacity(0.10), in: .rect(cornerRadius: 12))
                    .contentShape(.rect)
                }
                .accessibilityLabel(waiting ? "Analyzing…" : title)
                .accessibilityIdentifier("report-analyze")
                if !ready && !waiting {
                    Text(store.isDemo ? "Sample explanation · No network request"
                         : written ? "Sends distance, energy, charging, cost and coverage totals for this and the previous period to Bedrock Global. No locations or identifiers. Charges may apply."
                         : "Sends seven counts to Bedrock to rank checks. No written analysis. Charges may apply.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                }
            }
        }
    }

    private func analysisPage(_ report: ConsumptionReport, _ selection: HistoryPeriod) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(selection.label(in: snapshot.historyCalendar))
                    .font(.subheadline.weight(.medium)).foregroundStyle(Color.detailText)
                if waiting {
                    ProgressView(written ? "Analyzing your report…" : "Prioritizing checks…")
                        .frame(maxWidth: .infinity, minHeight: 150)
                        .accessibilityIdentifier("report-progress")
                } else if let answer = result(report) {
                    if let failure { Text(failure.message).accessibilityIdentifier("report-error") }
                    if let summary = answer.summary, let detail = answer.detail {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(verbatim: summary).font(.title2.weight(.semibold))
                                .accessibilityAddTraits(.isHeader).accessibilityIdentifier("report-takeaway")
                            Text(verbatim: detail).accessibilityIdentifier("report-explanation")
                        }
                    }
                    evidence(report)
                    if !answer.tasks.isEmpty {
                        Divider()
                        Text(written ? "What to check" : "Prioritized by Bedrock").font(.headline)
                        ForEach(answer.tasks) { task in
                            VStack(alignment: .leading, spacing: 0) {
                                sessions(task.title, selection, charging: task.charging, focus: task.focus)
                                    .accessibilityIdentifier("report-check-" + task.rawValue)
                                Text(report.explanation(task)).font(.subheadline).foregroundStyle(Color.detailText)
                            }
                        }
                    }
                    Text(store.isDemo ? "Demo data · Sample text only"
                         : written ? "Written by Amazon Bedrock. Check the figures in your report. AI can make mistakes."
                         : "Bedrock selected these checks. Your iPhone calculated the figures and explanations.")
                        .font(.footnote).foregroundStyle(Color.detailText)
                    if written && !store.isDemo && store.reading?.canReanalyze == true {
                        VStack(alignment: .leading, spacing: 4) {
                            Button("Analyze again") { run(report, reanalyze: true) }
                                .frame(minHeight: 44).accessibilityIdentifier("reanalyze")
                            Text("Requests a new Bedrock analysis even if the figures are unchanged. Charges may apply.")
                                .font(.footnote).foregroundStyle(Color.detailText)
                        }
                    }
                } else if let failure {
                    Text(written ? "Analysis unavailable" : "Priorities unavailable")
                        .font(.title2.weight(.semibold)).accessibilityIdentifier("report-error")
                    Text(failure.message)
                    Button(failure == .changed ? "Refresh and analyze" : "Try again") { run(report) }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44).accessibilityIdentifier("retry-analysis")
                    Button("Back to report") { showAnalysis = false }.frame(minHeight: 44)
                } else {
                    Text("Report updated").font(.title2.weight(.semibold))
                        .accessibilityIdentifier("report-updated")
                    evidence(report)
                    analysisButton(report)
                    Button("Back to report") { showAnalysis = false }.frame(minHeight: 44)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 20).padding(.vertical, 16)
        }
        .background(Color.driveCanvas.ignoresSafeArea())
        .navigationTitle(written ? "Report analysis" : "Priorities")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func evidence(_ report: ConsumptionReport) -> some View {
        let r = report.current
        return VStack(alignment: .leading, spacing: 8) {
            if r.trips > 0 {
                let multiplier = snapshot.unit == "mi" ? 1.609344 : 1.0
                let unit = "Wh/\(snapshot.unit)"
                metricRow("Est. consumption", quantity(r.consumptionWhKm.map { $0 * multiplier }, unit: unit, precision: 0))
                if report.comparable {
                    let prior = report.previous.consumptionWhKm.map { $0 * multiplier }
                    metricRow("Previous \(report.period.rawValue)", quantity(prior, unit: unit, precision: 0))
                }
                metricRow("Measured distance", quantity(snapshot.distance(r.measuredTrips > 0 ? r.measuredKm : nil), unit: snapshot.unit))
                if let change = report.energyChange {
                    metricRow("From distance", delta(change.distance))
                    metricRow("From consumption", delta(change.consumption))
                }
                Text("Energy estimates for \(r.consumptionTrips) of \(r.trips) trips")
                    .font(.footnote).foregroundStyle(Color.detailText)
            }
            if r.charges > 0 {
                metricRow("Energy added", quantity(r.addedCharges > 0 ? r.added : nil, unit: "kWh"))
                metricRow("Known cost", r.cost.map(snapshot.historyCost) ?? "Unavailable")
                Text("\(r.priced) of \(r.charges) charges priced · Energy recorded for \(r.addedCharges)")
                    .font(.footnote).foregroundStyle(Color.detailText)
            }
            if report.partial { Text("Partial period").font(.footnote).foregroundStyle(Color.detailText) }
        }
        .padding(14).background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 12))
    }

    private func invalidate() {
        request?.cancel()
        request = nil
        failure = nil
    }

    private func run(_ report: ConsumptionReport, reanalyze: Bool = false) {
        guard !waiting else { return }
        failure = nil
        let session = store.sessionID
        let revision = store.archive?.version
        let wantsText = written
        request = Task {
            defer {
                if !Task.isCancelled {
                    request = nil
                    if showAnalysis && scenePhase == .active {
                        UIAccessibility.post(notification: .announcement,
                                             argument: failure == nil ? "Results ready" : "Results unavailable")
                    }
                }
            }
            guard !Task.isCancelled, store.sessionID == session, store.archive?.version == revision,
                  written == wantsText else { return }
            if store.isDemo {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-reportFailure") && !demoRetry {
                    demoRetry = true
                    failure = .offline
                    return
                }
                #endif
                store.remember(report.preview, for: report.period)
                return
            }
            guard let connection = store.connection, let token = connection.validToken,
                  let scope = snapshot.archiveScope, !store.busy, !store.loadingHistory
            else { failure = .changed; return }
            @MainActor func current() -> Bool {
                store.sessionID == session && store.connection?.validToken == token &&
                store.reading?.archiveScope == scope && store.archive?.scope == scope &&
                store.reading?.hasAdvice == true && written == wantsText &&
                (!reanalyze || store.reading?.canReanalyze == true) &&
                !store.busy && !store.loadingHistory &&
                report.span == report.period.interval(in: snapshot.historyCalendar, asOf: .now)
            }
            guard current() else { failure = .changed; return }
            // Read the latest page first. Unchanged archives reuse their complete local copy.
            let loaded = await store.loadHistory(force: true)
            guard !Task.isCancelled, store.sessionID == session else { return }
            guard loaded else { failure = .history; return }
            guard current(), let archive = store.archive, let latest = store.history,
                  let verified = archive.version, archive.checked == store.checkedAt,
                  archive.checked >= report.span.upperBound
            else { failure = .changed; return }
            let fresh = ConsumptionReport(latest, period: report.period, asOf: anchor, prior: prior, through: archive.checked)
            guard fresh.span == report.span, fresh.current.trips + fresh.current.charges > 0,
                  wantsText || !fresh.tasks.isEmpty else { failure = .changed; return }
            do {
                let reader = try Reader(address: connection.host, source: connection.source)
                let value = try await reader.suggestions(fresh, token: token, scope: scope, written: wantsText,
                                                         revision: verified, reanalyze: reanalyze)
                guard !Task.isCancelled, store.sessionID == session else { return }
                guard current(), store.archive?.version == verified, store.archive?.checked == store.checkedAt
                else { failure = .changed; return }
                store.remember(value, for: report.period)
            } catch {
                guard !Task.isCancelled, store.sessionID == session else { return }
                if case ReadFailure.signIn = error { store.rejectedSession(token) }
                if case ReportFailure.changed = error { store.remember(nil, for: report.period) }
                if case ReadFailure.offline = error { failure = .offline }
                else { failure = (error as? ReportFailure) ?? .unavailable }
            }
        }
    }
}

private extension ConsumptionReport {
    var preview: ReportResult {
        let overview: String
        let detail: String
        if let change = energyChange {
            let net = change.distance + change.consumption
            overview = abs(net) < 0.05 ? "Estimated driving energy held steady."
                : net > 0 ? "Estimated driving energy went up." : "Estimated driving energy went down."
            if abs(change.distance) > abs(change.consumption) {
                detail = (change.distance > 0 ? "You drove farther." : "You drove less.")
                    + " The change in distance had a bigger effect than the change in efficiency."
            } else if abs(change.distance) < abs(change.consumption) {
                detail = (change.consumption > 0 ? "It took more energy to cover the same distance." : "It took less energy to cover the same distance.")
                    + " Compare trips of similar length to see how consumption varied."
            } else {
                detail = "Distance and efficiency had equal effects on energy use. Compare trips of similar length to see the difference in consumption."
            }
        } else {
            overview = "Check the coverage before comparing energy use."
            detail = "There isn’t enough matched driving data for a complete comparison. Start with the readings available for this period."
        }
        return ReportResult(start: start, summary: overview, detail: detail, tasks: Array(tasks.prefix(2)))
    }
}
