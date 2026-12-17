import Foundation
import Observation

// v2.4 R1: the reporting layer's state and the one pipeline that files.
//
// Owns the rider's setups, their contact details, and every city report
// from the moment a linked report type is logged to the city's case number.
//
// Three rules hold everything else up:
//
// 1. **Nothing is sent that the rider didn't ask for.** In "ask" mode a
//    report waits until it is tapped. In "automatic" mode setting it up was
//    the asking, and it still waits out the Undo window. A warning from the
//    service (a likely repeat, a daily limit) is never acknowledged on the
//    rider's behalf, in either mode.
// 2. **A report is filed once.** The service's handle for a prepared report
//    is saved before it is sent, so a crash or a relaunch resumes that
//    report instead of preparing a second.
// 3. **The service decides.** The app fills in and offers; the service's
//    checks are the ones that count, and its words are shown as written.

@Observable
final class CityReportStore {
    let providers: [any CityReportProvider]

    private(set) var setups: [CityReportSetup] = []
    private(set) var drafts: [CityReportDraft] = []
    /// Kept in the Keychain, never in a file or in iCloud.
    var contact: CityContact {
        didSet {
            guard contact != oldValue else { return }
            // Emptied means gone: no item left behind holding four blanks.
            CityKeychain.write(Self.contactKey, contact == CityContact() ? nil
                               : (try? JSONEncoder().encode(contact)).flatMap { String(data: $0, encoding: .utf8) })
        }
    }

    /// The report the ride screen is offering right now, if any.
    private(set) var offerID: UUID?

    /// How long an automatic report waits before it goes. A little longer
    /// than the 5 s Undo banner, so an undone tap is always caught first.
    static let automaticDelay: TimeInterval = 7

    nonisolated private static let log = DebugLog(category: "cityreport")
    private static let contactKey = "contact"

    @ObservationIgnored private var polls: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var offerGeneration = 0

    /// `directory` is where setups and drafts are kept; the default is the
    /// app's own. Tests pass a scratch folder.
    init(providers: [any CityReportProvider], directory: URL? = nil) {
        self.providers = providers
        self.directory = directory ?? Self.defaultDirectory
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        contact = CityKeychain.read(Self.contactKey)
            .flatMap { try? JSONDecoder().decode(CityContact.self, from: Data($0.utf8)) } ?? CityContact()
        setups = Self.load([CityReportSetup].self, from: setupsFile) ?? []
        drafts = Self.load([CityReportDraft].self, from: draftsFile) ?? []
    }

    func provider(_ id: String) -> (any CityReportProvider)? {
        providers.first { $0.descriptor.id == id }
    }

    // MARK: - Leaving a service

    /// Sign out of a service. With the last sign-in go the contact details:
    /// they are the rider's name, email and phone, and "signed out" must
    /// not leave them on the phone for whoever signs in next. Setups and
    /// the list of reports stay, so signing back in picks up where it was.
    func signOut(_ provider: any CityReportProvider) async {
        await provider.signOut()
        forgetContactIfSignedOut()
    }

    /// Delete the rider's account at a service (see the protocol). Reports
    /// already filed stay with the city, and stay listed here with their
    /// case numbers: they are the rider's record of what was sent.
    func deleteAccount(_ provider: any CityReportProvider) async throws -> String? {
        let note = try await provider.deleteAccount()
        forgetContactIfSignedOut()
        return note
    }

    private func forgetContactIfSignedOut() {
        if !providers.contains(where: \.isConnected) { contact = CityContact() }
    }

    // MARK: - Persistence

