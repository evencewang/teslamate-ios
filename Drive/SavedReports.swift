import SwiftUI

// A saved version is independent of the phone's current archive and price edits.
struct SavedReport: Decodable, Identifiable, Sendable {
    let id: String
    let generated: Date
    let period: ReportPeriod
    let span: Range<Date>
    let zone: TimeZone
    let figures: ReportFigures
    let answer: ReportResult

    static func date(_ id: String) -> Date? {
        guard id.wholeMatch(of: /[1-9][0-9]{18}/) != nil, let nanos = Int64(id) else { return nil }
        let stamp = Date(timeIntervalSince1970: Double(nanos) / 1_000_000_000)
        return stamp.timeIntervalSinceNow <= 300 ? stamp : nil
    }

    static func checkReceipt(_ id: String?, end: Date, after previous: String?) throws {
        guard let id, let generated = date(id), generated >= end,
              previous.map({ id > $0 }) != false else { throw ReportFailure.storage }
    }

    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        let id: String = try fields.read("id")
        let result: ReportResult = try fields.read("result")
        guard fields.done else { throw ReportFailure.invalid }
        try self.init(id: id, answer: result)
    }

    init(id: String, answer: ReportResult) throws {
        guard let date = Self.date(id), let r = answer.report, let period = ReportPeriod(rawValue: r.frequency),
              let zone = TimeZone(identifier: r.zone) else { throw ReportFailure.invalid }
        let calendar = Calendar.reporting(in: zone)
        let end = Date(timeIntervalSince1970: Double(r.end))
        let span = period.interval(in: calendar, asOf: end)
        let previous = period.interval(in: calendar, asOf: span.lowerBound)
        let values = r.evidence.current
        guard span.upperBound == end, end <= date, r.start == answer.start,
              Int64(span.lowerBound.timeIntervalSince1970) == r.start,
              Int64(previous.lowerBound.timeIntervalSince1970) == r.previousStart,
              values.trips + values.charges > 0, answer.tasks.count <= 2,
              Set(answer.tasks).count == answer.tasks.count, !answer.tasks.isEmpty || values.tasks.isEmpty,
              answer.tasks.allSatisfy(values.tasks.contains) else { throw ReportFailure.invalid }
        // A previous app version can request a two-paragraph analysis.
        try answer.validateText(structured: answer.charging != nil || answer.focus != nil)
        self.id = id
        self.generated = date
        self.period = period
        self.span = span
        self.zone = zone
        self.figures = r.evidence
        self.answer = answer
    }

    init(sample report: ConsumptionReport, zone: TimeZone) {
        id = UUID().uuidString
        generated = .now
        period = report.period
        span = report.span
        self.zone = zone
        figures = ReportFigures(local: report)
        answer = report.preview
    }

    var title: String {
        let style = Date.FormatStyle(timeZone: zone).year()
        switch period {
        case .week:
            let calendar = Calendar.reporting(in: zone)
            return HistoryPeriod.covering(span, in: calendar).label(in: calendar)
        case .month: return span.lowerBound.formatted(style.month(.wide))
        case .year: return span.lowerBound.formatted(style)
        }
    }

    var timestamp: String {
        generated.formatted(.dateTime.year().month().day().hour().minute().second())
    }

    func canRegenerate(with snapshot: Snapshot) -> Bool {
        snapshot.hasSavedReports == true && snapshot.hasReports == true && snapshot.hasAnalysis == true &&
        snapshot.canReanalyze == true && snapshot.zone == answer.report?.zone &&
        snapshot.canAnalyze(period, span: span)
    }
}

struct SavedPage: Decodable, Sendable {
    let items: [SavedReport]
    let more: Bool

    init(from decoder: Decoder) throws {
        var fields = try ReportFields(decoder)
        items = try fields.read("items")
        more = try fields.read("more")
        guard fields.done, items.count <= 12, !more || items.count == 12,
              zip(items, items.dropFirst()).allSatisfy({ $0.id > $1.id }) else { throw ReportFailure.invalid }
    }
}

extension Reader {
    func savedRequest(token: String?, scope: String, before: String?) throws -> URLRequest {
        if let before, SavedReport.date(before) == nil { throw ReadFailure.unsupported }
        var request = try scopedRequest(token: token, scope: scope, revision: nil)
        request.setValue(before ?? "first", forHTTPHeaderField: "X-Drive-Saved")
        return request
    }

