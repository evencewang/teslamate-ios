import SwiftUI
import AuthenticationServices

private enum Shortcut: String, Identifiable, CaseIterable {
    case trunks = "Trunks", climate = "Climate", locks = "Locks", windows = "Windows", charging = "Charging"
    var id: Self { self }

    func icon(for status: VehicleStatus) -> String {
        switch self {
        case .locks: status.locked.map { $0 ? "lock.fill" : "lock.open.fill" } ?? "lock"
        case .climate: status.climateOn == true ? "fanblades.fill" : "fanblades"
        case .windows: status.windowsOpen == true ? "window.vertical.open" : "window.vertical.closed"
        case .charging: status.state == "charging" ? "bolt.fill" : "bolt"
        case .trunks:
            status.trunkOpen == true ? "car.side.rear.open" : status.frunkOpen == true ? "car.side.front.open" : "car.side"
        }
    }

    func value(for status: VehicleStatus) -> String {
        switch self {
        case .locks: return status.locked.map { $0 ? "Locked" : "Unlocked" } ?? "Unknown"
        case .windows: return status.windowsOpen.map { $0 ? "Open or vented" : "Closed" } ?? "Unknown"
        case .climate: return status.climateOn.map { $0 ? "On" : "Off" } ?? "Unknown"
        case .charging:
            if status.state == "charging" { return "Charging" }
            return status.pluggedIn.map { $0 ? "Plugged in" : "Unplugged" } ?? "Unknown"
        case .trunks:
            let front = status.frunkOpen.map { $0 ? "open" : "closed" } ?? "unknown"
            let rear = status.trunkOpen.map { $0 ? "open" : "closed" } ?? "unknown"
            return "Frunk \(front), trunk \(rear)"
        }
    }

    func color(for status: VehicleStatus) -> Color {
        switch self {
        case .locks: status.locked == false ? .vehicleWarning : .detailText
        case .windows: status.windowsOpen == true ? .vehicleWarning : .detailText
        case .climate: status.climateOn == true ? .accentColor : .detailText
        case .charging: status.state == "charging" ? .charging : .detailText
        case .trunks: status.frunkOpen == true || status.trunkOpen == true ? .vehicleWarning : .detailText
        }
    }
}

struct VehicleControls: View {
    let snapshot: Snapshot
    let fleet: FleetStore
    @Environment(\.dynamicTypeSize) private var size
    @State private var shortcut: Shortcut?

    var body: some View {
        let status = snapshot.lastKnown
        let layout = size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 0))
                                      : AnyLayout(HStackLayout(spacing: 0))
        layout {
            ForEach(Shortcut.allCases) { item in
                Button { shortcut = item } label: {
                    let label = Label {
                        Text(item.rawValue)
                    } icon: {
                        Image(systemName: item.icon(for: status))
                            .overlay(alignment: .bottomTrailing) {
                                if (item == .locks && status.locked == nil) || (item == .windows && status.windowsOpen == nil) {
                                    Image(systemName: "questionmark.circle.fill")
                                        .font(.caption.bold()).background(Color.driveCanvas, in: Circle())
                                        .offset(x: 5, y: 3)
                                }
                            }
                    }
                    if size >= .xxLarge {
                        label.frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true).contentShape(.rect)
                    } else {
                        label.labelStyle(.iconOnly).font(.system(size: 22, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 60).contentShape(.rect)
                    }
                }
                .foregroundStyle(item.color(for: status))
                .accessibilityLabel(item.rawValue)
                .accessibilityValue("Last known. " + item.value(for: status))
                .accessibilityHint("Opens controls. No command is sent.")
                .accessibilityIdentifier("quick-" + item.rawValue.lowercased())
            }
        }
        .padding(.bottom, 6)
        .disabled(fleet.busy || fleet.unconfirmed)
        .sheet(item: $shortcut) { item in
            NavigationStack {
                ControlsPage(snapshot: snapshot, fleet: fleet, shortcut: item)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { shortcut = nil }.disabled(fleet.busy)
                        }
                    }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled(fleet.busy)
            .coveredWhenInactive()
        }

        VehicleStatusStrip(status: status, compact: true)
            .padding(.vertical, 14).padding(.horizontal, 12)
            .background(Color.primary.opacity(0.055), in: .rect(cornerRadius: 8))
            .padding(.horizontal, -10).padding(.bottom, 9)

        NavigationLink {
            ControlsPage(snapshot: snapshot, fleet: fleet)
        } label: {
            VehicleRow(title: "Controls", symbol: "car.fill",
                       detail: fleet.busy ? "In progress" : fleet.unconfirmed ? "Check command" : nil)
        }
        .accessibilityLabel("Vehicle controls")
        .accessibilityValue(fleet.busy ? "In progress" : fleet.unconfirmed ? "Command unconfirmed" : "")
        .accessibilityIdentifier("vehicle-controls")

        let temperature = snapshot.vehicle?.insideC.map { "Interior " + snapshot.temperature($0) }
        shortcutRow(.climate, symbol: "fanblades.fill", detail: temperature)
        TripMapView(trip: nil)
        let charge = status.state == "charging" ? snapshot.vehicle?.chargeLimit.map { "Limit \($0)%" }
                                                : Shortcut.charging.value(for: status)
        shortcutRow(.charging, symbol: "bolt.fill", detail: charge)
    }

    private func shortcutRow(_ item: Shortcut, symbol: String, detail: String?) -> some View {
        Button { shortcut = item } label: {
            VehicleRow(title: item.rawValue, symbol: symbol, detail: detail)
        }
        .accessibilityIdentifier("row-" + item.rawValue.lowercased())
        .accessibilityHint("Opens controls. No command is sent.")
        .disabled(fleet.busy || fleet.unconfirmed)
    }
}