    /// Application Support, this device only: a draft holds a location and
    /// has no business in iCloud Drive beside the ride files.
    private static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "CityReporting", directoryHint: .isDirectory)
    }
    @ObservationIgnored private let directory: URL
    private var setupsFile: URL { directory.appending(path: "setups.json") }
    private var draftsFile: URL { directory.appending(path: "drafts.json") }

    private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(T.self, from: data)
    }

    private static func save(_ value: some Encodable, to url: URL) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(value) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saveDrafts() { Self.save(drafts, to: draftsFile) }

    // MARK: - Setups

    func saveSetup(_ setup: CityReportSetup) {
        if let i = setups.firstIndex(where: { $0.id == setup.id }) { setups[i] = setup } else { setups.append(setup) }
        Self.save(setups, to: setupsFile)
    }

    func deleteSetup(_ id: UUID) {
        setups.removeAll { $0.id == id }
        Self.save(setups, to: setupsFile)
    }

    /// Report types already linked by another setup, so the editor can say
    /// so: one tap producing two city requests is rarely what was meant.
    func setups(linkedTo trigger: CityReportTrigger, excluding id: UUID) -> [CityReportSetup] {
        setups.filter { $0.id != id && $0.isTriggered(by: trigger) }
    }

    // MARK: - Events in

    /// A linked report type was logged. Makes one draft per matching setup
    /// and, for the first, offers it on the ride screen.
    func eventLogged(_ event: CityReportableEvent) {
        let matches = setups.filter { setup in
            guard setup.isEnabled, event.triggers.contains(where: setup.isTriggered(by:)),
                  let p = provider(setup.providerID), p.isConnected else { return false }
            // The geofence: outside the service's area nothing is offered.
            return p.descriptor.area.contains(latitude: event.latitude, longitude: event.longitude)
        }
        // A close call is logged first and categorised a moment later; both
        // arrive here. One draft per setup per event, whichever came first.
        let fresh = matches.filter { setup in
            !drafts.contains { $0.eventID == event.id && $0.setupID == setup.id }
        }
        // ...and a draft made at the tap learns its category once there is
        // one, while it is still unsent.
        for i in drafts.indices where drafts[i].eventID == event.id && drafts[i].isOpen && drafts[i].attemptToken == nil {
            drafts[i].typeLabel = event.typeLabel
        }
        guard !fresh.isEmpty else { return saveDrafts() }
        for setup in fresh {
            let draft = CityReportDraft(
                eventID: event.id, setupID: setup.id, providerID: setup.providerID,
                serviceCode: setup.serviceCode, serviceName: setup.serviceName,
                answers: setup.answers, descriptionTemplate: setup.descriptionTemplate,
                typeLabel: event.typeLabel, timestamp: event.timestamp,
                latitude: event.latitude, longitude: event.longitude,
                automatic: setup.mode == .automatic)
            drafts.append(draft)
            Self.log.info("draft created for \(event.typeLabel) -> \(setup.serviceName) (\(setup.mode.rawValue))")
            if draft.automatic { scheduleAutomaticSend(draft.id) }
        }
        saveDrafts()
        if let first = drafts.last(where: { $0.eventID == event.id && $0.isOpen }) { offer(first.id) }
    }

    /// The rider tapped Undo. Anything not yet sent for that event goes;
    /// what was already sent is a real request and stays on the record.
    func eventUndone(_ eventID: UUID) {
        let doomed = drafts.filter { $0.eventID == eventID && ($0.isOpen || $0.state == .sending && $0.attemptToken == nil) }
        guard !doomed.isEmpty else { return }
        let ids = Set(doomed.map(\.id))
        drafts.removeAll { ids.contains($0.id) }
        if let offerID, ids.contains(offerID) { self.offerID = nil }
        saveDrafts()
    }

    private func scheduleAutomaticSend(_ id: UUID) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.automaticDelay))
            guard let self, let draft = self.drafts.first(where: { $0.id == id }), draft.state == .waiting else { return }
            await self.send(id)
        }
    }

    // MARK: - The ride screen's offer

    private func offer(_ id: UUID) {
        offerID = id
        offerGeneration += 1
        let generation = offerGeneration
        Task { [weak self] in
            // Long enough to tap at a light; short enough not to sit over
            // the map. An unsent offer is not lost, it waits in the list.
            try? await Task.sleep(for: .seconds(20))
            guard let self, self.offerGeneration == generation else { return }
            self.offerID = nil
        }
    }

    func clearOffer() { offerID = nil }

    func draft(_ id: UUID?) -> CityReportDraft? {
        guard let id else { return nil }
        return drafts.first { $0.id == id }
    }

    func drafts(forEvents ids: Set<UUID>) -> [CityReportDraft] {
        drafts.filter { ids.contains($0.eventID) && $0.state != .dismissed }
            .sorted { $0.timestamp < $1.timestamp }
    }

    /// Reports still waiting on the rider.
    var openCount: Int { drafts.filter(\.isOpen).count }

    // MARK: - Out to the city

    private func update(_ id: UUID, _ change: (inout CityReportDraft) -> Void) {
        guard let i = drafts.firstIndex(where: { $0.id == id }) else { return }
        change(&drafts[i])
        saveDrafts()
    }

    private func hold(_ id: UUID, _ note: String, acknowledge: Bool = false) {
        update(id) {
            $0.state = .held
            $0.note = note
            $0.needsAcknowledgement = acknowledge
        }
        Self.log.notice("draft held: \(note)")
    }

    func dismiss(_ id: UUID) {
        update(id) { if $0.isOpen { $0.state = .dismissed } }
        if offerID == id { offerID = nil }
    }

    /// Send every open report in a set that doesn't need a decision first.
    func sendAll(_ ids: [UUID]) async {
        for id in ids {
            guard let d = draft(id), d.isOpen, !d.needsAcknowledgement else { continue }
            await send(id)
        }
    }

    /// File one report. `acknowledging` is the rider saying they have read
    /// the service's warning on a held report and still mean to send it; it
    /// is only ever true from a tap on that report.
    func send(_ id: UUID, acknowledging: Bool = false) async {
        guard let draft = draft(id), draft.isOpen,
              let provider = provider(draft.providerID) else { return }
        guard provider.isConnected else {
            return hold(id, "Sign in to \(provider.descriptor.name) under Settings › City Reporting to send this.")
        }
        guard contact.isComplete else {
            return hold(id, "Add your name, email and phone under Settings › City Reporting. The city asks for them.")
        }
        // A warning must be answered by the rider, on this report.
        if draft.needsAcknowledgement, !acknowledging { return }

        update(id) { $0.state = .sending }
        do {
            let token: String
            if let existing = draft.attemptToken {
                // Already prepared (a warning since accepted, or a send that
                // didn't get through): send that same report. Preparing
                // another is how one tap becomes two city requests.
                token = existing
            } else {
                let address = try await provider.nearestAddress(latitude: draft.latitude, longitude: draft.longitude)
                let ctx = CityReportContext(address: address, timestamp: draft.timestamp, typeLabel: draft.typeLabel,
                                            latitude: draft.latitude, longitude: draft.longitude,
                                            timeZone: provider.descriptor.timeZone)
                let service = provider.services.first { $0.serviceCode == draft.serviceCode }
                // Without the form (never loaded, or the type was retired)
                // there are no questions to decide visibility by; send the
                // answers as saved and let the service judge.
                let logic = CityFormLogic(questions: service?.questions ?? [])
                var answers = logic.payload(draft.answers, ctx)
                if service == nil {
                    for (k, v) in draft.answers where answers[k] == nil {
                        if case .single(let s) = v { answers[k] = .string(s) }
                    }
                }
                let description = String(CityReportTemplate.fill(draft.descriptionTemplate, ctx)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(provider.descriptor.textLimit))
                let prepared = try await provider.prepare(CitySubmission(
                    serviceCode: draft.serviceCode, serviceName: draft.serviceName, address: address,
                    latitude: draft.latitude, longitude: draft.longitude,
                    description: description, answers: answers))
                // Saved before anything is sent: from here a relaunch
                // resumes this report.
                update(id) {
                    $0.attemptToken = prepared.token
                    $0.address = address
                }
                switch prepared.verdict {
                case .refused:
                    update(id) { $0.attemptToken = nil }
                    return hold(id, prepared.message ?? "\(provider.descriptor.name) refused this one. Nothing was sent.")
                case .needsAcknowledgement where !acknowledging:
                    return hold(id, prepared.message ?? "This looks like a repeat of an earlier report.", acknowledge: true)
                default:
                    break
                }
                token = prepared.token
            }

            let message = try await provider.send(token: token, contact: contact,
                                                  acknowledged: acknowledging || draft.needsAcknowledgement)
            update(id) {
                $0.state = .sent
                $0.sentAt = Date()
                $0.needsAcknowledgement = false
                $0.note = message
            }
            Self.log.info("draft sent to \(provider.descriptor.name), token \(token)")
            startPolling(id)
        } catch let error as CityReportError {
            await recover(id, from: error)
        } catch {
            hold(id, error.localizedDescription)
        }
    }

    /// A send that threw. If the report had already been prepared the send
    /// may still have landed, so ask the service before calling it unsent.
    private func recover(_ id: UUID, from error: CityReportError) async {
        guard let draft = draft(id), let provider = provider(draft.providerID) else { return }
        if let token = draft.attemptToken {
            if case .http(404, _) = error {
                // The service no longer knows that report; start over next time.
                update(id) { $0.attemptToken = nil }
            } else if let s = try? await provider.status(token: token), s.phase != .prepared {
                // The send landed even though its answer didn't.
                update(id) { $0.sentAt = $0.sentAt ?? Date() }
                apply(s, to: id)
                if s.phase == .working { startPolling(id) }
                return
            }
        }
        let ack = draft.needsAcknowledgement
        hold(id, error.isTransient
             ? "Couldn't reach \(provider.descriptor.name). It's saved here; send it when you're back online."
             : (error.errorDescription ?? "That didn't go through."), acknowledge: ack)
    }

    private func apply(_ status: CityFilingStatus, to id: UUID) {
        update(id) {
            switch status.phase {
            case .filed:
                $0.state = .filed
                $0.caseNumber = status.caseNumber
                $0.note = nil
            case .failed:
                $0.state = .failed
                $0.note = status.message ?? "The city's form didn't take this one."
            case .working:
                $0.state = .sent
            case .prepared:
                // Reserved but not sent: back to the rider, keeping the
                // handle so the same report is the one that goes.
                $0.state = .waiting
            }
        }
    }

    /// Filing is a headless browser working through the city's form, and
    /// usually takes under a minute. Watch for five; after that the next
    /// launch picks it up.
    private func startPolling(_ id: UUID) {
        polls[id]?.cancel()
        polls[id] = Task { [weak self] in
            let deadline = Date().addingTimeInterval(300)
            while !Task.isCancelled, Date() < deadline {
                try? await Task.sleep(for: .seconds(4))
                guard let self, let draft = self.draft(id), draft.state == .sent,
                      let token = draft.attemptToken, let provider = self.provider(draft.providerID) else { return }
                if let s = try? await provider.status(token: token), s.phase == .filed || s.phase == .failed {
                    self.apply(s, to: id)
                    return
                }
            }
        }
    }

    // MARK: - Launch

    /// Pick up where the last run stopped, and tidy.
    func resume() async {
        for p in providers { await p.restore() }
        // Killed mid-send: with a handle, the service knows what happened;
        // without one, nothing was prepared and it is simply unsent.
        for draft in drafts where draft.state == .sending {
            if draft.attemptToken != nil {
                update(draft.id) { $0.state = .sent }
            } else {
                update(draft.id) { $0.state = .waiting }
            }
        }
        for draft in drafts where draft.state == .sent {
            guard let token = draft.attemptToken, let provider = provider(draft.providerID) else { continue }
            if let s = try? await provider.status(token: token) {
                apply(s, to: draft.id)
                if s.phase == .working { startPolling(draft.id) }
            }
        }
        // Finished business older than a month.
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        let before = drafts.count
        drafts.removeAll { $0.isFinished && $0.createdAt < cutoff }
        if drafts.count != before { saveDrafts() }
    }
}
