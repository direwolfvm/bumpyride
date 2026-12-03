import Foundation
import CoreLocation

/// A single sample emitted while recording a ride: GPS position, the current
/// bumpiness RMS at the time of sampling, and a snapshot of the recent vertical
/// acceleration window (used to redraw the seismograph during playback).
///
/// The JSON wire-format keys are locked via the explicit `CodingKeys` enum so
/// downstream consumers (server, exports) don't break if a Swift property is
/// renamed during a refactor.  See `docs/SCHEMA.md` for the field-by-field spec.
///
/// **v3 addition**: `horizontalAccel` — magnitude of user acceleration
/// projected onto the plane perpendicular to gravity, in g-units (multiples
/// of 9.80665 m/s²).  Captures horizontal motion (braking, accelerating,
/// cornering) independent of phone orientation, since the projection is done
/// in the phone's body frame using CMDeviceMotion's gravity vector at the
/// same instant.  Optional because v1 and v2 rides don't have it.
/// v2.0 P1: per-ride metadata held in memory by the lazy `RideStore`
/// (see `Ride.summary`).  Derived values (`distanceMeters`,
/// `averageBumpiness`, `maxBumpiness`, `pointCount`) are computed once
/// at summary time and stored — the whole point is not needing
/// `points` to answer them.  Persisted in a local (non-iCloud) cache
/// keyed by ride-file size + mtime so relaunches skip full decodes.
nonisolated struct RideSummary: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var title: String
    var startedAt: Date
    var endedAt: Date
    var pocketMode: Bool?
    var pointCount: Int
    var distanceMeters: Double
    var averageBumpiness: Double
    var maxBumpiness: Double
    var brakeEvents: [BrakeEvent]?
    var closeCallEvents: [CloseCall]?
    var otherEvents: [OtherEvent]?
    var healthKitWorkoutUUID: UUID?

    var duration: TimeInterval { endedAt.timeIntervalSince(startedAt) }
}

// v2.0 O1: every model type below is `nonisolated`.  The project's
// default actor isolation is MainActor, which put the synthesized
// Codable/Hashable machinery on the main thread — meaning a 500+ MB
// ride-corpus decode at startup froze the UI.  These are pure value
// types with Sendable stored properties; nonisolated lets RideStore
// decode on a background task and the sync path encode off-main.

nonisolated struct RidePoint: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    var speed: Double
    var bumpiness: Double
    var accelWindow: [Float]
    /// Magnitude of horizontal-plane user acceleration at sample time, in
    /// g-units.  Used by `BrakeEventDetector` as a refinement signal layered
    /// on top of GPS speed derivative.  `nil` for points from v1/v2 rides
    /// recorded before this field existed — the detector falls back to GPS
    /// only for those.
    var horizontalAccel: Float?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case latitude
        case longitude
        case speed
        case bumpiness
        case accelWindow
        case horizontalAccel
    }
}

/// A user-reported close call — a near-miss with a vehicle, pedestrian, or
/// road hazard the rider tagged by tapping the "Log close call" button
/// during recording.
///
/// **User-initiated**, in contrast to `BrakeEvent` which is auto-detected
/// post-hoc.  Captured live during the ride at the moment of the tap;
/// timestamp + location are the only fields.  Severity, category, and notes
/// are deliberately out of scope for v1.0 of this feature — the design
/// goal is one-handed, no-look tap-to-log while riding.  Editor surfaces
/// in the saved-ride view let the user delete accidental taps.
///
/// Wire format additive — old clients ignore unknown fields, and `Ride`'s
/// `closeCallEvents` is itself optional, so legacy rides decode unchanged.
/// v2.0 M1: a user-reported point event that isn't a close call —
/// "something noteworthy happened here."  Two flavors, split by
/// `isCustom`:
///
///   • **Built-in kinds** (`isCustom == false`): drawn from
///     `OtherEvent.builtinKinds`, a stable registry shared with the web
///     app.  One kind at launch — `"blocked-lane"`.  These are
///     community data: eligible for the public maps, same as close
///     calls.
///
///   • **Custom kinds** (`isCustom == true`): free-text labels the
///     rider defines in Settings → Reportable Events.  Private to the
///     rider's own account — the server must never surface them in
///     public tiles (see `docs/OTHER_EVENTS_WEB_HANDOFF.md`).
///
/// `kind` holds the registry identifier for built-ins and the rider's
/// label verbatim for customs.  The `isCustom` flag (rather than a
/// registry lookup) is what the server keys privacy on, so it doesn't
/// need to track our registry to make the right call.
nonisolated struct OtherEvent: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    /// Registry identifier ("blocked-lane") or custom label verbatim.
    var kind: String
    /// `true` → rider-defined, account-private.  `false` → built-in
    /// registry kind, eligible for public maps.
    var isCustom: Bool

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// Human-facing name: registry display name for built-ins, the
    /// label itself for customs (it IS the display name).
    var displayName: String {
        if !isCustom, let builtin = Self.builtinKinds.first(where: { $0.kind == kind }) {
            return builtin.displayName
        }
        return kind
    }

    /// The built-in event registry.  Append-only and shared with the
    /// web app — identifiers are wire format, never rename one.
    static let builtinKinds: [(kind: String, displayName: String)] = [
        ("blocked-lane", "Blocked Lane"),
    ]

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case latitude
        case longitude
        case kind
        case isCustom
    }
}

