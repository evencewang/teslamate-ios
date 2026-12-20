import SwiftUI

@main
struct DriveApp: App {
    @State private var store = DriveStore()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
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
}

struct QuickActionLabel: View {
    let title: String
    let symbol: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stacked = !typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 7)) : AnyLayout(HStackLayout(spacing: 14))
        layout {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .medium))
                .frame(width: 54, height: 54)
                .background(Color(uiColor: .secondarySystemBackground), in: Circle())
                .accessibilityHidden(true)
            Text(title).font(stacked ? .caption.weight(.medium) : .body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: stacked ? .center : .leading)
        .foregroundStyle(.primary)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

struct RootView: View {
    @Bindable var store: DriveStore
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
                let snapshot = reading.displaying(distance: distanceUnit, temperature: temperatureUnit, pressure: pressureUnit)
                TabView(selection: $section) {
                    ForEach(SectionID.allCases, id: \.self) { page in
                        NavigationStack {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    notice
                                    content(page, snapshot, time)
                                }
                                .padding(.horizontal, 20)
                                .padding(.bottom, 18)
                            }
                            .refreshable {
                                if !store.isDemo { await store.refresh(interactive: true) }
                            }
                            .navigationTitle(store.isDemo ? "Demo data" : page.rawValue)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { toolbar }
                        }
                        .id("\(page.rawValue)-\(weekOpens[page, default: 0])")
                        .tabItem { Label(page.rawValue, systemImage: page.icon) }
                        .tag(page)
                    }
                }
            } else {
                NavigationStack { welcome }
            }
        }
        .environment(store)
        .task(id: store.fleet?.wakeRetryAt) {
            guard let fleet = store.fleet, let until = fleet.wakeRetryAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) } catch { return }
            fleet.finishWakeWait(at: until)
        }
        .onChange(of: store.reading == nil) { _, disconnected in
            if disconnected { section = .overview }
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
    }

    @ViewBuilder private func content(_ page: SectionID, _ snapshot: Snapshot, _ checked: Date) -> some View {
        if page == .overview {
            Dashboard(snapshot: snapshot, checkedAt: checked)
            if store.fleet?.awaitingStatus == true {
                Label("Waiting for TeslaMate", systemImage: "clock")
                    .font(.footnote).foregroundStyle(Color.detailText).frame(maxWidth: .infinity)
            }
            quickActions(snapshot)
            if store.source == .standard && !store.isDemo {
                enableHistory
            }
            WeekSummary(snapshot: snapshot, openTrips: { openWeek(.trips) }, openCharges: { openWeek(.charging) })
            if let vehicle = snapshot.vehicle {
                VehicleDetails(snapshot: snapshot, vehicle: vehicle)
            }
            if let odometer = snapshot.odometer {
                OdometerDetails(snapshot: snapshot, reading: odometer)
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
        } else if snapshot.week == nil {
            ContentUnavailableView("History unavailable", systemImage: "wifi.slash",
                                   description: Text("Only the last battery reading is stored offline."))
        } else if page == .trends {
            Trends(snapshot: snapshot)
        } else {
            History(snapshot: snapshot, charging: page == .charging)
        }
    }

    private func openWeek(_ page: SectionID) {
        // An explicit weekly shortcut must not restore a previous trip map or selected day.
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

    @ViewBuilder private func quickActions(_ snapshot: Snapshot) -> some View {
        let signedIn = store.isDemo ? snapshot.week?.isEmpty == false : store.connection?.validToken != nil
        let trip = snapshot.trips?.first
        let charge = snapshot.charges?.first
        if signedIn || trip != nil || charge != nil {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 4))
            layout {
                if signedIn, let fleet = store.fleet, store.isDemo || snapshot.controlsCarID != nil {
                    VehicleControls(snapshot: snapshot, fleet: fleet)
                }
                if signedIn { TripMapView(trip: nil) }
                if let trip {
                    NavigationLink { HistoryDetail(snapshot: snapshot, entry: .trip(trip)) } label: {
                        QuickActionLabel(title: "Last trip", symbol: "road.lanes")
                    }
                    .accessibilityValue(snapshot.tripDistance(trip) ?? "")
                    .accessibilityIdentifier("last-trip")
                }
                if let charge {
                    NavigationLink { HistoryDetail(snapshot: snapshot, entry: .charge(charge)) } label: {
                        QuickActionLabel(title: "Last charge", symbol: "bolt.fill")
                    }
                    .accessibilityValue(quantity(charge.kWh, unit: "kWh"))
                    .accessibilityIdentifier("last-charge")
                }
            }
            .buttonStyle(.plain)
            .padding(.vertical, 7)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Settings", systemImage: "gearshape") { settings = true }
                .disabled(store.busy || store.fleet?.busy == true)
        }
        if store.isDemo {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { store.disconnect() }
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                if store.busy { ProgressView().accessibilityLabel("Refreshing") }
                else {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await store.refresh(interactive: true) }
                    }
                }
            }
        }
    }

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Landscape()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Atrium Drive").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text("Connect to your TeslaMate server.").foregroundStyle(Color.detailText)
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
                    Button("Sign in", action: connect).frame(minHeight: 44)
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
    var settingsView: some View {
        NavigationStack {
            Form {
                Section("Display units") {
                    Picker("Distance", selection: $distanceUnit) {
                        Text("Automatic (\(store.reading?.unit ?? "km"))").tag("")
                        Text("km").tag("km")
                        Text("mi").tag("mi")
                    }
                    Picker("Temperature", selection: $temperatureUnit) {
                        Text("Automatic (°\(store.reading?.vehicle?.temperatureUnit ?? "C"))").tag("")
                        Text("°C").tag("C")
                        Text("°F").tag("F")
                    }
                    Picker("Tire pressure", selection: $pressureUnit) {
                        Text("Automatic (\(store.reading?.vehicle?.pressureUnit ?? "bar"))").tag("")
                        Text("bar").tag("bar")
                        Text("psi").tag("psi")
                    }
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
                                Text("This clears the dashboard session and saved reading on this iPhone. Any Tesla connection on the server stays linked.")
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
                    Button("Done") { settings = false }
                }
            }
        }
    }
}
