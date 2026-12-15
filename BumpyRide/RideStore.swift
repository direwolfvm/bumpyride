import Foundation
import Observation
import OSLog
import CryptoKit

/// On-disk persistence for saved rides: one ISO-8601 JSON file per ride at
/// `<directoryURL>/<UUID>.json`, or `<UUID>.json.xz` once it is more than
/// two weeks old (v2.3 C1 — see "Compressed storage" below).  The directory is supplied at init time by
/// `CloudStorage`, which picks iCloud Documents when available and falls back
/// to the local app sandbox's `Documents/Rides/` otherwise.  RideStore itself
/// is storage-mode-agnostic — it sees a URL and writes to it.
///
/// v2.0 P1: **metadata-eager, points-lazy.**  `rides` is now
/// `[RideSummary]` — everything the list / score / map-event surfaces
/// need, without the `points` arrays that made a 168-ride library
/// occupy ~1 GB resident.  Full `Ride`s load on demand:
///
///   • `fullRide(id:)` — decode one ride off-main (small LRU cache for
///     the viewer/edit flows).
///   • `foldRides(ids:initial:_:)` — stream rides one at a time
///     through an accumulator off-main (bump-grid rebuilds,
///     calibration).  Peak memory: one ride.
///   • `encodedBody(id:)` / `contentHashes(ids:)` — sync-path
///     encode/hash without retaining anything.
///
/// Summaries are cached in a **local** (Caches, never iCloud) sidecar
/// keyed by ride-file size + mtime, so a relaunch skips full decodes
/// entirely; only new/changed files pay a one-ride decode.  The first
/// launch after this change performs one full background pass to seed
/// the cache.
///
/// Writes to iCloud Documents are wrapped in `NSFileCoordinator` because the
/// ubiquity container can be touched concurrently by the iCloud sync engine
/// or another instance of the app on a different device.  Reads are
/// intentionally *not* coordinated — reload() is best-effort, runs at
/// startup, and a torn read of a single ride just means that ride is
/// skipped this launch and reloaded next time.
@Observable
final class RideStore {
    /// v2.0 P1: summaries, not full rides.  Sorted newest-first.
    private(set) var rides: [RideSummary] = []

    /// Fired after every successful `save(_:)` write — whether for a brand-new ride or
    /// an in-place update from rename / trim / split.  `ContentView` wires this to
    /// `SyncCoordinator.enqueue(_:)` + `kick()` so the upload path doesn't have to
    /// reach into `RideStore` itself.
    var onRideSaved: ((Ride) -> Void)?

    /// Fired after `delete(_:)` removes a ride from disk.  Wired to
    /// `SyncCoordinator.remove(_:)` so we don't waste a network round trip uploading
    /// something the user already deleted locally.
    var onRideDeleted: ((UUID) -> Void)?

    /// Fired once after `removeAll()`: the rider cleared their data, as
    /// opposed to deleting rides one by one. v2.4 T2 uses it to remove
    /// routes too.
    var onLibraryCleared: (() -> Void)?

    /// Fired when `save(_:)` fails to write the ride to disk.  Unwired by default —
    /// callers (typically the view that just initiated the save) can attach a
    /// handler to surface an alert.  Failure is rare (disk full, IO error, sandbox
    /// permission revoked) but historically silent; this hook makes it actionable.
    var onSaveFailed: ((Ride, any Error) -> Void)?

    nonisolated private static let log = Logger(subsystem: "com.herbertindustries.BumpyRide", category: "ridestore")

    private let directoryURL: URL
    private let encoder: JSONEncoder

    /// v2.0 O1: `false` until the first `reload()` publishes.  UI uses
    /// this to distinguish "library is empty" from "library hasn't
    /// loaded yet"; SyncCoordinator uses it to defer drains (its
    /// missing-ride-means-deleted heuristic would wipe the queue
    /// against an unloaded store).
    private(set) var initialLoadComplete: Bool = false

    // MARK: - Summary cache (P1)

    /// One persisted cache row: the summary plus the file signature it
    /// was computed from.  mtime is stored as epoch seconds (not a
    /// Codable Date) so the ISO-8601 round-trip can't shave fractional
    /// seconds and silently invalidate every entry each launch.
    nonisolated private struct SummaryCacheEntry: Codable {
        let summary: RideSummary
        let fileSize: Int
        let fileModifiedEpoch: TimeInterval
    }

