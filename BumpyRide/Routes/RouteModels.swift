import Foundation
import CoreLocation

// v2.4 T1: routes.
//
// A route is a named path the rider takes more than once: the commute in,
// the commute home, the loop around the park. Rides are added to a route so
// they can be compared with each other: points, bumpiness and reports, ride
// by ride.
//
// This file is the pure half: what a ride's path looks like in a form small
// enough to keep and compare (`RouteSignature`), and the route itself.

/// A ride's path, reduced to what is needed to tell whether another ride
/// took the same one: where it started, where it ended, and which 150 m
/// squares of ground it passed through.
///
/// About 100 integers for a 12 km ride, against several megabytes for the
/// ride itself, so every ride's signature can stay on hand.
nonisolated struct RouteSignature: Codable, Hashable, Sendable {
    var startLatitude: Double
    var startLongitude: Double
    var endLatitude: Double
    var endLongitude: Double
    /// The squares passed through, packed and sorted.
    var cells: [Int64]
    var lengthMeters: Double

    /// Side of a square. Wide enough to absorb GPS scatter and which side
    /// of the street was ridden; narrow enough that the next street over is
    /// a different square.
    static let cellMeters = 150.0
    /// Rides shorter than this have no path to speak of.
    static let minimumLengthMeters = 800.0

    /// Two rides are the same route when they share at least this much of
    /// their ground (intersection over union)...
    static let minimumOverlap = 0.6
    /// ...and start and end within this distance of each other. Direction
    /// matters: the ride in and the ride home are two routes.
    static let endpointMeters = 400.0

    private static let latitudeStep = cellMeters / 111_320.0

    static func cell(latitude: Double, longitude: Double) -> Int64 {
        // Longitude squares are sized for the whole degree of latitude the
        // point is in, so the grid is the same for every ride and only
        // changes at a degree line.
        let band = latitude.rounded()
        let longitudeStep = latitudeStep / max(0.2, cos(band * .pi / 180))
        let y = Int64((latitude / latitudeStep).rounded(.down))
        let x = Int64((longitude / longitudeStep).rounded(.down))
        return (y << 32) | (x & 0xFFFF_FFFF)
    }

    /// Nil for a ride too short, or with too few fixes, to have a route.
    init?(points: [RidePoint]) {
        guard points.count >= 20, let first = points.first, let last = points.last else { return nil }
        var seen = Set<Int64>()
        var length = 0.0
        var previous = first
        for p in points {
            seen.insert(Self.cell(latitude: p.latitude, longitude: p.longitude))
            length += Self.distance(previous.latitude, previous.longitude, p.latitude, p.longitude)
            previous = p
        }
        guard length >= Self.minimumLengthMeters else { return nil }
        startLatitude = first.latitude
        startLongitude = first.longitude
        endLatitude = last.latitude
        endLongitude = last.longitude
        cells = seen.sorted()
        lengthMeters = length
    }

    static func distance(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let r = 6_371_000.0
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let dp = p2 - p1, dl = (lon2 - lon1) * .pi / 180
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * atan2(sqrt(a), sqrt(1 - a))
    }

    /// Share of ground in common, 0...1. Both lists are sorted, so this is
    /// one pass.
    func overlap(with other: RouteSignature) -> Double {
        var i = 0, j = 0, both = 0
        while i < cells.count, j < other.cells.count {
            if cells[i] == other.cells[j] { both += 1; i += 1; j += 1 }
            else if cells[i] < other.cells[j] { i += 1 }
            else { j += 1 }
        }
        let either = cells.count + other.cells.count - both
        return either == 0 ? 0 : Double(both) / Double(either)
    }

    func isSameRoute(as other: RouteSignature) -> Bool {
        Self.distance(startLatitude, startLongitude, other.startLatitude, other.startLongitude) < Self.endpointMeters
            && Self.distance(endLatitude, endLongitude, other.endLatitude, other.endLongitude) < Self.endpointMeters
            && overlap(with: other) >= Self.minimumOverlap
    }

    /// v2.4 T4: the other path runs the other way: it starts where this
    /// one ends and ends where this one starts. The ground between is not
    /// compared, because the way home is often on different streets (one-
    /// way pairs, a different bridge ramp) and is still the way home.
    func isReverse(of other: RouteSignature) -> Bool {
        Self.distance(startLatitude, startLongitude, other.endLatitude, other.endLongitude) < Self.endpointMeters
            && Self.distance(endLatitude, endLongitude, other.startLatitude, other.startLongitude) < Self.endpointMeters
    }
}

