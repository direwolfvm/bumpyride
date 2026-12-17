import Foundation
import Observation

/// Cross-tab connection state for the bumpyride-web account.  Owns the `TokenStorage`
/// (Keychain) and the `WebSyncClient` (HTTP).  Views observe `state` to decide whether
/// to show "Not connected", "Connecting…", "Connected as …", or an error message.
///
/// Two connect paths:
///
/// - `connectViaPairing()` — seamless flow.  Opens `ASWebAuthenticationSession` at
///   `bumpyride.me/ios-pair`, captures the redirected token automatically.
/// - `connect(token:)` — manual fallback.  Validates a token the user has pasted from
///   `bumpyride.me/settings/tokens`.
///
/// Both routes funnel into `validateAndStore(token:)` so the post-validation behavior
/// is identical: hit `/api/me`, persist on success, surface typed errors on failure.
///
/// Phase 2+ will add an `uploadRide` queue.
@Observable
final class WebAccount {
    enum State: Equatable {
        case notConnected
        case connecting
        case connected(identifier: String)
        case error(message: String)
    }

    private(set) var state: State

    private let baseURL: URL
    private let client: WebSyncClient
    private let storage: TokenStorage

    init(
        baseURL: URL = WebSyncClient.defaultBaseURL,
        client: WebSyncClient = WebSyncClient(),
        storage: TokenStorage = TokenStorage()
    ) {
        self.baseURL = baseURL
        self.client = client
        self.storage = storage
        if let stored = storage.load() {
            self.state = .connected(identifier: stored.identifier)
        } else {
            self.state = .notConnected
        }
    }

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    /// The account's sign-in identifier — a username or an email address.
    /// Display-only, plus the key the sync ledger uses to notice a genuine
    /// account switch.
    var connectedIdentifier: String? {
        if case let .connected(identifier) = state { return identifier }
        return nil
    }

    /// Run the seamless `ASWebAuthenticationSession` pairing flow.  On success the
    /// returned token is validated and persisted just like a manually pasted one.
    func connectViaPairing() async {
        state = .connecting
        let pairing = WebPairingService()
        let token: String
        do {
            token = try await pairing.pair(baseURL: baseURL)
        } catch WebPairingService.PairingError.userCancelled {
            // Quietly return to "not connected" without an error banner — user
            // explicitly dismissed the sheet.
            state = .notConnected
            return
        } catch let error as WebPairingService.PairingError {
            state = .error(message: error.errorDescription ?? "Couldn't sign in.")
            return
        } catch {
            state = .error(message: "Couldn't sign in: \(error.localizedDescription)")
            return
        }
        await validateAndStore(token: token)
    }

