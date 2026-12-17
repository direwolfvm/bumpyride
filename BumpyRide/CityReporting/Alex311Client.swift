import Foundation

// v2.4 R1: the Alex311 Reborn HTTP API, as much of it as reporting needs.
//
// Ported from that project's own iOS app (`Core/API/APIClient.swift`,
// `Core/Auth/FirebaseAuthREST.swift`), which is the reference client. The
// contract is in its repo: `docs/app-registry.md` for the form, and
// `dashboard/submit.py` for sign-in and the filing steps
// (validate → precheck → queue → status).
//
// Everything under `/submit/api` needs the `alex311_portal` session cookie,
// which the server issues only through `POST /submit/api/session` in
// exchange for a Firebase ID token. There is no bearer-token path, so the
// cookie's value is kept in the Keychain and sent by hand.

/// Wire shapes, decoded with `.convertFromSnakeCase`.
nonisolated enum Alex311Wire {
    struct WhoAmI: Decodable, Sendable {
        struct User: Decodable, Sendable {
            let userId: String
            let email: String?
            let label: String?
            let displayName: String?
        }
        let user: User?
    }

    /// `signInRemoved` is nil when there was no sign-in record to remove,
    /// false when there was and the service could not remove it.
    struct AccountDeletion: Decodable, Sendable {
        let removed: Bool
        let signInRemoved: Bool?
    }

    struct FirebaseConfig: Decodable, Sendable {
        struct Config: Decodable, Sendable {
            let apiKey: String
            let tenantId: String?
        }
        let config: Config?
    }

    struct EmailLinkReply: Decodable, Sendable {
        let sent: Bool?
        /// Whether the email carries a six-digit code as well as the link.
        let code: Bool?
    }

    struct RegistryFull: Decodable, Sendable {
        struct Limits: Decodable, Sendable { let text: Int? }
        let version: String
        let schema: Int
        let services: [CityService]
        let limits: Limits?
    }

    struct RegistryVersion: Decodable, Sendable {
        let version: String
        let schema: Int
    }

    struct Validation: Decodable, Sendable {
        struct Item: Decodable, Sendable {
            let question: String
            let message: String
        }
        let ok: Bool
        let errors: [Item]
        let blocking: [Item]
    }

    struct Reverse: Decodable, Sendable {
        struct Nearest: Decodable, Sendable {
            let address: String
            let meters: Int
        }
        let nearest: Nearest?
    }

    struct PrecheckBody: Encodable, Sendable {
        let service_code: String
        let service_name: String
        let address: String?
        let city_address: String?
        let lat: Double
        let long: Double
        let description: String
        let answers: [String: CityJSON]
    }

    struct Precheck: Decodable, Sendable {
        struct Finding: Decodable, Sendable {
            let rule: String
            let outcome: String
            let message: String
        }
        let attemptId: Int
        /// "allow", "notice", "review" or "block"
        let outcome: String
        let findings: [Finding]
    }

    struct QueueBody: Encodable, Sendable {
        let attempt_id: Int
        let first_name: String
        let last_name: String
        let email: String
        let phone: String
        let acknowledged: Bool
    }

    struct Queue: Decodable, Sendable {
        let submitState: String
        let message: String?
    }

    struct Status: Decodable, Sendable {
        /// prepared, queued, approved, filing, filed, failed, cancelled
        let submitState: String
        let cityCaseNumber: String?
        let error: String?
    }
}

final class Alex311Client {
    nonisolated static let productionURL = URL(string: "https://alex311-reborn.com")!
    static let sessionCookie = "alex311_portal"

    let baseURL: URL
    var sessionToken: String?

    private let urlSession: URLSession
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    init(baseURL: URL = Alex311Client.configuredBaseURL) {
        self.baseURL = baseURL
        // No cookie jar: the one cookie that matters is ours to keep and
        // send, and nothing else should ride along.
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        urlSession = URLSession(configuration: config)
    }

    /// Production, unless a Debug build is pointed at a local copy of the
    /// backend. Same pattern as `WebSyncClient.defaultBaseURL`: a real City
    /// request can dispatch staff, so development never talks to the live
    /// service by accident of forgetting, and Release builds can't be
    /// redirected at all.
    nonisolated static var configuredBaseURL: URL {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["BUMPYRIDE_ALEX311_URL"],
           let url = URL(string: raw), url.host != nil { return url }
        #endif
        return productionURL
    }

    // MARK: - Plumbing