/// A named route and the rides on it.
nonisolated struct RideRoute: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var createdAt = Date()
    /// The path that defines the route: the ride it was created from. New
    /// rides are compared with this, so the route means the same thing on
    /// every device and however many rides it holds. Nil for a route made
    /// from a ride too short to have a path; nothing auto-matches it.
    var reference: RouteSignature?
    /// A ride is on at most one route.
    var rideIDs: [UUID] = []
    /// v2.4 T4: the route that runs the other way (the ride home, for the
    /// ride in), when the rider has paired them. Each of the two names the
    /// other; a link only one side holds counts as no link (`pairs`).
    /// Absent from the file when nil.
    var pairedRouteID: UUID?
}

extension RideRoute {
    /// The routes file's bytes: what is written to disk and what is sent to
    /// bumpyride.me. Sorted keys and whole-second dates, so two copies of
    /// the same routes are the same bytes and can be compared.
    static func encode(_ routes: [RideRoute]) -> Data {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return (try? e.encode(routes)) ?? Data("[]".utf8)
    }

    static func decode(_ data: Data) -> [RideRoute]? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode([RideRoute].self, from: data)
    }

    /// Reconcile this phone's routes with the server's, given the copy both
    /// last agreed on (`base`).
    ///
    /// Routes can change on two devices between syncs, so neither side is
    /// simply right. Per route:
    /// - made on either side since `base` → kept;
    /// - deleted on either side → deleted (a delete beats an edit);
    /// - renamed here → this name, otherwise the server's;
    /// - rides: everything either side has, less what either side removed.
    ///
    /// A ride ends up on one route: where this phone has it, if it has it
    /// anywhere.
    ///
    /// Order follows the server (its routes, then ones new here; within a
    /// route its rides, then ones added here). Order means nothing to the
    /// rider, but it makes two devices settle on identical bytes instead
    /// of each re-sending its own arrangement for ever.
    static func merge(base: [RideRoute], local: [RideRoute], remote: [RideRoute]) -> [RideRoute] {
        let baseByID = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let localByID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var remoteIDs = Set<UUID>()
        var out: [RideRoute] = []

        for theirs in remote where remoteIDs.insert(theirs.id).inserted {
            guard let mine = localByID[theirs.id] else {
                // Not on this phone: new there, unless it was deleted here.
                if baseByID[theirs.id] == nil { out.append(theirs) }
                continue
            }
            var merged = theirs
            var removed = Set<UUID>()
            // The pair link, like the name: this phone's if it changed
            // it, otherwise the server's.
            merged.pairedRouteID = theirs.pairedRouteID ?? mine.pairedRouteID
            if let was = baseByID[theirs.id] {
                if mine.name != was.name { merged.name = mine.name }
                merged.pairedRouteID = mine.pairedRouteID != was.pairedRouteID ? mine.pairedRouteID : theirs.pairedRouteID
                removed = Set(was.rideIDs).subtracting(mine.rideIDs).union(Set(was.rideIDs).subtracting(theirs.rideIDs))
            }
            // With no common ancestor (a first sync, or after the server
            // was cleared) nothing counts as removed: both sides' rides.
            var seen = Set<UUID>()
            merged.rideIDs = (theirs.rideIDs + mine.rideIDs).filter { !removed.contains($0) && seen.insert($0).inserted }
            merged.reference = theirs.reference ?? mine.reference
            out.append(merged)
        }
        // On this phone only: new here, unless it was deleted there.
        var localIDs = Set<UUID>()
        for mine in local where localIDs.insert(mine.id).inserted && !remoteIDs.contains(mine.id) && baseByID[mine.id] == nil {
            out.append(mine)
        }

        // One route per ride. This phone's own placement wins while that
        // route still has the ride; otherwise the first route that does.
        var home: [UUID: UUID] = [:]
        for route in local { for ride in route.rideIDs where home[ride] == nil { home[ride] = route.id } }
        let holds = Dictionary(out.map { ($0.id, Set($0.rideIDs)) }, uniquingKeysWith: { a, _ in a })
        var placed = Set<UUID>()
        for i in out.indices {
            out[i].rideIDs = out[i].rideIDs.filter { ride in
                if let owner = home[ride], holds[owner]?.contains(ride) == true { return owner == out[i].id }
                return placed.insert(ride).inserted
            }
        }
        return withMutualPairs(out)
    }

    /// Drop every pair link that isn't held by both routes. Two devices
    /// can each pair a route with a different partner, and a paired route
    /// can be deleted on one of them; what is left after a merge is only
    /// the links both ends agree on.
    static func withMutualPairs(_ routes: [RideRoute]) -> [RideRoute] {
        let linkByID = Dictionary(routes.map { ($0.id, $0.pairedRouteID) }, uniquingKeysWith: { a, _ in a })
        var out = routes
        for i in out.indices {
            guard let partner = out[i].pairedRouteID else { continue }
            if partner == out[i].id || linkByID[partner] != .some(.some(out[i].id)) { out[i].pairedRouteID = nil }
        }
        return out
    }

    /// What to call a pair's two routes where there is little room (a
    /// switch, a chart legend): their names without the words both begin
    /// or end with. "Home To Work - River Trail" and "Work To Home -
    /// River Trail" become "Home To Work" and "Work To Home". Names with
    /// nothing in common, or nothing left, are returned as they are; two
    /// identical names get a number.
    static func shortNames(_ a: String, _ b: String) -> (String, String) {
        guard a != b else { return (a + " 1", b + " 2") }
        var first = a.split(separator: " "), second = b.split(separator: " ")
        while let x = first.last, let y = second.last, x == y { first.removeLast(); second.removeLast() }
        while let x = first.first, let y = second.first, x == y { first.removeFirst(); second.removeFirst() }
        // A separator left dangling by the cut: "Home To Work -".
        let edges = CharacterSet(charactersIn: " -–—:·,/()|")
        let shortA = first.joined(separator: " ").trimmingCharacters(in: edges)
        let shortB = second.joined(separator: " ").trimmingCharacters(in: edges)
        return shortA.isEmpty || shortB.isEmpty ? (a, b) : (shortA, shortB)
    }

    /// The order a pair is shown in, the same on every device: the older
    /// route first.
    static func inPairOrder(_ a: RideRoute, _ b: RideRoute) -> (RideRoute, RideRoute) {
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt ? (a, b) : (b, a) }
        return a.id.uuidString < b.id.uuidString ? (a, b) : (b, a)
    }
}

