import Foundation
import Observation

// v2.4 R1: Alex311 Reborn as a city reporting service.
//
// Alex311 Reborn is an independent mirror of Alexandria, VA's 311 system
// that can also file requests with the City on a resident's behalf. This
// class is the whole of what BumpyRide knows about it.

@Observable
final class Alex311Provider: CityReportProvider {
    nonisolated static let providerID = "alex311"

    let descriptor = CityProviderDescriptor(
        id: Alex311Provider.providerID,
        name: "Alex311 Reborn",
        place: "Alexandria, VA",
        shortName: "Alexandria 311",
        // The box Alex311's own form treats as "in Alexandria" (submit.html,
        // and `Geo.isInCity` in its iOS app).
        area: CityServiceArea(minLatitude: 38.760, maxLatitude: 38.860,
                              minLongitude: -77.170, maxLongitude: -77.020),
        timeZone: TimeZone(identifier: "America/New_York") ?? .current,
        website: URL(string: "https://alex311-reborn.com")!,
        privacyPolicy: URL(string: "https://alex311-reborn.com/privacy")!,
        textLimit: 1000,
        blurb: "Alex311 Reborn is an independent service that files requests with the City of Alexandria's 311 system on your behalf, under your name."
    )

    private(set) var isConnected: Bool
    private(set) var accountLabel: String?
    private(set) var services: [CityService] = []
    private(set) var servicesProblem: String?

    /// The registry shape this build's form logic understands.
    private static let supportedSchema = 1
    nonisolated private static let log = DebugLog(category: "cityreport")

    @ObservationIgnored private let client: Alex311Client
    @ObservationIgnored private var registryVersion: String?
    @ObservationIgnored private var registryCheckedAt: Date?
    @ObservationIgnored private var firebase: Alex311Firebase?
    /// One renewal at a time: several calls can hit an expired session at
    /// once, and each refresh token is spent by using it.
    @ObservationIgnored private var renewal: Task<Bool, Never>?

    private enum Key {
        static let session = "alex311.session"
        static let refresh = "alex311.refresh"
        static let account = "alex311.account"
    }

    init(client: Alex311Client = Alex311Client()) {
        self.client = client
        var token = CityKeychain.read(Key.session)
        #if DEBUG
        // A session minted on a local copy of the backend, where there is
        // no email to sign in with. Debug builds only, and never stored.
        if let seeded = ProcessInfo.processInfo.environment["BUMPYRIDE_ALEX311_SESSION"], !seeded.isEmpty {
            token = seeded
        }
        #endif
        client.sessionToken = token
        isConnected = token != nil || CityKeychain.read(Key.refresh) != nil
        accountLabel = CityKeychain.read(Key.account)
        loadStoredRegistry()
    }

    // MARK: - Account

    private func firebaseAuth() async throws -> Alex311Firebase {
        if let firebase { return firebase }
        guard let config = try await client.firebaseConfig().config else {
            throw CityReportError.message("Sign-in isn't available on this service right now.")
        }
        let fb = Alex311Firebase(apiKey: config.apiKey, tenantID: config.tenantId)
        firebase = fb
        return fb
    }

    func sendSignInCode(to raw: String) async throws {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard email.contains("@"), email.contains(".") else {
            throw CityReportError.message("That doesn't look like an email address.")
        }
        do {
            _ = try await client.emailSignIn(to: email)
        } catch CityReportError.http(503, _) {
            throw CityReportError.message("This service can't send sign-in email right now. Try again later.")
        }
    }

    func signIn(email rawEmail: String, code rawCode: String) async throws {
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let oob: String
        if let fromLink = Alex311Firebase.oobCode(in: rawCode) {
            // The whole sign-in link, pasted from the email.
            oob = fromLink
        } else {
            let digits = rawCode.filter(\.isNumber)
            guard digits.count == 6 else {
                throw CityReportError.message("The code is six digits, in the sign-in email under the button.")
            }
            do {
                oob = try await client.redeemSignInCode(email: email, code: digits)
            } catch CityReportError.http(400, _) {
                throw CityReportError.message("That code isn't right. Check it against the newest email.")
            } catch CityReportError.http(410, _) {
                throw CityReportError.message("That code has expired or was already used. Send a new one.")
            } catch CityReportError.http(503, _) {
                throw CityReportError.message("Codes aren't available right now. Paste the sign-in link from the email instead.")
            }
        }
        let tokens = try await firebaseAuth().signIn(email: email, oobCode: oob)
        let session = try await client.createSession(idToken: tokens.idToken)
        client.sessionToken = session
        CityKeychain.write(Key.session, session)
        CityKeychain.write(Key.refresh, tokens.refreshToken)
        CityKeychain.write(Key.account, email)
        accountLabel = email
        isConnected = true
        Self.log.info("alex311: signed in")
        await refreshServices(force: true)
    }

