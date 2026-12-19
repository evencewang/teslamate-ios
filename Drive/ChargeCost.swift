import SwiftUI

func cad(_ value: Double) -> String {
    value.formatted(.currency(code: "CAD").presentation(.isoCode).precision(.fractionLength(2)))
}

func chargeCents(_ input: String) -> Int? {
    let text = input.hasPrefix(".") || input.hasPrefix(",") ? "0" + input : input
    guard let parts = text.wholeMatch(of: /([0-9]{1,4})(?:[.,]([0-9]{1,2}))?/),
          let dollars = Int(parts.1) else { return nil }
    let digits = parts.2 ?? ""
    return dollars * 100 + (Int(digits) ?? 0) * (digits.count == 1 ? 10 : 1)
}

extension Charge {
    var pricingEnergy: (label: String, kWh: Double)? {
        if let usedKWh, usedKWh.isFinite, usedKWh > 0 { return ("Grid energy", usedKWh) }
        if let kWh, kWh.isFinite, kWh > 0 { return ("Battery energy", kWh) }
        return nil
    }

    func pricePerKWh(total: Double) -> Double? {
        guard let energy = pricingEnergy else { return nil }
        let rate = total / energy.kWh
        return rate.isFinite ? rate : nil
    }
}

struct ChargeCost: View {
    let charge: Charge
    @Environment(DriveStore.self) private var store
    @State private var draft: Draft?

    // Keep the original price for the conflict check even if the dashboard refreshes.
    private struct Draft: Identifiable {
        let charge: Charge
        var id: SessionKey { charge.key }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if let cost = charge.cost {
                metricRow("Cost", cad(cost))
                ChargeRate(charge: charge, total: cost)
            }
            Button(charge.cost == nil ? "Add cost" : "Edit cost") {
                draft = Draft(charge: charge)
            }
            .frame(minHeight: 44)
            .disabled(store.busy)
        }
        .monospacedDigit()
        .sheet(item: $draft) { draft in
            CostEditor(original: draft.charge).coveredWhenInactive()
        }
    }
}

private struct ChargeRate: View {
    let charge: Charge
    let total: Double?

    var body: some View {
        if let energy = charge.pricingEnergy {
            if let total, let value = charge.pricePerKWh(total: total) {
                metricRow("Cost per kWh", quantity(value, unit: "CAD/kWh", precision: 4))
            }
            Text("\(energy.label) · \(quantity(energy.kWh, unit: "kWh", precision: 3))")
                .font(.footnote).foregroundStyle(Color.detailText)
        } else {
            Text("No energy reading for a per-kWh rate.").font(.footnote).foregroundStyle(Color.detailText)
        }
    }

}

private struct CostEditor: View {
    let original: Charge
    @Environment(DriveStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var input: String
    @State private var saving = false
    @State private var failure: CostFailure?
    @FocusState private var focused: Bool

    init(original: Charge) {
        self.original = original
        _input = State(initialValue: original.cost?.formatted(.number.grouping(.never).precision(.fractionLength(2))) ?? "")
    }

    var body: some View {
        let cents = chargeCents(input)
        let total = cents.map { Double($0) / 100 }
        return NavigationStack {
            Form {
                Section {
                    TextField("Total in CAD", text: $input)
                        .keyboardType(.decimalPad).focused($focused)
                        .accessibilityIdentifier("charge-cost-input")
                        .disabled(saving)
                    if !input.isEmpty && cents == nil {
                        Text("Enter 0 to 9999.99 CAD with up to two decimal places.").font(.footnote)
                    }
                    ChargeRate(charge: original, total: total)
                } header: {
                    Text("Total in CAD")
                } footer: {
                    Text(store.isDemo ? "Demo changes last until you exit the demo."
                         : "Saves this charge’s total to TeslaMate.")
                }
                if let failure {
                    Section {
                        switch failure {
                        case .conflict: Text("This charge changed. Close the editor and refresh before trying again.")
                        case .signIn: Text("Close the editor and sign in again to save a cost.")
                        case .unconfirmed: Text("Save couldn’t be confirmed. Refresh and check the cost before trying again.")
                        case .unavailable: Text("Couldn’t save. Check your connection and try again.")
                        }
                    }
                }
            }
            .navigationTitle(original.cost == nil ? "Add cost" : "Edit cost")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView().accessibilityLabel("Saving") }
                    else {
                        Button("Save") {
                            guard let cents, !saving else { return }
                            saving = true
                            focused = false
                            failure = nil
                            Task {
                                defer { saving = false }
                                do {
                                    try await store.saveCost(original, cents: cents)
                                    dismiss()
                                } catch {
                                    failure = error as? CostFailure ?? .unconfirmed
                                }
                            }
                        }
                        .disabled(store.busy || cents == nil || total == original.cost ||
                                  (failure != nil && failure != .unavailable))
                    }
                }
            }
            .onAppear { focused = true }
        }
        .interactiveDismissDisabled(saving)
    }
}