/// One ride's figures on a route's page.
nonisolated struct RouteRideStats: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let startedAt: Date
    let duration: TimeInterval
    let distanceMeters: Double
    let averageBumpiness: Double
    let maxBumpiness: Double
    /// Close calls plus logged events.
    let reports: Int
    let hardBrakes: Int
    /// Nil while loading, or when the ride earned none (pocket mode,
    /// sharing off, never synced).
    let points: Int?
    /// The route the ride is on: which way it went, when a pair's rides
    /// are shown together.
    let routeName: String

    init(_ ride: RideSummary, points: Int?, routeName: String = "") {
        self.routeName = routeName
        id = ride.id
        title = ride.title
        startedAt = ride.startedAt
        duration = ride.duration
        distanceMeters = ride.distanceMeters
        averageBumpiness = ride.averageBumpiness
        maxBumpiness = ride.maxBumpiness
        reports = (ride.closeCallEvents?.count ?? 0) + (ride.otherEvents?.count ?? 0)
        hardBrakes = ride.brakeEvents?.count ?? 0
        self.points = points
    }
}

/// A route's figures across its rides.
nonisolated struct RouteTotals: Hashable, Sendable {
    var rides = 0
    var totalDistanceMeters = 0.0
    var averageDuration: TimeInterval = 0
    var fastestDuration: TimeInterval?
    var averageBumpiness = 0.0
    var totalReports = 0
    var totalPoints = 0
    /// Rides whose points are known; the average is over these only.
    var scoredRides = 0
    var averagePoints: Double? { scoredRides == 0 ? nil : Double(totalPoints) / Double(scoredRides) }

    init(_ stats: [RouteRideStats]) {
        guard !stats.isEmpty else { return }
        rides = stats.count
        totalDistanceMeters = stats.reduce(0) { $0 + $1.distanceMeters }
        averageDuration = stats.reduce(0) { $0 + $1.duration } / Double(stats.count)
        fastestDuration = stats.map(\.duration).min()
        averageBumpiness = stats.reduce(0) { $0 + $1.averageBumpiness } / Double(stats.count)
        totalReports = stats.reduce(0) { $0 + $1.reports }
        let scored = stats.compactMap(\.points)
        scoredRides = scored.count
        totalPoints = scored.reduce(0, +)
    }
}
