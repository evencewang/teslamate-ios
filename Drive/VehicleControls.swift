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

private struct ControlsPage: View {
    let snapshot: Snapshot
    let fleet: FleetStore
    @Environment(\.webAuthenticationSession) private var browser
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var size
    @State private var temperature = 210
    @State private var limit: Int
    @State private var review: Review?
    @State private var pending: Task<Void, Never>?
    private var submitting: Bool { pending != nil }

    private func begin(_ operation: @escaping @MainActor () async -> Void) {
        guard pending == nil, !fleet.busy, !fleet.unconfirmed else { return }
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
            ScrollView {
                VStack(spacing: 16) {
                    if !fleet.isDemo && !fleet.deviceReady {
                        phoneSetup
                    } else if fleet.linked {
                        if fleet.isDemo {
                            Text("Demo only").font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.detailText)
                        }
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
            .safeAreaInset(edge: .bottom, spacing: 0) { feedback(waiting: waiting) }
        }
        .navigationTitle("Controls").navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .task { await fleet.loadStatus() }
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
                Label(climate ? "Climate" : "Charging", systemImage: climate ? "fanblades.fill" : "bolt.fill")
                    .font(.headline).accessibilityAddTraits(.isHeader)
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