@MainActor
enum TeslaSignIn {
    static func open(_ url: URL, in session: WebAuthenticationSession) async throws -> URL {
        try await waitForWindow()
        let callback: URL
        if #available(iOS 17.4, *) {
            callback = try await session.authenticate(using: url, callback: .customScheme("atriumdrive"),
                                                       preferredBrowserSession: .ephemeral, additionalHeaderFields: [:])
        } else {
            callback = try await session.authenticate(using: url, callbackURLScheme: "atriumdrive",
                                                       preferredBrowserSession: .ephemeral)
        }
        try await waitForWindow(onTimeout: .approvalInterrupted)
        return callback
    }

    // Face ID and the browser can each finish while the app window is still inactive.
    static func waitForWindow(timeout: Duration = .seconds(3), onTimeout: FleetFailure = .signInPresentation,
                              ready: () -> Bool = {
        UIApplication.shared.applicationState == .active &&
        UIApplication.shared.connectedScenes.contains { scene in
            scene.activationState == .foregroundActive && (scene as? UIWindowScene)?.keyWindow?.isHidden == false
        }
    }) async throws {
        let deadline = ContinuousClock.now + timeout
        repeat {
            try Task.checkCancellation()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw onTimeout
    }
}

struct VehicleStatusStrip: View {
    let status: VehicleStatus
    let compact: Bool
    @Environment(\.dynamicTypeSize) private var size

    private var stacked: Bool { size >= .xxLarge }

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: compact ? 14 : 16))
        VStack(spacing: 7) {
            layout {
                if compact {
                    Text("Last known").font(.caption).foregroundStyle(Color.detailText)
                } else {
                    item("Vehicle", status.powerState, powerIcon)
                }
                item("Locks", status.locked.map { $0 ? "Locked" : "Unlocked" } ?? "Unknown",
                     status.locked == nil ? "questionmark.circle" : status.locked == true ? "lock.fill" : "lock.open.fill",
                     alert: status.locked == false)
                item("Windows", status.windowsOpen.map { $0 ? "Open" : "Closed" } ?? "Unknown",
                     status.windowsOpen == nil ? "questionmark.circle" : status.windowsOpen == true ? "window.vertical.open" : "window.vertical.closed",
                     alert: status.windowsOpen == true)
            }
            let showWindows = !compact && status.windowsOpen == true
            let open = [status.doorsOpen == true ? "Door open" : nil,
                        status.frunkOpen == true ? "Frunk open" : nil,
                        status.trunkOpen == true ? "Trunk open" : nil].compactMap { $0 }
            if showWindows || !open.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        if showWindows {
                            let names = status.openWindows.joined(separator: ", ")
                            Text(names.isEmpty ? "Windows open or vented" : "Open or vented · \(names)")
                        }
                        if !open.isEmpty { Text(open.joined(separator: " · ")) }
                    }
                }
                .multilineTextAlignment(.leading)
                .font(.footnote.weight(.medium)).foregroundStyle(Color.vehicleWarning)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.vehicleWarning.opacity(0.09), in: .rect(cornerRadius: 12))
                .padding(.top, 4)
            }
        }
        .multilineTextAlignment(stacked ? .leading : .center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: stacked ? .leading : .center)
        .privacySensitive()
    }

    private var powerIcon: String {
        switch status.state {
        case "asleep", "suspended", "falling asleep": "moon.fill"
        case "offline": "wifi.slash"
        case "online", "driving", "charging": "car.fill"
        case "updating": "arrow.down.circle"
        default: "questionmark.circle"
        }
    }

    private func item(_ title: String, _ value: String, _ icon: String, alert: Bool = false) -> some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                              : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            if stacked {
                Label(title, systemImage: icon).font(.subheadline).foregroundStyle(Color.detailText)
                if !size.isAccessibilitySize { Spacer(minLength: 4) }
            } else {
                Image(systemName: icon).foregroundStyle(alert ? Color.vehicleWarning : Color.detailText)
            }
            Text(!stacked && (title == "Windows" || value == "Unknown")
                 ? "\(title) \(value.lowercased())" : value)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(alert ? Color.vehicleWarning : value == "Unknown" ? Color.detailText : Color.primary)
        }
        .font(compact ? .footnote.weight(.medium) : .subheadline.weight(.medium))
        .frame(maxWidth: stacked ? .infinity : nil, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("status-" + title.lowercased())
    }
}