nonisolated struct CloseCall: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    /// What the close call was with.  Added in v1.7 (J3) so the
    /// public bump map can disambiguate the type — a near-miss with
    /// a vehicle has different infrastructure implications from one
    /// with a pedestrian on a multi-use trail.  `nil` for rides
    /// recorded before the field existed; the live capture path
    /// stamps `.vehicle` by default (most common case), the saved-
    /// ride editor (J4) lets the user change it.
    var category: CloseCallCategory?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case latitude
        case longitude
        case category
    }
}

/// What a `CloseCall` was with.  Stored as a JSON string so the web
/// side and a future Android port can both consume it directly.
/// `unknown` is intentionally NOT a case here — the live modal
/// auto-dismisses to `.vehicle` (the documented default), and saved
/// edits always carry an intentional value.
nonisolated enum CloseCallCategory: String, Codable, Equatable, Sendable, CaseIterable {
    case vehicle
    case bike
    case pedestrian

    /// Human-readable label for the saved-ride editor's category
    /// picker and badge.  Capitalized noun form so it reads as a
    /// label, not an enum case.
    var displayLabel: String {
        switch self {
        case .vehicle: return "Vehicle"
        case .bike: return "Bike"
        case .pedestrian: return "Pedestrian"
        }
    }
}

/// A discrete hard-braking event detected post-hoc on a saved ride.  Sparse
/// (typically 0–10 per ride) — emitted by `BrakeEventDetector` from the saved
/// `points` array, not captured live during recording.
///
/// Located by the **timestamp + lat/lon at the moment of peak deceleration**.
/// `peakDecelerationMPS2` is the maximum sustained rate of speed reduction
/// during the event, in m/s² (positive = slowing).  `durationSeconds` is how
/// long the rate stayed above the detector's threshold.
///
/// Wire format additive — old clients ignore unknown fields, and `Ride`'s
/// `brakeEvents` is itself optional, so v1/v2 rides decode unchanged.
nonisolated struct BrakeEvent: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    var peakDecelerationMPS2: Double
    var durationSeconds: Double
    /// Why the rider braked, as categorized by the user.  Added in
    /// v1.7 (J2).  `nil` on legacy events and on freshly-detected
    /// events whose live categorization modal timed out — the
    /// playback UI renders nil as "Unknown" to match the
    /// documented dismissal-default semantic.  The saved-ride
    /// editor (J4) lets the user assign or change this.
    var category: BrakeEventCategory?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case latitude
        case longitude
        case peakDecelerationMPS2
        case durationSeconds
        case category
    }
}

