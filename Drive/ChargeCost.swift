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
    // The server compares the previous total in integer cents before saving.
    var hasWholeCentCost: Bool {
        guard let cost else { return true }
        return cost.isFinite && (cost * 100).rounded() / 100 == cost
    }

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
    @Environment(\.dynamicTypeSize) private var size
    @State private var draft: Draft?

    // Keep the original price for the conflict check even if the dashboard refreshes.
    private struct Draft: Identifiable {
        let charge: Charge
        var id: SessionKey { charge.key }
    }

    var body: some View {
        let layout = size >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            if let total = charge.cost {
                VStack(alignment: .leading, spacing: 5) {
                    Text(cad(total)).font(.title3.weight(.semibold))
                        .accessibilityLabel("Cost").accessibilityValue(cad(total))
                    ChargeRate(charge: charge, total: total, showEnergy: false)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if charge.hasWholeCentCost {
                Button {
                    draft = Draft(charge: charge)
                } label: {
                    Label(charge.cost == nil ? "Add cost" : "Edit cost",
                          systemImage: charge.cost == nil ? "plus.circle.fill" : "pencil")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .layoutPriority(1)
                .disabled(store.busy)
            } else {
                Text("View only. The recorded total includes a fraction of a cent.")
                    .font(.footnote).foregroundStyle(Color.detailText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, charge.cost == nil ? 6 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 16))
        .monospacedDigit()
        .sheet(item: $draft) { draft in
            CostEditor(original: draft.charge).coveredWhenInactive()
        }
    }
}

private struct ChargeRate: View {
    let charge: Charge
    let total: Double?
    let showEnergy: Bool

    var body: some View {
        if let energy = charge.pricingEnergy {
            let basis = "\(energy.label) · \(quantity(energy.kWh, unit: "kWh", precision: 3))"
            if let total, let value = charge.pricePerKWh(total: total) {
                let rate = quantity(value, unit: "CAD/kWh", precision: 4)
                HStack(spacing: 5) {
                    Image(systemName: "bolt.fill").foregroundStyle(Color.accentColor)
                    Text(rate)
                }
                .font(.subheadline.weight(.medium)).monospacedDigit()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Cost per kWh").accessibilityValue(rate)
                .accessibilityHint(showEnergy ? "" : basis)
            }
            if showEnergy {
                Text(basis).font(.footnote).foregroundStyle(Color.detailText)
            }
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
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("CAD").font(.headline).foregroundStyle(Color.detailText)
                        TextField("0.00", text: $input)
                            .font(.largeTitle.weight(.semibold)).monospacedDigit()
                            .keyboardType(.decimalPad).focused($focused)
                            .accessibilityLabel("Total in CAD")
                            .accessibilityIdentifier("charge-cost-input")
                            .disabled(saving)
                    }
                    .padding(.vertical, 6)
                    if !input.isEmpty && cents == nil {
                        Text("Enter 0 to 9999.99 CAD with up to two decimal places.").font(.footnote)
                    }
                    ChargeRate(charge: original, total: total, showEnergy: true)
                } header: {
                    Text("Charge total")
                } footer: {
                    Text(store.isDemo ? "Demo only. Changes reset on exit."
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