    private func url(_ path: String, _ query: [URLQueryItem] = []) -> URL {
        var c = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            c.queryItems = query
            // A `+` in a query is a space to Starlette; keep a literal one.
            c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return c.url!
    }

    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [],
                      body: Data? = nil, headers: [String: String] = [:],
                      timeout: TimeInterval = 30) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url(path, query), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        // Without this the server answers an unauthenticated call with a
        // redirect to its HTML sign-in page rather than a 401.
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("BumpyRide-iOS", forHTTPHeaderField: "X-Client")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if path.hasPrefix("submit"), let sessionToken {
            req.setValue("\(Self.sessionCookie)=\(sessionToken)", forHTTPHeaderField: "Cookie")
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: req)
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .networkConnectionLost || error.code == .dataNotAllowed {
            throw CityReportError.offline
        } catch {
            throw CityReportError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw CityReportError.unreadable }
        if http.statusCode == 401 { throw CityReportError.signedOut }
        if http.statusCode == 304 { return (data, http) }
        guard (200..<300).contains(http.statusCode) else {
            struct Detail: Decodable { let detail: String? }
            let detail = (try? JSONDecoder().decode(Detail.self, from: data))?.detail
            if http.statusCode == 429 {
                let after = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                throw CityReportError.rateLimited(detail: detail, retryAfter: after)
            }
            throw CityReportError.http(status: http.statusCode, detail: detail)
        }
        return (data, http)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try decoder.decode(T.self, from: data) } catch { throw CityReportError.unreadable }
    }

    private func get<T: Decodable>(_ path: String, _ query: [URLQueryItem] = []) async throws -> T {
        try decode(T.self, try await send("GET", path, query: query).0)
    }

    private func post<T: Decodable>(_ path: String, _ body: some Encodable) async throws -> T {
        try decode(T.self, try await send("POST", path, body: try JSONEncoder().encode(body)).0)
    }

    // MARK: - Sign-in

    func whoami() async throws -> Alex311Wire.WhoAmI { try await get("submit/api/whoami") }

    func firebaseConfig() async throws -> Alex311Wire.FirebaseConfig { try await get("submit/api/firebase-config") }

    /// Ask the site to email a sign-in link and code from its own address.
    func emailSignIn(to email: String) async throws -> Alex311Wire.EmailLinkReply {
        try await post("submit/api/email-link", ["email": email])
    }

    /// Trade the six-digit code for that email's one-time link code
    /// (Firebase's oobCode), redeemed exactly as the link would be.
    func redeemSignInCode(email: String, code: String) async throws -> String {
        struct Reply: Decodable { let oobCode: String }
        let data = try await send("POST", "submit/api/email-code",
                                  body: try JSONEncoder().encode(["email": email, "code": code])).0
        // camelCase on the wire already; a plain decoder, not the snake one.
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw CityReportError.unreadable }
        return reply.oobCode
    }

    /// Trade a Firebase ID token for a session; returns the cookie's value.
    func createSession(idToken: String) async throws -> String {
        let (_, http) = try await send("POST", "submit/api/session",
                                       body: try JSONEncoder().encode(["id_token": idToken]))
        let headers = http.allHeaderFields as? [String: String] ?? [:]
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: http.url ?? baseURL)
        guard let token = cookies.first(where: { $0.name == Self.sessionCookie })?.value else {
            throw CityReportError.message("The service did not start a session.")
        }
        return token
    }

    func logout() async {
        _ = try? await send("POST", "submit/logout")
    }

    /// Remove the signed-in account and everything hanging off it, and its
    /// sign-in record. The same call the service's own app and website make.
    func deleteAccount() async throws -> Alex311Wire.AccountDeletion {
        try decode(Alex311Wire.AccountDeletion.self, try await send("DELETE", "submit/api/account").0)
    }

    // MARK: - The form

    func registryVersion() async throws -> Alex311Wire.RegistryVersion {
        try await get("submit/api/registry/version")
    }

    /// The whole form, or nil when `etag` is still current (a bodyless 304).
    /// The raw bytes come back too, to store exactly what was served.
    func registryFull(ifNoneMatch etag: String?) async throws -> (Alex311Wire.RegistryFull, Data)? {
        let (data, http) = try await send("GET", "submit/api/registry/full",
                                          headers: etag.map { ["If-None-Match": "\"\($0)\""] } ?? [:],
                                          timeout: 60)
        if http.statusCode == 304 { return nil }
        return (try decode(Alex311Wire.RegistryFull.self, data), data)
    }

    nonisolated static func decodeRegistry(_ data: Data) -> Alex311Wire.RegistryFull? {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try? d.decode(Alex311Wire.RegistryFull.self, from: data)
    }

    // MARK: - Filing

    func validate(serviceCode: String, answers: [String: CityJSON], description: String) async throws -> Alex311Wire.Validation {
        struct Body: Encodable { let service_code: String; let answers: [String: CityJSON]; let description: String }
        return try await post("submit/api/validate", Body(service_code: serviceCode, answers: answers, description: description))
    }

    func reverse(latitude: Double, longitude: Double) async throws -> Alex311Wire.Reverse {
        try await get("submit/api/reverse", [.init(name: "lat", value: String(latitude)),
                                             .init(name: "long", value: String(longitude))])
    }

    func precheck(_ body: Alex311Wire.PrecheckBody) async throws -> Alex311Wire.Precheck {
        try await post("submit/api/precheck", body)
    }

    func queue(_ body: Alex311Wire.QueueBody) async throws -> Alex311Wire.Queue {
        try await post("submit/api/queue", body)
    }

    func status(attemptID: Int) async throws -> Alex311Wire.Status {
        try await get("submit/api/status/\(attemptID)")
    }
}

