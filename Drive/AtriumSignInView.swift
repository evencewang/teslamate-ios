import SwiftUI

struct AtriumSignInView: View {
    let store: DriveStore
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var failure: String?
    @State private var signingIn = false
    @FocusState private var field: Field?
    private enum Field { case name, password }

    var body: some View {
        Form {
            Section {
                TextField("Username", text: $username, prompt: Text("Username").foregroundStyle(Color.detailText))
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($field, equals: .name)
                    .submitLabel(.next)
                    .onSubmit { field = .password }
                SecureField("Password", text: $password, prompt: Text("Password").foregroundStyle(Color.detailText))
                    .textContentType(.password)
                    .focused($field, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(submit)
            } footer: {
                Text("Use your existing Atrium login. Approve this iPhone once to stay signed in. Your password isn’t saved in Drive.")
                    .foregroundStyle(Color.detailText)
            }
            .disabled(signingIn)
            Section {
                Button(action: submit) {
                    HStack {
                        Spacer()
                        if signingIn { ProgressView().accessibilityLabel("Signing in") }
                        else { Text("Sign in").fontWeight(.semibold) }
                        Spacer()
                    }
                    .frame(minHeight: 44)
                    .foregroundStyle(Color.primary)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(store.busy || signingIn)
            } footer: {
                if let failure { Text(failure).foregroundStyle(Color.primary) }
                else { Text("Vehicle commands still require your approval.").foregroundStyle(Color.detailText) }
            }
        }
        .navigationTitle("Sign in with Atrium")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(signingIn)
        .interactiveDismissDisabled(signingIn)
        .onDisappear { password = "" }
    }

    private func submit() {
        guard !signingIn, !store.busy else { return }
        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            field = .name
            failure = "Enter your Atrium username."
            return
        }
        if password.isEmpty {
            field = .password
            failure = "Enter your Atrium password."
            return
        }
        field = nil
        signingIn = true
        failure = nil
        Task { @MainActor [password] in
            self.password = ""
            defer { signingIn = false }
            do {
                try await store.signInToAtrium(username: username, password: password)
                dismiss()
            } catch {
                failure = (error as? LoginFailure ?? .unavailable).message
            }
        }
    }
}
