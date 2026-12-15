import SwiftUI

// v2.4 R1: one report, set up ahead of time.
//
// The order follows how a rider thinks about it: what I log → what the city
// calls that → the city's questions, answered once → the wording → whether
// to ask me first. Everything the app can know by itself at report time
// (where, when, which report type) is filled in then, not asked here.

struct CityReportSetupEditor: View {
    let store: CityReportStore
    let provider: any CityReportProvider
    let customKinds: [String]
    @State var setup: CityReportSetup
    let isNew: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var problems: [String] = []
    @State private var confirmingDelete = false

    private var service: CityService? {
        provider.services.first { $0.serviceCode == setup.serviceCode }
    }
    private var logic: CityFormLogic { CityFormLogic(questions: service?.questions ?? []) }
    private var check: CityFormLogic.Check { logic.check(setup.answers) }

    /// Every report type that can be linked, in the order the Log sheet
    /// shows them.
    private var allTriggers: [CityReportTrigger] {
        [.closeCall(category: nil)]
            + CloseCallCategory.allCases.map { .closeCall(category: $0.rawValue) }
            + OtherEvent.builtinKinds.map { .builtin(kind: $0.kind) }
            + customKinds.map { .custom(kind: $0) }
    }

    /// A made-up report, to show the wording as the city will read it.
    private var sample: CityReportContext {
        CityReportContext(address: "100 King St", timestamp: Date(),
                          typeLabel: setup.triggers.first?.label ?? "Blocked Lane",
                          latitude: 38.80462, longitude: -77.04017,
                          timeZone: provider.descriptor.timeZone)
    }