/// Sign-in against Firebase's Identity Toolkit REST API, as the service's
/// own apps do it. The site signs people into its own Identity Platform
/// tenant and rejects tokens from anywhere else, so every call names it.
nonisolated struct Alex311Firebase: Sendable {
    let apiKey: String
    let tenantID: String?

    struct Tokens: Sendable {
        let idToken: String
        /// Kept so an expired 14-day session can be renewed without asking
        /// the rider for another emailed code.
        let refreshToken: String?
    }

    private static func message(for code: String) -> String {
        switch code {
        case "INVALID_OOB_CODE", "EXPIRED_OOB_CODE": "That code has been used or has expired. Ask for a new one."
        case "INVALID_EMAIL": "That code was sent to a different email address."
        case "USER_DISABLED": "That account can't sign in."
        case "TOKEN_EXPIRED", "INVALID_REFRESH_TOKEN", "USER_NOT_FOUND": "Your sign-in has expired."
        default: "Sign-in didn't work (\(code)). Try again."
        }
    }

    private func call(_ url: URL, _ body: Data, contentType: String) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: req) } catch {
            throw CityReportError.offline
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let raw = (json["error"] as? [String: Any])?["message"] as? String ?? "UNKNOWN"
            // Firebase appends detail after a space: "INVALID_OOB_CODE : The action code…"
            throw CityReportError.message(Self.message(for: raw.components(separatedBy: " ").first ?? raw))
        }
        return json
    }

    /// Redeem an emailed link's one-time code.
    func signIn(email: String, oobCode: String) async throws -> Tokens {
        var body: [String: Any] = ["email": email, "oobCode": oobCode]
        if let tenantID { body["tenantId"] = tenantID }
        let url = URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:signInWithEmailLink?key=\(apiKey)")!
        let json = try await call(url, try JSONSerialization.data(withJSONObject: body), contentType: "application/json")
        guard let id = json["idToken"] as? String else { throw CityReportError.unreadable }
        return Tokens(idToken: id, refreshToken: json["refreshToken"] as? String)
    }

    /// A fresh ID token from the stored refresh token.
    func refresh(_ refreshToken: String) async throws -> Tokens {
        var form = URLComponents()
        form.queryItems = [.init(name: "grant_type", value: "refresh_token"),
                           .init(name: "refresh_token", value: refreshToken)]
        let url = URL(string: "https://securetoken.googleapis.com/v1/token?key=\(apiKey)")!
        let json = try await call(url, Data((form.percentEncodedQuery ?? "").utf8),
                                  contentType: "application/x-www-form-urlencoded")
        guard let id = json["id_token"] as? String else { throw CityReportError.unreadable }
        return Tokens(idToken: id, refreshToken: json["refresh_token"] as? String ?? refreshToken)
    }

    /// The one-time code inside a pasted sign-in link, for when the email
    /// carried no six-digit code. Mail services wrap links (Outlook Safe
    /// Links, `google.com/url?q=`), so a query value that is itself a link
    /// is searched too.
    static func oobCode(in text: String, depth: Int = 0) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard depth < 4, let url = URL(string: trimmed),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let q = Dictionary(items.compactMap { i in i.value.map { (i.name, $0) } }, uniquingKeysWith: { a, _ in a })
        if q["mode"] == "signIn", let code = q["oobCode"], !code.isEmpty { return code }
        for value in q.values where value.hasPrefix("http") {
            if let code = oobCode(in: value, depth: depth + 1) { return code }
        }
        return nil
    }
}
