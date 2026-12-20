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
            if !compact, status.windowsOpen == true {
                let names = status.openWindows.joined(separator: ", ")
                Text(names.isEmpty ? "Open includes vented windows" : "Open or vented · \(names)")
                    .font(.footnote.weight(.medium)).foregroundStyle(warning)
            }
            let open = [status.doorsOpen == true ? "Door open" : nil,
                        status.frunkOpen == true ? "Frunk open" : nil,
                        status.trunkOpen == true ? "Trunk open" : nil].compactMap { $0 }
            if !open.isEmpty {
                Label(open.joined(separator: " · "), systemImage: "exclamationmark.triangle")
                    .font(.footnote.weight(.medium)).foregroundStyle(warning)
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
    @State private var pending: Task<Void, Never>?
    private var submitting: Bool { pending != nil }
    private var reading: Snapshot? { store.controlsReading(for: fleet) }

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
        TimelineView(.explicit([Date.now, fleet.retryAt ?? .distantFuture].sorted())) { clock in
            let waiting = fleet.retryAt.map { $0 > clock.date } ?? false
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 16) {
                        if let reading {
                            VStack(spacing: 8) {
                                VehicleStatusStrip(status: reading.lastKnown, compact: false)
                                TimelineView(.periodic(from: .now, by: 30)) { context in
                                    Text(statusNote(at: context.date))
                                        .font(.footnote).foregroundStyle(Color.detailText)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                        if reading == nil {
                            ContentUnavailableView("Status unavailable", systemImage: "car",
                                                   description: Text("Return to Overview and refresh this vehicle."))
                        } else if !fleet.isDemo && !fleet.deviceReady {
                            phoneSetup
                        } else if fleet.linked {
                            if fleet.requiresPairing { pairKey }
                            controls.disabled(waiting)
                            if !fleet.isDemo {
                                if !fleet.requiresPairing { pairKey }
                                Button("Disconnect Tesla", role: .destructive) {
                                    review = Review(action: "disconnect", title: "Disconnect Tesla", value: 0)
                                }
                                .frame(minHeight: 44)
                                .accessibilityIdentifier("fleet-disconnect")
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
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .disabled(fleet.busy || submitting || fleet.unconfirmed)
                feedback(waiting: waiting)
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
        }
        .refreshable { await store.refreshControls(for: fleet) }
        .task {
            guard reading != nil else { return }
            await fleet.loadStatus()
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
            guard let sent = fleet.sentAt, sent.timeIntervalSinceNow > -20 else { return }
            for seconds in [3, 12] {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard phase == .active else { return }
                await store.refreshControls(for: fleet)
            }
        }
        .onDisappear {
            pending?.cancel()
            review = nil
        }
        .onChange(of: fleet.linked) { review = nil }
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
                Button(fleet.isDemo ? "Simulate" : "Send command", role: item.caution == nil ? nil : .destructive) {
                    guard fleet.linked, fleet.retryAt.map({ $0 <= .now }) ?? true else { return }
                    begin { await fleet.send(item.action, value: item.value) }
                }
            }
        } message: { item in
            if item.action == "disconnect" {
                Text("Remove this server’s Tesla grant. To revoke all access, also revoke the app in your Tesla account and remove the virtual key in the car’s Locks settings. TeslaMate stays connected.")
            } else {
                let note = fleet.isDemo ? "This is a simulation." : "Tesla may charge for this command."
                Text([item.caution, note].compactMap { $0 }.joined(separator: " "))
            }
        }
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
        } else if let id = fleet.phoneID, let bytes = Data(base64Encoded: id), bytes.count == 32 {
            VStack(spacing: 6) {
                Text("Match this fingerprint on your Mac")
                    .font(.subheadline).foregroundStyle(Color.detailText)
                Text(bytes.prefix(6).map { String(format: "%02X", $0) }.joined())
                    .font(.system(.title3, design: .monospaced).weight(.medium))
                    .speechSpellsOutCharacters()
                    .privacySensitive()
            }
            .multilineTextAlignment(.center)
            Button("Check approval", systemImage: "checkmark.shield") {
                begin { await fleet.loadStatus() }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityIdentifier("fleet-check-approval")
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
        Text("Fast-charge preconditioning is in the Tesla app under Charging, if supported.")
            .font(.footnote).foregroundStyle(Color.detailText)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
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

    private func adjustment(climate: Bool) -> some View {
        let kind = climate ? "climate" : "charging"
        let field = climate ? "temperature" : "charge limit"
        let value = climate ? $temperature : $limit
        let newValue = climate ? snapshot.temperature(Double(temperature) / 10) : "\(limit)%"
        let row = size >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return VStack(spacing: 6) {
            row {
                VStack(alignment: .leading, spacing: 3) {
                    Label(climate ? "Climate" : "Charging", systemImage: climate ? "fanblades.fill" : "bolt.fill")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    if let status = reading?.lastKnown {
                        let value = climate ? status.climateOn.map { $0 ? "On" : "Off" }
                            : status.state == "charging" ? "In progress" : status.pluggedIn.map { $0 ? "Plugged in" : "Unplugged" }
                        Text(value ?? "Unknown").font(.footnote).foregroundStyle(Color.detailText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    command(climate ? "climateOn" : "chargeStart", "Start \(kind)") {
                        Image(systemName: "play.fill").frame(width: 44, height: 44)
                    }
                    command(climate ? "climateOff" : "chargeStop", "Stop \(kind)") {
                        Image(systemName: "stop.fill").frame(width: 44, height: 44)
                    }
                }
                .font(.body.weight(.medium))
                .background(Color(uiColor: .tertiarySystemFill), in: .capsule)
            }
            row {
                Slider(value: Binding(get: { Double(value.wrappedValue) },
                                      set: { value.wrappedValue = Int($0.rounded()) }),
                       in: climate ? 150...280 : 50...100, step: climate ? 5 : 1)
                    .frame(minHeight: 44)
                    .accessibilityLabel("New \(field)").accessibilityValue(newValue)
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
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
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

    @ViewBuilder private var pairKey: some View {
        if let url = fleet.pairingURL {
            VStack(spacing: 6) {
                Button("Pair virtual key", systemImage: "key") { openURL(url) }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("fleet-pair")
                if fleet.requiresPairing {
                    Text("Check the car and \(fleet.domain ?? "the domain") in the Tesla app before pairing.")
                        .font(.subheadline).foregroundStyle(Color.detailText)
                        .multilineTextAlignment(.center)
                }
            }
        }
    }

    @ViewBuilder private func feedback(waiting: Bool) -> some View {
        if fleet.busy || submitting || fleet.message != nil || waiting {
            VStack(spacing: 4) {
                if fleet.busy || submitting {
                    ProgressView().accessibilityLabel("Checking approval")
                } else {
                    if let message = fleet.message { Text(message) }
                    if fleet.unconfirmed {
                        Button("Acknowledge") { fleet.acknowledge() }
                            .frame(minHeight: 44)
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
