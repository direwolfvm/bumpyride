import SwiftUI

// v2.4 R1: Settings › City Reporting.
//
// Everything is set up here ahead of time so that reporting itself is one
// tap: connect a service, give the contact details the city asks for, and
// link report types to the city's request types.

struct CityReportingSettingsView: View {
    @Bindable var store: CityReportStore
    @Bindable var settings: AppSettings

    @State private var connecting: ProviderID?
    @State private var editing: EditorTarget?
    @State private var deleting: ProviderID?
    /// A deletion in flight, so it can't be asked for twice.
    @State private var isDeleting = false
    /// What a deletion had to say: why it failed, or what it left undone.
    @State private var accountNote: String?

    /// `sheet(item:)` wants something Identifiable; a provider isn't.
    private struct ProviderID: Identifiable { let id: String }
    private struct EditorTarget: Identifiable {
        let setup: CityReportSetup
        let isNew: Bool
        var id: UUID { setup.id }
    }

    var body: some View {
        Form {
            Section {
                ForEach(store.providers, id: \.descriptor.id) { provider in
                    providerRow(provider)
                }
            } header: {
                Text("Services")
            } footer: {
                Text("A reporting service files requests with a city for you. Reports are only offered inside the service's area, and nothing is sent until you set up a report below.")
            }

            if store.providers.contains(where: \.isConnected) {
                contactSection
                setupsSection
                Section {
                    NavigationLink {
                        CityReportsListView(store: store)
                    } label: {
                        HStack {
                            Text("Reports")
                            Spacer()
                            if store.openCount > 0 {
                                Text("\(store.openCount) waiting")
                                    .font(.callout).foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("City Reporting")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $connecting) { target in
            if let provider = store.provider(target.id) {
                CityProviderSignInSheet(provider: provider) { email in
                    // A sensible start: the address they just signed in with.
                    if store.contact.email.isEmpty { store.contact.email = email }
                }
            }
        }
        .sheet(item: $editing) { target in
            if let provider = store.provider(target.setup.providerID) {
                CityReportSetupEditor(store: store, provider: provider,
                                      customKinds: settings.customEventKinds,
                                      setup: target.setup, isNew: target.isNew)
            }
        }
        .confirmationDialog("Delete your account?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { target in
            Button("Delete Account", role: .destructive) { delete(target.id) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            if let d = store.provider(target.id)?.descriptor {
                Text("This deletes your \(d.name) account itself, for every app and browser you use it from, not only BumpyRide. Requests already filed stay with the city. It can't be undone.")
            }
        }
        .alert("City Reporting", isPresented: Binding(get: { accountNote != nil }, set: { if !$0 { accountNote = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(accountNote ?? "")
        }
        .task {
            for provider in store.providers where provider.isConnected {
                await provider.refreshServices()
            }
        }
    }

    private func delete(_ providerID: String) {
        guard let provider = store.provider(providerID), !isDeleting else { return }
        isDeleting = true
        Task {
            defer { isDeleting = false }
            do {
                accountNote = try await store.deleteAccount(provider)
            } catch {
                accountNote = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    // MARK: - Services

    @ViewBuilder
    private func providerRow(_ provider: any CityReportProvider) -> some View {
        let d = provider.descriptor
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.name).font(.body.weight(.medium))
                    Text(d.place).font(.caption).foregroundStyle(Color.secondary)
                }
                Spacer()
                if provider.isConnected {
                    Label("Connected", systemImage: "checkmark.circle.fill")
                        .labelStyle(.iconOnly).foregroundStyle(.green)
                } else {
                    Button("Connect") { connecting = ProviderID(id: d.id) }
                        .buttonStyle(.borderedProminent).tint(.teal).controlSize(.small)
                }
            }
            if provider.isConnected {
                if let account = provider.accountLabel {
                    Text("Signed in as \(account)").font(.caption).foregroundStyle(Color.secondary)
                }
                // Borderless, so each is its own tap target inside the row.
                HStack(spacing: 20) {
                    Button("Sign out") {
                        Task { await store.signOut(provider) }
                    }
                    Button(isDeleting ? "Deleting…" : "Delete account…", role: .destructive) {
                        deleting = ProviderID(id: d.id)
                    }
                }
                .font(.caption)
                .buttonStyle(.borderless)
                .disabled(isDeleting)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Contact

    private var contactSection: some View {
        Section {
            TextField("First name", text: $store.contact.firstName)
                .textContentType(.givenName)
            TextField("Last name", text: $store.contact.lastName)
                .textContentType(.familyName)
            TextField("Email", text: $store.contact.email)
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("Phone", text: $store.contact.phone)
                .textContentType(.telephoneNumber)
                .keyboardType(.phonePad)
        } header: {
            Text("Your contact details")
        } footer: {
            Text(store.contact.isComplete
                 ? "Sent with each report, because the city asks who is reporting. Kept in this phone's Keychain until you sign out; BumpyRide's own servers never see them."
                 : "The city asks who is reporting. All four are needed before a report can be sent.")
        }
    }

    // MARK: - Setups

    private var setupsSection: some View {
        Section {
            ForEach(store.setups) { setup in
                Button {
                    editing = EditorTarget(setup: setup, isNew: false)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(setup.triggers.map(\.label).joined(separator: ", "))
                                .font(.body.weight(.medium)).foregroundStyle(Color.primary)
                            Spacer()
                            if !setup.isEnabled {
                                Text("Off").font(.caption).foregroundStyle(Color.secondary)
                            } else if setup.mode == .automatic {
                                Text("Automatic").font(.caption).foregroundStyle(.teal)
                            }
                        }
                        Text("→ \(setup.serviceName)")
                            .font(.caption).foregroundStyle(Color.secondary)
                    }
                }
            }
            .onDelete { offsets in
                for i in offsets { store.deleteSetup(store.setups[i].id) }
            }

            if let provider = store.providers.first(where: \.isConnected) {
                Button {
                    editing = EditorTarget(
                        setup: CityReportSetup(providerID: provider.descriptor.id, serviceCode: "", serviceName: ""),
                        isNew: true)
                } label: {
                    Label("Set up a report", systemImage: "plus.circle.fill")
                }
            }
        } header: {
            Text("Report setups")
        } footer: {
            Text("A setup links report types you log while riding to one of the city's request types, with its questions answered ahead of time. Then reporting is one tap.")
        }
    }
}

/// Sign in to a service, or create the account, with an emailed code.
struct CityProviderSignInSheet: View {
    let provider: any CityReportProvider
    /// Called with the email once signed in.
    let onSignedIn: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var code = ""
    @State private var codeSent = false
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        let d = provider.descriptor
        NavigationStack {
            Form {
                Section {
                    Text(d.blurb)
                        .font(.callout)
                    Link("Privacy policy", destination: d.privacyPolicy)
                        .font(.callout)
                } footer: {
                    Text("BumpyRide sends a report only when you tap Send, or automatically for setups you switch to automatic. Each report carries the location, the time, your answers and your contact details.")
                }

                Section {
                    TextField("Email address", text: $email)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(codeSent || working)
                    if codeSent {
                        TextField("Six-digit code", text: $code)
                            .textContentType(.oneTimeCode)
                            .keyboardType(.numberPad)
                            .font(.body.monospacedDigit())
                    }
                } header: {
                    Text(codeSent ? "Enter the code" : "Sign in or create an account")
                } footer: {
                    Text(codeSent
                         ? "\(d.name) emailed a code to \(email). It's under the button in that email. There's no password."
                         : "\(d.name) will email you a six-digit code. If you don't have an account, this creates one.")
                }

                if let problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(.orange)
                    }
                }

                Section {
                    Button {
                        Task { codeSent ? await verify() : await sendCode() }
                    } label: {
                        HStack {
                            Text(codeSent ? "Sign in" : "Email me a code")
                            if working { Spacer(); ProgressView() }
                        }
                    }
                    // Six digits, or the whole sign-in link pasted from the email.
                    .disabled(working || (codeSent ? (code.filter(\.isNumber).count < 6 && !code.contains("oobCode"))
                                                   : !email.contains("@")))

                    if codeSent {
                        Button("Use a different email") {
                            codeSent = false
                            code = ""
                            problem = nil
                        }
                        .disabled(working)
                    }
                }
            }
            .navigationTitle("Connect \(d.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func sendCode() async {
        working = true
        problem = nil
        defer { working = false }
        do {
            try await provider.sendSignInCode(to: email)
            codeSent = true
        } catch {
            problem = error.localizedDescription
        }
    }

    private func verify() async {
        working = true
        problem = nil
        defer { working = false }
        do {
            try await provider.signIn(email: email, code: code)
            onSignedIn(email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
