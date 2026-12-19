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

struct RootView: View {
    @Bindable var store: DriveStore
    @State private var settings = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            if let snapshot = store.reading, let time = store.checkedAt {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        notice
                        if snapshot.week == nil && store.source == .standard {
                            Landscape()
                        }
                        Dashboard(snapshot: snapshot, checkedAt: time)
                    }
                    .padding(.horizontal, 20)
                }
                .refreshable {
                    if !store.isDemo { await store.refresh(interactive: true) }
                }
                .navigationTitle(store.isDemo ? "Demo data" : "Atrium Drive")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if store.isDemo {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { store.disconnect() }
                        }
                    } else {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Connection", systemImage: "gearshape") { settings = true }
                                .disabled(store.busy)
                        }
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
            } else {
                welcome
            }
        }
        .sheet(isPresented: $settings) {
            if let connection = store.connection {
                SettingsView(connection: connection, busy: store.busy, switchSource: { choice in
                    settings = false
                    Task { await store.refresh(switchingTo: choice) }
                }, disconnect: {
                    settings = false
                    store.disconnect()
                })
                .coveredWhenInactive()
            }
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

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Landscape()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Atrium Drive").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text("A read-only view of your TeslaMate data.").foregroundStyle(Color.detailText)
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
                         ? "Adds trips, charging sessions and weekly totals. Requires the server add-on."
                         : "Battery, range and charging status from your existing dashboard.")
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

private struct SettingsView: View {
    let connection: Connection
    let busy: Bool
    let switchSource: (Source) -> Void
    let disconnect: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Server", value: connection.host)
                    LabeledContent("Source", value: connection.source == .history ? "History add-on" : "Standard")
                    if let checked = connection.checkedAt {
                        LabeledContent("Last checked", value: checked.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                Section {
                    let history = connection.source == .history
                    Button(history ? "Use Standard" : "Use history add-on") {
                        switchSource(history ? .standard : .history)
                    }
                    .disabled(busy)
                } footer: {
                    Text(connection.source == .history
                         ? "Standard reads only the TeslaMate dashboard."
                         : "Requires the optional service on this server. If it’s unavailable, you’ll stay on Standard.")
                }
                Section {
                    Button("Disconnect", role: .destructive, action: disconnect)
                        .disabled(busy)
                } footer: {
                    Text("Removes the saved session and last reading from this iPhone.")
                }
            }
            .navigationTitle("Connection").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
