import Foundation
import CoreLocation
import Observation
import UIKit

/// The recording coordinator: owns a `LocationManager` and `MotionManager`, ingests
/// each location update by stamping it with the current bumpiness and accelerometer
/// window, and on `stop()` returns a `Ride` ready to be saved.
///
/// The returned ride has `pocketMode = nil` ("undetermined") and raw `bumpiness` /
/// raw `accelWindow` values.  `MountStyleDetector` decides pocketMode at save time,
/// and if pocket: `Ride.reprocessedWithPocketHPF()` retroactively recomputes
/// bumpiness through the 3 Hz HPF before the ride is persisted.
@Observable
final class RideRecorder {
    /// DebugLog so lifecycle events land in the per-ride sidecar file
    /// during a recording (and in the daily session file before/after).
    /// Matches the K9 instrumentation pattern — bracket each
    /// state-changing API entry/exit so field-diagnosis of "what
    /// happened during my ride" reads as a clean trace.
    nonisolated static let log = DebugLog(category: "recorder")

    /// Lifecycle states.  `paused` is reachable from `recording` via the
    /// explicit `pause()` API or the stillness auto-pause (see
    /// `autoPauseAfterMinutes`); there is no auto-pause on app
    /// backgrounding — the location entitlement covers that.
    enum State { case idle, recording, paused, finished }

    // MARK: - Battery stamps (v2.1 T6)

    /// Battery level (0…1) at `start()`, for the per-ride delta logged at
    /// `stop()`.  MetricKit gives daily aggregates; this gives "that ride
    /// cost 6 %".
    @ObservationIgnored private var startBatteryLevel: Float?