    func signOut() async {
        await client.logout()
        forget()
    }

    func deleteAccount() async throws -> String? {
        let reply: Alex311Wire.AccountDeletion
        do {
            reply = try await signedIn { try await client.deleteAccount() }
        } catch CityReportError.signedOut {
            // Deleting needs a live sign-in, and this one could not be
            // renewed. Say what to do; "sign in again" alone reads oddly
            // to someone trying to leave.
            throw CityReportError.message("Your sign-in has lapsed. Connect again, then delete the account.")
        } catch CityReportError.http(409, _) {
            // The service's last administrator: it refuses, because nobody
            // would be left who could let anyone in.
            throw CityReportError.message("This account is \(descriptor.name)'s only administrator, so it can't be deleted.")
        }
        forget()
        Self.log.info("alex311: account deleted")
        // The account and what it held are gone either way. Only `false`
        // is worth a word: a sign-in record that is still there.
        if reply.signInRemoved == false {
            return "Your account and what it held were deleted, but \(descriptor.name) couldn't remove its sign-in record for your email just now. Ask them to finish at \(descriptor.website.host() ?? descriptor.name)."
        }
        return nil
    }

    private func forget() {
        client.sessionToken = nil
        CityKeychain.write(Key.session, nil)
        CityKeychain.write(Key.refresh, nil)
        CityKeychain.write(Key.account, nil)
        accountLabel = nil
        isConnected = false
    }

    /// The session lasts 14 days. When it lapses, buy a new one with the
    /// stored Firebase refresh token rather than ask for another emailed
    /// code — a reporting link that quietly stops after two weeks is worse
    /// than none. False when that can't be done, and the rider has to sign
    /// in again.
    private func renewSession() async -> Bool {
        if let renewal { return await renewal.value }
        let task = Task { [weak self] () -> Bool in
            guard let self else { return false }
            guard let refresh = CityKeychain.read(Key.refresh) else {
                // Nothing to renew with: this is signed out, and saying
                // "connected" would leave every call failing behind it.
                self.forget()
                return false
            }
            do {
                let tokens = try await self.firebaseAuth().refresh(refresh)
                let session = try await self.client.createSession(idToken: tokens.idToken)
                self.client.sessionToken = session
                CityKeychain.write(Key.session, session)
                CityKeychain.write(Key.refresh, tokens.refreshToken)
                Self.log.info("alex311: session renewed")
                return true
            } catch let error as CityReportError where error.isTransient {
                // Offline is not signed out: keep everything and try later.
                Self.log.notice("alex311: renewal deferred (\(error.localizedDescription))")
                return false
            } catch {
                Self.log.notice("alex311: renewal refused; sign-in needed (\(error.localizedDescription))")
                self.forget()
                return false
            }
        }
        renewal = task
        let ok = await task.value
        renewal = nil
        return ok
    }

    /// Run a signed-in call; on an expired session, renew once and retry.
    private func signedIn<T>(_ call: () async throws -> T) async throws -> T {
        if client.sessionToken == nil {
            guard await renewSession() else { throw CityReportError.signedOut }
        }
        do {
            return try await call()
        } catch CityReportError.signedOut {
            guard await renewSession() else { throw CityReportError.signedOut }
            return try await call()
        }
    }

    func restore() async {
        guard isConnected else { return }
        do {
            // whoami answers 200 with no user for a dead session, so ask it
            // directly and renew on that, not on a 401.
            var user = try await client.whoami().user
            if user == nil, await renewSession() {
                user = try await client.whoami().user
            }
            // The service doesn't hand the email back (whoami answers with
            // an opaque label), so the address signed in with stays the
            // label; the server's is used only when it does send one, or
            // when nothing was stored.
            if let user, let label = user.email ?? (accountLabel == nil ? (user.displayName ?? user.label) : nil),
               label != accountLabel {
                accountLabel = label
                CityKeychain.write(Key.account, label)
            }
        } catch {
            // Offline: keep the sign-in and try again later.
        }
        if isConnected { await refreshServices() }
    }

    // MARK: - The form