    func savedReports(token: String, scope: String, before: String?) async throws -> SavedPage {
        try await perform(savedRequest(token: token, scope: scope, before: before), token: token) { bytes, response in
            try await decodeSaved(bytes, response: response, scope: scope, before: before)
        }
    }

    func decodeSaved<Body: AsyncSequence>(_ bytes: Body, response: URLResponse, scope: String,
                                         before: String?) async throws -> SavedPage where Body.Element == UInt8 {
        let data = try await reportBody(bytes, response: response, limit: 102_400)
        guard let http = response as? HTTPURLResponse, http.value(forHTTPHeaderField: "X-Drive-Saved") == "1",
              http.value(forHTTPHeaderField: "X-Drive-Scope") == scope,
              let page = try? JSONDecoder().decode(SavedPage.self, from: data),
              before.map({ cursor in page.items.allSatisfy { $0.id < cursor } }) != false
        else { throw ReportFailure.invalid }
        return page
    }
}

extension Snapshot {
    func canAnalyze(_ period: ReportPeriod, span: Range<Date>, now: Date = .now) -> Bool {
        guard hasAdvice == true, span.upperBound <= now, !span.isEmpty else { return false }
        if span == period.interval(in: historyCalendar, asOf: now) { return true }
        return hasSavedReports == true && hasAnalysis == true && hasReports == true
            && span == period.interval(in: historyCalendar, asOf: span.upperBound)
    }
}

extension DriveStore {
    func handleReportFailure(_ error: Error, token: String) async {
        guard connection?.token == token else { return }
        if case ReadFailure.signIn = error { rejectedSession(token) }
        // A disabled add-on and a revoked session can both return 403. Only the
        // regular dashboard can tell them apart. Never retry the paid request.
        if case ReportFailure.denied = error { await refresh() }
    }

    // Both entry points recheck the same owner, dates and archive revision before a paid request.
    func analyze(period: ReportPeriod, span: Range<Date>, snapshot: Snapshot,
                 reanalyze: Bool, after previous: String? = nil) async throws -> ReportResult {
        guard !isDemo, let connection, let token = connection.validToken, let scope = snapshot.archiveScope,
              snapshot.canAnalyze(period, span: span) else { throw ReportFailure.changed }
        let session = sessionID
        let written = snapshot.hasAnalysis == true
        func current() -> Bool {
            guard let reading else { return false }
            return !Task.isCancelled && sessionID == session && self.connection?.validToken == token &&
                reading.archiveScope == scope && reading.zone == snapshot.zone &&
                reading.hasAnalysis == snapshot.hasAnalysis && reading.hasReports == snapshot.hasReports &&
                reading.hasSavedReports == snapshot.hasSavedReports && reading.canAnalyze(period, span: span) &&
                (!reanalyze || (written && reading.canReanalyze == true)) && !busy && !loadingHistory
        }
        guard current() else { throw ReportFailure.changed }
        guard await loadHistory(force: true) else { throw ReportFailure.history }
        guard current(), let archive, archive.scope == scope, let latest = history,
              let verified = archive.version, archive.checked == checkedAt, archive.checked >= span.upperBound,
              latest.archiveScope == scope, latest.hasAnalysis == snapshot.hasAnalysis,
              latest.hasReports == snapshot.hasReports, latest.hasSavedReports == snapshot.hasSavedReports
        else { throw ReportFailure.changed }
        let fresh = ConsumptionReport(latest, period: period, asOf: span.upperBound, through: archive.checked)
        guard fresh.span == span, fresh.current.trips + fresh.current.charges > 0,
              written || !fresh.tasks.isEmpty else { throw ReportFailure.changed }
        do {
            let reader = try Reader(address: connection.host, source: connection.source)
            let value = try await reader.suggestions(fresh, snapshot: latest, token: token, scope: scope, written: written,
                                                     revision: verified, reanalyze: reanalyze)
            guard current(), self.archive?.scope == scope, self.archive?.version == verified,
                  self.archive?.checked == checkedAt else { throw ReportFailure.changed }
            if written, snapshot.hasSavedReports == true {
                try SavedReport.checkReceipt(value.savedID, end: span.upperBound, after: previous)
            }
            remember(value, for: period)
            return value
        } catch {
            if sessionID == session {
                await handleReportFailure(error, token: token)
                if case ReportFailure.changed = error { remember(nil, for: period) }
            }
            if case ReadFailure.offline = error { throw ReportFailure.offline }
            throw error
        }
    }
}

