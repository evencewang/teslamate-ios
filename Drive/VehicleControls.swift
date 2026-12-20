import SwiftUI
import AuthenticationServices

struct VehicleControls: View {
    let snapshot: Snapshot
    let fleet: FleetStore

    var body: some View {
        NavigationLink {
            ControlsPage(snapshot: snapshot, fleet: fleet)
        } label: {
            QuickActionLabel(title: "Controls", symbol: "slider.horizontal.3")
                .overlay(alignment: .topTrailing) {
                    if fleet.busy {
                        ProgressView().controlSize(.small)
                    } else if fleet.unconfirmed {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Vehicle controls")
        .accessibilityValue(fleet.busy ? "In progress" : fleet.unconfirmed ? "Command unconfirmed" : "")
        .accessibilityIdentifier("vehicle-controls")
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
    @Environment(\.colorScheme) private var scheme

    private var stacked: Bool { size >= .xxLarge }
    private var warning: Color { scheme == .dark ? .orange : Color(red: 0.60, green: 0.26, blue: 0.02) }

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: compact ? 14 : 6))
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
                .font(.footnote.weight(.medium)).foregroundStyle(warning)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(warning.opacity(0.09), in: .rect(cornerRadius: 12))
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
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : stacked || compact ? AnyLayout(HStackLayout(spacing: 5)) : AnyLayout(VStackLayout(spacing: 5))
        return layout {
            if compact && !stacked {
                Image(systemName: icon).foregroundStyle(alert ? warning : Color.detailText)
            } else {
                Label(title, systemImage: icon).font(.caption).foregroundStyle(Color.detailText)
                if stacked && !size.isAccessibilitySize { Spacer(minLength: 4) }
            }
            Text(compact && !stacked && (title == "Windows" || value == "Unknown")
                 ? "\(title) \(value.lowercased())" : value)
                .font(compact ? .footnote.weight(.medium) : .headline)
                .foregroundStyle(alert ? warning : value == "Unknown" ? Color.detailText : Color.primary)
        }
        .frame(maxWidth: compact && !stacked ? nil : .infinity, alignment: stacked ? .leading : .center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("status-" + title.lowercased())
    }
}

private struct ControlsPage: View {
    let snapshot: Snapshot
    let fleet: FleetStore
    @Environment(DriveStore.self) private var store
    @Environment(\.scenePhase) private var phase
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

    init(snapshot: Snapshot, fleet: FleetStore) {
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
                                    Label(statusNote(at: context.date), systemImage: "clock")
                                        .font(.footnote).foregroundStyle(Color.detailText)
                                        .frame(maxWidth: .infinity, alignment: size.isAccessibilitySize ? .leading : .center)
                                        .fixedSize(horizontal: false, vertical: true)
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
                            controls.disabled(waiting)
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
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .disabled(fleet.busy || submitting || fleet.unconfirmed)
                feedback(waiting: waiting, wakeOnHold: wakeOnHold)
            }
        }
        .navigationTitle("Controls").navigationBarTitleDisplayMode(.inline)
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
        .task(id: fleet.sentAt) {
            guard let sent = fleet.sentAt else { return }
            let checks = fleet.waitingForWake ? [8, 20, 40, 58] : [3, 15]
            for seconds in checks {
                let delay = sent.addingTimeInterval(Double(seconds)).timeIntervalSinceNow
                guard delay > 0 else { continue }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard phase == .active, fleet.sentAt == sent else { return }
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
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18).frame(minHeight: 46)
                .background(Color.accentColor.opacity(0.11), in: .rect(cornerRadius: 14))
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
        Image("DriveTop").resizable().scaledToFit().accessibilityHidden(true)
    }

    @ViewBuilder private var phoneSetup: some View {
        car.frame(height: size.isAccessibilitySize ? 160 : 240)
            .padding(.vertical, 12)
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

    @ViewBuilder private var controls: some View {
        if size.isAccessibilitySize {
            car.frame(height: 180)
            compartments
            sides
        } else {
            ZStack {
                car
                compartments.padding(.vertical, 18)
                sides.padding(.vertical, 14)
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 420)
        }
        adjustment(climate: true)
        adjustment(climate: false)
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

    private var compartments: some View {
        VStack(spacing: 8) {
            carButton("frunk", "Frunk", "car.side.front.open", "Open frunk")
            Spacer(minLength: 0)
            carButton("trunk", "Trunk", "car.side.rear.open", "Open or close rear trunk")
        }
    }

    private var sides: some View {
        let row = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 0))
        return VStack(spacing: 8) {
            row {
                carButton("lock", "Lock", "lock.fill", "Lock doors")
                Spacer(minLength: 0)
                carButton("unlock", "Unlock", "lock.open.fill", "Unlock doors")
            }
            Spacer(minLength: 0)
            row {
                carButton("ventWindows", "Vent windows", "arrow.down.to.line", "Vent windows")
                Spacer(minLength: 0)
                carButton("closeWindows", "Close windows", "arrow.up.to.line", "Close windows")
            }
            Spacer(minLength: 0)
            row {
                carButton("flashLights", "Flash", "headlight.high.beam", "Flash lights")
                Spacer(minLength: 0)
                carButton("honk", "Honk", "speaker.wave.2.fill", "Honk horn")
            }
        }
    }

    private func carButton(_ name: String, _ label: String, _ icon: String, _ title: String) -> some View {
        command(name, title) {
            if size.isAccessibilitySize {
                Label(label, systemImage: icon)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .padding(12)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
            } else if name == "frunk" || name == "trunk" {
                Label(label, systemImage: icon)
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .background(.regularMaterial, in: .capsule)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.title3.weight(.medium)).frame(width: 52, height: 52)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .circle)
                    Text(label).font(.caption.weight(.medium))
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 92)
            }
        }
    }

    private func currentSetting(climate: Bool) -> String {
        guard let reading else { return "Unknown" }
        let status = reading.lastKnown
        if climate {
            let temperature = reading.vehicle?.insideC.map { snapshot.temperature($0) }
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
                        Image(systemName: climate ? "fanblades.fill" : "bolt.fill").foregroundStyle(Color.accentColor)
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
                .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 12))
            }
            Divider()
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
                            .background(Color.accentColor.opacity(0.1), in: .rect(cornerRadius: 12))
                    }
                    .layoutPriority(1)
                }
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 18))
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