    private var canSave: Bool {
        !setup.triggers.isEmpty && service != nil && check.canSave
            && !setup.descriptionTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Why Save is off, in the order a rider would fix it.
    private var saveBlocker: String? {
        if setup.triggers.isEmpty { return "Pick at least one report type under “When I log”." }
        if service == nil { return "Choose the city's request type." }
        if let q = check.missing.first { return "Answer “\(q.text)” to save." }
        if !check.blocking.isEmpty { return "One answer isn't accepted online. Change it to save." }
        if setup.descriptionTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Add a sentence under Additional information." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                triggersSection
                serviceSection
                if let service {
                    questionsSection(service)
                    descriptionSection
                    modeSection
                }
                if !problems.isEmpty {
                    Section {
                        ForEach(problems, id: \.self) { p in
                            Label(p, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout).foregroundStyle(.orange)
                        }
                    } header: {
                        Text("\(provider.descriptor.name) says")
                    }
                }
                if let reason = saveBlocker {
                    Section {
                        Label(reason, systemImage: "info.circle")
                            .font(.callout).foregroundStyle(Color.secondary)
                    }
                }
                if !isNew {
                    Section {
                        Toggle("Use this setup", isOn: $setup.isEnabled)
                        Button("Delete setup", role: .destructive) { confirmingDelete = true }
                    }
                }
            }
            .navigationTitle(isNew ? "New report setup" : "Report setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(!canSave)
                    }
                }
            }
            .confirmationDialog("Delete this setup?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    store.deleteSetup(setup.id)
                    dismiss()
                }
            } message: {
                Text("Reports already sent or waiting are kept.")
            }
            .task { await provider.refreshServices() }
        }
    }

    // MARK: - What I log

    private var triggersSection: some View {
        Section {
            ForEach(allTriggers, id: \.self) { trigger in
                let on = setup.triggers.contains { $0.matches(trigger) }
                let taken = store.setups(linkedTo: trigger, excluding: setup.id)
                Button {
                    if on { setup.triggers.removeAll { $0.matches(trigger) } } else { setup.triggers.append(trigger) }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(trigger == .closeCall(category: nil) ? "Any close call" : trigger.label)
                                .foregroundStyle(Color.primary)
                            if let other = taken.first {
                                Text("Also linked to \(other.serviceName)")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(on ? Color.teal : Color.secondary.opacity(0.5))
                    }
                }
            }
        } header: {
            Text("When I log")
        } footer: {
            Text(customKinds.isEmpty
                 ? "Your own report types, added under Settings › Reportable Events, appear here too."
                 : "Pick every report type that should produce this request.")
        }
    }

    // MARK: - What the city calls it

    private var serviceSection: some View {
        Section {
            NavigationLink {
                CityServicePicker(provider: provider,
                                  hints: setup.triggers.map(\.searchHints),
                                  selected: setup.serviceCode) { chosen in
                    guard chosen.serviceCode != setup.serviceCode else { return }
                    setup.serviceCode = chosen.serviceCode
                    setup.serviceName = chosen.serviceName
                    // A different form: old answers mean nothing on it.
                    setup.answers = CityFormLogic(questions: chosen.questions).defaults()
                    problems = []
                }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(setup.serviceName.isEmpty ? "Choose a request type" : setup.serviceName)
                        .foregroundStyle(setup.serviceName.isEmpty ? Color.secondary : Color.primary)
                    if let text = service?.description, !text.isEmpty {
                        Text(text).font(.caption).foregroundStyle(Color.secondary).lineLimit(3)
                    }
                }
            }
            if !setup.serviceCode.isEmpty, service == nil {
                Label(provider.servicesProblem ?? "\(provider.descriptor.place) no longer offers this request type. Choose another.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
        } header: {
            Text("File this with \(provider.descriptor.shortName)")
        }
    }

    // MARK: - The city's questions

    @ViewBuilder
    private func questionsSection(_ service: CityService) -> some View {
        let questions = logic.visibleQuestions(setup.answers)
        if !questions.isEmpty {
            Section {
                ForEach(questions) { q in
                    questionRow(q)
                }
            } header: {
                Text("The city's questions")
            } footer: {
                Text("Answered once, here. Every report from this setup carries these answers.")
            }
        }
        if let banner = service.banners?.first, !banner.isEmpty {
            Section {
                Label(banner, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(Color.secondary)
            }
        }
    }

    @ViewBuilder
    private func questionRow(_ q: CityQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(q.text + (q.required ? "" : " (optional)"))
                .font(.callout.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            // Save stays off until these are answered; say which.
            if check.missing.contains(where: { $0.key == q.key }) {
                Label("The city requires an answer", systemImage: "asterisk")
                    .font(.caption).foregroundStyle(.orange)
            }
            switch q.input {
            case .single:
                Picker("Answer", selection: Binding(
                    get: { if case .single(let s) = setup.answers[q.key] { s } else { "" } },
                    set: { set(q.key, $0.isEmpty ? nil : .single($0)) }
                )) {
                    Text("Choose…").tag("")
                    ForEach(q.choosableOptions, id: \.value) { Text($0.value).tag($0.value) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            case .multiple:
                let chosen: [String] = { if case .multiple(let s) = setup.answers[q.key] { s } else { [] } }()
                ForEach(q.choosableOptions, id: \.value) { option in
                    Toggle(option.value, isOn: Binding(
                        get: { chosen.contains(option.value) },
                        set: { on in
                            let next = on ? chosen + [option.value] : chosen.filter { $0 != option.value }
                            set(q.key, next.isEmpty ? nil : .multiple(next))
                        }))
                        .font(.callout)
                }
            case .dateTime:
                // The app knows this one by itself.
                Label("Filled in with the time of each report", systemImage: "clock.badge.checkmark")
                    .font(.callout).foregroundStyle(.teal)
            case .text:
                TextField("Answer (you can use [address])", text: Binding(
                    get: { if case .text(let s) = setup.answers[q.key] { s } else { "" } },
                    set: { set(q.key, $0.isEmpty ? nil : .text($0)) }
                ), axis: .vertical)
                    .lineLimit(1...4)
            }
            ForEach(check.blocking.filter { $0.question == q.key }, id: \.self) { m in
                Label("The city doesn't take this answer online. \(m.text)", systemImage: "xmark.octagon.fill")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach((check.advisories + check.info).filter { $0.question == q.key }, id: \.self) { m in
                Label(m.text, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private func set(_ key: String, _ answer: CityStoredAnswer?) {
        setup.answers[key] = answer
        problems = []
    }

    // MARK: - The wording

    private var descriptionSection: some View {
        let filled = CityReportTemplate.fill(setup.descriptionTemplate, sample)
        let limit = provider.descriptor.textLimit
        return Section {
            TextField("What should the report say?", text: $setup.descriptionTemplate, axis: .vertical)
                .lineLimit(3...8)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(CityReportTemplate.tokens, id: \.token) { t in
                        Button(t.token) {
                            let needsSpace = !(setup.descriptionTemplate.isEmpty || setup.descriptionTemplate.hasSuffix(" "))
                            setup.descriptionTemplate += (needsSpace ? " " : "") + t.token
                        }
                        .font(.caption.monospaced())
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Insert \(t.meaning)")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("For example").font(.caption.weight(.semibold)).foregroundStyle(Color.secondary)
                Text(filled).font(.callout).foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if filled.count > limit {
                Label("The city's form keeps \(limit) characters. This is \(filled.count).", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        } header: {
            Text("Additional information")
        } footer: {
            Text("The words in brackets are filled in for each report: the nearest address, when you logged it, and which report type it was. The location itself is always sent.")
        }
    }

    // MARK: - Ask first, or not

    private var modeSection: some View {
        Section {
            Picker("When I log one", selection: $setup.mode) {
                Text("Ask me first").tag(CityReportSetup.Mode.ask)
                Text("Send automatically").tag(CityReportSetup.Mode.automatic)
            }
        } footer: {
            Text(setup.mode == .ask
                 ? "A Send button appears for a few seconds after you log one. Reports you don't send wait on the ride's summary."
                 : "Sent \(Int(CityReportStore.automaticDelay)) seconds after you log one, unless you tap Undo. Each one is a real request to \(provider.descriptor.place) under your name. If the service flags a repeat or a limit, the report waits for you instead.")
        }
    }

    // MARK: - Save

    /// Checked twice: by the form's rules here, and then by the service
    /// itself with a made-up report, so a setup that the city's form would
    /// refuse is caught now rather than on the trail.
    private func save() async {
        saving = true
        defer { saving = false }
        let answers = logic.payload(setup.answers, sample)
        let description = CityReportTemplate.fill(setup.descriptionTemplate, sample)
        do {
            let found = try await provider.problems(serviceCode: setup.serviceCode, answers: answers, description: description)
            guard found.isEmpty else {
                problems = found
                return
            }
        } catch let error as CityReportError where error.isTransient {
            // Offline: save it. The service checks every report anyway.
        } catch {
            problems = [error.localizedDescription]
            return
        }
        // Answers to questions no longer showing have no business riding along.
        let visible = Set(logic.visibleQuestions(setup.answers).map(\.key))
        setup.answers = setup.answers.filter { visible.contains($0.key) }
        store.saveSetup(setup)
        dismiss()
    }
}

/// Choose the city's request type. With report types already picked, the
/// ones that look like a match come first: "Scooter" finds "Scooters and
/// Dockless Mobility" without a search.
struct CityServicePicker: View {
    let provider: any CityReportProvider
    let hints: [String]
    let selected: String
    let onChoose: (CityService) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let all = provider.services
        let q = query.trimmingCharacters(in: .whitespaces)
        List {
            if all.isEmpty {
                ContentUnavailableView("No request types yet", systemImage: "arrow.triangle.2.circlepath",
                    description: Text(provider.servicesProblem ?? "Loading \(provider.descriptor.place)'s form…"))
            } else if q.isEmpty {
                let suggested = all
                    .map { ($0, hints.map($0.relevance(to:)).max() ?? 0) }
                    .filter { $0.1 > 0 }
                    .sorted { ($0.1, $0.0.popularity) > ($1.1, $1.0.popularity) }
                    .prefix(4).map(\.0)
                if !suggested.isEmpty {
                    Section("Suggested for what you picked") { rows(Array(suggested)) }
                }
                Section("All request types") {
                    rows(all.sorted { $0.serviceName.localizedCaseInsensitiveCompare($1.serviceName) == .orderedAscending })
                }
            } else {
                let found = all.map { ($0, $0.relevance(to: q)) }.filter { $0.1 > 0 }
                    .sorted { ($0.1, $0.0.popularity) > ($1.1, $1.0.popularity) }.map(\.0)
                if found.isEmpty {
                    ContentUnavailableView.search(text: q)
                } else {
                    rows(found)
                }
            }
        }
        .searchable(text: $query, prompt: "Search request types")
        .navigationTitle("Request type")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func rows(_ services: [CityService]) -> some View {
        ForEach(services) { s in
            Button {
                onChoose(s)
                dismiss()
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.serviceName).foregroundStyle(Color.primary)
                        if let text = s.description, !text.isEmpty {
                            Text(text).font(.caption).foregroundStyle(Color.secondary).lineLimit(2)
                        }
                    }
                    Spacer()
                    if s.serviceCode == selected {
                        Image(systemName: "checkmark").foregroundStyle(.teal)
                    }
                }
            }
        }
    }
}