/// User-supplied classification of a `BrakeEvent`.  Stored as a JSON
/// string for cross-platform clarity.  `nil` (not present) is the
/// "user dismissed the modal / hasn't categorized yet" state — see
/// `BrakeEvent.category` doc for the rendering semantic.  Different
/// from CloseCallCategory because we explicitly want an `.unknown`
/// case here: a brake that the detector emitted but the rider never
/// touched is meaningfully different from one the rider actively
/// flagged as `.other`.
nonisolated enum BrakeEventCategory: String, Codable, Equatable, Sendable, CaseIterable {
    /// Rider braked to avoid an accident or hazard.  Informs the
    /// public bump map's safety overlay (future).
    case safety
    /// Rider braked for a normal traffic reason — stoplight, stop
    /// sign, turn, view, etc.  Not safety-relevant.
    case other
    /// The detector triggered on something that wasn't really a
    /// brake (GPS noise, surface bump that looked like one).
    /// Lets the user filter false positives out of aggregate
    /// statistics.
    case error
    /// User saw the modal but dismissed without choosing.  Distinct
    /// from `nil` (modal timed out untouched) only in record-
    /// keeping; both render the same in the UI for now.
    case unknown

    /// Human-readable label for the saved-ride editor's category
    /// picker and badge.  Capitalized noun form so it reads as a
    /// label, not an enum case.  `error` displays as "False
    /// trigger" — the underlying enum case name is technical, the
    /// display label is plain-language.
    var displayLabel: String {
        switch self {
        case .safety: return "Safety"
        case .other: return "Other"
        case .error: return "False trigger"
        case .unknown: return "Unknown"
        }
    }
}

/// A complete saved ride: title, time bounds, ordered points, and the sensing mode
/// that was active when it was recorded.  Provides derived metrics (distance, max
/// and average bumpiness) plus pure-functional `trimmed` and `split` helpers used
/// by the editor.
///
/// One WeatherKit observation used while a ride was recording (v2.3 W1).
/// Wire format and server behaviour: `docs/WEATHER_IOS_HANDOFF.md`.
///
/// These are the readings the live weather chip already fetched — saving
/// them costs no extra WeatherKit calls.  The server uses them for weather
/// achievements: feels-like temperature, and head-on wind against the
/// ride's own heading.
///
/// Plain values rather than WeatherKit types so this file stays free of
/// the WeatherKit import; `WeatherCoordinator` does the conversion.  Field
/// names are the wire keys verbatim (synthesized `Codable`, and the wire
/// encoder sorts keys), and `windGustMps` is omitted when nil.
nonisolated struct WeatherSample: Codable, Hashable, Sendable {
    /// When the observation applies (`CurrentWeather.date`), not when it
    /// was fetched.  Also the dedup key: one entry per distinct timestamp.
    var timestamp: Date
    var temperatureC: Double
    /// Feels-like.  What the temperature achievements count against.
    var apparentTemperatureC: Double
    /// Same unit as `RidePoint.speed`.
    var windSpeedMps: Double
    /// Compass degrees the wind blows FROM — WeatherKit's convention, and
    /// the one `WindRelation` uses.
    var windDirectionDeg: Double
    var windGustMps: Double?
    /// `WeatherCondition.rawValue`, verbatim.  An open set on the server.
    var condition: String

    /// The bounds the server enforces.  It drops a reading outside them
    /// rather than failing the sync, but there is no point sending one.
    var isWithinServerBounds: Bool {
        let nums = [temperatureC, apparentTemperatureC, windSpeedMps, windDirectionDeg] + (windGustMps.map { [$0] } ?? [])
        return nums.allSatisfy(\.isFinite)
            && (-80...70).contains(temperatureC) && (-80...70).contains(apparentTemperatureC)
            && (0...120).contains(windSpeedMps) && (0...360).contains(windDirectionDeg)
            && (windGustMps.map { (0...120).contains($0) } ?? true)
    }

    /// The server's per-ride cap.
    static let maxPerRide = 500

    /// The readings that describe `start...end`: those inside it, plus the
    /// last one before `start`, which still describes the weather at the
    /// new start (the handoff's trim/split rule).  `end` is inclusive
    /// unless `endExclusive`.  `nil` in, `nil` out: a ride that predates
    /// the feature stays that way after an edit.
    static func covering(_ samples: [WeatherSample]?, from start: Date, to end: Date,
                         endExclusive: Bool = false) -> [WeatherSample]? {
        guard let samples else { return nil }
        let before = samples.filter { $0.timestamp < start }.max { $0.timestamp < $1.timestamp }
        let inside = samples.filter { $0.timestamp >= start && (endExclusive ? $0.timestamp < end : $0.timestamp <= end) }
        return (before.map { [$0] } ?? []) + inside
    }
}

