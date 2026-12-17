import Foundation

// v2.4 R1: what a city reporting service has to be able to do.
//
// Alex311 Reborn (Alexandria, VA) is the first. The reporting layer talks
// only to this protocol, so a second city, or a second app for the same
// city, is another implementation: its area, its sign-in, its form, and how
// it files. Nothing above this line knows what an "attempt" or a "registry"
// is.

/// Who a service is and where it works. Fixed per implementation.
nonisolated struct CityProviderDescriptor: Hashable, Sendable {
    /// Stable identifier, stored in setups and drafts.
    let id: String
    /// "Alex311 Reborn"
    let name: String
    /// "Alexandria, VA"
    let place: String
    /// Short enough for a banner button: "Alexandria 311".
    let shortName: String
    let area: CityServiceArea
    /// The city's zone, for dates and times on its form.
    let timeZone: TimeZone
    let website: URL
    let privacyPolicy: URL
    /// The longest text the city's form keeps in one box.
    let textLimit: Int
    /// One sentence on what the service is, shown before sign-in.
    let blurb: String
}

/// Why a call to a service did not work, in words fit to show.
nonisolated enum CityReportError: LocalizedError {
    /// Not signed in, and signing in again without the rider did not work.
    case signedOut
    case http(status: Int, detail: String?)
    /// 429. `retryAfter` in seconds when the service says.
    case rateLimited(detail: String?, retryAfter: TimeInterval?)
    case unreadable
    case offline
    case transport(String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .signedOut:
            "Sign in again under Settings › City Reporting."
        case .http(let status, let detail):
            // The service writes its refusals for people, so they read
            // better as written than wrapped in a status code.
            detail.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "The service answered \(status)."
        case .rateLimited(let detail, _):
            detail.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Too many tries just now. Wait a moment and try again."
        case .unreadable:
            "The service sent something this version of BumpyRide doesn't understand."
        case .offline:
            "You're offline."
        case .transport(let text), .message(let text):
            text
        }
    }

    /// Worth trying again later without the rider doing anything.
    var isTransient: Bool {
        switch self {
        case .offline, .transport: true
        case .http(let status, _): status >= 500
        default: false
        }
    }
}

/// One report, filled in and ready for the service to look at.
nonisolated struct CitySubmission: Sendable {
    var serviceCode: String
    var serviceName: String
    var address: String?
    var latitude: Double
    var longitude: Double
    var description: String
    var answers: [String: CityJSON]
}

/// What the service made of a submission before anything is filed.
nonisolated struct CityPrepared: Sendable {
    enum Verdict: Sendable {
        /// Good to send.
        case clear
        /// Looks like a repeat (or similar). The rider must read `message`
        /// and say they still mean it.
        case needsAcknowledgement
        /// Refused: a limit, or the service's policy. Nothing can be sent
        /// with this token.
        case refused
    }
    /// The service's handle for the prepared request.
    var token: String
    var verdict: Verdict
    /// The service's own explanation, when it gave one.
    var message: String?
}

/// Where a sent request has got to.
nonisolated struct CityFilingStatus: Sendable {
    enum Phase: Sendable {
        /// Checked and reserved, but never sent. Sending it is still the
        /// rider's to do.
        case prepared
        /// Sent; the service is filing it with the city.
        case working
        case filed
        case failed
    }
    var phase: Phase
    var caseNumber: String?
    var message: String?
}

/// A city reporting service the rider can connect and file through.
///
/// Implementations are `@Observable`, so views that read `isConnected`,
/// `accountLabel` or `services` through this protocol still update.
protocol CityReportProvider: AnyObject {
    var descriptor: CityProviderDescriptor { get }

    // Account
    var isConnected: Bool { get }
    /// The signed-in account, as the rider would recognise it.
    var accountLabel: String? { get }
    /// Email the rider a sign-in code. Creates the account on first use.
    func sendSignInCode(to email: String) async throws
    /// Finish signing in with the emailed code (or the emailed link, pasted).
    func signIn(email: String, code: String) async throws
    func signOut() async
    /// Delete the rider's account at the service, with everything it holds
    /// there, and sign out here. The account is the service's, not this
    /// app's: it goes for every app and browser the rider uses it from.
    /// Returns something to tell the rider when part of it could not be
    /// done; nil when it is all gone.
    func deleteAccount() async throws -> String?
    /// At launch: confirm a stored sign-in still works and refresh the form.
    func restore() async

    // The city's form
    var services: [CityService] { get }
    /// Set when the form can't be used: not loaded yet, or in a shape this
    /// build doesn't know.
    var servicesProblem: String? { get }
    func refreshServices() async

    // Filing
    /// The city's wording for the nearest address, or nil if it has none
    /// close by.
    func nearestAddress(latitude: Double, longitude: Double) async throws -> String?
    /// Check a setup's answers without preparing anything. Returns the
    /// problems, empty when the service would take it.
    func problems(serviceCode: String, answers: [String: CityJSON], description: String) async throws -> [String]
    /// Check a filled-in report and reserve it. Files nothing.
    func prepare(_ submission: CitySubmission) async throws -> CityPrepared
    /// Send a prepared report to the city. This is the real thing.
    /// Returns the service's message about what happens next.
    func send(token: String, contact: CityContact, acknowledged: Bool) async throws -> String?
    func status(token: String) async throws -> CityFilingStatus
}
