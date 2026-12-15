import Foundation
import CoreLocation

// v2.4 R1: city reporting.
//
// A rider links one of BumpyRide's report types (a close call, Blocked Lane,
// a custom kind such as "Scooter") to a request type on a city reporting
// service. Logging that report type inside the service's area then offers,
// or sends, a real request to the city with everything filled in ahead of
// time.
//
// This file is the pure half: the city's form as data, the rules that
// interpret it, the rider's saved setups, and the reports waiting to go.
// Nothing here touches the network, so all of it is `nonisolated` and
// testable on its own.

// MARK: - JSON of unknown shape

/// Answers go to the service as `String`, `[String]` or `{date, time}`.
nonisolated enum CityJSON: Codable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([CityJSON])
    case object([String: CityJSON])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([CityJSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: CityJSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }
}

// MARK: - The city's form

/// One request type the city accepts, with its questions.
///
/// The shape is the Alex311 registry's (`docs/app-registry.md` in that
/// repo), decoded with `.convertFromSnakeCase`. Another service would map
/// its own form onto this.
nonisolated struct CityService: Decodable, Identifiable, Hashable, Sendable {
    struct Coverage: Decodable, Hashable, Sendable {
        let minedRecords: Int?
    }
    let serviceCode: String
    let serviceName: String
    let description: String?
    let keywords: String?
    let groups: [String]?
    let coverage: Coverage?
    let banners: [String]?
    let questions: [CityQuestion]

    var id: String { serviceCode }
    /// How often residents file this type; orders the picker.
    var popularity: Int { coverage?.minedRecords ?? 0 }

    /// How well this type fits a search, or one of the rider's report
    /// types. Name hits count most. 0 is no match.
    func relevance(to query: String) -> Int {
        let words = query.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 3 }
        guard !words.isEmpty else { return 0 }
        let name = serviceName.lowercased()
        let rest = [keywords ?? "", description ?? ""].joined(separator: " ").lowercased()
        var score = 0
        for w in words {
            // "scooter" should find "Scooters"; "blocked" should find "block".
            let stem = w.count > 4 ? String(w.dropLast(w.hasSuffix("ed") ? 2 : (w.hasSuffix("s") ? 1 : 0))) : w
            if name.contains(stem) { score += 3 } else if rest.contains(stem) { score += 1 }
        }
        return score
    }
}

nonisolated struct CityQuestion: Decodable, Identifiable, Hashable, Sendable {
    struct Option: Decodable, Hashable, Sendable {
        struct Rule: Decodable, Hashable, Sendable {
            struct Condition: Decodable, Hashable, Sendable {
                let question: String
                let option: String
            }
            /// "hard_stop", "advisory" or "info"
            let type: String
            let message: String?
            /// A hard stop that applies only after these other answers.
            let when: [Condition]?
        }
        let value: String
        let rendered: Bool?
        let seenInData: Bool?
        let rule: Rule?
    }
    struct Reveal: Decodable, Hashable, Sendable {
        let question: String
        let option: String
    }
    let order: Int
    let code: String?
    let text: String
    let kind: String?
    let datatype: String?
    let required: Bool
    let options: [Option]
    /// "wizard", "wizard+data" or "data-only"
    let source: String?
    let conditional: Bool
    let revealedBy: [Reveal]

    /// The answer key: the city's code, or `q<order>` when it has none.
    var key: String {
        if let code, !code.isEmpty { return code }
        return "q\(order)"
    }
    var id: String { key }

    var isDataOnly: Bool { source == "data-only" }

    enum Input { case single, multiple, dateTime, text }

    /// How the service's own web form draws this question, mirrored so an
    /// answer has the same shape whichever client sent it.
    var input: Input {
        if kind == "checkbox" || kind == "multiselect" || datatype == "multivaluelist" { return .multiple }
        if !options.isEmpty { return .single }
        if kind == "composite" || (datatype ?? "").hasPrefix("date") { return .dateTime }
        return .text
    }

    /// Options a person may pick: the ones the city's web form draws.
    var choosableOptions: [Option] {
        kind == nil ? options : options.filter { $0.rendered != false }
    }
}

