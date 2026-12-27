import SwiftUI

@main
struct DriveApp: App {
    @State private var store = DriveStore()
    @UIApplicationDelegateAdaptor(ReportAlerts.self) private var alerts
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView(store: store, alerts: alerts)
                .privacySensitive()
                .coveredWhenInactive()
                .task { await store.resume() }
                .onChange(of: phase) { _, next in
                    if next == .active { Task { await store.resume() } }
                }
        }
    }
}

private struct PrivacyCover: ViewModifier {
    @Environment(\.scenePhase) var phase

    func body(content: Content) -> some View {
        content.overlay {
            if phase != .active {
                Color(uiColor: .systemBackground).ignoresSafeArea()
            }
        }
    }
}

extension View {
    func coveredWhenInactive() -> some View { modifier(PrivacyCover()) }

    @ViewBuilder fileprivate func historyEdges(_ active: Bool) -> some View {
        if #available(iOS 26, *), active {
            // Keep the scrolling rows from drawing through the system bars.
            scrollEdgeEffectStyle(.hard, for: .vertical).padding(.vertical, 1).clipped()
        } else { self }
    }
}

struct VehicleRow: View {
    let title: String
    let symbol: String
    var detail: String?

    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 24).foregroundStyle(Color.detailText).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.semibold))
                if let detail {
                    Text(detail).font(.footnote.weight(.medium)).monospacedDigit().foregroundStyle(Color.detailText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.forward").font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.secondary).accessibilityHidden(true)
        }
        .padding(.horizontal, 5).padding(.vertical, 10)
        .frame(minHeight: 56)
        .foregroundStyle(.primary)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

struct RootView: View {
    @Bindable var store: DriveStore
    @ObservedObject var alerts: ReportAlerts
    @State private var report: ReportLink?
    @State private var initialFocus: HistoryFocus = .all
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var settings = false
    @State private var confirmDisconnect = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("distanceUnit") private var distanceUnit = ""
    @AppStorage("temperatureUnit") private var temperatureUnit = ""
    @AppStorage("pressureUnit") private var pressureUnit = ""

    @State private var section = SectionID.overview
    @State private var weekOpens: [SectionID: Int] = [:]

    private enum SectionID: String, CaseIterable {
        case overview = "Overview", trips = "Trips", charging = "Charges", trends = "Trends"

        var icon: String {
            switch self {
            case .overview: "car.fill"
            case .trips: "road.lanes"
            case .charging: "bolt.fill"
            case .trends: "chart.xyaxis.line"
            }
        }
    }

    var body: some View {
        Group {
            if let reading = store.reading, let time = store.checkedAt {
                let snapshot = display(reading)
                TabView(selection: $section) {
                    ForEach(SectionID.allCases, id: \.self) { page in
                        NavigationStack {
                            ScrollView {
                                VStack(alignment: .leading, spacing: page == .overview ? 0 : 12) {
                                    notice
                                    content(page, snapshot, time)
                                }
                                .padding(.horizontal, 20)
                                .padding(.bottom, 18)
                            }
                            .historyEdges(page == .trips || page == .charging)
                            .task(id: progressDate(for: page)) {
                                guard progressDate(for: page) != nil else { return }
                                while !Task.isCancelled {
                                    await store.refreshProgress()
                                    let delay = store.reading?.currentDrive?.status(at: .now) == .active ? 12 : 45
                                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                                }
                            }
                            .safeAreaInset(edge: .top, spacing: 0) {
                                if page == .overview {
                                    vehicleHeader
                                        .padding(.horizontal, 26)
                                        .background(Color.driveCanvas.ignoresSafeArea(edges: .top))
                                }
                            }
                            .background(Color.driveCanvas.ignoresSafeArea())
                            .refreshable {
                                if !store.isDemo { await store.refresh(interactive: true) }
                            }
                            .navigationTitle(store.isDemo ? "Demo data" : page.rawValue)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar(page == .overview ? .hidden : .automatic, for: .navigationBar)
                            .toolbar { if page != .overview { toolbar } }
                        }
                        .id("\(store.sessionID)-\(page.rawValue)-\(weekOpens[page, default: 0])")
                        .tabItem { Label(page.rawValue, systemImage: page.icon) }
                        .tag(page)
                    }
                }
            } else {
                NavigationStack { welcome }
            }
        }
        .task(id: section == .overview ? nil : store.checkedAt) {
            if section != .overview { await store.loadHistory() }
        }
        .task(id: store.connection?.expires) {
            guard let expires = store.connection?.expires else { return }
            while expires > .now {
                do { try await Task.sleep(for: .seconds(min(86_400, expires.timeIntervalSinceNow))) }
                catch { return }
            }
            store.expireIfNeeded()
        }
        .onChange(of: alerts.pending, initial: true) { _, link in
            guard link != nil else { return }
            if store.connection?.source == .history { section = .trends }
            openPendingReport()
        }
        .onChange(of: store.connection?.reportScope) { alerts.pending = nil }
        .onChange(of: store.archive?.scope) { openPendingReport() }
        .onChange(of: section) { _, next in
            if next != .trends { alerts.pending = nil }
        }
        .onChange(of: store.sessionID) { report = nil; initialFocus = .all }
        .onChange(of: store.needsSignIn) { _, needsSignIn in
            if needsSignIn { report = nil; weekOpens = [:] }
        }
        .sheet(item: $report) { link in
            Group {
                if link.saved {
                    if let current = store.reading, store.isDemo || current.hasSavedReports == true {
                        SavedReports(snapshot: display(current))
                    } else {
                        ContentUnavailableView("Saved reports unavailable", systemImage: "lock",
                            description: Text("Sign in with the report owner’s account to open this library."))
                    }
                } else if let history = store.history, let checked = store.archive?.checked {
                    Reports(snapshot: display(history), checked: checked, link: link)
                } else if store.loadingHistory || store.busy {
                    ProgressView("Loading history…")
                } else {
                    ContentUnavailableView("Report unavailable", systemImage: "calendar",
                        description: Text("Refresh lifetime history in Trends or sign in again."))
                }
            }
            .coveredWhenInactive()
        }
        // A confirmed action can outlive its sheet. Only poll the same TeslaMate feed in the foreground.
        .task(id: phase == .active ? store.fleet?.sentAt : nil) {
            guard phase == .active, let fleet = store.fleet, !fleet.isDemo, let sent = fleet.sentAt else { return }
            let checks = fleet.waitingForWake ? [8, 20, 40, 58] : [3, 15]
            for seconds in checks {
                let delay = sent.addingTimeInterval(Double(seconds)).timeIntervalSinceNow
                guard delay > 0 else { continue }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard phase == .active, store.fleet === fleet, fleet.sentAt == sent else { return }
                await store.refreshControls(for: fleet)
            }
            if !Task.isCancelled, store.fleet === fleet { fleet.finishCommandWait(sent: sent) }
        }
        .task(id: store.fleet?.wakeRetryAt) {
            guard let fleet = store.fleet, let until = fleet.wakeRetryAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) } catch { return }
            fleet.finishWakeWait(at: until)
        }
        .onChange(of: store.reading == nil) { _, disconnected in
            if disconnected {
                section = .overview
                report = nil
                initialFocus = .all
                weekOpens = [:]
            }
        }
        .sheet(isPresented: $store.showAtrium) {
            NavigationStack {
                AtriumSignInView(store: store)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", systemImage: "xmark") { store.showAtrium = false }
                                .labelStyle(.iconOnly).disabled(store.busy)
                        }
                    }
            }
            .coveredWhenInactive()
        }
        .sheet(isPresented: $settings) {
            settingsView.coveredWhenInactive()
        }
        .sheet(isPresented: Binding(get: { store.signInURL != nil }, set: { if !$0 { store.signInURL = nil } })) {
            if let url = store.signInURL {
                NavigationStack {
                    AccessSignIn(url: url, onSuccess: { cookie in
                        store.signInURL = nil
                        Task { await store.refresh(interactive: true, cookie: cookie) }
                    }, onFailure: store.signInFailed)
                    .id(url)
                    .navigationTitle("Cloudflare Access")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { store.signInURL = nil }
                        }
                    }
                }
                .coveredWhenInactive()
            }
        }
        // Keep all presented sheets, including report preferences in Settings, inside the store environment.
        .environment(store)
    }

    private func progressDate(for page: SectionID) -> Date? {
        guard phase == .active, page == section, page == .overview || page == .trips,
              !settings, !confirmDisconnect, report == nil, !store.isDemo,
              store.reading?.hasCurrentDrive == true, store.connection?.validToken != nil else { return nil }
        return store.checkedAt
    }

    private func openPendingReport() {
        if let ready = alerts.takeReport(connection: store.connection, historyScope: store.archive?.scope) {
            report = ready
        }
    }

    private func display(_ snapshot: Snapshot) -> Snapshot {
        snapshot.displaying(distance: distanceUnit, temperature: temperatureUnit, pressure: pressureUnit)
    }

    @ViewBuilder private func content(_ page: SectionID, _ snapshot: Snapshot, _ checked: Date) -> some View {
        if page == .trends && (store.isDemo || snapshot.hasSavedReports == true) {
            Button { report = ReportLink(period: .week, asOf: .now, saved: true) } label: {
                VehicleRow(title: "Saved reports", symbol: "tray.full")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("saved-reports")
        }
        if page == .overview {
            let layout = heightClass == .compact && !typeSize.isAccessibilitySize
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 36))
                : AnyLayout(VStackLayout(spacing: 0))
            layout {
                Dashboard(snapshot: snapshot, checkedAt: checked)
                VStack(spacing: 0) {
                    if store.fleet?.awaitingStatus == true {
                        Label("Waiting for TeslaMate", systemImage: "clock")
                            .font(.footnote).foregroundStyle(Color.detailText).frame(maxWidth: .infinity)
                    }
                    vehicleMenu(snapshot)
                    if store.source == .standard && !store.isDemo { enableHistory }
                }
                .frame(maxWidth: .infinity)
            }
            WeekSummary(snapshot: snapshot, openTrips: { openWeek(.trips) }, openCharges: { openWeek(.charging) })
                .padding(.vertical, 14)
            if let vehicle = snapshot.vehicle {
                VehicleDetails(snapshot: snapshot, vehicle: vehicle)
            }
            if let odometer = snapshot.odometer {
                OdometerDetails(snapshot: snapshot, reading: odometer).padding(.top, 18)
                if odometer.missingTrips > 0, snapshot.hasArchive == true || store.isDemo {
                    Button {
                        initialFocus = .odometer
                        weekOpens[.trips, default: 0] += 1
                        section = .trips
                    } label: {
                        Label("Review missing trip distances", systemImage: "road.lanes")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("missing-distance")
                }
            }
        } else if store.source == .standard && !store.isDemo {
            ContentUnavailableView {
                Label(page.rawValue, systemImage: page.icon)
            } description: {
                Text("Standard shows the current vehicle. Connect the history add-on to see recorded activity.")
            } actions: {
                enableHistory
            }
            .padding(.top, 48)
        } else if snapshot.week == nil && store.history == nil {
            ContentUnavailableView("History unavailable", systemImage: "wifi.slash",
                                   description: Text("Connect to TeslaMate to load your history."))
        } else if store.history == nil && snapshot.hasArchive == true && store.historyMessage == nil {
            if store.loadingHistory { ProgressView("Loading lifetime history…").padding(.vertical, 32) }
            else { Button("Load history") { Task { await store.loadHistory(force: true) } }.frame(minHeight: 44) }
        } else {
            let detail = store.history.map(display) ?? snapshot
            let complete = store.history != nil || store.isDemo
            if let warning = store.historyMessage {
                Text(warning).font(.subheadline).foregroundStyle(Color.detailText)
                Button("Retry history") { Task { await store.loadHistory(force: true) } }
                    .frame(minHeight: 44).disabled(store.loadingHistory)
            }
            if let copy = store.archive, !store.isDemo, store.message != nil || store.historyMessage != nil || copy.checked != store.checkedAt {
                Text("History as of \(copy.checked.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote).foregroundStyle(Color.detailText)
            }
            if page == .trends {
                if complete, store.archive != nil {
                    Button { report = ReportLink(period: .week, asOf: .now) } label: {
                        VehicleRow(title: "Consumption reports", symbol: "calendar.badge.clock")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("consumption-reports")
                }
                Trends(snapshot: detail, complete: complete)
            } else {
                let focus: HistoryFocus = page == .trips && complete ? initialFocus : .all
                History(snapshot: detail, charging: page == .charging, complete: complete,
                        initialPeriod: focus == .all ? .week : .lifetime, focus: focus,
                        currentDrive: page == .trips ? snapshot.currentDrive : nil)
                    .id(complete)
            }
        }
    }

    private func openWeek(_ page: SectionID) {
        // An explicit weekly shortcut must not restore a previous trip map or selected day.
        if page == .trips { initialFocus = .all }
        weekOpens[page, default: 0] += 1
        section = page
    }

    private var enableHistory: some View {
        Button {
            Task { await store.refresh(switchingTo: .history) }
        } label: {
            Label("Use history add-on", systemImage: "chart.bar")
                .frame(minHeight: 44)
        }
        .disabled(store.busy)
    }

    @ViewBuilder private func vehicleMenu(_ snapshot: Snapshot) -> some View {
        let signedIn = store.isDemo ? snapshot.week?.isEmpty == false : store.connection?.validToken != nil
        VStack(spacing: 0) {
            if signedIn, let fleet = store.fleet, store.isDemo || snapshot.controlsCarID != nil {
                VehicleControls(snapshot: snapshot, fleet: fleet)
            } else {
                let status = snapshot.lastKnown
                if snapshot.status != nil || status.locked != nil || status.windowsOpen != nil || snapshot.controlsCarID != nil {
                    VehicleStatusStrip(status: status, compact: true).padding(.vertical, 10)
                }
                if signedIn { TripMapView(trip: nil) }
            }
            if let trip = snapshot.trips?.first {
                NavigationLink { HistoryDetail(snapshot: snapshot, entry: .trip(trip)) } label: {
                    VehicleRow(title: "Last trip", symbol: "road.lanes", detail: snapshot.tripDistance(trip))
                }
                .accessibilityLabel("Last trip")
                .accessibilityValue(snapshot.tripDistance(trip) ?? "")
                .accessibilityIdentifier("last-trip")
            }
            if let charge = snapshot.charges?.first {
                NavigationLink { HistoryDetail(snapshot: snapshot, entry: .charge(charge)) } label: {
                    VehicleRow(title: "Last charge", symbol: "bolt.fill", detail: quantity(charge.kWh, unit: "kWh"))
                }
                .accessibilityLabel("Last charge")
                .accessibilityValue(quantity(charge.kWh, unit: "kWh"))
                .accessibilityIdentifier("last-charge")
            }
        }
        .buttonStyle(.plain)
    }

    private var vehicleHeader: some View {
        HStack(spacing: 10) {
            let title = store.isDemo ? "Model Y" : "My Tesla"
            if typeSize.isAccessibilitySize {
                Text(store.isDemo ? "Demo data" : title).font(.headline)
                    .accessibilityAddTraits(.isHeader)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(title).font(.title2.weight(.semibold))
                        if store.isDemo { Text("Demo data").font(.caption).foregroundStyle(Color.detailText) }
                    }
                    Text(store.isDemo ? "Demo data" : title).font(.title2.bold())
                }
                .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            if store.isDemo {
                Button { store.disconnect() } label: {
                    Text("Done").font(.body.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44).contentShape(.rect)
                }
            } else {
                refreshButton
            }
            settingsButton
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .buttonStyle(.plain)
        .font(.title3)
    }

    private var settingsButton: some View {
        Button { settings = true } label: {
            Image(systemName: "line.3.horizontal").frame(minWidth: 44, minHeight: 44).contentShape(.rect)
        }
        .accessibilityLabel("Settings")
        .disabled(store.busy || store.fleet?.busy == true)
    }

    @ViewBuilder private var refreshButton: some View {
        if store.isDemo {
            Button { store.disconnect() } label: {
                Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44).contentShape(.rect)
            }
            .accessibilityLabel("Done")
            .accessibilityHint("Leave demo data.")
        } else if store.busy {
            ProgressView().accessibilityLabel("Refreshing").frame(width: 44, height: 44)
        } else {
            Button { Task { await store.refresh(interactive: true) } } label: {
                Image(systemName: "arrow.clockwise").frame(minWidth: 44, minHeight: 44).contentShape(.rect)
            }
            .accessibilityLabel("Refresh")
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { settingsButton }
        ToolbarItem(placement: .topBarTrailing) { refreshButton }
    }

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Landscape()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Atrium Drive").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text("Connect to your TeslaMate server.").foregroundStyle(Color.detailText)
                }

                if store.atriumEnabled {
                    Button { store.showAtrium = true } label: {
                        Label("Sign in with Atrium", systemImage: "person.crop.circle")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Server").font(.subheadline.weight(.medium))
                    TextField("Server address", text: $store.address,
                              prompt: Text(typeSize.isAccessibilitySize ? "Host" : "cars.example.com")
                                  .foregroundStyle(Color.detailText), axis: .vertical)
                        .lineLimit(1...6)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityLabel("Server address")
                        .accessibilityHint("Enter a hostname, such as cars.example.com.")
                        .submitLabel(.go)
                        .onSubmit(connect)
                        .padding(14)
                        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 12))
                }

                VStack(alignment: .leading, spacing: 10) {
                    let picker = Picker("Data source", selection: $store.source) {
                        Text("Standard").tag(Source.standard)
                        Text("History add-on").tag(Source.history)
                    }
                    if typeSize.isAccessibilitySize { picker.pickerStyle(.menu) }
                    else { picker.pickerStyle(.segmented) }
                    Text(store.source == .history
                         ? "Adds trips, charges and trends. Requires the server add-on."
                         : "Current readings. No add-on needed.")
                        .font(.subheadline).foregroundStyle(Color.detailText)
                }

                notice
                VStack(spacing: 8) {
                    Button(action: connect) {
                        Group {
                            if store.busy { ProgressView().accessibilityLabel("Connecting") }
                            else { Text("Connect").fontWeight(.semibold) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .background(Color.primary, in: .rect(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    Button { store.demo() } label: {
                        Text("Try demo").frame(maxWidth: .infinity, minHeight: 46)
                            .contentShape(Rectangle())
                    }
                }
            }
            .disabled(store.busy)
            .padding(22)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func connect() {
        Task { await store.refresh(interactive: true) }
    }

    @ViewBuilder private var notice: some View {
        if let message = store.message {
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.subheadline).accessibilityElement(children: .combine)
                if store.needsSignIn {
                    if store.atriumEnabled {
                        Button("Sign in with Atrium") { store.showAtrium = true }.frame(minHeight: 44)
                    }
                    if !store.usesAtrium {
                        Button(store.atriumEnabled ? "Use Cloudflare" : "Sign in", action: connect).frame(minHeight: 44)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 12))
        }
    }
}

private struct Landscape: View {
    var body: some View {
        Image("Horizon").resizable().scaledToFit().saturation(0.78)
            .clipShape(.rect(cornerRadius: 14)).accessibilityHidden(true)
    }
}

private extension RootView {
    func unitPicker(_ name: String, _ selection: Binding<String>, automatic: String,
                    choices: [String], prefix: String = "") -> some View {
        let inherited = "Automatic (\(prefix)\(automatic))"
        let value = selection.wrappedValue.isEmpty ? inherited : prefix + selection.wrappedValue
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                                 : AnyLayout(HStackLayout(spacing: 8))
        return Menu {
            Picker(name, selection: selection) {
                Text(inherited).tag("")
                ForEach(choices, id: \.self) { Text(prefix + $0).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            layout {
                Text(name).foregroundStyle(.primary)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                HStack(spacing: 5) {
                    Text(value)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .foregroundStyle(Color.detailText)
            }
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(value)")
    }

    var settingsView: some View {
        NavigationStack {
            Form {
                if store.atriumEnabled {
                    Section {
                        if store.usesAtrium && !store.needsSignIn {
                            Label("Signed in with Atrium", systemImage: "person.crop.circle.badge.checkmark")
                        } else {
                            NavigationLink {
                                AtriumSignInView(store: store)
                            } label: {
                                Label("Sign in with Atrium", systemImage: "person.crop.circle")
                            }
                            .disabled(store.busy || store.fleet?.busy == true)
                        }
                    } footer: {
                        Text(store.usesAtrium
                             ? "This iPhone renews your session while you use Drive. Disconnect below to sign out."
                             : "Stay signed in on this iPhone with your Atrium account.")
                    }
                }
                Section("Display units") {
                    unitPicker("Distance", $distanceUnit, automatic: store.reading?.unit ?? "km", choices: ["km", "mi"])
                    unitPicker("Temperature", $temperatureUnit,
                               automatic: store.reading?.vehicle?.temperatureUnit ?? store.archive?.temperatureUnit ?? "C",
                               choices: ["C", "F"], prefix: "°")
                    unitPicker("Tire pressure", $pressureUnit,
                               automatic: store.reading?.vehicle?.pressureUnit ?? "bar", choices: ["bar", "psi"])
                }
                if let connection = store.connection, connection.source == .history,
                   store.reading?.hasArchive == true || connection.historyKey != nil {
                    Section {
                        Toggle("Keep history on this iPhone", isOn: Binding(
                            get: { store.connection?.historyKey != nil },
                            set: { store.keepOffline($0) }
                        ))
                        .disabled(store.busy || store.loadingHistory ||
                                  (connection.historyKey == nil && (store.archive == nil || connection.expires == nil)))
                        if let warning = store.historyMessage { Text(warning).font(.footnote) }
                    } header: {
                        Text("Offline access")
                    } footer: {
                        Text(store.archive == nil ? "Open Trips, Charges or Trends first to load lifetime history."
                             : "Encrypted on this iPhone until sign-in expires or you disconnect. Excludes locations, routes and backups.")
                    }
                }
                if store.connection?.source == .history, store.reading?.hasArchive == true || store.needsSignIn {
                    ReportPreferences(zone: store.reading?.timeZone ?? .current)
                }
                if let connection = store.connection {
                    let history = connection.source == .history
                    Section {
                        LabeledContent("Server", value: connection.host)
                        LabeledContent("Source", value: history ? "History add-on" : "Standard")
                        if let checked = connection.checkedAt {
                            LabeledContent("Last checked", value: checked.formatted(date: .abbreviated, time: .shortened))
                        }
                        Button(history ? "Use Standard" : "Use history add-on") {
                            settings = false
                            Task { await store.refresh(switchingTo: history ? .standard : .history) }
                        }
                        .disabled(store.busy)
                    } header: {
                        Text("Connection")
                    } footer: {
                        Text(history
                             ? "Standard hides history and controls. Any Tesla connection stays linked."
                             : "Requires the optional service on this server. If it’s unavailable, you’ll stay on Standard.")
                    }
                    Section {
                        Button("Disconnect TeslaMate…", role: .destructive) { confirmDisconnect = true }
                            .disabled(store.busy || store.fleet?.busy == true)
                            .accessibilityIdentifier("disconnect-dashboard")
                            .alert("Disconnect TeslaMate?", isPresented: $confirmDisconnect) {
                                Button("Cancel", role: .cancel) {}
                                Button("Disconnect", role: .destructive) {
                                    guard !store.busy, store.fleet?.busy != true else { return }
                                    store.disconnect()
                                    settings = false
                                }
                            } message: {
                                Text("This clears your sign-in, saved readings, report alerts and any offline history on this iPhone. Any Tesla connection on the server stays linked.")
                            }
                    } footer: {
                        if store.fleet != nil {
                            Text("To remove Tesla access, use the connection menu in Controls first.")
                        }
                    }
                }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { settings = false }.disabled(store.busy)
                }
            }
        }
    }
}
