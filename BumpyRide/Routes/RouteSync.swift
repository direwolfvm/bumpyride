import Foundation
import Observation

// v2.4 T2: keeps the rider's routes on bumpyride.me in step with this phone.
// Contract: docs/ROUTES_IOS_HANDOFF.md (GET/PUT /api/me/routes, versioned).
//
// The website only shows routes; the app makes and edits them. But the app
// can be on two devices, so a sync is always: fetch the server's copy,
// reconcile it with this phone's (`RideRoute.merge`), keep the result here,
// and send it back if the server's copy differs. The server refuses a write
// based on a stale version (412), and the pass starts again.
//
// Nothing here runs for a rider who isn't connected to bumpyride.me.

/// What `GET /api/me/routes` said.
nonisolated enum RoutesFetch: Equatable, Sendable {
    /// 304: the server still has the version we named.
    case notModified
    /// The routes array and its version (`"0"`: nothing was ever sent).
    case routes(Data, version: String)
}

/// What `PUT /api/me/routes` said.
nonisolated enum RoutesPut: Equatable, Sendable {
    case saved(version: String)
    /// 412: another device wrote first. Fetch, merge, try again.
    case conflict
}

/// The part of `WebAccount` route syncing needs. A protocol so the sync
/// rules can be run against a stand-in server.
protocol RouteSyncTransport: AnyObject {
    var isConnected: Bool { get }
    var connectedIdentifier: String? { get }
    func fetchRoutes(ifNoneMatch version: String?) async throws -> RoutesFetch
    func saveRoutes(_ body: Data, ifMatch version: String) async throws -> RoutesPut
}

@Observable
final class RouteSync {
    /// What this phone knows of the server's copy. Device-local.
    nonisolated struct State: Codable, Equatable, Sendable {
        /// The account this is about. A different account starts over.
        var owner: String?
        /// The server's version when last seen; nil before the first sync.
        var version: String?
        /// The routes the server had at that version: the common ancestor
        /// for the next merge.
        var server: [RideRoute] = []
        /// The rider cleared their data on bumpyride.me while this phone
        /// kept its routes. They stay here, and are not sent back until
        /// the rider next changes a route.
        var held = false
    }

    enum Outcome: Equatable, Sendable {
        case notConnected
        case upToDate
        case pulled
        case pushed
        case pulledAndPushed
        /// The rider cleared server data; this phone's routes are kept
        /// and held back.
        case held
        /// The server has no routes API (older deployment).
        case unavailable
        case failed
    }

    private(set) var state: State
    private(set) var lastOutcome: Outcome?

    @ObservationIgnored private let store: RouteStore
    @ObservationIgnored private unowned let transport: RouteSyncTransport
    @ObservationIgnored private let stateFile: URL
    @ObservationIgnored private var running = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var againLocal = false
    @ObservationIgnored private var debounce: Task<Void, Never>?

    nonisolated private static let log = DebugLog(category: "routes")
    /// A route change is sent this long after the last one, so a burst
    /// (adding a hundred matching rides) is one write.
    static let pushDelay: Duration = .seconds(2)

    init(store: RouteStore, transport: RouteSyncTransport, directory: URL) {
        self.store = store
        self.transport = transport
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        stateFile = directory.appendingPathComponent("route-sync.json")
        if let data = try? Data(contentsOf: stateFile), let saved = try? Self.decoder.decode(State.self, from: data) {
            state = saved
        } else {
            state = State()
        }
    }

    /// The rider changed a route. Sync shortly.
    func localChange() {
        guard transport.isConnected else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: Self.pushDelay)
            guard !Task.isCancelled else { return }
            await self?.sync(localChange: true)
        }
    }

    /// Fetch, reconcile, and send if needed. Safe to call at any time; a
    /// call during a running sync makes it go round once more.
    @discardableResult
    func sync(localChange: Bool = false) async -> Outcome {
        if running {
            again = true
            againLocal = againLocal || localChange
            return lastOutcome ?? .upToDate
        }
        running = true
        defer { running = false }
        var local = localChange
        var outcome = await pass(localChange: local)
        while again {
            again = false
            local = againLocal
            againLocal = false
            outcome = await pass(localChange: local)
        }
        lastOutcome = outcome
        return outcome
    }

    private func pass(localChange: Bool) async -> Outcome {
        guard transport.isConnected else { return .notConnected }
        let owner = transport.connectedIdentifier
        if state.owner != owner {
            // Another account: nothing known about its server copy.
            state = State(owner: owner)
            persist()
        }
        do {
            var pulled = false
            // A write can lose to another device more than once; a few
            // rounds, then leave it for the next sync.
            for _ in 0..<4 {
                let remote: [RideRoute]
                let remoteVersion: String
                var base = state.server
                switch try await transport.fetchRoutes(ifNoneMatch: state.version) {
                case .notModified:
                    guard let known = state.version else { throw WebSyncClient.ClientError.decoding }
                    remote = state.server
                    remoteVersion = known
                case .routes(let data, let version):
                    // A body this app can't read is never overwritten.
                    guard let decoded = RideRoute.decode(data) else { throw WebSyncClient.ClientError.decoding }
                    remote = decoded
                    remoteVersion = version
                    if let known = state.version.flatMap({ Int($0) }), let now = Int(version), now < known {
                        // The version went backwards: the rider cleared
                        // their data on bumpyride.me. What the server no
                        // longer has was not "deleted on another device",
                        // so there is no common ancestor, and this phone's
                        // routes stay. They are not sent back by
                        // themselves: clearing means clearing.
                        base = []
                        state.held = !store.routes.isEmpty
                        Self.log.info("routes sync: server was cleared (version \(known) → \(now))")
                    }
                }
                if localChange { state.held = false }

                // No suspension between reading the routes and adopting
                // the result, so a change the rider makes meanwhile is
                // never lost: it lands after, and triggers its own sync.
                let before = RideRoute.encode(store.routes)
                let merged = RideRoute.merge(base: base, local: store.routes, remote: remote)
                let body = RideRoute.encode(merged)
                if body != before {
                    store.adopt(merged)
                    pulled = true
                }
                // This phone now includes everything the server had.
                state.version = remoteVersion
                state.server = remote
                let agrees = body == RideRoute.encode(remote)
                // Nothing left to hold back once the server has it all.
                if agrees { state.held = false }
                persist()

                if agrees { return pulled ? .pulled : .upToDate }
                if state.held { return .held }

                switch try await transport.saveRoutes(body, ifMatch: remoteVersion) {
                case .saved(let version):
                    state.version = version
                    state.server = merged
                    persist()
                    Self.log.info("routes sync: sent \(merged.count) routes (version \(version))")
                    return pulled ? .pulledAndPushed : .pushed
                case .conflict:
                    continue
                }
            }
            Self.log.notice("routes sync: kept losing to another device; will try again later")
            return .failed
        } catch WebSyncClient.ClientError.http(status: 404) {
            return .unavailable
        } catch {
            Self.log.notice("routes sync: \(String(describing: error))")
            return .failed
        }
    }

    // MARK: - State file

    nonisolated private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private func persist() {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(state) else { return }
        try? data.write(to: stateFile, options: .atomic)
    }
}

extension WebAccount: RouteSyncTransport {}