// MARK: - Answers, saved ahead of time

/// One answer in a saved setup.
///
/// Unlike a form being filled in now, a setup is answered once and used
/// many times, so two kinds of answer are placeholders rather than values:
/// text may carry tokens (`[address]`), and a date question is answered
/// "when the report was logged".
nonisolated enum CityStoredAnswer: Codable, Hashable, Sendable {
    case single(String)
    case multiple([String])
    case text(String)
    case eventTime

    var isEmpty: Bool {
        switch self {
        case .single(let s), .text(let s): s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .multiple(let s): s.isEmpty
        case .eventTime: false
        }
    }

    var selectedValues: [String] {
        switch self {
        case .single(let s): [s]
        case .multiple(let s): s
        default: []
        }
    }
}

// MARK: - Filling in

/// What is known about one logged report, for filling the placeholders.
nonisolated struct CityReportContext: Sendable {
    /// The city's own wording for the place, when it has one nearby.
    var address: String?
    var timestamp: Date
    /// "Blocked Lane", "Scooter", "Close call (vehicle)".
    var typeLabel: String
    var latitude: Double
    var longitude: Double
    /// The city's zone: its form reads dates and times as local.
    var timeZone: TimeZone

    var coordinateText: String {
        String(format: "%.5f, %.5f", latitude, longitude)
    }
}

nonisolated enum CityReportTemplate {
    /// Every placeholder, with what it stands for (shown in the editor).
    static let tokens: [(token: String, meaning: String)] = [
        ("[address]", "The nearest street address"),
        ("[time]", "Time of the report"),
        ("[date]", "Date of the report"),
        ("[type]", "The report type you tapped"),
        ("[coordinates]", "Latitude and longitude"),
    ]

    /// Replace the placeholders, in any letter case. With no address on
    /// record the coordinates stand in: a report must still say where.
    static func fill(_ text: String, _ ctx: CityReportContext) -> String {
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.timeZone = ctx.timeZone
        time.dateFormat = "h:mm a"
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = ctx.timeZone
        day.dateFormat = "MMMM d, yyyy"
        let values: [String: String] = [
            "[address]": ctx.address ?? ctx.coordinateText,
            "[time]": time.string(from: ctx.timestamp),
            "[date]": day.string(from: ctx.timestamp),
            "[type]": ctx.typeLabel,
            "[coordinates]": ctx.coordinateText,
        ]
        var out = text
        for (token, value) in values {
            out = out.replacingOccurrences(of: token, with: value, options: .caseInsensitive)
        }
        return out
    }
}