struct SavedReports: View {
    let snapshot: Snapshot
    @Environment(DriveStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var items: [SavedReport] = []
    @State private var more = false
    @State private var loading = false
    @State private var retryOlder: Bool?
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if store.isDemo {
                        Text("Demo data · Previews stay here until you exit the demo.")
                            .font(.footnote).foregroundStyle(Color.detailText).padding(.vertical, 10)
                    }
                    if loaded && items.isEmpty && retryOlder == nil && !loading {
                        ContentUnavailableView("No saved reports", systemImage: "tray",
                            description: Text(store.isDemo ? "Preview an analysis in Consumption reports."
                                : snapshot.hasAnalysis == true && snapshot.hasReports == true
                                    ? "Choose a completed period in Consumption reports and tap Analyze with Bedrock. Each version will appear here."
                                    : "New analysis is unavailable. You can still open saved versions here."))
                            .padding(.top, 60)
                    }
                    ForEach(items) { item in
                        let earlier = items.first(where: { $0.period == item.period && $0.span == item.span })?.id != item.id
                        NavigationLink {
                            SavedReportDetail(snapshot: snapshot, original: item, newestID: items.first?.id) { next in
                                if !items.contains(where: { $0.id == next.id }) { items.insert(next, at: 0) }
                            }
                        } label: {
                            HStack(spacing: 14) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("\(item.period.title) · \(item.title)").font(.headline)
                                    Text(verbatim: item.answer.summary ?? "").font(.subheadline)
                                    Text(earlier ? "Earlier version · \(item.timestamp)" : item.timestamp)
                                        .font(.footnote).foregroundStyle(Color.detailText)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                    .foregroundStyle(Color.detailText).accessibilityHidden(true)
                            }
                            .padding(.vertical, 16).contentShape(.rect)
                            .accessibilityElement(children: .combine)
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("saved-report-row")
                        Divider()
                    }
                    if loading {
                        ProgressView("Loading saved reports…").frame(maxWidth: .infinity).padding(.vertical, 32)
                    } else if let retryOlder {
                        Text("Couldn’t load saved reports. Check your connection and try again.")
                            .padding(.top, 24)
                        Button("Try again") { Task { await load(older: retryOlder) } }.frame(minHeight: 44)
                    } else if more {
                        Button("Load older reports") { Task { await load(older: true) } }
                            .frame(minHeight: 48).accessibilityIdentifier("saved-older")
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
            }
            .background(Color.driveCanvas.ignoresSafeArea())
            .refreshable { await load() }
            .navigationTitle("Saved reports").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { await load() }
    }

    private func load(older: Bool = false) async {
        guard !loading else { return }
        loading = true
        retryOlder = nil
        defer { loading = false; loaded = true }
        if store.isDemo {
            items = store.sampleReports
            return
        }
        guard let connection = store.connection, let token = connection.validToken, let scope = snapshot.archiveScope,
              snapshot.hasSavedReports == true, store.reading?.archiveScope == scope else { retryOlder = older; return }
        let session = store.sessionID
        let cursor = older ? items.last?.id : nil
        do {
            let reader = try Reader(address: connection.host, source: connection.source)
            let page = try await reader.savedReports(token: token, scope: scope, before: cursor)
            guard !Task.isCancelled, session == store.sessionID, store.connection?.validToken == token,
                  store.reading?.archiveScope == scope, store.reading?.hasSavedReports == true else { return }
            items = older ? items + page.items : page.items
            more = page.more
        } catch {
            guard !Task.isCancelled, session == store.sessionID else { return }
            if let failure = error as? ReportFailure, failure == .changed || failure == .denied {
                items = []
                await store.refresh()
                dismiss()
                return
            }
            if case ReadFailure.signIn = error { store.rejectedSession(token) }
            retryOlder = older
        }
    }
}

struct RegenerateButton: View {
    var demo = false
    var savesVersions = true
    let action: () -> Void
    @State private var confirming = false

