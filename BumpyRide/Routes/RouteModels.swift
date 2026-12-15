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

    init(_ ride: RideSummary, points: Int?) {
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