/// The form's rules, following the service's own (`dashboard/registry.py`
/// in the Alex311 repo, by way of its iOS app's `FormLogic`). The server
/// re-checks everything before filing; this only has to agree with it so a
/// setup is right when it is saved.
nonisolated struct CityFormLogic {
    let questions: [CityQuestion]

    /// Questions to show, in order. Data-only questions are left out: every
    /// option on them is one the city's web form refuses.
    func visibleQuestions(_ answers: [String: CityStoredAnswer]) -> [CityQuestion] {
        questions
            .filter { !$0.isDataOnly && isVisible($0, answers) }
            .sorted { $0.order < $1.order }
    }

    private func selected(_ answers: [String: CityStoredAnswer], _ question: String, _ option: String) -> Bool {
        answers[question]?.selectedValues.contains(option) == true
    }

    func isVisible(_ q: CityQuestion, _ answers: [String: CityStoredAnswer]) -> Bool {
        if q.isDataOnly || !q.conditional { return true }
        return q.revealedBy.contains { selected(answers, $0.question, $0.option) }
    }

    struct Message: Hashable {
        let question: String
        let option: String
        let text: String
    }

    struct Check: Equatable {
        var missing: [CityQuestion] = []
        /// Answers the city's form rejects outright.
        var blocking: [Message] = []
        var advisories: [Message] = []
        var info: [Message] = []

        var canSave: Bool { missing.isEmpty && blocking.isEmpty }
    }

    func check(_ answers: [String: CityStoredAnswer]) -> Check {
        var out = Check()
        for q in visibleQuestions(answers) {
            guard let a = answers[q.key], !a.isEmpty else {
                if q.required { out.missing.append(q) }
                continue
            }
            for value in a.selectedValues {
                guard let rule = q.options.first(where: { $0.value == value })?.rule else { continue }
                let text = rule.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                switch rule.type {
                case "hard_stop":
                    // A stop with `when` blocks only on that path; elsewhere
                    // the city's form takes the answer, so it is advice.
                    let applies = (rule.when ?? []).allSatisfy { selected(answers, $0.question, $0.option) }
                    if applies {
                        out.blocking.append(.init(question: q.key, option: value, text: text.isEmpty
                            ? "The city's form rejects this answer without giving a reason." : text))
                    } else if !text.isEmpty {
                        out.advisories.append(.init(question: q.key, option: value, text: text))
                    }
                case "advisory" where !text.isEmpty:
                    out.advisories.append(.init(question: q.key, option: value, text: text))
                case "info" where !text.isEmpty:
                    out.info.append(.init(question: q.key, option: value, text: text))
                default: break
                }
            }
        }
        return out
    }

    /// What to send for one logged report: answers to the questions that
    /// are showing, with placeholders filled.
    func payload(_ answers: [String: CityStoredAnswer], _ ctx: CityReportContext) -> [String: CityJSON] {
        var out: [String: CityJSON] = [:]
        for q in visibleQuestions(answers) {
            guard let a = answers[q.key], !a.isEmpty else { continue }
            switch a {
            case .single(let s):
                out[q.key] = .string(s)
            case .multiple(let s):
                out[q.key] = .array(s.sorted().map(CityJSON.string))
            case .text(let s):
                out[q.key] = .string(CityReportTemplate.fill(s, ctx).trimmingCharacters(in: .whitespacesAndNewlines))
            case .eventTime:
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.timeZone = ctx.timeZone
                f.dateFormat = "yyyy-MM-dd"
                let date = f.string(from: ctx.timestamp)
                f.dateFormat = "HH:mm"
                out[q.key] = .object(["date": .string(date), "time": .string(f.string(from: ctx.timestamp))])
            }
        }
        return out
    }

    /// What a fresh setup starts with: date questions answer themselves.
    func defaults() -> [String: CityStoredAnswer] {
        Dictionary(uniqueKeysWithValues: questions
            .filter { !$0.isDataOnly && $0.input == .dateTime }
            .map { ($0.key, CityStoredAnswer.eventTime) })
    }
}

// MARK: - What the rider set up

/// One of BumpyRide's report types, as something a setup can be linked to.
nonisolated enum CityReportTrigger: Codable, Hashable, Sendable {
    /// `category` nil is any close call; otherwise "vehicle", "bike" or
    /// "pedestrian" (`CloseCallCategory.rawValue`).
    case closeCall(category: String?)
    /// A built-in event kind, by registry identifier ("blocked-lane").
    case builtin(kind: String)
    /// One of the rider's own kinds, by label.
    case custom(kind: String)

    var label: String {
        switch self {
        case .closeCall(nil): "Close call"
        case .closeCall(let c?): "Close call (\(c))"
        case .builtin(let kind):
            OtherEvent.builtinKinds.first { $0.kind == kind }?.displayName ?? kind
        case .custom(let kind): kind
        }
    }

    /// Words to look for among a city's request types. A rider's own label
    /// is its own best hint ("Scooter"); the built-in types are BumpyRide's
    /// names for things a city files under other words, so they say what
    /// they mean.
    var searchHints: String {
        switch self {
        case .closeCall: "traffic safety bicycle pedestrian mobility"
        case .builtin("blocked-lane"): "bicycle lane mobility access parking enforcement"
        case .builtin(let kind): kind.replacingOccurrences(of: "-", with: " ")
        case .custom(let kind): kind
        }
    }

    /// Custom labels match without regard to case, as Settings treats them.
    func matches(_ other: CityReportTrigger) -> Bool {
        switch (self, other) {
        case (.custom(let a), .custom(let b)): a.caseInsensitiveCompare(b) == .orderedSame
        default: self == other
        }
    }
}