    /// Validate a manually pasted token and, on success, persist it.
    func connect(token rawToken: String) async {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            state = .error(message: "Please paste a token from bumpyride.me/settings/tokens.")
            return
        }
        state = .connecting
        await validateAndStore(token: token)
    }

    /// Clear the stored token from the device.  The token remains valid on the
    /// server until the user revokes it at `bumpyride.me/settings/tokens`.
    func disconnect() {
        storage.delete()
        state = .notConnected
    }

    /// Called by `SyncCoordinator` when an upload comes back with 401 — the token
    /// has been revoked server-side (or was never valid).  Wipes Keychain and puts
    /// the account into an error state so the Settings row reflects "needs to
    /// re-pair" rather than a stale "Connected as …".
    func invalidate() {
        storage.delete()
        state = .error(message: "Your sync connection was invalidated. Sign in again to keep syncing rides.")
    }

    // MARK: - Public bump map sharing

    /// Read the user's full public-bump-map sharing state (both `shareToPublicMap`
    /// and `publicMapEager`).  Surfaces a 401 by calling `invalidate()` (same
    /// semantics as a 401 from `/api/sync/ride`) and then rethrowing so the
    /// caller knows the fetch failed.
    func fetchSharing() async throws -> WebSyncClient.SharingSettings {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            return try await client.getSharing(token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    /// Patch one or both sharing fields.  Returns the server's authoritative
    /// post-PATCH state, which the caller MUST adopt directly — the server
    /// enforces a force-off rule (turning `shareToPublicMap` off clears
    /// `publicMapEager`) and clamps eager to false if sharing is currently
    /// off.  Echoing what we sent would drift the UI out of sync.
    ///
    /// Surfaces 401 the same way `fetchSharing` does.
    func setSharing(
        shareToPublicMap: Bool? = nil,
        publicMapEager: Bool? = nil
    ) async throws -> WebSyncClient.SharingSettings {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            return try await client.setSharing(
                shareToPublicMap: shareToPublicMap,
                publicMapEager: publicMapEager,
                token: stored.token
            )
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    // MARK: - Destructive operations

    /// Drop every ride from the server, keeping the account.  See
    /// `WebSyncClient.clearData` for the keep/drop matrix.  Token stays
    /// valid after this call; account state is untouched.
    ///
    /// Caller is responsible for any iOS-side cleanup (sync queue drain,
    /// local-ride deletion).  This method only handles the network side.
    func clearWebData(keepPublicContributions: Bool) async throws -> WebSyncClient.DataDeletionResult {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            return try await client.clearData(keepPublicContributions: keepPublicContributions, token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    /// Drop every ride AND remove the user.  See `WebSyncClient.deleteAccount`
    /// for the keep/drop matrix and the `confirmEmail` stray-click guard.
    ///
    /// **On a successful return, the token is invalidated server-side**
    /// (the user row is gone and the token cascade-dropped).  This method
    /// follows through with a local `invalidate()` so the in-memory state
    /// transitions to `.error` and the Keychain entry is wiped.  Caller
    /// should also clear local rides + sync queue, since the bumpyride.me
    /// presence is gone.
    func deleteWebAccount(
        keepPublicContributions: Bool,
        confirmEmail: String
    ) async throws -> WebSyncClient.DataDeletionResult {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            let result = try await client.deleteAccount(
                keepPublicContributions: keepPublicContributions,
                confirmEmail: confirmEmail,
                token: stored.token
            )
            // Server side has dropped (or anonymized) the user row.  Our
            // token is now dead.  Wipe Keychain + transition state so the
            // UI reflects disconnection.  Reuse invalidate() but with a
            // friendlier message than the "session was invalidated" copy
            // it uses for unexpected 401s.
            storage.delete()
            state = .notConnected
            return result
        } catch WebSyncClient.ClientError.unauthorized {
            // The token was already invalid before we even tried.  Clean up
            // the same way invalidate() would, but treat it as not-connected
            // rather than the error state used for surprising 401s.
            storage.delete()
            state = .notConnected
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    // MARK: - Score

    /// Read the user's gamification score from `/api/me/score`.  Same
    /// 401-then-invalidate semantics as `fetchSharing`.  When the user
    /// isn't sharing publicly, the server returns 200 with `eligible:
    /// false` — the caller (typically `WebAccountView`) renders a
    /// "turn on sharing to start earning points" empty state in that
    /// case instead of misleading zero numbers.
    func fetchScore() async throws -> WebSyncClient.ScoreData {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            return try await client.getScore(token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    /// v2.0 N1: read the achievements registry + recent feed from
    /// `/api/me/achievements`.  Same 401-then-invalidate semantics as
    /// `fetchScore`.
    func fetchAchievements() async throws -> WebSyncClient.AchievementsData {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            return try await client.getAchievements(token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    /// Read the per-ride score breakdown for a single ride from
    /// `/api/rides/{id}/score`.  Returns `RideScoreData` with the same
    /// 401-then-invalidate semantics as `fetchScore`.  404 (ride doesn't
    /// exist or doesn't belong to this user) surfaces as a generic
    /// `.http(status: 404)`, which callers (the saved-ride playback view)
    /// treat as "no score to display" — same UX as the eligible: false
    /// case from a 200 response.
    func fetchRideScore(rideId: UUID) async throws -> WebSyncClient.RideScoreData {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            return try await client.getRideScore(rideId: rideId, token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    // MARK: - Routes (v2.4 T2)

    /// Run a signed-in call with the stored token; a 401 invalidates the
    /// account, as everywhere else.
    private func authorized<T>(_ call: (String) async throws -> T) async throws -> T {
        guard let stored = storage.load() else { throw WebSyncClient.ClientError.unauthorized }
        do {
            return try await call(stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    func fetchRoutes(ifNoneMatch version: String?) async throws -> RoutesFetch {
        try await authorized { try await client.getRoutes(ifNoneMatch: version, token: $0) }
    }

    func saveRoutes(_ body: Data, ifMatch version: String) async throws -> RoutesPut {
        try await authorized { try await client.putRoutes(body, ifMatch: version, token: $0) }
    }

    func fetchRouteStats(routeId: UUID, pair: Bool = false) async throws -> RouteStatsData? {
        try await authorized { try await client.getRouteStats(routeId: routeId, pair: pair, token: $0) }
    }

    func fetchRideScores(rideIds: [UUID]) async throws -> WebSyncClient.RideScoresBatch {
        try await authorized { try await client.getRideScores(rideIds: rideIds, token: $0) }
    }

    // MARK: - Restore (server-side ride download)

    /// List one page of the user's rides on the server, paginated via
    /// `cursor`.  Caller (`RestoreCoordinator`) loops until
    /// `nextCursor == nil`.  Standard 401-then-invalidate semantics.
    func listRides(cursor: String? = nil, limit: Int? = nil) async throws -> WebSyncClient.RideListPage {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            return try await client.listRides(cursor: cursor, limit: limit, token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    /// Download one ride payload by id.  Fetches the raw JSON bytes
    /// from the actor-isolated client, then decodes on this MainActor
    /// (which can reach `Ride`'s `Decodable` conformance without a
    /// Swift 6 isolation violation).  The returned `Ride` is in the
    /// same shape we upload via `POST /api/sync/ride` and can be
    /// persisted directly via `RideStore.save(_:)` after dedup.
    ///
    /// 404 surfaces as `.http(status: 404)` so the coordinator can
    /// skip and continue.  Decode failures surface as
    /// `ClientError.decoding`.
    func downloadRide(rideId: UUID) async throws -> Ride {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        let data: Data
        do {
            data = try await client.downloadRide(rideId: rideId, token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            // v2.0 R1: tolerant date decoding.  Rides the WEB editor has
            // touched are rewritten as server-canonical JSON whose dates
            // carry fractional seconds — strict .iso8601 rejected those,
            // which would have failed both restore and pull-on-conflict
            // adoption for any web-edited ride.
            return try WebSyncClient.tolerantISO8601Decoder().decode(Ride.self, from: data)
        } catch {
            throw WebSyncClient.ClientError.decoding
        }
    }

    // MARK: - Pocket-mode calibration

    /// Read the server's stored pocket-mode calibration.  Same 401-then-invalidate
    /// semantics as `fetchSharing`.
    func fetchCalibration() async throws -> WebSyncClient.ServerCalibration {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            return try await client.getCalibration(token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    /// Push a calibration value to the server.  Idempotent; safe to retry on
    /// transport failure.  Used by `ContentView` whenever the local
    /// `CalibrationStore` produces a new value, or whenever a connection / network
    /// state change suggests our last push may have been lost.
    func setCalibration(_ value: WebSyncClient.ServerCalibration) async throws {
        guard let stored = storage.load() else {
            throw WebSyncClient.ClientError.unauthorized
        }
        do {
            try await client.setCalibration(value, token: stored.token)
        } catch WebSyncClient.ClientError.unauthorized {
            invalidate()
            throw WebSyncClient.ClientError.unauthorized
        }
    }

    // MARK: - Private

    private func validateAndStore(token: String) async {
        do {
            let me = try await client.getMe(token: token)
            try storage.save(token: token, identifier: me.displayIdentifier)
            state = .connected(identifier: me.displayIdentifier)
        } catch WebSyncClient.ClientError.unauthorized {
            state = .error(message: "That token isn't valid. Try signing in again, or copy a fresh one from bumpyride.me/settings/tokens.")
        } catch WebSyncClient.ClientError.transport {
            state = .error(message: "Couldn't reach bumpyride.me. Check your network and try again.")
        } catch WebSyncClient.ClientError.http(let status) {
            state = .error(message: "Server returned an unexpected status (\(status)). Try again in a moment.")
        } catch WebSyncClient.ClientError.decoding {
            state = .error(message: "Server response didn't look like what we expected. Try again later.")
        } catch let error as TokenStorage.StorageError {
            switch error {
            case .keychain(let status):
                state = .error(message: "Couldn't save the token to Keychain (status \(status)). Try again.")
            case .malformed:
                state = .error(message: "Couldn't save the token.")
            }
        } catch {
            state = .error(message: "Unexpected error: \(error.localizedDescription)")
        }
    }
}