private struct ControlsPage: View {
    let shortcut: Shortcut?
    let snapshot: Snapshot
    let fleet: FleetStore
    @Environment(DriveStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.webAuthenticationSession) private var browser
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var size
    @State private var temperature = 210
    @State private var limit: Int
    @State private var review: Review?
    @State private var checkingConnection = true
    @State private var showKey = false
    @State private var keyOpenFailed = false
    @State private var showHelp = false
    @State private var showFingerprint = false
    @State private var pending: Task<Void, Never>?
    private var submitting: Bool { pending != nil }
    private var reading: Snapshot? { store.controlsReading(for: fleet) }

    private var wakeNearStatus: Bool {
        guard fleet.offersWake, !fleet.sleepFailure, let reading else { return false }
        switch reading.lastKnown.state {
        case "online", "driving", "charging", "updating": return false
        default: return true
        }
    }

    private func begin(_ operation: @escaping @MainActor () async -> Void) {
        guard pending == nil, !fleet.busy, !fleet.unconfirmed, reading != nil else { return }
        pending = Task {
            defer { pending = nil }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    init(snapshot: Snapshot, fleet: FleetStore, shortcut: Shortcut? = nil) {
        self.shortcut = shortcut
        self.snapshot = snapshot
        self.fleet = fleet
        let recorded = snapshot.vehicle?.chargeLimit ?? 80
        _limit = State(initialValue: (50...100).contains(recorded) ? recorded : 80)
    }

    private struct Review {
        let action: String
        let title: String
        let value: Int

        var caution: String? {
            switch action {
            case "unlock": "Anyone nearby could enter the vehicle."
            case "trunk": "This can open or close the rear trunk. Check that the car is parked and the area is clear."
            case "frunk": "Check that the car is parked and the hood is clear. Secure the hood before driving."
            case "ventWindows", "closeWindows": "Check that the car is parked and everyone is clear of the windows."
            case "honk": "Check that it’s safe to sound the horn."
            default: nil
            }
        }
    }

    var body: some View {
        TimelineView(.explicit([Date.now, fleet.retryAt, fleet.wakeRetryAt].compactMap { $0 }.sorted())) { clock in
            let waiting = fleet.retryAt.map { $0 > clock.date } ?? false
            let wakeOnHold = fleet.wakeRetryAt.map { $0 > clock.date } ?? false
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 16) {
                        if let reading {
                            VStack(spacing: 8) {
                                VehicleStatusStrip(status: reading.lastKnown, compact: false)
                                TimelineView(.periodic(from: .now, by: 30)) { context in
                                    Text(statusNote(at: context.date))
                                        .font(.footnote).foregroundStyle(Color.detailText)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .multilineTextAlignment(size.isAccessibilitySize ? .leading : .center)
                                        .frame(maxWidth: .infinity, alignment: size.isAccessibilitySize ? .leading : .center)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                        if reading == nil {
                            ContentUnavailableView("Status unavailable", systemImage: "car",
                                                   description: Text("Return to Overview and refresh this vehicle."))
                        } else if checkingConnection && !fleet.isDemo {
                            car.frame(height: 250).padding(.top, 12)
                            ProgressView("Checking this iPhone…")
                        } else if !fleet.isDemo && !fleet.deviceReady {
                            phoneSetup
                        } else if fleet.linked {
                            if wakeNearStatus && !fleet.waitingForWake {
                                wakeButton(onHold: wakeOnHold).disabled(waiting)
                            }
                            if let shortcut {
                                focusedControls(shortcut).disabled(waiting)
                            } else {
                                controls.disabled(waiting)
                            }
                        } else {
                            car.frame(height: 290).padding(.vertical, 16)
                            Button("Connect Tesla", systemImage: "link") {
                                let session = browser
                                begin {
                                    await fleet.connect { try await TeslaSignIn.open($0, in: session) }
                                }
                            }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .accessibilityIdentifier("fleet-connect")
                            .disabled(waiting)
                            Text("Approve access for \(fleet.domain ?? "your server"). Readings stay on TeslaMate.")
                                .font(.subheadline).foregroundStyle(Color.detailText)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .frame(maxWidth: heightClass == .compact ? 920 : 600)
                    .frame(maxWidth: .infinity)
                }
                .background(Color.driveCanvas.ignoresSafeArea())
                .disabled(fleet.busy || submitting || fleet.unconfirmed)
                feedback(waiting: waiting, wakeOnHold: wakeOnHold)
            }
        }
        .navigationTitle(shortcut?.rawValue ?? "Controls").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if !fleet.isDemo {
                ToolbarItem(placement: .topBarTrailing) {
                    if store.busy { ProgressView().accessibilityLabel("Refreshing status") }
                    else {
                        Button("Refresh TeslaMate status", systemImage: "arrow.clockwise") {
                            Task { await store.refreshControls(for: fleet) }
                        }
                        .disabled(fleet.busy || reading == nil)
                        .accessibilityHint("Checks TeslaMate without waking the vehicle.")
                    }
                }
            }
            if fleet.linked, fleet.deviceReady, !fleet.isDemo {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if fleet.offersWake && !wakeNearStatus && !fleet.sleepFailure {
                            Button("Wake vehicle", systemImage: "sunrise.fill") { reviewWake() }
                                .disabled(fleet.retryAt.map { $0 > .now } == true || fleet.wakeRetryAt.map { $0 > .now } == true)
                                .accessibilityIdentifier("fleet-wake-menu")
                        }
                        Button("Virtual key", systemImage: "key") { showKey = true }
                            .accessibilityIdentifier("fleet-key")
                        Divider()
                        Button("Disconnect Tesla", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                            review = Review(action: "disconnect", title: "Disconnect Tesla", value: 0)
                        }
                        .accessibilityIdentifier("fleet-disconnect")
                    } label: {
                        Label("Tesla connection", systemImage: "ellipsis")
                    }
                    .accessibilityIdentifier("fleet-connection")
                    .disabled(!canManage)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { canManage && (showKey || fleet.keyHint != nil) },
            set: { if !$0 { dismissKey() } }
        )) {
            virtualKey.coveredWhenInactive()
        }
        .refreshable { await store.refreshControls(for: fleet) }
        .task {
            guard reading != nil else { return }
            await fleet.loadStatus()
            checkingConnection = false
            if !Task.isCancelled, phase == .active { await store.refreshControls(for: fleet) }
        }
        .task(id: phase) {
            guard !fleet.isDemo, phase == .active else { return }
            if fleet.awaitingStatus { await store.refreshControls(for: fleet) }
            while reading != nil {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await store.refreshControls(for: fleet)
            }
        }
        .onDisappear {
            pending?.cancel()
            review = nil
        }
        .onChange(of: fleet.linked) { _, linked in
            review = nil
            if !linked { dismissKey() }
        }
        .onChange(of: fleet.isDemo) { review = nil }
        .onChange(of: fleet.message) { _, text in
            if let text { AccessibilityNotification.Announcement(text).post() }
        }
        .alert((review?.title ?? "") + "?", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), presenting: review) { item in
            Button("Cancel", role: .cancel) {}
            if item.action == "disconnect" {
                Button("Disconnect", role: .destructive) { begin { await fleet.disconnect() } }
            } else {
                Button(fleet.isDemo ? "Simulate" : item.action == "wake" ? "Wake" : "Send command",
                       role: item.caution == nil ? nil : .destructive) {
                    guard fleet.linked, fleet.retryAt.map({ $0 <= .now }) ?? true else { return }
                    begin { await fleet.send(item.action, value: item.value) }
                }
            }
        } message: { item in
            if item.action == "disconnect" {
                Text("Remove this server’s Tesla grant. To revoke all access, also revoke the app in your Tesla account and remove the virtual key in the car’s Locks settings. TeslaMate stays connected.")
            } else if item.action == "wake" {
                Text(fleet.isDemo ? "This is a simulation. Climate won’t start."
                     : "Tesla may charge for this wake. Allow up to a minute to reconnect. Start climate separately.")
            } else {
                let note = fleet.isDemo ? "This is a simulation." : "Tesla may charge for this command."
                Text([item.caution, note].compactMap { $0 }.joined(separator: " "))
            }
        }
    }

    private func reviewWake() {
        guard fleet.offersWake, reading != nil, !submitting, !fleet.busy, !fleet.unconfirmed,
              fleet.retryAt.map({ $0 > .now }) != true, fleet.wakeRetryAt.map({ $0 > .now }) != true else { return }
        review = Review(action: "wake", title: "Wake vehicle", value: 0)
    }

    private func wakeButton(onHold: Bool) -> some View {
        Button(action: reviewWake) {
            Label(onHold ? "Wait to wake again" : "Wake vehicle", systemImage: onHold ? "clock" : "sunrise.fill")
                .font(.subheadline.weight(.semibold)).tint(.primary)
                .padding(.horizontal, 18).frame(minHeight: 46)
                .foregroundStyle(.primary)
                .background(Color.primary.opacity(0.08), in: .rect(cornerRadius: 9))
                .contentShape(.rect)
        }
        .disabled(onHold || fleet.busy || submitting || fleet.unconfirmed || reading == nil)
        .accessibilityHint(onHold ? "Wait before requesting another wake." : "Opens confirmation. Climate starts separately.")
        .accessibilityIdentifier("fleet-wake")
    }

    private func statusNote(at now: Date) -> String {
        if fleet.isDemo { return "Demo only · Last known" }
        if store.message != nil { return "Last known · Refresh failed" }
        guard let checked = store.checkedAt else { return "Last known · Check unavailable" }
        let age = now.timeIntervalSince(checked) < 60 ? "just now"
            : checked.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        let quiet = reading?.status?.feedAt.map { now.timeIntervalSince($0) > 600 } ?? true
        return quiet ? "Last known · No recent signal · Checked \(age)" : "Last known · Checked \(age)"
    }

    private var car: some View {
        Image("DriveTop").resizable().scaledToFit().allowsHitTesting(false).accessibilityHidden(true)
    }

    @ViewBuilder private var phoneSetup: some View {
        car.frame(height: size.isAccessibilitySize ? 160 : 240).padding(.vertical, 12)
        if fleet.needsSetup {
            Button("Set up this iPhone", systemImage: "faceid") {
                begin { await fleet.setupPhone() }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityIdentifier("fleet-setup")
            Text("Approve each action with Face ID or your passcode. Setup leaves Tesla disconnected.")
                .font(.subheadline).foregroundStyle(Color.detailText)
                .multilineTextAlignment(.center)
        } else {
            let reveal = fleet.awaitingPhoneApproval || showFingerprint
            if let id = fleet.phoneID, let bytes = Data(base64Encoded: id), bytes.count == 32,
               bytes.base64EncodedString() == id {
                if reveal {
                    VStack(spacing: 6) {
                        Text("Match this fingerprint on your Mac")
                            .font(.subheadline).foregroundStyle(Color.detailText)
                        Text(bytes.prefix(6).map { String(format: "%02X", $0) }.joined())
                            .font(.system(.title3, design: .monospaced).weight(.medium))
                            .speechSpellsOutCharacters().privacySensitive()
                            .accessibilityIdentifier("fleet-fingerprint")
                    }
                    .multilineTextAlignment(.center)
                } else {
                    Button { showFingerprint = true } label: {
                        Label("Show iPhone fingerprint", systemImage: "key")
                            .frame(minHeight: 44).contentShape(.rect)
                    }
                    .accessibilityIdentifier("fleet-show-fingerprint")
                }
            }
            Button(reveal ? "Check approval" : "Check connection",
                   systemImage: reveal ? "checkmark.shield" : "arrow.clockwise") {
                begin { await fleet.loadStatus() }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityIdentifier(reveal ? "fleet-check-approval" : "fleet-check-connection")
        }
    }

    @ViewBuilder private func focusedControls(_ shortcut: Shortcut) -> some View {
        switch shortcut {
        case .climate:
            if !size.isAccessibilitySize {
                Image("DriveCabin").resizable().scaledToFit()
                    .scaleEffect(1.32)
                    .frame(maxWidth: .infinity)
                    .containerRelativeFrame(.vertical) { height, _ in min(430, height * 0.52) }
                    .clipped()
                    .allowsHitTesting(false)
                    .mask(LinearGradient(stops: [
                        .init(color: .clear, location: 0), .init(color: .black, location: 0.10),
                        .init(color: .black, location: 0.82), .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom))
                    .accessibilityHidden(true)
            }
            if let vehicle = reading?.vehicle {
                let inside = vehicle.insideC.map { "Cabin " + snapshot.temperature($0) }
                let outside = vehicle.outsideC.map { "Outside " + snapshot.temperature($0) }
                if inside != nil || outside != nil {
                    Text([inside, outside].compactMap { $0 }.joined(separator: "  ·  "))
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.detailText)
                        .monospacedDigit().multilineTextAlignment(.center)
                }
            }
            adjustment(climate: true)
        case .charging:
            if !size.isAccessibilitySize {
                VehiclePortrait().frame(maxWidth: 460).padding(.horizontal, -20)
            }
            if let reading {
                ChargeProgress(snapshot: reading)
                if reading.lastKnown.state == "charging", reading.state == "charging", let finish = reading.vehicle?.finishAt {
                    Text("Expected finish \(finish.formatted(Date.FormatStyle(timeZone: reading.timeZone).hour().minute()))")
                        .font(.subheadline).foregroundStyle(Color.detailText)
                }
            }
            adjustment(climate: false)
        case .locks, .trunks, .windows:
            if !size.isAccessibilitySize, heightClass != .compact {
                car.containerRelativeFrame(.vertical) { height, _ in min(420, height * 0.53) }
            }
            let layout = size >= .xxLarge ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                switch shortcut {
                case .locks: locks
                case .windows: windows
                default: compartments
                }
            }
            .padding(.vertical, 18)
        }
    }

    @ViewBuilder private var diagram: some View {
        if size >= .xxLarge {
            car.frame(height: 184)
            VStack(spacing: 4) {
                locks
                compartments
                windows
                signals
            }
        } else {
            VStack(spacing: 0) {
                frunk
                HStack(alignment: .center, spacing: 0) {
                    VStack(spacing: 0) {
                        lock
                        Spacer(minLength: 4)
                        vent
                        Spacer(minLength: 4)
                        flash
                    }
                    car.layoutPriority(1)
                    VStack(spacing: 0) {
                        unlock
                        Spacer(minLength: 4)
                        close
                        Spacer(minLength: 4)
                        honk
                    }
                }
                .frame(maxWidth: 430)
                .frame(height: heightClass == .compact ? 228 : 312)
                trunk
            }
        }
    }

    @ViewBuilder private var controls: some View {
        let wide = heightClass == .compact && size < .xxLarge
        let layout = wide ? AnyLayout(HStackLayout(spacing: 36)) : AnyLayout(VStackLayout(spacing: 16))
        layout {
            diagram
            VStack(spacing: 16) {
                if !wide { Divider() }
                adjustment(climate: true)
                Divider()
                adjustment(climate: false)
            }
            .frame(maxWidth: .infinity)
        }
        Button { showHelp = true } label: {
            Label("How controls work", systemImage: "info.circle")
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(.rect)
        }
        .accessibilityIdentifier("fleet-help")
        .sheet(isPresented: $showHelp) {
            NavigationStack {
                List {
                    Section("Vehicle status") {
                        Text("TeslaMate shows the last reported state. Refreshing won’t wake the car. Open windows may be vented or fully open.")
                    }
                    if fleet.offersWake {
                        Section("Waking the car") {
                            Text("Choose Wake vehicle, wait for TeslaMate to report Awake, then start climate separately. Nothing retries automatically.")
                        }
                    }
                    Section("Approvals") {
                        Text(fleet.isDemo ? "Demo controls simulate actions on this iPhone." : "Review each action, then approve it on this iPhone. Tesla may charge for a command. Check the car before repeating an unconfirmed action.")
                    }
                    Section("Fast charging") {
                        Text("Cabin climate adjusts the interior. For battery preconditioning, open Charging in the Tesla app if your car supports it.")
                    }
                }
                .navigationTitle("How controls work").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { showHelp = false } }
                }
            }
            .presentationDetents(size.isAccessibilitySize ? [.large] : [.fraction(0.68), .large])
        }
    }