/// A report set up ahead of time: a city request type with its questions
/// answered, linked to the report types that should produce it.
nonisolated struct CityReportSetup: Codable, Identifiable, Hashable, Sendable {
    enum Mode: String, Codable, Sendable, CaseIterable {
        /// Offer it with one tap; nothing goes until the rider says so.
        case ask
        /// Send it once the Undo window has passed.
        case automatic
    }

    var id = UUID()
    var providerID: String
    var serviceCode: String
    var serviceName: String
    var answers: [String: CityStoredAnswer] = [:]
    var descriptionTemplate: String = CityReportSetup.defaultDescription
    var triggers: [CityReportTrigger] = []
    var mode: Mode = .ask
    var isEnabled = true

    static let defaultDescription = "[type] at [address], reported by a cyclist on [date] at [time]."

    func isTriggered(by trigger: CityReportTrigger) -> Bool {
        triggers.contains { $0.matches(trigger) }
    }
}

/// A report type the rider just logged, as the reporting layer sees it.
nonisolated struct CityReportableEvent: Sendable {
    var id: UUID
    /// Every way this event could be linked: a categorised close call is
    /// both "any close call" and its category.
    var triggers: [CityReportTrigger]
    var typeLabel: String
    var timestamp: Date
    var latitude: Double
    var longitude: Double
}

/// The reporter's details. The city asks for all four on some request
/// types; kept in the Keychain, on this phone only.
nonisolated struct CityContact: Codable, Hashable, Sendable {
    var firstName = ""
    var lastName = ""
    var email = ""
    var phone = ""

    var isComplete: Bool {
        [firstName, lastName, email, phone].allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}

// MARK: - Reports waiting to go, and gone

/// One city report for one logged event, from offer to case number.
///
/// It carries a copy of the setup's request type, answers and description
/// as they were when the event was logged, so editing or deleting the setup
/// later changes nothing about a report already waiting.
nonisolated struct CityReportDraft: Codable, Identifiable, Hashable, Sendable {
    enum State: String, Codable, Sendable {
        /// Offered, not sent. Waits in the ride's review list.
        case waiting
        case sending
        /// Stopped for the rider: a warning to read, a limit, something
        /// missing, or no connection. `note` says which.
        case held
        /// With the service; the city's case number is on its way.
        case sent
        case filed
        case failed
        case dismissed
    }

    var id = UUID()
    var eventID: UUID
    var setupID: UUID
    var providerID: String
    var serviceCode: String
    var serviceName: String
    var answers: [String: CityStoredAnswer]
    var descriptionTemplate: String
    var typeLabel: String
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    /// Set up to send without asking.
    var automatic: Bool

    var state: State = .waiting
    /// The service's handle for the prepared request (Alex311's attempt
    /// id). Saved before sending, so a relaunch resumes rather than files a
    /// second one.
    var attemptToken: String?
    /// The service flagged this as a likely repeat. Sending it again is the
    /// rider saying they have read that and still mean it.
    var needsAcknowledgement = false
    /// The service's own words, or ours, about where this stands.
    var note: String?
    var address: String?
    var caseNumber: String?
    var createdAt = Date()
    var sentAt: Date?

    /// Still the rider's to send or dismiss.
    var isOpen: Bool { state == .waiting || state == .held }
    var isFinished: Bool { state == .filed || state == .failed || state == .dismissed }
}

// MARK: - Where a service works

/// The area a reporting service covers. A box for now, which is what
/// Alex311's own form uses to decide a pin is "in Alexandria".
nonisolated struct CityServiceArea: Hashable, Sendable {
    var minLatitude: Double
    var maxLatitude: Double
    var minLongitude: Double
    var maxLongitude: Double

    func contains(latitude: Double, longitude: Double) -> Bool {
        (minLatitude...maxLatitude).contains(latitude) && (minLongitude...maxLongitude).contains(longitude)
    }
}