    /// Device-local on purpose: file mtimes differ across devices, so
    /// a cache that synced through iCloud would be wrong everywhere
    /// but its birthplace.
    nonisolated private static var summaryCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ride-summaries.json")
    }

    /// v2.1 U13: cache of wire-content hashes, keyed on file identity.
    ///
    /// Hashing the library means decoding *and* re-encoding every ride —
    /// ~650 MB of work that took 31 s at the head of every drain, before a
    /// single byte could be uploaded. That is affordable once; it is not
    /// affordable on every kick, and it would consume the whole budget of a
    /// background relaunch. A ride whose file has not changed cannot have a
    /// different hash, so size + mtime is a sound key — the same reasoning
    /// (and the same device-local caveat) as the summary cache above.
    nonisolated private struct HashCacheEntry: Codable {
        let hash: String
        let fileSize: Int
        let fileModifiedEpoch: TimeInterval
    }

    nonisolated private static var hashCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ride-content-hashes.json")
    }

    private var hashCache: [UUID: HashCacheEntry] = {
        guard let data = try? Data(contentsOf: RideStore.hashCacheURL),
              let decoded = try? JSONDecoder().decode([UUID: HashCacheEntry].self, from: data)
        else { return [:] }
        return decoded
    }()

    private func persistHashCacheSoon() {
        let snapshot = hashCache
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: Self.hashCacheURL, options: .atomic)
        }
    }

    /// In-memory mirror of the persisted cache, mutated on save/delete
    /// and flushed via `persistSummaryCacheSoon`.
    private var summaryCache: [UUID: SummaryCacheEntry] = [:]

    // MARK: - Full-ride LRU (P1)

    private var fullRideCache: [UUID: Ride] = [:]
    private var fullRideOrder: [UUID] = []
    private static let fullRideCacheCap = 3

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
        // CloudStorage already ensured the directory exists; doing it again is
        // a cheap idempotent operation that protects against any caller that
        // hands us a URL without preparing it.
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // v2.0 O1: no load here — ContentView's startup task calls
        // reload() (after the iCloud migration).
    }

    // MARK: - Loading

    /// v2.0 O1/P1: scan the directory off-main, serving summaries from
    /// the cache where the file signature matches and decoding only
    /// new/changed rides.  Publishes on the main actor.
    func reload() async {
        let dir = directoryURL
        let (summaries, cache, decoded) = await Task.detached(priority: .userInitiated) {
            Self.loadSummaries(in: dir)
        }.value
        rides = summaries.sorted { $0.startedAt > $1.startedAt }
        summaryCache = cache
        initialLoadComplete = true
        fullRideCache = [:]
        fullRideOrder = []
        Self.log.info("Loaded \(summaries.count, privacy: .public) ride summaries (\(decoded, privacy: .public) required full decode)")
    }

    nonisolated private static func loadSummaries(
        in dir: URL
    ) -> ([RideSummary], [UUID: SummaryCacheEntry], Int) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let priorCache: [UUID: SummaryCacheEntry] = {
            guard let data = try? Data(contentsOf: summaryCacheURL) else { return [:] }
            return (try? decoder.decode([UUID: SummaryCacheEntry].self, from: data)) ?? [:]
        }()

        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        )) ?? []

        var summaries: [RideSummary] = []
        var cache: [UUID: SummaryCacheEntry] = [:]
        var decodedCount = 0

        // v2.3 C1: a ride is `<id>.json` or `<id>.json.xz`.  If both are
        // present (a compression pass interrupted mid-swap, or an edit
        // landing on a compressed ride) the plain file wins — every write
        // produces plain JSON, so it is the newer.  One entry per id either
        // way: listing both would show the ride twice.
        var chosen: [UUID: URL] = [:]
        for url in files {
            guard let id = rideID(fromFileName: url.lastPathComponent) else { continue }
            if let prior = chosen[id], !prior.lastPathComponent.hasSuffix(packedSuffix) { continue }
            chosen[id] = url
        }
        for (id, url) in chosen {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? -1
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? -1

            if let hit = priorCache[id],
               hit.fileSize == size,
               abs(hit.fileModifiedEpoch - mtime) < 0.001 {
                summaries.append(hit.summary)
                cache[id] = hit
                continue
            }
            guard let data = readRideData(at: url),
                  let ride = try? decoder.decode(Ride.self, from: data) else { continue }
            let summary = ride.summary
            summaries.append(summary)
            cache[id] = SummaryCacheEntry(summary: summary, fileSize: size, fileModifiedEpoch: mtime)
            decodedCount += 1
        }

        persistSummaryCache(cache)
        return (summaries, cache, decodedCount)
    }

    nonisolated private static func persistSummaryCache(_ cache: [UUID: SummaryCacheEntry]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(cache) else { return }
        try? data.write(to: summaryCacheURL, options: .atomic)
    }

    /// Flush the in-memory cache mirror to disk off-main.  Fire-and-
    /// forget; the cache is an optimization, and a lost write just
    /// means one extra decode next launch.
    private func persistSummaryCacheSoon() {
        let snapshot = summaryCache
        Task.detached(priority: .utility) {
            Self.persistSummaryCache(snapshot)
        }
    }

    // MARK: - On-demand full rides (P1)

    /// Load one full ride, decoding off-main.  Small LRU keeps the
    /// viewer/edit flows snappy without re-accumulating the library.
    func fullRide(id: UUID) async -> Ride? {
        if let cached = fullRideCache[id] {
            fullRideOrder.removeAll { $0 == id }
            fullRideOrder.append(id)
            return cached
        }
        let dir = directoryURL
        guard let ride = await Task.detached(priority: .userInitiated, operation: {
            Self.loadFullRide(id: id, in: dir)
        }).value else { return nil }
        cacheFullRide(ride)
        return ride
    }

    nonisolated private static func loadFullRide(id: UUID, in dir: URL) -> Ride? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = readRideData(at: fileURL(for: id, in: dir)) else { return nil }
        return try? decoder.decode(Ride.self, from: data)
    }

    private func cacheFullRide(_ ride: Ride) {
        fullRideCache[ride.id] = ride
        fullRideOrder.removeAll { $0 == ride.id }
        fullRideOrder.append(ride.id)
        while fullRideOrder.count > Self.fullRideCacheCap {
            let evicted = fullRideOrder.removeFirst()
            fullRideCache.removeValue(forKey: evicted)
        }
    }

    private func invalidateFullRide(id: UUID) {
        fullRideCache.removeValue(forKey: id)
        fullRideOrder.removeAll { $0 == id }
    }

    /// Stream full rides one at a time through `body` off-main —
    /// the aggregator primitive (bump grid, calibration).  Peak
    /// memory is a single decoded ride.  Missing/undecodable ids are
    /// skipped, matching reload()'s tolerance.
    func foldRides<T: Sendable>(
        ids: [UUID],
        initial: T,
        _ body: @escaping @Sendable (inout T, Ride) -> Void
    ) async -> T {
        let dir = directoryURL
        return await Task.detached(priority: .utility) {
            var acc = initial
            for id in ids {
                // v2.1 U4: one pool per ride.  Without it, the Foundation
                // temporaries from decoding hundreds of multi-MB ride files
                // accumulate until the whole loop ends — which is how a
                // library-wide fold reached a 467 MB peak and got the app
                // killed under background memory pressure three times in a
                // day.  Draining per iteration keeps the peak at one ride.
                autoreleasepool {
                    guard let ride = Self.loadFullRide(id: id, in: dir) else { return }
                    body(&acc, ride)
                }
            }
            return acc
        }.value
    }

    /// v2.0 P1: sync-path helper — the wire-format encode of one ride,
    /// produced off-main and not retained.  nil = ride file is gone
    /// (deleted) or undecodable.
    /// v2.1 U12: the **canonical** wire encoder.  Both the upload body and the
    /// content hash must come from here.
    ///
    /// `.sortedKeys` is not cosmetic, it is load-bearing.  `JSONEncoder` makes
    /// no guarantee about key order, and Swift seeds dictionary hashing per
    /// process, so the same `Ride` re-encoded produced a *different key order*
    /// every time — measured: two decodes of one file in a single process
    /// differed in 100,045 of 106,983 byte positions, identical length, wholly
    /// reordered. Every content hash we computed was therefore a fresh random
    /// value, which is why `/check-batch` never pruned and the app re-uploaded
    /// its whole library. With `.sortedKeys` the same ride hashes identically
    /// across separate processes.
    ///
    /// Do not add `.prettyPrinted` or remove `.sortedKeys` without
    /// understanding that it invalidates every stored hash.
    nonisolated static func wireEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    func encodedBody(id: UUID) async -> Data? {
        let dir = directoryURL
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let ride = Self.loadFullRide(id: id, in: dir) else { return nil }
            return try? Self.wireEncoder().encode(ride)
        }.value
    }

    /// v2.0 P1: content hashes for the L1 batch check, streamed
    /// off-main one ride at a time.  Ids whose file is gone are
    /// omitted from the result.
    func contentHashes(ids: [UUID]) async -> [(id: UUID, hash: String)] {
        let dir = directoryURL
        let cached = hashCache
        let (out, fresh) = await Task.detached(priority: .utility) { () -> ([(id: UUID, hash: String)], [UUID: HashCacheEntry]) in
            let encoder = Self.wireEncoder()
            var out: [(id: UUID, hash: String)] = []
            var fresh: [UUID: HashCacheEntry] = [:]
            for id in ids {
                let url = Self.fileURL(for: id, in: dir)
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = values?.fileSize ?? -1
                let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? -1
                // Unchanged file ⇒ unchanged bytes ⇒ unchanged hash.
                if let hit = cached[id], hit.fileSize == size, hit.fileModifiedEpoch == mtime {
                    out.append((id: id, hash: hit.hash))
                    continue
                }
                // See foldRides for why each iteration gets its own pool:
                // this loop decodes *and* re-encodes a ride, so it is the
                // heavier of the two.
                autoreleasepool {
                    guard let ride = Self.loadFullRide(id: id, in: dir),
                          let body = try? encoder.encode(ride) else { return }
                    let hash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
                    out.append((id: id, hash: hash))
                    fresh[id] = HashCacheEntry(hash: hash, fileSize: size, fileModifiedEpoch: mtime)
                }
            }
            return (out, fresh)
        }.value
        if !fresh.isEmpty {
            for (id, entry) in fresh { hashCache[id] = entry }
            persistHashCacheSoon()
        }
        return out
    }

    // MARK: - Mutations

    func save(_ ride: Ride) {
        let url = Self.plainURL(ride.id, in: directoryURL)
        do {
            let data = try encoder.encode(ride)
            try coordinatedWrite(data, to: url)
            retirePackedCopy(of: ride.id)
            upsertSummary(for: ride, at: url)
            cacheFullRide(ride)
            onRideSaved?(ride)
        } catch {
            // Silent save failure has historically been the worst failure mode of
            // this app — the ride looks saved but isn't on disk.  Log loudly via
            // OSLog (visible in Console.app) and surface to whoever wired up
            // onSaveFailed, so future versions can show a banner.  The in-memory
            // rides array is left unchanged so the rest of the app behaves
            // consistently with disk state.
            Self.log.error("Failed to save ride \(ride.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            onSaveFailed?(ride, error)
        }
    }

    /// Update the summaries array + persisted cache after a successful
    /// file write.
    private func upsertSummary(for ride: Ride, at url: URL) {
        let summary = ride.summary
        if let idx = rides.firstIndex(where: { $0.id == summary.id }) {
            rides[idx] = summary
        } else {
            rides.insert(summary, at: 0)
            rides.sort { $0.startedAt > $1.startedAt }
        }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        summaryCache[summary.id] = SummaryCacheEntry(
            summary: summary,
            fileSize: values?.fileSize ?? -1,
            fileModifiedEpoch: values?.contentModificationDate?.timeIntervalSince1970 ?? -1
        )
        persistSummaryCacheSoon()
    }

    func delete(_ summary: RideSummary) {
        delete(id: summary.id)
    }

    func delete(id: UUID) {
        coordinatedRemove(at: Self.plainURL(id, in: directoryURL))
        coordinatedRemove(at: Self.packedURL(id, in: directoryURL))
        rides.removeAll { $0.id == id }
        summaryCache.removeValue(forKey: id)
        hashCache.removeValue(forKey: id)
        invalidateFullRide(id: id)
        persistSummaryCacheSoon()
        onRideDeleted?(id)
    }

    /// Remove every ride from disk and from the in-memory list.  Fires
    /// `onRideDeleted` once per ride so the sync queue and the calibration
    /// store both follow.  Used by the "Clear my data" and "Delete account"
    /// flows in `WebAccountView`, where the user has explicitly asked for
    /// a clean slate.
    ///
    /// Iterates over a *snapshot* of the IDs rather than `rides` directly
    /// so the in-loop mutation of `rides` (via the onRideDeleted handler's
    /// access chain through `store.rides`) can't index-shift mid-iteration.
    ///
    /// File removals go through the coordinated path for the same reason
    /// `delete(_:)` does — the ubiquity container may have concurrent
    /// readers (Files app, another device) that benefit from coordination.
    func removeAll() {
        let snapshot = rides.map(\.id)
        for id in snapshot {
            coordinatedRemove(at: Self.plainURL(id, in: directoryURL))
            coordinatedRemove(at: Self.packedURL(id, in: directoryURL))
        }
        rides = []
        summaryCache = [:]
        fullRideCache = [:]
        fullRideOrder = []
        persistSummaryCacheSoon()
        for id in snapshot {
            onRideDeleted?(id)
        }
        onLibraryCleared?()
    }

    /// Update only the `brakeEvents` field of an existing ride in place,
    /// without firing `onRideSaved`.
    ///
    /// Used by the launch-time brake reprocessor (`BrakeReprocessor`) where
    /// going through `save(_:)` would inflate the Saved-tab badge (every
    /// backfilled ride would land in the sync queue as user-initiated) and
    /// recompute calibration N times unnecessarily.  Reprocessor saves are
    /// effectively backfill — the call site is responsible for enqueueing
    /// touched IDs as backfill on the sync coordinator after the batch.
    ///
    /// v2.0 P1: async — loads the full ride on demand first.  Returns
    /// `false` when the ride file is gone (deleted between snapshot
    /// and processing) or the write fails.
    @discardableResult
    func updateBrakeEvents(_ events: [BrakeEvent], forRideId id: UUID) async -> Bool {
        guard var ride = await fullRide(id: id) else { return false }
        ride.brakeEvents = events
        return persistQuietly(ride)
    }

    /// Update only the `healthKitWorkoutUUID` field of an existing ride
    /// in place, without firing `onRideSaved` — see the pre-P1 doc
    /// history for why the quiet path exists (loud saves cascaded
    /// multi-MB POSTs + calibration PUTs per stamped ride).
    ///
    /// v2.0 P1: async — loads the full ride on demand first.
    @discardableResult
    func updateHealthKitWorkoutUUID(_ uuid: UUID, forRideId id: UUID) async -> Bool {
        guard var ride = await fullRide(id: id) else { return false }
        ride.healthKitWorkoutUUID = uuid
        return persistQuietly(ride)
    }

    /// v2.0 R1: persist a server-authoritative copy of a ride —
    /// the pull half of the editedAt conflict rule.  Quiet on purpose:
    /// firing onRideSaved would re-enqueue the ride for upload and
    /// loop the very 409 that triggered the adoption.
    @discardableResult
    func adoptServerCopy(_ ride: Ride) -> Bool {
        persistQuietly(ride)
    }

    /// Shared quiet-persist: write the file and refresh summary +
    /// caches WITHOUT firing onRideSaved.
    private func persistQuietly(_ ride: Ride) -> Bool {
        let url = Self.plainURL(ride.id, in: directoryURL)
        do {
            let data = try encoder.encode(ride)
            try coordinatedWrite(data, to: url)
            retirePackedCopy(of: ride.id)
            upsertSummary(for: ride, at: url)
            cacheFullRide(ride)
            return true
        } catch {
            Self.log.error("Quiet persist failed for \(ride.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func rename(_ ride: Ride, to title: String) {
        var updated = ride
        updated.title = title
        // v2.0 Q1: renames are user content edits — stamp editedAt so a
        // future web-side editor can order conflicting edits.
        updated.editedAt = Date()
        save(updated)
    }

    // MARK: - Coordinated IO

    /// Atomic write wrapped in `NSFileCoordinator` so the iCloud sync engine
    /// (or another device touching the same file) sees a consistent snapshot.
    /// For local-only storage this adds negligible overhead and the
    /// coordinator simply gates the inner block.
    ///
    /// The coordinator's API is a little awkward: it takes an in-out NSError
    /// for *scheduling* errors and runs the closure synchronously.  Any IO
    /// error thrown from inside the closure is captured separately and
    /// re-thrown.
    private func coordinatedWrite(_ data: Data, to url: URL) throws {
        try Self.coordinatedWrite(data, to: url)
    }

    nonisolated private static func coordinatedWrite(_ data: Data, to url: URL) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var writeError: Error?
        coordinator.coordinate(writingItemAt: url, options: [.forReplacing], error: &coordinationError) { writeURL in
            do {
                try data.write(to: writeURL, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
    }

    /// Coordinated delete — same rationale as `coordinatedWrite`.  Failures
    /// are swallowed because the prior behavior was `try?` and the worst case
    /// (file leaks on disk) is recoverable.
    private func coordinatedRemove(at url: URL) {
        Self.coordinatedRemove(at: url)
    }

    nonisolated private static func coordinatedRemove(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        coordinator.coordinate(writingItemAt: url, options: [.forDeleting], error: &coordinationError) { deleteURL in
            try? FileManager.default.removeItem(at: deleteURL)
        }
    }

    // MARK: - Compressed storage (v2.3 C1)

    /// Old rides are stored LZMA-compressed as `<id>.json.xz`.
    ///
    /// Why it is worth doing: 92% of a ride file is `RidePoint.accelWindow`,
    /// a 5 s window of 50 Hz samples stored at every ~1 Hz point — so each
    /// sample is written about five times (consecutive windows share 200 of
    /// 250 values).  LZMA finds that repetition: measured 10.4x on the
    /// largest ride and 10.3x on a median one, with 63 ms to decompress a
    /// 20 MB ride.  Lossless; nothing about the ride changes.
    ///
    /// Why it is safe for sync: uploads and content hashes are computed
    /// from the *decoded* `Ride` re-encoded with `wireEncoder()`, never
    /// from file bytes.  A compressed file decodes to the identical ride,
    /// so its hash is identical and nothing re-uploads.
    ///
    /// Why `.xz`: Apple's `.lzma` output is a standard xz stream, so the
    /// name is honest and any tool can read it (`xz -d`, Python's `lzma`)
    /// — the scooter-report scripts read ride files directly.
    nonisolated static let packedSuffix = ".json.xz"

    nonisolated private static func plainURL(_ id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("\(id.uuidString).json")
    }

    nonisolated private static func packedURL(_ id: UUID, in dir: URL) -> URL {
        dir.appendingPathComponent("\(id.uuidString)\(packedSuffix)")
    }

    /// The file currently holding this ride.  Plain wins when both exist
    /// (see `loadSummaries`).  Falls back to the plain path when neither
    /// does, so callers keep their existing "file is gone" handling.
    nonisolated private static func fileURL(for id: UUID, in dir: URL) -> URL {
        let plain = plainURL(id, in: dir)
        if FileManager.default.fileExists(atPath: plain.path) { return plain }
        let packed = packedURL(id, in: dir)
        return FileManager.default.fileExists(atPath: packed.path) ? packed : plain
    }

    nonisolated private static func rideID(fromFileName name: String) -> UUID? {
        for suffix in [packedSuffix, ".json"] where name.hasSuffix(suffix) {
            return UUID(uuidString: String(name.dropLast(suffix.count)))
        }
        return nil
    }

    /// The one place ride bytes come off disk.  Every reader goes through
    /// here so none of them can mistake a compressed file for JSON.
    nonisolated private static func readRideData(at url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard url.lastPathComponent.hasSuffix(packedSuffix) else { return data }
        return try? (data as NSData).decompressed(using: .lzma) as Data
    }

    /// After a write: the plain file is now the truth, so a compressed
    /// copy is stale.  Left in place it would be harmless (plain wins) but
    /// would waste the space this feature exists to save.
    private func retirePackedCopy(of id: UUID) {
        Self.coordinatedRemove(at: Self.packedURL(id, in: directoryURL))
    }

    /// Compress rides older than `age`, at most `limit` per call, and
    /// return how many were converted.  Runs at background priority and
    /// does nothing in Low Power Mode or on a warm phone — this whole app
    /// spent v2.1 earning its battery numbers back, and a one-time
    /// migration of ~1.5 GB through LZMA is real CPU.  The backlog
    /// therefore clears over several launches; after that each launch
    /// typically finds a ride or two that just turned 14 days old.
    ///
    /// Recent rides stay plain because saving happens on the main actor
    /// and LZMA costs up to ~1.5 s on a long ride.  An edit to a
    /// compressed ride writes plain again; a later pass recompresses it.
    @discardableResult
    func compressOldRides(olderThan age: TimeInterval = 14 * 86_400, limit: Int = 25) async -> Int {
        let info = ProcessInfo.processInfo
        guard !info.isLowPowerModeEnabled, info.thermalState == .nominal || info.thermalState == .fair else {
            Self.log.info("compress: skipped (low power or thermal)")
            return 0
        }
        let cutoff = Date().addingTimeInterval(-age)
        let candidates = rides.filter { $0.startedAt < cutoff }.map(\.id)
        let dir = directoryURL
        struct Sig: Sendable { let size: Int; let mtime: TimeInterval }
        struct Converted: Sendable { let id: UUID; let old: Sig; let new: Sig; let before: Int; let after: Int }

        let done: [Converted] = await Task.detached(priority: .background) { () -> [Converted] in
            func sig(_ url: URL) -> Sig? {
                guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let size = v.fileSize, let m = v.contentModificationDate else { return nil }
                return Sig(size: size, mtime: m.timeIntervalSince1970)
            }
            var out: [Converted] = []
            for id in candidates where out.count < limit {
                if Task.isCancelled { break }
                autoreleasepool {
                    let plain = Self.plainURL(id, in: dir), packed = Self.packedURL(id, in: dir)
                    // Only rides present locally as plain JSON.  A file iCloud
                    // has evicted is not listed as `.json`, so this never
                    // triggers a download.
                    guard let before = sig(plain), let data = try? Data(contentsOf: plain),
                          let squeezed = try? (data as NSData).compressed(using: .lzma) as Data,
                          // Never swap a file we cannot read back byte-for-byte.
                          let check = try? (squeezed as NSData).decompressed(using: .lzma) as Data,
                          check == data
                    else { return }
                    do { try Self.coordinatedWrite(squeezed, to: packed) } catch { return }
                    // Delete the plain file only if it is still exactly what we
                    // compressed.  If an edit (here, or on another device via
                    // iCloud) landed meanwhile, keep it: plain wins on read, and
                    // the stale .xz is recompressed or retired later.
                    var removed = false
                    var err: NSError?
                    NSFileCoordinator().coordinate(writingItemAt: plain, options: .forDeleting, error: &err) { url in
                        guard let now = sig(url), now.size == before.size, now.mtime == before.mtime else { return }
                        removed = (try? FileManager.default.removeItem(at: url)) != nil
                    }
                    guard removed, let after = sig(packed) else { return }
                    out.append(Converted(id: id, old: before, new: after, before: before.size, after: after.size))
                }
            }
            return out
        }.value

        guard !done.isEmpty else { return 0 }
        // Carry the caches across instead of letting them miss.  They are
        // keyed on file size + mtime, which compression changes, but the
        // decoded ride — and so its summary and wire hash — does not.  Only
        // entries that matched the pre-compression file are carried; a stale
        // one is left to recompute as before.
        for c in done {
            if let e = summaryCache[c.id], e.fileSize == c.old.size, e.fileModifiedEpoch == c.old.mtime {
                summaryCache[c.id] = SummaryCacheEntry(summary: e.summary, fileSize: c.new.size, fileModifiedEpoch: c.new.mtime)
            }
            if let e = hashCache[c.id], e.fileSize == c.old.size, e.fileModifiedEpoch == c.old.mtime {
                hashCache[c.id] = HashCacheEntry(hash: e.hash, fileSize: c.new.size, fileModifiedEpoch: c.new.mtime)
            }
        }
        persistSummaryCacheSoon()
        persistHashCacheSoon()
        let b = done.reduce(0) { $0 + $1.before }, a = done.reduce(0) { $0 + $1.after }
        Self.log.info("compress: \(done.count) rides, \(b / 1_000_000) MB -> \(a / 1_000_000) MB")
        return done.count
    }
}
