import Foundation
import Observation

// v2.4 T1: the rider's routes, and which rides are on them.
//
// Routes live in one small file in the same place as the rides (iCloud
// Drive when it is on), in a `Routes` folder beside `Rides`. They are
// deliberately NOT a field on the ride: a ride's file is what gets hashed
// and uploaded, so stamping a route onto 100 rides would re-upload 100
// rides. `RouteSync` keeps the same file in step with bumpyride.me for a
// connected rider (docs/ROUTES.md, docs/ROUTES_IOS_HANDOFF.md).
//
// Each ride's path signature is cached on this device only. It is derived
// from the ride and can always be recomputed, and it is what makes "find
// the other rides on this route" a comparison of small lists rather than a
// re-read of the whole library.

@Observable
final class RouteStore {
    private(set) var routes: [RideRoute] = []

    /// Set while the library is being read for signatures.
    private(set) var scan: Scan?
    nonisolated struct Scan: Equatable, Sendable {
        var done: Int
        var total: Int
    }

    nonisolated private static let log = DebugLog(category: "routes")

    /// The rider changed a route on this phone (not: routes arrived from
    /// iCloud or bumpyride.me). `RouteSync` pushes on this.
    @ObservationIgnored var onLocalChange: (() -> Void)?

    @ObservationIgnored private let routesFile: URL
    @ObservationIgnored private let cacheFile: URL
    /// Path signatures by ride. Device-local.
    @ObservationIgnored private var signatures: [UUID: RouteSignature] = [:]
    /// Rides read and found to have no path (too short), so they are not
    /// read again every time.
    @ObservationIgnored private var pathless: Set<UUID> = []

    nonisolated private struct Cache: Codable, Sendable {
        var signatures: [UUID: RouteSignature]
        var pathless: Set<UUID>
    }

    /// - Parameters:
    ///   - directory: where `routes.json` lives; shared with other devices.
    ///   - cacheDirectory: where the signature cache lives; this device only.
    init(directory: URL, cacheDirectory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        routesFile = directory.appendingPathComponent("routes.json")
        cacheFile = cacheDirectory.appendingPathComponent("route-signatures.json")
        reload()
        if let data = try? Data(contentsOf: cacheFile),
           let cache = try? JSONDecoder().decode(Cache.self, from: data) {
            signatures = cache.signatures
            pathless = cache.pathless
        }
    }

    // MARK: - Persistence