    private var registryFile: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "CityReporting", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "alex311-registry.json")
    }

    private func loadStoredRegistry() {
        guard let data = try? Data(contentsOf: registryFile),
              let full = Alex311Client.decodeRegistry(data),
              full.schema == Self.supportedSchema else { return }
        registryVersion = full.version
        services = full.services
    }

    func refreshServices() async {
        await refreshServices(force: false)
    }

    /// Fetch, or confirm, the City's form. It changes without notice, so
    /// nothing about it is compiled in; the stored copy is revalidated with
    /// its ETag and an unchanged form costs a bodyless 304. At most every
    /// ten minutes unless forced.
    private func refreshServices(force: Bool) async {
        if !force, let registryCheckedAt, Date().timeIntervalSince(registryCheckedAt) < 600 { return }
        guard isConnected else { return }
        do {
            if let (full, data) = try await signedIn({ try await client.registryFull(ifNoneMatch: registryVersion) }) {
                guard full.schema == Self.supportedSchema else {
                    // A shape this build's form logic doesn't know: say so
                    // rather than guess at what a question means.
                    servicesProblem = "Alexandria's form has changed in a way this version of BumpyRide doesn't understand. Update the app to set up new reports."
                    return
                }
                services = full.services
                registryVersion = full.version
                try? data.write(to: registryFile, options: .atomic)
            }
            servicesProblem = nil
            registryCheckedAt = Date()
        } catch {
            // The stored copy still works; only an empty one is a problem.
            servicesProblem = services.isEmpty ? error.localizedDescription : nil
        }
    }

    // MARK: - Filing

    func nearestAddress(latitude: Double, longitude: Double) async throws -> String? {
        try await signedIn { try await client.reverse(latitude: latitude, longitude: longitude) }.nearest?.address
    }

    func problems(serviceCode: String, answers: [String: CityJSON], description: String) async throws -> [String] {
        let v = try await signedIn {
            try await client.validate(serviceCode: serviceCode, answers: answers, description: description)
        }
        return (v.errors + v.blocking).map(\.message).filter { !$0.isEmpty }
    }

    func prepare(_ s: CitySubmission) async throws -> CityPrepared {
        // The server checks the answers against the form it holds now, which
        // may be newer than the copy the setup was written against.
        let found = try await problems(serviceCode: s.serviceCode, answers: s.answers, description: s.description)
        if !found.isEmpty {
            throw CityReportError.message("Alexandria's form no longer accepts this setup: \(found[0]) Edit it under Settings › City Reporting.")
        }
        let r = try await signedIn {
            try await client.precheck(.init(
                service_code: s.serviceCode, service_name: s.serviceName,
                // `address` is what is shown back; `city_address` is the
                // City's own spelling. Ours came from the City's records, so
                // they are the same.
                address: s.address, city_address: s.address,
                lat: (s.latitude * 1e6).rounded() / 1e6, long: (s.longitude * 1e6).rounded() / 1e6,
                description: s.description, answers: s.answers))
        }
        // The findings are written for the person; the summary's lead-in
        // ("Held for review:") describes a moderator who no longer exists.
        let said = r.findings.filter { $0.outcome != "allow" }.map(\.message).joined(separator: " ")
        let verdict: CityPrepared.Verdict = switch r.outcome {
        case "block": .refused
        case "review": .needsAcknowledgement
        default: .clear
        }
        return CityPrepared(token: String(r.attemptId), verdict: verdict, message: said.isEmpty ? nil : said)
    }

    func send(token: String, contact: CityContact, acknowledged: Bool) async throws -> String? {
        guard let id = Int(token) else { throw CityReportError.message("That report can't be sent.") }
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        let r = try await signedIn {
            try await client.queue(.init(attempt_id: id, first_name: trim(contact.firstName),
                                         last_name: trim(contact.lastName), email: trim(contact.email),
                                         phone: trim(contact.phone), acknowledged: acknowledged))
        }
        return r.message
    }

    func status(token: String) async throws -> CityFilingStatus {
        guard let id = Int(token) else { throw CityReportError.message("That report can't be found.") }
        let s = try await signedIn { try await client.status(attemptID: id) }
        let phase: CityFilingStatus.Phase = switch s.submitState {
        case "prepared": .prepared
        case "filed": .filed
        case "failed", "cancelled": .failed
        default: .working
        }
        return CityFilingStatus(phase: phase, caseNumber: s.cityCaseNumber, message: s.error)
    }
}