    private var frunk: some View { carButton("frunk", "Frunk", "car.side.front.open", "Open frunk") }
    private var trunk: some View { carButton("trunk", "Trunk", "car.side.rear.open", "Open or close rear trunk") }
    private var lock: some View { carButton("lock", "Lock", "lock", "Lock doors") }
    private var unlock: some View { carButton("unlock", "Unlock", "lock.open", "Unlock doors") }
    private var vent: some View { carButton("ventWindows", "Vent windows", "arrow.down.to.line", "Vent windows") }
    private var close: some View { carButton("closeWindows", "Close windows", "arrow.up.to.line", "Close windows") }
    private var flash: some View { carButton("flashLights", "Flash", "headlight.high.beam", "Flash lights") }
    private var honk: some View { carButton("honk", "Honk", "speaker.wave.2", "Honk horn") }

    @ViewBuilder private var locks: some View { lock; unlock }
    @ViewBuilder private var compartments: some View { frunk; trunk }
    @ViewBuilder private var windows: some View { vent; close }
    @ViewBuilder private var signals: some View { flash; honk }

    private func carButton(_ name: String, _ label: String, _ icon: String, _ title: String) -> some View {
        command(name, title) {
            if size >= .xxLarge {
                Label(label, systemImage: icon)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                    .padding(.vertical, 4)
            } else if shortcut == nil && (name == "frunk" || name == "trunk") {
                Label(label, systemImage: icon)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).frame(minHeight: 48)
            } else {
                VStack(spacing: 7) {
                    Image(systemName: icon).font(.system(size: 25, weight: .regular)).frame(height: 28)
                    Text(label).font(.caption.weight(.medium)).foregroundStyle(Color.detailText)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: shortcut == nil ? 72 : 100)
                .background(Color.primary.opacity(shortcut == nil ? 0 : 0.06), in: .rect(cornerRadius: 12))
            }
        }
    }

    private func currentSetting(climate: Bool) -> String {
        guard let reading else { return "Unknown" }
        let status = reading.lastKnown
        if climate {
            let temperature = shortcut == .climate ? nil : reading.vehicle?.insideC.map { snapshot.temperature($0) }
            return [status.climateOn.map { $0 ? "On" : "Off" } ?? "Unknown", temperature].compactMap { $0 }.joined(separator: " · ")
        }
        let power = reading.state == "charging" ? reading.powerKW.map { quantity($0, unit: "kW") } : nil
        let state = status.state == "charging" ? power ?? "In progress" : status.pluggedIn.map { $0 ? "Plugged in" : "Unplugged" }
        return [reading.battery.map { "\($0)%" }, state ?? "Unknown"].compactMap { $0 }.joined(separator: " · ")
    }

    private func adjustment(climate: Bool) -> some View {
        let kind = climate ? "climate" : "charging"
        let field = climate ? "temperature" : "charge limit"
        let value = climate ? $temperature : $limit
        let newValue = climate ? snapshot.temperature(Double(temperature) / 10) : "\(limit)%"
        let row = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return VStack(alignment: .leading, spacing: 12) {
            row {
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text(climate ? "Climate" : "Charging")
                    } icon: {
                        Image(systemName: climate ? "fanblades.fill" : "bolt.fill").foregroundStyle(Color.detailText)
                    }
                    .font(.headline).accessibilityAddTraits(.isHeader)
                    Text(currentSetting(climate: climate))
                        .font(.subheadline).monospacedDigit().foregroundStyle(Color.detailText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 0) {
                    command(climate ? "climateOn" : "chargeStart", "Start \(kind)") {
                        Text("Start").padding(.horizontal, 12).frame(minWidth: 64, minHeight: 44)
                    }
                    Divider().frame(height: 18)
                    command(climate ? "climateOff" : "chargeStop", "Stop \(kind)") {
                        Text("Stop").padding(.horizontal, 12).frame(minWidth: 64, minHeight: 44)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .font(.subheadline.weight(.semibold))
                .background(Color.primary.opacity(0.065), in: .rect(cornerRadius: 9))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(climate ? "Target temperature" : "Charge limit")
                    .font(.caption.weight(.medium)).foregroundStyle(Color.detailText).accessibilityHidden(true)
                row {
                    Slider(value: Binding(get: { Double(value.wrappedValue) },
                                          set: { value.wrappedValue = Int($0.rounded()) }),
                           in: climate ? 150...280 : 50...100, step: climate ? 5 : 1)
                        .frame(minHeight: 44)
                        .accessibilityLabel(climate ? "Target temperature" : "Charge limit").accessibilityValue(newValue)
                        .accessibilityIdentifier(climate ? "fleet-temperature-stepper" : "fleet-limit-stepper")
                    command(climate ? "temperature" : "chargeLimit", "Set \(field) to \(newValue)", value.wrappedValue) {
                        Text("Set \(newValue)").font(.subheadline.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(Color.accentColor).fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12).frame(minWidth: 98, minHeight: 44)
                            .background(Color.accentColor.opacity(0.09), in: .rect(cornerRadius: 9))
                    }
                    .layoutPriority(1)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func command(_ name: String, _ title: String, _ value: Int = 0,
                         @ViewBuilder label: () -> some View) -> some View {
        Button {
            review = Review(action: name, title: title, value: value)
        } label: {
            label().contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint("Opens a confirmation dialog.")
        .accessibilityIdentifier("fleet-" + name)
    }

    private var canManage: Bool {
        !fleet.isDemo && fleet.deviceReady && fleet.linked && fleet.pairingURL != nil &&
        !fleet.busy && !submitting && !fleet.unconfirmed && reading != nil
    }

    private func dismissKey() {
        showKey = false
        keyOpenFailed = false
        fleet.dismissKeyHint()
    }

    private var virtualKey: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "key.fill").font(.largeTitle).foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(fleet.keyHint == .rejected ? "Tesla didn’t recognize this key" : "Add the key once per car")
                        .font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                    Text(fleet.keyHint == .rejected
                         ? "Check this car’s keys in Tesla. If the key is missing, add it and match the domain below."
                         : "Already added this key? Tap Done. Otherwise, check the car and match this domain in Tesla before accepting.")
                        .foregroundStyle(Color.detailText)
                    if let domain = fleet.domain {
                        Text(domain).font(.body.monospaced()).textSelection(.enabled)
                            .privacySensitive().fixedSize(horizontal: false, vertical: true)
                    }
                    if keyOpenFailed {
                        Text("Couldn’t open Tesla. Check that the Tesla app is installed.").font(.callout)
                    }
                    Button {
                        guard canManage, let url = fleet.pairingURL else { return }
                        openURL(url) { accepted in
                            if accepted { dismissKey() } else { keyOpenFailed = true }
                        }
                    } label: {
                        Label("Open Tesla app", systemImage: "arrow.up.forward.app")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canManage)
                    .accessibilityIdentifier("fleet-pair")
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
            .navigationTitle("Virtual key").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: dismissKey) }
            }
        }
        .presentationDetents(size.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private func feedback(waiting: Bool, wakeOnHold: Bool) -> some View {
        if !checkingConnection && (fleet.busy || submitting || fleet.message != nil || waiting) {
            VStack(spacing: 4) {
                if fleet.busy || submitting {
                    ProgressView().accessibilityLabel("Checking approval")
                } else {
                    if let message = fleet.message { Text(message) }
                    if fleet.sleepFailure && fleet.offersWake && !waiting && reading != nil {
                        wakeButton(onHold: wakeOnHold)
                    }
                    if fleet.unconfirmed {
                        Button { fleet.acknowledge() } label: {
                            Text("Acknowledge").frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
                        }
                    }
                    if waiting, let date = fleet.retryAt {
                        Text("Try again \(date.formatted(date: .abbreviated, time: .standard)).")
                    }
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12).frame(maxWidth: .infinity)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
        }
    }
}