    /// Read the routes file again: at launch, and when the app comes back
    /// to the front, since another device may have changed it.
    func reload() {
        var read: [RideRoute]?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: routesFile, options: [], error: &error) { url in
            guard let data = try? Data(contentsOf: url) else { return }
            read = RideRoute.decode(data)
        }
        if let read { routes = read }
    }

    private func save() {
        write()
        onLocalChange?()
    }

    /// Take routes reconciled with bumpyride.me. Written to the file like
    /// any change, but not announced as a local one, or adopting the
    /// server's copy would push it straight back.
    func adopt(_ merged: [RideRoute]) {
        guard RideRoute.encode(merged) != RideRoute.encode(routes) else { return }
        routes = merged
        write()
    }

    /// The rider cleared their data: routes go with the rides. A route's
    /// end points are, in effect, a home and a workplace.
    func removeAll() {
        guard !routes.isEmpty else { return }
        routes = []
        save()
    }

    private func write() {
        let data = RideRoute.encode(routes)
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: routesFile, options: .forReplacing, error: &error) { url in
            do { try data.write(to: url, options: .atomic) } catch {
                Self.log.error("routes: save failed: \(error.localizedDescription)")
            }
        }
    }

    private func saveCacheSoon() {
        let snapshot = Cache(signatures: signatures, pathless: pathless)
        let url = cacheFile
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Lookups

    func route(_ id: UUID?) -> RideRoute? {
        guard let id else { return nil }
        return routes.first { $0.id == id }
    }

    func route(forRide rideID: UUID) -> RideRoute? {
        routes.first { $0.rideIDs.contains(rideID) }
    }

    // MARK: - Pairs (v2.4 T4)

    /// The route paired with this one, if they are paired: each has to
    /// name the other.
    func partner(of routeID: UUID?) -> RideRoute? {
        guard let mine = route(routeID), let other = route(mine.pairedRouteID),
              other.id != mine.id, other.pairedRouteID == mine.id else { return nil }
        return other
    }

    /// Two routes can be paired when one runs the other way: it starts
    /// where the other ends, and ends where the other starts.
    func canPair(_ a: RideRoute, _ b: RideRoute) -> Bool {
        guard a.id != b.id, let pathA = a.reference, let pathB = b.reference else { return false }
        return pathA.isReverse(of: pathB)
    }

    /// The routes this one could be paired with: unpaired, and running the
    /// other way. Best first: the one sharing the most ground.
    func pairCandidates(for routeID: UUID) -> [RideRoute] {
        guard let mine = route(routeID), let path = mine.reference else { return [] }
        return pairCandidates(for: path, excluding: routeID)
    }

    /// The same, for a path that isn't a route yet (the New Route sheet).
    func pairCandidates(for path: RouteSignature, excluding routeID: UUID? = nil) -> [RideRoute] {
        routes
            .filter { $0.id != routeID && partner(of: $0.id) == nil }
            .compactMap { route in route.reference.map { (route, $0) } }
            .filter { $0.1.isReverse(of: path) }
            .sorted { $0.1.overlap(with: path) > $1.1.overlap(with: path) }
            .map(\.0)
    }

    /// Pair two routes. Either one's earlier pairing ends. Their rides stay
    /// where they are: a pair is two routes shown together, not one route.
    func pair(_ a: UUID, with b: UUID) {
        guard let first = route(a), let second = route(b), canPair(first, second) else { return }
        for i in routes.indices where [a, b].contains(routes[i].pairedRouteID) || [a, b].contains(routes[i].id) {
            routes[i].pairedRouteID = nil
        }
        if let i = routes.firstIndex(where: { $0.id == a }) { routes[i].pairedRouteID = b }
        if let i = routes.firstIndex(where: { $0.id == b }) { routes[i].pairedRouteID = a }
        save()
        Self.log.info("routes: paired \"\(first.name)\" with \"\(second.name)\"")
    }

    func unpair(_ routeID: UUID) {
        guard unlink(routeID) else { return }
        save()
    }

    /// Clear this route's link and any link to it. True if anything changed.
    @discardableResult
    private func unlink(_ routeID: UUID) -> Bool {
        var changed = false
        for i in routes.indices where routes[i].pairedRouteID == routeID || (routes[i].id == routeID && routes[i].pairedRouteID != nil) {
            routes[i].pairedRouteID = nil
            changed = true
        }
        return changed
    }

    /// Every ride that is on some route.
    var assignedRideIDs: Set<UUID> {
        Set(routes.flatMap(\.rideIDs))
    }

    /// The route a ride's path matches, if any: for the save card.
    func suggestion(for ride: Ride) -> RideRoute? {
        guard let signature = RouteSignature(points: ride.points) else { return nil }
        return suggestion(for: signature)
    }

    func suggestion(for signature: RouteSignature) -> RideRoute? {
        // The best overlap wins when two routes share most of a path.
        routes
            .compactMap { route in route.reference.map { (route, $0) } }
            .filter { $0.1.isSameRoute(as: signature) }
            .max { $0.1.overlap(with: signature) < $1.1.overlap(with: signature) }?.0
    }

    // MARK: - Changes

    /// Make a route from a ride. The ride's path becomes what the route
    /// means; the ride leaves any route it was on.
    @discardableResult
    func createRoute(named name: String, from ride: Ride) -> RideRoute {
        let signature = RouteSignature(points: ride.points)
        remember(signature, for: ride.id)
        detach(ride.id)
        // Whole seconds: the file keeps no fraction, and a route should
        // equal itself after a round trip through it.
        let route = RideRoute(name: Self.clean(name), createdAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)),
                              reference: signature, rideIDs: [ride.id])
        routes.append(route)
        save()
        Self.log.info("routes: created \"\(route.name)\" (\(signature?.cells.count ?? 0) cells)")
        return route
    }

    private static func clean(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Route" : String(trimmed.prefix(60))
    }

    private func detach(_ rideID: UUID) {
        for i in routes.indices { routes[i].rideIDs.removeAll { $0 == rideID } }
    }

    func add(_ rideID: UUID, to routeID: UUID) {
        guard routes.contains(where: { $0.id == routeID }) else { return }
        detach(rideID)
        if let i = routes.firstIndex(where: { $0.id == routeID }) { routes[i].rideIDs.append(rideID) }
        save()
    }

    func removeFromRoute(_ rideID: UUID) {
        detach(rideID)
        save()
    }

    func rename(_ routeID: UUID, to name: String) {
        guard let i = routes.firstIndex(where: { $0.id == routeID }) else { return }
        routes[i].name = Self.clean(name)
        save()
    }

    /// Delete the route. Its rides are untouched; they are simply no
    /// longer on a route.
    func delete(_ routeID: UUID) {
        unlink(routeID)
        routes.removeAll { $0.id == routeID }
        save()
    }

    /// Move every ride of one route onto another and delete the first. The
    /// surviving route keeps its own defining path, and its own pairing;
    /// the deleted route's pairing ends with it.
    /// What to tell the rider before a merge. Merging is one tap from
    /// pairing in the same menu, removes a route and has no undo, and for
    /// two routes that run opposite ways it is almost never what was
    /// meant: one route would hold both directions, and its times and
    /// statistics would describe neither.
    enum MergeCaution: Equatable {
        /// Two routes over the same ground the same way, or with nothing
        /// to compare. An ordinary merge.
        case none
        /// Opposite directions of one trip, not paired yet. Offer to pair.
        case oppositeDirections
        /// Opposite directions, already paired with each other.
        case pairedTogether
    }

    func mergeCaution(_ sourceID: UUID, into targetID: UUID) -> MergeCaution {
        guard let source = route(sourceID), let target = route(targetID) else { return .none }
        if partner(of: sourceID)?.id == targetID { return .pairedTogether }
        return canPair(source, target) ? .oppositeDirections : .none
    }

    func merge(_ sourceID: UUID, into targetID: UUID) {
        guard sourceID != targetID, let source = route(sourceID),
              let t = routes.firstIndex(where: { $0.id == targetID }) else { return }
        let have = Set(routes[t].rideIDs)
        routes[t].rideIDs.append(contentsOf: source.rideIDs.filter { !have.contains($0) })
        unlink(sourceID)
        routes.removeAll { $0.id == sourceID }
        save()
    }

    // MARK: - Rides coming and going

    private func remember(_ signature: RouteSignature?, for rideID: UUID) {
        if let signature {
            signatures[rideID] = signature
            pathless.remove(rideID)
        } else {
            signatures.removeValue(forKey: rideID)
            pathless.insert(rideID)
        }
        saveCacheSoon()
    }

    /// A ride was saved (new, trimmed, or the first half of a split): its
    /// path may have changed, so its signature is taken again.
    func rideSaved(_ ride: Ride) {
        remember(RouteSignature(points: ride.points), for: ride.id)
    }

    func rideDeleted(_ rideID: UUID) {
        signatures.removeValue(forKey: rideID)
        pathless.remove(rideID)
        if routes.contains(where: { $0.rideIDs.contains(rideID) }) {
            detach(rideID)
            save()
        }
        saveCacheSoon()
    }

    // MARK: - Finding the other rides on a route

    /// How many rides `addMatchingRides` would look through.
    func unassignedCount(among rides: [RideSummary]) -> Int {
        let assigned = assignedRideIDs
        return rides.filter { !assigned.contains($0.id) }.count
    }

    /// Go through the rides that are not on any route and add the ones
    /// whose path matches this route's. Rides already on a route are never
    /// moved. Returns how many were added.
    ///
    /// The first time, this has to read each of those rides to take its
    /// signature, which is the slow part (a few minutes for a few hundred
    /// rides); after that the signatures are on hand and it is immediate.
    @discardableResult
    func addMatchingRides(to routeID: UUID, among rides: [RideSummary], reading store: RideStore) async -> Int {
        guard let reference = route(routeID)?.reference, scan == nil else { return 0 }
        let assigned = assignedRideIDs
        let candidates = rides.map(\.id).filter { !assigned.contains($0) }
        let unread = candidates.filter { signatures[$0] == nil && !pathless.contains($0) }

        if !unread.isEmpty {
            scan = Scan(done: 0, total: unread.count)
            // In batches, so progress shows and a batch's worth of work is
            // kept if the app is closed part-way.
            let batch = 10
            var index = 0
            while index < unread.count {
                let ids = Array(unread[index..<min(index + batch, unread.count)])
                let found = await store.foldRides(ids: ids, initial: [UUID: RouteSignature?]()) { acc, ride in
                    acc[ride.id] = .some(RouteSignature(points: ride.points))
                }
                for id in ids {
                    // A ride that could not be read at all is left for next
                    // time rather than recorded as having no path.
                    guard let result = found[id] else { continue }
                    if let signature = result { signatures[id] = signature } else { pathless.insert(id) }
                }
                index += ids.count
                scan = Scan(done: index, total: unread.count)
                saveCacheSoon()
            }
            scan = nil
        }

        // Routes may have changed while the library was being read.
        let nowAssigned = assignedRideIDs
        let matches = candidates.filter { id in
            !nowAssigned.contains(id) && (signatures[id]?.isSameRoute(as: reference) ?? false)
        }
        guard !matches.isEmpty, let i = routes.firstIndex(where: { $0.id == routeID }) else { return 0 }
        routes[i].rideIDs.append(contentsOf: matches)
        save()
        Self.log.info("routes: added \(matches.count) matching rides to \"\(routes[i].name)\"")
        return matches.count
    }
}