    var body: some View {
        Button { confirming = true } label: {
            Label("Regenerate", systemImage: "arrow.clockwise")
                .font(.body.weight(.medium)).frame(minHeight: 44)
        }
        .accessibilityIdentifier("reanalyze")
        .alert("Regenerate this report?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Regenerate", action: action)
        } message: {
            Text(demo ? "A new sample version will appear in Saved reports. No network request."
                : savesVersions ? "Bedrock Global will use the latest anonymous totals and statistics for this period. Earlier saved versions stay available. Charges may apply."
                : "Bedrock Global will use the latest anonymous totals for this period. This replaces the current answer. Charges may apply.")
        }
    }
}

private struct SavedReportDetail: View {
    let snapshot: Snapshot
    let original: SavedReport
    let newestID: String?
    let onSaved: (SavedReport) -> Void
    @Environment(DriveStore.self) private var store
    @State private var replacement: SavedReport?
    @State private var request: Task<Void, Never>?
    @State private var failure: ReportFailure?

    private var item: SavedReport { replacement ?? original }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(item.period.title) · \(item.title)").font(.headline)
                    Text("Saved \(item.timestamp)").font(.subheadline).foregroundStyle(Color.detailText)
                        .accessibilityIdentifier("saved-time")
                    if store.isDemo {
                        Text("Demo data · Sample text").font(.footnote).foregroundStyle(Color.detailText)
                    }
                }
                if let summary = item.answer.summary, let detail = item.answer.detail {
                    Text(verbatim: summary).font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("saved-summary")
                    Text(verbatim: detail)
                }
                if let failure {
                    Text(failure.message).font(.subheadline).accessibilityIdentifier("saved-error")
                } else if replacement != nil {
                    Label("New version saved", systemImage: "checkmark.circle")
                        .font(.subheadline).accessibilityIdentifier("saved-success")
                }
                if request != nil {
                    ProgressView("Generating a new version…").frame(minHeight: 44)
                } else if store.isDemo || item.canRegenerate(with: snapshot) {
                    RegenerateButton(demo: store.isDemo, action: regenerate)
                }
                Divider()
                Text("Figures at the time of analysis").font(.subheadline).foregroundStyle(Color.detailText)
                if item.figures.current.partial {
                    Text("Only part of this period was recorded.").font(.subheadline)
                }
                ReportSections(snapshot: snapshot, period: item.period, report: nil, figures: item.figures,
                               source: store.isDemo ? "Demo data" : "TeslaMate MCP", detail: true,
                               chargingNote: item.answer.charging)
                if let engine = item.answer.report {
                    ReportExclusions(engine: engine)
                }
                ReportSpotlight(snapshot: snapshot, period: item.period, report: nil,
                                highlights: item.answer.report?.highlights, commentary: item.answer.focus)
                if !item.answer.tasks.isEmpty {
                    Divider()
                    Text("Suggested checks at the time").font(.headline)
                    ForEach(item.answer.tasks) { task in Text(task.title) }
                }
                Text(store.isDemo ? "This sample uses no Bedrock requests."
                     : "Written by Amazon Bedrock. AI can make mistakes. Later edits won’t change these figures.")
                    .font(.footnote).foregroundStyle(Color.detailText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 16)
        }
        .background(Color.driveCanvas.ignoresSafeArea())
        .navigationTitle("Saved report").navigationBarTitleDisplayMode(.inline)
        .onDisappear { request?.cancel(); request = nil }
    }

    private func regenerate() {
        guard request == nil else { return }
        let session = store.sessionID
        let selected = item
        failure = nil
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            guard !Task.isCancelled, store.sessionID == session else { return }
            do {
                let next: SavedReport
                if store.isDemo, let history = store.history {
                    let report = ConsumptionReport(history, period: selected.period, asOf: selected.span.upperBound, through: .now)
                    next = SavedReport(sample: report, zone: history.timeZone)
                    store.sampleReports.insert(next, at: 0)
                    store.remember(next.answer, for: next.period)
                } else {
                    let answer = try await store.analyze(period: selected.period, span: selected.span, snapshot: snapshot,
                                                         reanalyze: true, after: max(selected.id, newestID ?? ""))
                    guard let id = answer.savedID else { throw ReportFailure.storage }
                    next = try SavedReport(id: id, answer: answer)
                }
                guard !Task.isCancelled, store.sessionID == session else { return }
                replacement = next
                onSaved(next)
                UIAccessibility.post(notification: .announcement, argument: "New version saved")
            } catch {
                guard !Task.isCancelled, store.sessionID == session else { return }
                failure = error as? ReportFailure ?? .unavailable
            }
        }
    }
}
