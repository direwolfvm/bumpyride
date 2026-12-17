import Foundation

// v2.4 T3: a route's statistics as bumpyride.me computes them
// (`GET /api/me/routes/{id}/stats`, docs/ROUTE_STATS_IOS_HANDOFF.md).
//
// The phone can total up a route's rides from their summaries, but the
// server has every ride's full track and events in one place, so it can say
// things the phone would have to read a hundred ride files for: how often
// something happens per ride, and where along the route it happens.
//
// Private: this includes the route's coordinates and the rider's own
// labels. It is fetched when a route's page opens and kept only while the
// page is up. Nothing here is written to disk.
//
// Distances are meters, durations seconds, speeds m/s, bumpiness g. Only
// the fields the page shows are decoded; the rest (and anything added
// later) is ignored.
//
// v2.4 T5: the same answer can be about a pair's two routes together
// (`?pair=1`, docs/ROUTE_PAIRS_IOS_HANDOFF.md). It is the same shape over
// both routes' rides, plus the fields marked "pair" below.

nonisolated struct RouteStatsData: Decodable, Equatable, Sendable {
    /// The meaning of the fields this app reads. A different version is
    /// not shown rather than shown wrongly.
    static let supportedVersion = 1

    struct RouteInfo: Decodable, Equatable, Sendable {
        /// Rides the route lists, and how many of them the server has.
        let ridesListed: Int
        let ridesSynced: Int
        /// Lowercase on the wire.
        let id: String?
        let name: String?
    }

    /// Pair: one of the two routes, with its own typical ride.
    struct Direction: Decodable, Equatable, Sendable {
        let route: RouteInfo
        let typical: Typical
        var routeID: UUID? { route.id.flatMap(UUID.init(uuidString:)) }
    }

    /// Pair: one direction's share of a count. Always in `directions`
    /// order, one entry each, zeros included.
    struct Share: Decodable, Equatable, Sendable {
        let routeId: String
        /// An event kind's split.
        let total: Int?
        /// A place's split.
        let rides: Int?
        let events: Int?
    }

    /// Pair: events too far from the shared line to place on it.
    struct Unplaced: Decodable, Equatable, Sendable {
        let key: String
        let routeId: String
        let events: Int
    }

    struct Spread: Decodable, Equatable, Sendable {
        let median: Double
        let fastest: Double
        let slowest: Double
        /// `p10`–`p90` is the "most rides take" range.
        let p10: Double
        let p90: Double
    }

    struct Typical: Decodable, Equatable, Sendable {
        /// Nil when no ride has synced.
        let durationSec: Spread?
        let distanceM: Double?
        /// Total distance over total time, stops included. One ride with
        /// a long stop drags it down.
        let speedMps: Double?
        /// The middle ride's own average speed: what belongs beside the
        /// typical time. Absent from older servers.
        let medianSpeedMps: Double?
        /// The speed to show, and what to call it.
        var shownSpeed: (value: Double, label: String)? {
            if let medianSpeedMps { return (medianSpeedMps, "typical speed") }
            return speedMps.map { ($0, "average speed") }
        }
    }

    struct Tag: Decodable, Equatable, Sendable {
        let label: String
        let count: Int
    }

    /// One kind of thing that happens on rides: hard brakes, close calls,
    /// a logged kind, or one of the rider's own labels.
    struct Event: Decodable, Equatable, Sendable, Identifiable {
        /// `hard-brake`, `close-call`, `other:<kind>` or `custom:<label>`.
        let key: String
        let label: String
        let total: Int
        let ridesWith: Int
        /// Rides recorded after the app could log this kind. Rates use
        /// it, so older rides don't understate them.
        let ridesCounted: Int
        let perRide: Double?
        let share: Double?
        let breakdown: [Tag]?
        /// Hard brakes marked as false triggers, left out of the counts.
        let excluded: Int?
        /// Pair: how many in each direction.
        let byRoute: [Share]?
        var id: String { key }
    }

    struct Bin: Decodable, Equatable, Sendable {
        /// Where this stretch starts, from the route's start.
        let atM: Double
        /// Nil where no sampled ride has data.
        let bumpiness: Double?
        let lat: Double
        let lon: Double
    }

    struct AlongEvent: Decodable, Equatable, Sendable, Identifiable {
        let key: String
        let label: String
        /// Per stretch: how many rides had this event there.
        let ridesPerBin: [Int]
        var id: String { key }
    }

    struct Hotspot: Decodable, Equatable, Sendable, Identifiable {
        let key: String
        let atM: Double
        let lat: Double
        let lon: Double
        /// "On `rides` of `ridesCounted` rides", `events` times in all.
        let rides: Int
        let events: Int
        let ridesCounted: Int
        /// Pair: how many rides had it here in each direction.
        let byRoute: [Share]?
        var id: String { "\(key)@\(atM)" }
    }

    struct Along: Decodable, Equatable, Sendable {
        let lengthM: Double
        let binM: Double
        /// The bumpiness profile averages the latest this-many rides.
        let sampleRides: Int?
        let bins: [Bin]
        let events: [AlongEvent]
        let hotspots: [Hotspot]
        /// Pair: per kind and direction, what could not be put on the
        /// line. Zeros are left out.
        let unplaced: [Unplaced]?
    }

    let statsVersion: Int
    let route: RouteInfo
    let typical: Typical
    let events: [Event]
    /// Nil when no ride has synced or the track is very short.
    let along: Along?
    /// Pair: "pair". Absent for one route.
    let scope: String?
    /// Pair: the two routes, older first. The first is the one distance
    /// is measured along.
    let directions: [Direction]?

    /// An answer about a pair's two routes together.
    var isPair: Bool { scope == "pair" && directions?.count == 2 }

    /// The server's answer, or nil when it can't be read or is a version
    /// this app doesn't know the meaning of.
    static func decode(_ data: Data) -> RouteStatsData? {
        guard let stats = try? JSONDecoder().decode(RouteStatsData.self, from: data),
              stats.statsVersion == supportedVersion else { return nil }
        return stats
    }

    /// The answer to a question about a pair. A server from before pairs
    /// ignores the question and answers about the one route with a 200;
    /// that is not shown as if it were both.
    static func decodePair(_ data: Data) -> RouteStatsData? {
        guard let stats = decode(data), stats.isPair else { return nil }
        return stats
    }

    /// Pair: what could not be placed on the line for a kind, by route id
    /// (lowercase), in `directions` order.
    func unplaced(for key: String?) -> [(routeId: String, events: Int)] {
        let mine = (along?.unplaced ?? []).filter { $0.key == key && $0.events > 0 }
        return (directions ?? []).compactMap { direction in
            guard let id = direction.route.id, let entry = mine.first(where: { $0.routeId.lowercased() == id.lowercased() }) else { return nil }
            return (id, entry.events)
        }
    }

    // MARK: - What the page says

    /// Kinds that happened at least once, in the server's order.
    var eventsThatHappened: [Event] { events.filter { $0.total > 0 } }

    /// Kinds that can be shown along the route: located at least once.
    var locatedKinds: [AlongEvent] {
        guard let along else { return [] }
        return along.events.filter { e in e.ridesPerBin.count == along.bins.count && e.ridesPerBin.contains { $0 > 0 } }
    }

    /// The kind to show first: one with a place that stands out, if any.
    var defaultKind: String? {
        let located = locatedKinds
        let withHotspot = Set(along?.hotspots.map(\.key) ?? [])
        return (located.first { withHotspot.contains($0.key) } ?? located.first)?.key
    }

    func hotspots(for key: String?) -> [Hotspot] {
        (along?.hotspots ?? []).filter { $0.key == key }
    }

    /// "3.3 per ride", "about 1 in 4 rides"…: how often, in words.
    static func rate(_ event: Event) -> String? {
        guard event.ridesCounted > 0, let perRide = event.perRide else { return nil }
        if perRide >= 0.95 { return String(format: "%.1f per ride", perRide) }
        guard let share = event.share, share > 0 else { return nil }
        let oneIn = (1 / share).rounded()
        return oneIn <= 1 ? "most rides" : "about 1 ride in \(Int(oneIn))"
    }

    /// "Safety 9 · Not tagged 306". Empty when there are no tags.
    static func tags(_ event: Event) -> String {
        let tags = (event.breakdown ?? []).filter { $0.count > 0 }
        guard tags.count > 1 || tags.first.map({ $0.label != "Not tagged" }) == true else { return "" }
        return tags.map { "\($0.label) \($0.count)" }.joined(separator: " · ")
    }
}