/// The JSON wire-format keys are locked via the explicit `CodingKeys` enum, and the
/// custom `init(from:)` supplies sensible defaults for fields that didn't exist in
/// earlier on-disk records (`schemaVersion` → 1, `pocketMode` → nil), so old files
/// keep decoding after schema additions.  See `docs/SCHEMA.md`.
nonisolated struct Ride: Codable, Identifiable, Hashable {
    var id: UUID
    var title: String
    var startedAt: Date
    var endedAt: Date
    var points: [RidePoint]
    /// Whether the high-pass "pocket mode" filter was active when this ride was recorded.
    /// `nil` for rides recorded before the field existed.  Trim/split ops preserve the
    /// tag because they copy the whole struct (`var copy = self`).
    var pocketMode: Bool?
    /// Wire-format schema version.  Records on disk that predate the version field
    /// decode as `1` via the custom `init(from:)`.
    ///
    /// `1` — `accelWindow` was post-filter when `pocketMode == true` (the high-pass
    /// ran live during recording); raw otherwise.  `bumpiness` was RMS of the same.
    ///
    /// `2` — `accelWindow` is always raw vertical acceleration.  `bumpiness` is the
    /// raw RMS at recording time, but is recomputed via `reprocessedWithPocketHPF()`
    /// at save time / on retag when `pocketMode == true`, applying the HPF to the
    /// raw window before taking RMS.  Lets us decide mode after the fact and retag
    /// either direction without information loss.
    ///
    /// `3` — Adds three optional fields, all introduced together for the
    /// v1.3 release:
    ///  - `RidePoint.horizontalAccel` (g-units): per-sample horizontal-plane
    ///    accel magnitude, used by `BrakeEventDetector` for peak refinement.
    ///  - `brakeEvents`: post-hoc-detected hard-braking events.
    ///  - `closeCallEvents`: user-reported close calls captured live during
    ///    the ride.
    /// All three are independently optional.  Legacy v1/v2 rides decode
    /// with all three set to `nil`; the brake reprocessor populates the
    /// first two on launch.  Close calls aren't backfillable (the data
    /// doesn't exist for rides recorded before the feature shipped), so
    /// `closeCallEvents == nil` on a legacy ride stays `nil` indefinitely —
    /// treat it as semantically equivalent to `[]` for rendering.
    var schemaVersion: Int
    /// Hard-braking events detected on this ride.  `nil` means detection hasn't
    /// run yet (legacy rides queued for auto-reprocessing); `[]` means it ran
    /// and found nothing.  This distinction matters — see `BrakeEventDetector`
    /// and the launch-time reprocessor.
    var brakeEvents: [BrakeEvent]?
    /// User-reported close calls captured live during recording.  `nil` for
    /// rides predating the feature; `[]` for rides recorded with the feature
    /// available but no calls logged.  Both render as "no close calls" — no
    /// background reprocessor backfills these since the data is user-initiated.
    var closeCallEvents: [CloseCall]?
    /// v2.0 M1: user-reported "other" events (Blocked Lane + custom
    /// kinds).  Same additive-optional lifecycle as `closeCallEvents`:
    /// `nil` predates the feature, `[]` means feature present but
    /// nothing logged, and no reprocessor backfills user-initiated
    /// data.
    var otherEvents: [OtherEvent]?
    /// UUID of the `HKWorkout` we wrote to Apple Health for this ride, if
    /// any.  `nil` for rides never exported (the steady state for most
    /// rides until v1.5+) and for rides recorded before the integration
    /// existed.
    ///
    /// **Device-local semantics**: an HKWorkout UUID is only meaningful
    /// to the HealthKit store on the device that wrote it.  The field
    /// rides through the server's storage for now (added as an
    /// additive-optional JSON key, not interpreted server-side), but
    /// when a ride is restored to a different device the stamped UUID
    /// points to nothing in *that* device's HealthKit.
    ///
    /// The exporter's idempotency check (`HKMetadataKeyExternalUUID ==
    /// ride.id.uuidString`) handles the cross-device case correctly —
    /// it queries HealthKit by ride id, not by stamped UUID, so a
    /// re-export on a fresh device finds no match and writes cleanly.
    /// The only user-visible consequence is that a "✓ In Apple Health"
    /// badge on a restored ride may be wrong until reconciled by an
    /// actual export attempt.  Phase E's badge logic accepts this
    /// trade-off.
    var healthKitWorkoutUUID: UUID?
    /// v2.0 Q1: when the ride's CONTENT was last edited by the user
    /// (trim, split, rename) — additive optional, `nil` for rides never
    /// edited.  This is the conflict-detection hook for a future
    /// web-side editor: with both clients able to modify a ride, the
    /// server compares `editedAt` and keeps the newer edit instead of
    /// letting an iOS re-upload silently clobber a web edit (or vice
    /// versa).  See `docs/RIDE_EDIT_WEB_HANDOFF.md`.
    var editedAt: Date?
    /// v2.3 W1: WeatherKit readings used while recording, in time order.
    /// Same three states as `closeCallEvents`: `nil` predates the feature
    /// (and is *omitted* on the wire, so every existing ride keeps its
    /// exact bytes and content hash); `[]` means the feature was present
    /// but no fetch succeeded; otherwise the readings.  Not backfillable.
    var weatherSamples: [WeatherSample]?

    init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date,
        endedAt: Date,
        points: [RidePoint],
        pocketMode: Bool? = nil,
        schemaVersion: Int = 3,
        brakeEvents: [BrakeEvent]? = nil,
        closeCallEvents: [CloseCall]? = nil,
        otherEvents: [OtherEvent]? = nil,
        healthKitWorkoutUUID: UUID? = nil,
        weatherSamples: [WeatherSample]? = nil
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.points = points
        self.pocketMode = pocketMode
        self.schemaVersion = schemaVersion
        self.brakeEvents = brakeEvents
        self.closeCallEvents = closeCallEvents
        self.otherEvents = otherEvents
        self.healthKitWorkoutUUID = healthKitWorkoutUUID
        self.weatherSamples = weatherSamples
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case startedAt
        case endedAt
        case points
        case pocketMode
        case schemaVersion
        case brakeEvents
        case closeCallEvents
        case otherEvents
        case healthKitWorkoutUUID
        case editedAt
        case weatherSamples
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.startedAt = try c.decode(Date.self, forKey: .startedAt)
        self.endedAt = try c.decode(Date.self, forKey: .endedAt)
        self.points = try c.decode([RidePoint].self, forKey: .points)
        self.pocketMode = try c.decodeIfPresent(Bool.self, forKey: .pocketMode)
        // Records written before schemaVersion existed are treated as v1 — the format
        // they were emitted in.
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        // brakeEvents missing → nil → reprocessor will run detection on launch.
        // brakeEvents == [] → detection has already run and found nothing.
        self.brakeEvents = try c.decodeIfPresent([BrakeEvent].self, forKey: .brakeEvents)
        // closeCallEvents missing → nil → ride predates the feature; treat as
        // empty for rendering.  No reprocessor backfills this.
        self.closeCallEvents = try c.decodeIfPresent([CloseCall].self, forKey: .closeCallEvents)
        // otherEvents missing → nil → ride predates the feature (v2.0).
        // User-initiated data; no backfill.
        self.otherEvents = try c.decodeIfPresent([OtherEvent].self, forKey: .otherEvents)
        // healthKitWorkoutUUID missing → nil → ride hasn't been exported on
        // this device (the common case for any ride from a build that
        // predates v1.5, or any v1.5+ ride with auto-export off).
        self.healthKitWorkoutUUID = try c.decodeIfPresent(UUID.self, forKey: .healthKitWorkoutUUID)
        // editedAt missing → nil → never edited (v2.0 Q1 additive).
        self.editedAt = try c.decodeIfPresent(Date.self, forKey: .editedAt)
        // weatherSamples missing → nil → ride predates v2.3 W1.  Decoded
        // strictly: a malformed array from a future server would throw
        // here, the same as any other field, rather than be half-read.
        self.weatherSamples = try c.decodeIfPresent([WeatherSample].self, forKey: .weatherSamples)
    }

    var duration: TimeInterval { endedAt.timeIntervalSince(startedAt) }

    /// v2.0 P1: the lightweight projection the metadata-eager store
    /// keeps in memory.  Everything the list/score/map-event surfaces
    /// need, WITHOUT `points` — the points (accelWindow especially)
    /// are what made 168 rides occupy ~1 GB resident.  Event arrays
    /// ride along in full because they're tiny (dozens per ride) and
    /// the brake/close-call map layers are built from them.
    var summary: RideSummary {
        RideSummary(
            id: id,
            title: title,
            startedAt: startedAt,
            endedAt: endedAt,
            pocketMode: pocketMode,
            pointCount: points.count,
            distanceMeters: distanceMeters,
            averageBumpiness: averageBumpiness,
            maxBumpiness: maxBumpiness,
            brakeEvents: brakeEvents,
            closeCallEvents: closeCallEvents,
            otherEvents: otherEvents,
            healthKitWorkoutUUID: healthKitWorkoutUUID
        )
    }

    var distanceMeters: Double {
        guard points.count > 1 else { return 0 }
        var total: Double = 0
        for i in 1..<points.count {
            let a = CLLocation(latitude: points[i-1].latitude, longitude: points[i-1].longitude)
            let b = CLLocation(latitude: points[i].latitude, longitude: points[i].longitude)
            total += b.distance(from: a)
        }
        return total
    }

    var maxBumpiness: Double {
        points.map(\.bumpiness).max() ?? 0
    }

    var averageBumpiness: Double {
        guard !points.isEmpty else { return 0 }
        return points.map(\.bumpiness).reduce(0, +) / Double(points.count)
    }

    static func defaultTitle(for date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return "Ride \(f.string(from: date))"
    }

    func trimmed(startIndex: Int, endIndex: Int) -> Ride {
        let lo = max(0, min(points.count - 1, startIndex))
        let hi = max(lo, min(points.count - 1, endIndex))
        let slice = Array(points[lo...hi])
        var copy = self
        copy.points = slice
        copy.startedAt = slice.first?.timestamp ?? startedAt
        copy.endedAt = slice.last?.timestamp ?? endedAt
        // The pre-trim HKWorkout (if any) was authored for the full ride.
        // A trimmed ride is a different shape; clear the stamp so the UI
        // re-offers export.  The original HKWorkout still lives in Apple
        // Health for the user to delete manually if they want; we don't
        // proactively reach into HealthKit to clean it up.
        copy.healthKitWorkoutUUID = nil
        // v2.0 Q1: keep only user events inside the kept window.  The
        // old behavior carried the FULL arrays through, so a trimmed
        // ride retained close calls / other events located outside its
        // own time range (rendering off-route pins and double-counting
        // on the public maps once synced).  Brake events are nil'd —
        // they're derived data; the caller re-runs detection on the
        // new points.
        copy.brakeEvents = nil
        copy.closeCallEvents = closeCallEvents.map { calls in
            calls.filter { $0.timestamp >= copy.startedAt && $0.timestamp <= copy.endedAt }
        }
        copy.otherEvents = otherEvents.map { events in
            events.filter { $0.timestamp >= copy.startedAt && $0.timestamp <= copy.endedAt }
        }
        copy.weatherSamples = WeatherSample.covering(weatherSamples, from: copy.startedAt, to: copy.endedAt)
        copy.editedAt = Date()
        return copy
    }

    func split(at index: Int) -> (first: Ride, second: Ride)? {
        guard index > 0, index < points.count - 1 else { return nil }
        var first = self
        first.points = Array(points[0..<index])
        first.endedAt = first.points.last?.timestamp ?? endedAt

        var second = self
        second.id = UUID()
        second.points = Array(points[index..<points.count])
        second.startedAt = second.points.first?.timestamp ?? startedAt
        second.endedAt = second.points.last?.timestamp ?? endedAt
        second.title = title + " (part 2)"
        first.title = title + " (part 1)"
        // Same reasoning as `trimmed`: both halves are structurally
        // different from the original exported ride.  Clear the stamp on
        // both so the UI re-offers export and the badge is honest.
        first.healthKitWorkoutUUID = nil
        second.healthKitWorkoutUUID = nil
        // v2.0 Q1: PARTITION user events between the halves by the
        // split boundary.  The old `var second = self` copy carried the
        // full arrays into BOTH halves — every close call / other
        // event appeared twice (once per half), usually outside one
        // half's time range entirely.  Brake events are nil'd on both;
        // the caller re-runs detection per half.
        let boundary = second.startedAt
        first.brakeEvents = nil
        second.brakeEvents = nil
        first.closeCallEvents = closeCallEvents.map { calls in
            calls.filter { $0.timestamp < boundary }
        }
        second.closeCallEvents = closeCallEvents.map { calls in
            calls.filter { $0.timestamp >= boundary }
        }
        first.otherEvents = otherEvents.map { events in
            events.filter { $0.timestamp < boundary }
        }
        second.otherEvents = otherEvents.map { events in
            events.filter { $0.timestamp >= boundary }
        }
        // Weather is a reading of conditions, not an event, so unlike the
        // events above it is NOT a strict partition: the second half also
        // keeps the last reading before its start, which still describes
        // the weather there.  The first half keeps a pre-start seed the
        // same way, through `covering`.
        first.weatherSamples = WeatherSample.covering(weatherSamples, from: startedAt, to: boundary, endExclusive: true)
        second.weatherSamples = WeatherSample.covering(weatherSamples, from: boundary, to: second.endedAt)
        let now = Date()
        first.editedAt = now
        second.editedAt = now
        return (first, second)
    }

    /// Return a copy of this Ride with each point's `bumpiness` recomputed as the
    /// RMS of the last 1 s of an HPF'd version of its `accelWindow`.  This is the
    /// pocket-mode bumpiness — what the value would have been if the 3 Hz HPF had
    /// run live during recording.
    ///
    /// Safe for **v2** rides where `accelWindow` is raw.  For **v1** rides where
    /// `accelWindow` was already filtered at recording time (when `pocketMode` was
    /// true), this re-filters already-filtered data and is a slight distortion —
    /// callers should gate on `schemaVersion >= 2` before applying.
    ///
    /// Doesn't touch `accelWindow` itself, so the raw signal is preserved on disk
    /// for any future re-tagging in either direction.
    func reprocessedWithPocketHPF() -> Ride {
        let sampleRateHz: Double = 50.0
        let cutoffHz: Double = 3.0
        let rmsTailSamples: Int = 50  // last 1 s — matches live computation in MotionManager

        var copy = self
        for i in copy.points.indices {
            let window = copy.points[i].accelWindow
            guard !window.isEmpty else { continue }
            var filter = Biquad.butterworthHighPass(cutoffHz: cutoffHz, sampleRateHz: sampleRateHz)
            var filtered: [Float] = []
            filtered.reserveCapacity(window.count)
            for s in window {
                filtered.append(Float(filter.process(Double(s))))
            }
            let tail = filtered.suffix(rmsTailSamples)
            var sumSq: Double = 0
            for s in tail { sumSq += Double(s) * Double(s) }
            let rms = sqrt(sumSq / Double(max(tail.count, 1)))
            copy.points[i].bumpiness = rms
        }
        return copy
    }

    /// Inverse of `reprocessedWithPocketHPF` — recompute `bumpiness` as the raw RMS
    /// of each `accelWindow` (no filtering).  Used when retagging a v2 ride from
    /// pocket back to mounted.  No-op for v1 rides since their `accelWindow` was
    /// already filtered (we can't undo that); callers should gate on `schemaVersion >= 2`.
    func reprocessedAsMounted() -> Ride {
        let rmsTailSamples: Int = 50
        var copy = self
        for i in copy.points.indices {
            let window = copy.points[i].accelWindow
            guard !window.isEmpty else { continue }
            let tail = window.suffix(rmsTailSamples)
            var sumSq: Double = 0
            for s in tail { sumSq += Double(s) * Double(s) }
            let rms = sqrt(sumSq / Double(max(tail.count, 1)))
            copy.points[i].bumpiness = rms
        }
        return copy
    }
}