    /// One line of power context for the debug log.  Level is −1 until
    /// battery monitoring is enabled, which `init` does.
    private func batteryStamp() -> String {
        let d = UIDevice.current
        let level = d.batteryLevel >= 0 ? String(format: "%.0f%%", d.batteryLevel * 100) : "n/a"
        let state: String
        switch d.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        default: state = "unknown"
        }
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "?"
        }
        return "battery \(level) \(state) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) thermal=\(thermal)"
    }

    /// v2.1 U6: our own CoreLocation call tally, for the rate-limit question.
    /// See `CLCallAudit` — this counts only calls we make, not MapKit's.
    private func auditStamp() -> String {
        CLCallAudit.snapshot()
    }

    // MARK: - Stillness auto-pause

    /// A ride left recording after the rider has stopped keeps GPS at full
    /// accuracy and the accelerometer at 50 Hz in the background for as
    /// long as nobody notices.  If nothing has moved for this long, pause —
    /// which turns both off — and say so in the UI.  Resume is manual; we
    /// deliberately don't auto-resume on movement, because that would
    /// silently record whatever trip comes next.
    static let autoPauseAfterMinutes = 15
    private static let autoPauseAfter: TimeInterval = TimeInterval(autoPauseAfterMinutes * 60)
    /// Below this GPS speed a fix counts as stationary…
    private static let stillSpeed: CLLocationSpeed = 0.7
    /// …unless it has drifted this far from where we last saw movement.
    private static let stillRadius: CLLocationDistance = 30
    private static let autoPauseCheckInterval: TimeInterval = 30
    /// UserDefaults key shared with `AppSettings.autoPauseWhenStill`.
    private static let autoPauseSettingKey = "autoPauseWhenStill"

    /// Set when the stillness rule paused the ride; cleared on resume,
    /// start and reset.  The UI uses it to explain the pause.
    private(set) var autoPausedAt: Date?
    @ObservationIgnored private var lastMovementAt: Date?
    @ObservationIgnored private var stillAnchor: CLLocation?
    @ObservationIgnored private var autoPauseTimer: Timer?

    let location = LocationManager()
    let motion = MotionManager()
    let journal = RideJournal()

    /// Max horizontal accuracy (in meters) we'll accept for a fix.  Bumped from
    /// 50 m → 100 m to recover from a real bug: in pocket-mode rides, the GPS
    /// antenna is partially occluded by clothing/body and routinely reports
    /// 80–150 m accuracy.  The old 50 m floor silently dropped every one of
    /// those fixes mid-ride, producing a "GPS went quiet" symptom followed by a
    /// straight-line polyline jump when the user pulled the phone out to stop
    /// recording.  At 100 m a fix still places a sample inside the correct
    /// ~6 m bump-map cell's broader neighborhood — much better than nothing.
    /// See LocationManager's logging notes for how to verify on Console.app.
    private static let maxHorizontalAccuracyMeters: CLLocationAccuracy = 100

    /// Maximum age (in seconds) of a `CLLocation`'s `timestamp` relative to
    /// now.  Older than this and we treat it as a stale/cached delivery —
    /// not safe to pair with current motion-ring-buffer data, because the
    /// location is from "then" and the bumpiness reading is from "now."
    ///
    /// Matters during recovery from a mid-ride dropout: iOS may deliver
    /// cached fixes from before the gap when location resumes, with
    /// `timestamp`s from minutes ago.  Saving a `RidePoint` that pairs
    /// that stale lat/lon with the current bumpiness reading creates a
    /// corrupted data point — looks like a bump happened in a place the
    /// rider was minutes ago.
    ///
    /// 30 s threshold: loose enough that backgrounded-app batched
    /// deliveries (where iOS bundles several seconds' worth of fixes
    /// into one callback) all pass through, but still tight enough to
    /// reject genuinely-stale cached fixes from a multi-minute dropout
    /// recovery.  Was 5 s briefly, but with `LocationManager`'s
    /// full-bundle processing the older entries in a normal background
    /// batch were getting rejected and we ended up under-sampling.
    private static let maxLocationAgeSeconds: TimeInterval = 30.0

    private(set) var state: State = .idle
    private(set) var points: [RidePoint] = []
    /// User-initiated close-call events captured during this recording.  Each
    /// `logCloseCall()` appends one entry here and to the journal.  Empty
    /// at start; included in the `Ride` returned from `stop()`.
    private(set) var closeCalls: [CloseCall] = []
    /// v2.0 M1: user-reported "other" events (Blocked Lane + custom
    /// kinds) captured during this recording.  In-memory only until
    /// save — unlike close calls these are NOT crash-journaled yet
    /// (known follow-up; the sidecar-ndjson pattern from closeCalls
    /// extends naturally when we get there).
    private(set) var otherEvents: [OtherEvent] = []
    /// v2.3 W1: WeatherKit readings used during this recording, in time
    /// order, one per distinct observation time.  Fed by
    /// `WeatherCoordinator` through `noteWeather(_:)` — the recorder makes
    /// no WeatherKit calls of its own.  Like `otherEvents`, NOT
    /// crash-journaled: a recovered ride carries `nil` ("unknown"), not
    /// `[]` ("tried and got nothing").
    private(set) var weatherSamples: [WeatherSample] = []
    /// Supplies the coordinator's current observation if it is still
    /// fresh for this location, so a ride started under a cached reading
    /// gets it even if no new fetch happens before Stop.  Wired by
    /// `ContentView`; nil in previews and leaves the seed out.
    @ObservationIgnored var freshWeather: ((CLLocation?) -> WeatherSample?)?
    /// v2.4 R1: a report type was logged (or a close call just got its
    /// category), for city reporting. Wired by `ContentView`; the recorder
    /// knows nothing about what happens next.
    @ObservationIgnored var onReportableEvent: ((CityReportableEvent) -> Void)?
    /// The rider tapped Undo on one.
    @ObservationIgnored var onReportableEventUndone: ((UUID) -> Void)?
    /// v1.7 J2: user-supplied categorizations of brake events that were
    /// detected and acknowledged during live recording.  Keyed by the
    /// brake event's `timestamp` (the peak-decel moment) because the
    /// auto-generated UUIDs on `BrakeEvent` aren't stable across the
    /// 1 Hz re-runs of `BrakeEventDetector.detect` — but the timestamp
    /// of the peak doesn't drift across re-runs once enough trailing
    /// context exists.
    ///
    /// Applied to the final brake events at save time via
    /// `Ride.applyingBrakeCategorizations(_:)` (closest-timestamp
    /// match within a 5 s tolerance).  Reset on `reset()` along
    /// with the rest of the per-ride buffers.
    private(set) var brakeCategorizations: [Date: BrakeEventCategory] = [:]
    private(set) var startedAt: Date?
    private(set) var endedAt: Date?

    /// Incrementally-maintained ride totals.  Computed once per appended
    /// `RidePoint` and read in O(1) by views, instead of being recomputed
    /// from the full `points` array on every render.
    ///
    /// Earlier code had these as O(N) computed properties on RideView,
    /// which the per-second TimelineView refresh of the stats bar turned
    /// into a real lag source on long rides: 2N CLLocation allocations
    /// per render every second, scaling with ride length.  These cached
    /// values stay constant-time at the read site regardless.
    ///
    /// Reset to zero in `start()` and `reset()`.
    private(set) var totalDistanceMeters: Double = 0
    private(set) var maxRecordedBumpiness: Double = 0
    /// Stable ride id assigned at `start()` time and used by both the journal and
    /// the eventual `Ride` returned from `stop()`.  Lets us recover the exact same
    /// ride identity if the app dies and the user accepts recovery on relaunch.
    private var pendingRideId: UUID?

    var liveSamples: [Float] { motion.latestSamples }
    var currentBumpiness: Double { motion.currentBumpiness }
    var currentLocation: CLLocation? { location.lastLocation }

    init() {
        location.onLocationUpdate = { [weak self] loc in
            self?.handleLocation(loc)
        }
        // Fresh process, not recording: clear any location registration a
        // previous process left behind (see LocationManager.ensureIdle).
        location.ensureIdle()
        // Needed for `batteryLevel` to report anything but −1.
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    private func startAutoPauseWatch() {
        stopAutoPauseWatch()
        lastMovementAt = Date()
        stillAnchor = nil
        let t = Timer(timeInterval: Self.autoPauseCheckInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.autoPauseTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        autoPauseTimer = t
    }

    private func stopAutoPauseWatch() {
        autoPauseTimer?.invalidate()
        autoPauseTimer = nil
    }

    private func autoPauseTick() {
        // v2.1 U6: a 30 s time series of our CoreLocation call count, written
        // to the sidecar (not OSLog, which is what gets quarantined).  Only
        // emitted when the total actually moved.
        if state == .recording, let audit = CLCallAudit.snapshotIfChanged() {
            Self.log.info("CoreLocation calls: \(audit)")
        }
        guard state == .recording,
              UserDefaults.standard.object(forKey: Self.autoPauseSettingKey) as? Bool ?? true,
              let last = lastMovementAt,
              Date().timeIntervalSince(last) >= Self.autoPauseAfter else { return }
        Self.log.notice("auto-pause: no movement for \(Int(Date().timeIntervalSince(last)))s — pausing")
        autoPausedAt = Date()
        pause()
    }

    /// Movement bookkeeping for the auto-pause rule.  A fix counts as
    /// movement if GPS says we're moving, or if we've drifted out of the
    /// still radius (GPS jitter at rest stays well inside it).
    private func noteMovement(_ loc: CLLocation) {
        if let anchor = stillAnchor {
            if loc.speed >= Self.stillSpeed || loc.distance(from: anchor) > Self.stillRadius {
                lastMovementAt = Date()
                stillAnchor = loc
            }
        } else {
            lastMovementAt = Date()
            stillAnchor = loc
        }
    }

    func requestPermissions() {
        location.requestAuthorization()
    }

    func start() {
        // Reject from .recording (already going) and .paused (caller meant
        // resume(), not a new ride — silently starting over would discard their
        // in-progress points).  .idle and .finished are the legitimate entry
        // points for a fresh ride.
        guard state == .idle || state == .finished else {
            Self.log.notice("start() ignored: state=\(state)")
            return
        }
        Self.log.info("start() from state=\(state)")
        points = []
        closeCalls = []
        otherEvents = []
        weatherSamples = []
        brakeCategorizations = [:]
        totalDistanceMeters = 0
        maxRecordedBumpiness = 0
        let now = Date()
        startedAt = now
        endedAt = nil
        let rideId = UUID()
        pendingRideId = rideId
        // Switch the debug-log sidecar (when enabled in Settings) to
        // per-ride mode so every DebugLog call during this recording
        // lands in <rideId>-debug.log alongside the JSON.  Hop to the
        // sink actor without awaiting — order vs. journal start
        // doesn't matter for correctness.
        Task { await DebugLogSink.shared.bindRide(rideId) }
        // Open the crash-safe journal.  Failures are non-fatal — recording still
        // happens in memory, we just lose the ability to recover on force-quit.
        // Schema version 3 matches Models.swift's default — new fields
        // (horizontalAccel, brakeEvents, closeCallEvents) are all additive
        // and optional, so v3 readers handle in-flight v3 records seamlessly.
        try? journal.start(rideId: rideId, startedAt: now, schemaVersion: 3)
        autoPausedAt = nil
        state = .recording
        if let seed = freshWeather?(location.lastLocation) {
            noteWeather(seed)
            Self.log.info("weather: seeded with a fresh reading from \(seed.timestamp)")
        }
        motion.start()
        location.startUpdating()
        startAutoPauseWatch()
        startBatteryLevel = UIDevice.current.batteryLevel >= 0 ? UIDevice.current.batteryLevel : nil
        Self.log.info("start() complete: rideId=\(rideId), state=recording, motion+location started; \(batteryStamp())")
        Self.log.info("CoreLocation calls at start: \(auditStamp())")
    }

    /// Temporarily halt sampling without ending the ride.  Stops the GPS + motion
    /// streams (so battery isn't drained while the user is at a stoplight or taking
    /// a break) but leaves `points`, the journal, and `startedAt` intact so
    /// `resume()` picks up exactly where we left off.  Idempotent — repeated
    /// `pause()` calls from `.paused` are no-ops.
    func pause() {
        guard state == .recording else {
            Self.log.notice("pause() ignored: state=\(state) (not recording)")
            return
        }
        location.stopUpdating()
        motion.stop()
        stopAutoPauseWatch()
        state = .paused
        Self.log.info("pause() complete: state=paused auto=\(autoPausedAt != nil); \(batteryStamp())")
    }

    /// Resume sampling after a `pause()`.  Calling `motion.start()` resets the
    /// MotionManager's ring buffer + filter state, so the seismograph will look
    /// "empty" for ~1 s after resume while the window refills — that's a feature,
    /// not a bug (the pause discontinuity shouldn't be smeared through the filter).
    func resume() {
        guard state == .paused else {
            Self.log.notice("resume() ignored: state=\(state) (not paused)")
            return
        }
        autoPausedAt = nil
        motion.start()
        location.startUpdating()
        startAutoPauseWatch()
        state = .recording
        Self.log.info("resume() complete: state=recording; \(batteryStamp())")
    }

    func stop() -> Ride? {
        // Accept stop from either active or paused — users who tap Stop after a
        // pause expect the same save-sheet flow they get from a recording-state
        // stop.  No need to "re-start before stopping."
        guard state == .recording || state == .paused else {
            Self.log.notice("stop() ignored: state=\(state) (neither recording nor paused)")
            return nil
        }
        Self.log.info("stop() from state=\(state): \(points.count) points captured, totalDistance=\(totalDistanceMeters)m; \(batteryStamp())")
        if let s0 = startBatteryLevel, UIDevice.current.batteryLevel >= 0, let t0 = startedAt {
            let drop = (s0 - UIDevice.current.batteryLevel) * 100
            let hours = Date().timeIntervalSince(t0) / 3600
            Self.log.info(String(format: "ride battery cost: %.0f%% over %.2f h (%.1f%%/h)", drop, hours, hours > 0 ? drop / Float(hours) : 0))
        }
        Self.log.info("CoreLocation calls at stop: \(auditStamp())")
        if CLCallAudit.total < 500 {
            Self.log.info("CoreLocation: our own call volume is low — a rate-limit warning this ride would be MapKit's manager, not ours")
        }
        location.stopUpdating()
        motion.stop()
        stopAutoPauseWatch()
        endedAt = Date()
        state = .finished
        // Close the file handle but leave the journal on disk until the user
        // saves or discards.  If the user kills the app before resolving the
        // save sheet, recovery on next launch picks up where we left off.
        journal.close()
        guard let start = startedAt, let end = endedAt, !points.isEmpty else {
            Self.log.notice("stop() returning nil: empty points or missing startedAt/endedAt")
            return nil
        }
        // pocketMode is left nil here — the save flow runs `MountStyleDetector` and
        // decides.  Per Option C the recording is always raw; the mode label is a
        // post-hoc characterization, not a pre-flight setting.
        return Ride(
            id: pendingRideId ?? UUID(),
            title: Ride.defaultTitle(for: start),
            startedAt: start,
            endedAt: end,
            points: points,
            pocketMode: nil,
            closeCallEvents: closeCalls,
            otherEvents: otherEvents,
            // `[]` when nothing was fetched: the feature was present, the
            // weather just never arrived.  The server awards nothing for it.
            weatherSamples: weatherSamples
        )
    }

    // MARK: - Weather

    /// Record a reading the weather chip fetched.  Kept while recording
    /// or paused — a pause is still inside the ride's span, and the
    /// server matches each moving stretch to the nearest reading in time.
    /// Ignored otherwise, so the idle heartbeat before and after a ride
    /// never leaks into one.
    func noteWeather(_ sample: WeatherSample) {
        guard state == .recording || state == .paused else { return }
        guard sample.isWithinServerBounds else {
            Self.log.notice("weather: dropped an out-of-bounds reading at \(sample.timestamp)")
            return
        }
        // WeatherKit hands back the same observation until it updates, so
        // a refetch can repeat a timestamp.  One entry per timestamp.
        guard !weatherSamples.contains(where: { $0.timestamp == sample.timestamp }),
              weatherSamples.count < WeatherSample.maxPerRide else { return }
        weatherSamples.append(sample)
        weatherSamples.sort { $0.timestamp < $1.timestamp }
    }

    func reset() {
        Self.log.info("reset() from state=\(state)")
        motion.stop()
        location.stopUpdating()
        stopAutoPauseWatch()
        autoPausedAt = nil
        motion.reset()
        // Release the per-ride sidecar binding now that the user has
        // resolved this ride (saved or discarded).  Subsequent log
        // events fall through to the daily session file until the
        // next start() rebinds.  start() unconditionally rotates to
        // the new ride id, so it's safe even if reset() is somehow
        // skipped between rides.
        Task { await DebugLogSink.shared.unbindRide() }
        // Discard any in-progress journal as well.  Called from save / discard
        // paths in RideView, and from start-over flows.  Safe to call when no
        // journal exists.
        journal.clear()
        points = []
        closeCalls = []
        otherEvents = []
        weatherSamples = []
        brakeCategorizations = [:]
        totalDistanceMeters = 0
        maxRecordedBumpiness = 0
        startedAt = nil
        endedAt = nil
        pendingRideId = nil
        state = .idle
    }

    // MARK: - Close calls

    /// `true` when a close-call log button tap will succeed.  False during
    /// `.idle` / `.finished` (no ride to attach the call to) and when we
    /// don't yet have a GPS fix (can't place the call on the map).  Both
    /// `.recording` and `.paused` are valid — a user can experience a close
    /// call while paused at a light, and tagging it there is legitimate.
    var canLogCloseCall: Bool {
        guard state == .recording || state == .paused else { return false }
        return location.lastLocation != nil
    }

    /// Capture a close call at the current GPS location and timestamp.
    /// Appends to the in-memory list and the journal.  Returns the created
    /// event so the UI can show a confirmation banner with an undo button
    /// referencing this specific call.  Returns `nil` if `canLogCloseCall`
    /// would be `false` (no recording, or no fix yet) — the caller should
    /// gate the button on `canLogCloseCall` to avoid silent no-ops, but
    /// returning nil rather than crashing here is the defensive choice.
    /// v1.7 J2: stash a user-supplied category for a brake event
    /// detected during live recording.  `timestamp` is the brake
    /// event's `timestamp` field (peak-decel moment).  Idempotent —
    /// re-calling with the same timestamp overwrites the prior
    /// category.  Applied to final detected events at save time
    /// via `Ride.applyingBrakeCategorizations`.
    func setBrakeCategory(_ category: BrakeEventCategory, at timestamp: Date) {
        brakeCategorizations[timestamp] = category
    }

    /// v1.7 J3: assign a category to a close call already in the
    /// recorder's `closeCalls` buffer.  Used by the live close-call
    /// categorization sheet on iPhone (immediately after the tap)
    /// and by the watch command handler (which stamps `.vehicle`
    /// as the default per the v1.7 design decision).  No-op if the
    /// id isn't present (close call was undone before this fired).
    func setCloseCallCategory(_ category: CloseCallCategory, for id: UUID) {
        guard let idx = closeCalls.firstIndex(where: { $0.id == id }) else { return }
        closeCalls[idx].category = category
        let call = closeCalls[idx]
        onReportableEvent?(CityReportableEvent(
            id: call.id,
            triggers: [.closeCall(category: nil), .closeCall(category: category.rawValue)],
            typeLabel: "Close call (\(category.displayLabel.lowercased()))",
            timestamp: call.timestamp, latitude: call.latitude, longitude: call.longitude))
    }

    @discardableResult
    func logCloseCall() -> CloseCall? {
        guard canLogCloseCall, let loc = location.lastLocation else { return nil }
        let call = CloseCall(
            timestamp: Date(),
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude
        )
        closeCalls.append(call)
        journal.appendCloseCall(call)
        onReportableEvent?(CityReportableEvent(
            id: call.id, triggers: [.closeCall(category: nil)], typeLabel: "Close call",
            timestamp: call.timestamp, latitude: call.latitude, longitude: call.longitude))
        return call
    }

    /// Undo a specific close call by id — typically called from a brief
    /// post-tap banner with an Undo button.  Only the in-memory list is
    /// mutated; the journal's append-only file is untouched.  See
    /// `RideJournal`'s class doc for the trade-off (crash during the undo
    /// window would resurrect the call on recovery).
    ///
    /// Returns `true` if a matching call was removed, `false` if no such id
    /// is currently in the list (e.g., the banner stayed visible past
    /// reset() somehow).
    @discardableResult
    func undoCloseCall(id: UUID) -> Bool {
        guard let idx = closeCalls.firstIndex(where: { $0.id == id }) else { return false }
        closeCalls.remove(at: idx)
        onReportableEventUndone?(id)
        return true
    }

    // MARK: - Other events (v2.0 M1)

    /// Capture an "other" event (Blocked Lane or a custom kind) at the
    /// current GPS location.  Same gate as close calls
    /// (`canLogCloseCall`: recording-or-paused + a GPS fix) — the two
    /// features are siblings and the preconditions are identical.
    /// Returns the created event for the UI's undo banner, or `nil`
    /// when the gate fails.
    func logOtherEvent(kind: String, isCustom: Bool) -> OtherEvent? {
        guard canLogCloseCall, let loc = location.lastLocation else { return nil }
        let event = OtherEvent(
            timestamp: Date(),
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            kind: kind,
            isCustom: isCustom
        )
        otherEvents.append(event)
        Self.log.info("logOtherEvent: \(kind) (custom=\(isCustom))")
        onReportableEvent?(CityReportableEvent(
            id: event.id, triggers: [isCustom ? .custom(kind: kind) : .builtin(kind: kind)],
            typeLabel: event.displayName,
            timestamp: event.timestamp, latitude: event.latitude, longitude: event.longitude))
        return event
    }

    /// Undo a specific other-event by id — same contract as
    /// `undoCloseCall`.
    @discardableResult
    func undoOtherEvent(id: UUID) -> Bool {
        guard let idx = otherEvents.firstIndex(where: { $0.id == id }) else { return false }
        otherEvents.remove(at: idx)
        onReportableEventUndone?(id)
        return true
    }

    private func handleLocation(_ loc: CLLocation) {
        guard state == .recording else { return }
        // `horizontalAccuracy < 0` is CoreLocation's "no valid fix" sentinel.
        // All drop conditions are silent (no OSLog) — this method is on the
        // hot path (fires per location callback, ~2–3 Hz at cycling speed)
        // and an earlier per-drop log got the subsystem quarantined.  If you
        // need to see drop counts for debugging, attach Xcode.
        guard loc.horizontalAccuracy >= 0 else { return }
        guard loc.horizontalAccuracy < Self.maxHorizontalAccuracyMeters else { return }
        // Freshness gate.  iOS sometimes delivers a cached `CLLocation`
        // whose `timestamp` is from minutes ago — most commonly after a
        // mid-ride location dropout, when delivery first resumes with one
        // stale fix before fresh ones flow.  Pairing that stale lat/lon
        // with the current motion-ring-buffer bumpiness reading produces
        // a corrupted RidePoint: the bump shows up at a location the
        // rider was at minutes earlier, not where they are now.  Filter
        // these out — the next real fix will produce a clean point.
        guard abs(loc.timestamp.timeIntervalSinceNow) < Self.maxLocationAgeSeconds else { return }
        noteMovement(loc)
        let bumpiness = motion.currentBumpiness
        let window = motion.snapshotWindow()
        // Snapshot the latest horizontal-plane accel magnitude for post-hoc
        // brake-event refinement.  `nil` if the motion stream hasn't yet
        // produced a sample (e.g., the very first GPS callback can fire
        // before the device-motion handler).  Optional storage means legacy
        // rides + transient gaps are both naturally represented.
        let horizontalAccel = motion.currentHorizontalAccelG
        let point = RidePoint(
            timestamp: loc.timestamp,
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            speed: max(0, loc.speed),
            bumpiness: bumpiness,
            accelWindow: window,
            horizontalAccel: horizontalAccel
        )
        // Maintain the incremental ride totals BEFORE appending so we can
        // reference the previous-last point as the segment start.  The
        // totals become O(1) reads at the stats-bar render site instead
        // of O(N) recomputations every TimelineView tick.
        if let prev = points.last {
            let a = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
            let b = CLLocation(latitude: point.latitude, longitude: point.longitude)
            totalDistanceMeters += b.distance(from: a)
        }
        if point.bumpiness > maxRecordedBumpiness {
            maxRecordedBumpiness = point.bumpiness
        }
        points.append(point)
        // Persist immediately to the journal so a process kill in the next
        // microsecond doesn't lose this point.
        journal.append(point)
    }
}
