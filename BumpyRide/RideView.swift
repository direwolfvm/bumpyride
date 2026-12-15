import SwiftUI
import UIKit
import CoreLocation
import CoreMotion

/// The Ride tab: shows the live recording UI when no ride is loaded, or the playback
/// UI (seismograph chart + colored map + scrubber + zoom) when `appState.loadedRide`
/// is set.  Owns the save sheet, the trim/split editor, rename/delete alerts, and
/// the export-to-Photos flow.  Drives the screen-on idle timer and pushes Pocket Mode
/// state changes into the `MotionManager`.
struct RideView: View {
    @Bindable var recorder: RideRecorder
    @Bindable var appState: AppState
    var store: RideStore
    @Bindable var settings: AppSettings
    /// Lazy per-ride score cache shared with `ContentView` so the
    /// playback view can show a "Points earned" stat for the currently-
    /// loaded ride.  Survives view teardown (e.g. tab switches), so
    /// scores stay cached across sessions in the same launch.
    @Bindable var rideScoreCache: RideScoreCache
    /// Auth state for the Apple Health integration.  The per-ride Apple
    /// Health row hides entirely when HealthKit isn't available, and
    /// triggers an auth request before the first manual export if the
    /// user hasn't already granted via the Settings toggle.
    @Bindable var healthKitAuth: HealthKitAuthManager
    /// Writes individual rides to Apple Health.  Used by the per-ride
    /// "Add to Apple Health" button.  Same instance as the auto-export
    /// path in `ContentView.onRideSaved`, so the exporter's idempotency
    /// check naturally dedups manual + auto attempts.
    ///
    /// Plain `let` (not `@Bindable`) — the exporter has no observable
    /// state for the view to bind to; it's a stateless command service.
    let healthKitExporter: HealthKitExporter
    /// v1.7 WeatherKit cache owned at the ContentView level.  Live
    /// recording polls `refresh(near:)` at 1 Hz; the coordinator's
    /// freshness gate makes most calls no-ops, so the WeatherKit
    /// quota is sipped not gulped.  RouteMapView reads
    /// `weatherCoordinator.current` for its top-trailing overlay.
    @Bindable var weatherCoordinator: WeatherCoordinator
    /// Lifetime visited-cells grid, source for the live map's purple
    /// "visited cells" overlay (v1.7 K21).  Same store the Bump Map tab
    /// renders; here we only read `grid` + `dataVersion`.
    @Bindable var bumpMap: BumpMapStore
    /// v2.4 R1: city reporting. Drives the one-tap offer under the Undo
    /// banners and the report list on a ride's summary.
    var cityReports: CityReportStore
    /// v2.4 T1: routes. The save card suggests one; a ride's summary shows
    /// and changes which it is on.
    var routes: RouteStore
    /// What the save card's Route row is set to.
    @State private var saveRouteChoice: SaveRouteChoice = .none
    /// The route the saved ride's path matched, if any (for the caption).
    @State private var suggestedRouteID: UUID?
    /// A ride whose New Route sheet is up.
    @State private var routeCreationRide: Ride?
    /// Chosen "New route…" on the save card; presented once it closes.
    @State private var routeAfterSave: Ride?

    private enum SaveRouteChoice: Hashable {
        case none
        case existing(UUID)
        case new
    }

    @State private var showingSaveSheet: Bool = false
    @State private var pendingRide: Ride?
    @State private var editableTitle: String = ""

    @State private var scrubIndex: Int = 0
    // v2.0 S2: visible chart span as fractions of the ride.  Two
    // independent edges (was: a single `zoom` width, which pinned the
    // window's left edge to the ride start).
    @State private var windowStart: Double = 0
    @State private var windowEnd: Double = 1

    // v1.7 K21 live-map controls.  Default off / north-up; not persisted —
    // each ride starts clean (per the chosen design).
    @State private var showVisitedCells: Bool = false
    @State private var headingUp: Bool = false
    /// Monotonic recenter counter handed to LiveRouteMapView; each tap
    /// re-arms user-location tracking after the rider panned away.
    @State private var liveRecenterTrigger: Int = 0

    /// v2.1 U3: heading-up tracking is only meaningful while actually
    /// riding.  MapKit runs its own CLLocationManager behind
    /// `showsUserLocation` + `userTrackingMode`, and MetricKit recorded it
    /// asking for navigation-grade accuracy (40 min on 8 Sep) on days our
    /// own manager never left `kCLLocationAccuracyBest`.  Outside a
    /// recording the map drops to plain north-up follow; once the ride ends
    /// it stops tracking altogether (`rideIsOver`).
    private var isLiveRecording: Bool {
        recorder.state == .recording || recorder.state == .paused
    }

    @State private var showingEditSheet: Bool = false
    @State private var showingRenameAlert: Bool = false
    @State private var renameText: String = ""
    @State private var showingDeleteConfirm: Bool = false
    @State private var showingStartOverConfirm: Bool = false

    @State private var showExportAlert: Bool = false
    @State private var exportAlertTitle: String = ""
    @State private var exportAlertMessage: String = ""
    @State private var isExporting: Bool = false

    /// v2.0 M5: the freshly-rendered ride photo, presented in the
    /// system share sheet when non-nil.  Save-to-Photos is one of the
    /// sheet's built-in activities, so the old save-only flow is a
    /// strict subset of this one.
    @State private var sharePayload: RidePhotoSharePayload?

    /// Local "currently writing this ride to HealthKit" flag for the
    /// per-ride Apple Health row's spinner.  Persists across the
    /// auth-then-export sequence so the row stays in "Adding…" state
    /// from the moment of tap until completion.  Reset by the ride's
    /// `.task(id:)` block when the loaded ride changes.
    /// v1.7 H4: whether the score breakdown disclosure is expanded.
    /// Per-view; resets when the loaded ride changes via the same
    /// .task(id: ride.id) block that resets other transient row
    /// state.
    @State private var scoreBreakdownExpanded: Bool = false

    @State private var isExportingToHealth: Bool = false

    /// Inline error caption under the Apple Health row.  `nil` when no
    /// error to show; cleared at the start of each export attempt and
    /// when the loaded ride changes.
    @State private var healthExportError: String?

    /// Bike's current compass heading in degrees, gated on
    /// `CLLocation.speed >= 3 m/s` because `CLLocation.course` is
    /// unreliable below that.  Returned as nil so `WeatherChip`
    /// hides the headwind/tailwind label when the rider is
    /// stationary or just starting.  3 m/s ≈ 6.7 mph — comfortably
    /// below a casual cyclist's cruising speed.
    private var reliableBikeHeading: Double? {
        guard let loc = recorder.location.lastLocation else { return nil }
        guard loc.speed >= 3.0 else { return nil }
        guard loc.course >= 0 else { return nil }
        return loc.course
    }

    /// Live brake-event list maintained during recording so the live
    /// map can render red brake pins alongside the bumpiness polyline.
    /// Recomputed at ~1 Hz by a polling task in `liveContent` while
    /// `recorder.state == .recording`; cleared on pause / stop.
    ///
    /// We re-run the post-hoc detector on the in-progress points
    /// rather than maintaining a separate streaming detector — same
    /// algorithm at save time and during recording, so what the user
    /// sees live matches what the saved ride keeps.  The detector is
    /// O(N) and pure, so a 1 Hz recompute on a several-thousand-point
    /// ride is single-digit milliseconds.
    @State private var liveBrakeEvents: [BrakeEvent] = []

    /// v1.7 J2: timestamps of brake events whose categorization
    /// modal has already been shown (or queued) during this live
    /// recording.  Dedup gate so the 1 Hz detector re-emitting the
    /// same brake doesn't queue duplicate modals.
    @State private var seenBrakeTimestamps: Set<Date> = []

    /// v1.7 J2: FIFO of brake events still awaiting categorization.
    /// Head of the queue drives the modal sheet's item binding —
    /// when the user picks a category (or the 20 s timeout fires),
    /// the head is popped and the next brake (if any) presents.
    @State private var pendingBrakeQueue: [BrakeEvent] = []

    /// v1.8 L5: the brake currently being categorized — the ONLY brake
    /// bound to the sheet.  Presentation is a strict one-at-a-time
    /// state machine: `presentNextBrakeIfIdle()` promotes the queue
    /// head into this slot only when no sheet is up, and the next
    /// promotion happens in the sheet's `onDismiss` (after the
    /// previous sheet has fully left the screen).
    ///
    /// Why not bind the sheet to `pendingBrakeQueue.first` (the old
    /// design): when several brakes were detected in short
    /// succession, committing the head popped the queue and swapped
    /// the sheet's item identity WHILE PRESENTED.  SwiftUI glitches
    /// on rapid item swaps — the stale sheet content stayed on
    /// screen with its internal `committed` flag already true, so
    /// every subsequent button tap no-opped and the sheet could
    /// never be dismissed.  (Field bug: "popover stays up no matter
    /// what button I press, when several hard brakes fire close
    /// together.")
    @State private var activeBrakeCategorization: BrakeEvent?

    /// v2.0 S3: true from the instant we clear `activeBrakeCategorization`
    /// until the dismissal has fully settled.  **This is the fix for the
    /// stuck-sheet bug L5 only half-closed.**
    ///
    /// L5 stopped `onDismiss` from promoting the next brake too early,
    /// but `updateLiveBrakes()` — which runs at 1 Hz — calls
    /// `presentNextBrakeIfIdle()` too, and its only guard was
    /// "item == nil".  That's *already* true during a dismissal, so a
    /// tick landing in the ~350 ms dismissal window re-populated the
    /// item mid-flight: the same identity swap, through the other door.
    /// SwiftUI then kept the stale sheet on screen with its `committed`
    /// flag already set — every tap a no-op, its timer already
    /// cancelled.  Hence "tapped Other and it didn't drop" and "it
    /// never disappeared on its own."
    @State private var brakeSheetIsSettling: Bool = false

    /// Invalidates a stale settle-watchdog when a newer dismissal
    /// starts (same generation-counter pattern as the ride banners).
    @State private var brakeSettleGeneration: Int = 0

    /// v2.0 S3 instrumentation.  Brake-sheet lifecycle is hard to
    /// reproduce on demand (it needs real detections arriving close
    /// together mid-ride), so every transition is logged to the
    /// sidecar under one greppable category.
    nonisolated private static let brakeLog = DebugLog(category: "brake-sheet")

    /// v1.7 J3: close call awaiting categorization from the live
    /// tap path.  Drives the close-call categorization sheet's
    /// item binding.  Single-slot rather than a queue because the
    /// rider can only tap one button at a time; the modal blocks
    /// further taps via interactiveDismissDisabled.
    @State private var pendingCloseCallCategorization: CloseCall?

    /// Pocket-mode value the save sheet will commit.  Primed from
    /// `MountStyleDetector`'s verdict on Stop; user can override via the toggle in
    /// the Sensing section before tapping Save.
    @State private var pendingPocketMode: Bool = false

    /// Auto-detect result for the just-recorded ride.  Surfaced as a small caption
    /// on the Sensing section so the user can see what the detector concluded
    /// (and decide whether to override).  `nil` when detection couldn't run —
    /// extremely short rides or accelWindow data missing entirely.
    @State private var pendingMountDetection: MountStyleDetector.Result?

    /// Controls the "Recover unfinished ride?" alert that fires when
    /// `ContentView.task` finds a non-empty journal on launch.
    @State private var showingRecoveryAlert: Bool = false

    /// The most recently-logged close call awaiting its undo window.  Drives
    /// the brief "Close call logged" banner that appears under the Log
    /// button.  Set on tap, cleared by Undo or auto-dismissed after the
    /// task in `scheduleCloseCallBannerDismiss`.
    @State private var pendingCloseCall: CloseCall?
    /// Monotonic counter incremented on every Log tap.  Used to invalidate
    /// stale auto-dismiss tasks — if a user taps Log twice within 5 seconds,
    /// the first tap's dismiss task sees a mismatched counter and bails,
    /// leaving the second tap's banner visible for its full window.
    @State private var closeCallTapGeneration: Int = 0

    // v2.0 M2: Log Event flow — kind-picker sheet + undo banner,
    // mirroring the close-call pattern (generation counter invalidates
    // stale 5 s dismiss tasks when events are logged in succession).
    @State private var showingLogEventSheet: Bool = false
    @State private var pendingOtherEvent: OtherEvent?
    @State private var otherEventTapGeneration: Int = 0

    /// v2.0 N6: reporting mode.  While recording/paused, a long-press
    /// on the seismograph or the stats bar collapses the map + the
    /// seismograph and blows the two report buttons up into large
    /// slabs — a no-look surface for logging events mid-ride.  A
    /// long-press on the stats bar (still visible) switches back.
    /// Auto-exits when the recording ends.  Not persisted.
    ///
    /// The map can't host the toggle gesture — MKMapView owns its
    /// gesture recognizers (pan/zoom would fight a long-press), which
    /// is why the seismograph and stats bar are the gesture surfaces.
    @State private var reportingMode: Bool = false

    // v1.8 L3: idle-timer control moved to ContentView's centralized
    // applyScreenWakePolicy() — a single owner watching tab, recorder
    // state, and the Settings screen-wake mode.  RideView no longer
    // touches UIApplication.isIdleTimerDisabled (the old per-view
    // toggling would have fought the "On the Ride tab" / "Whenever
    // open" policies).

    /// Mirrors ContentView's `hasSeenIntro`; read here only to keep the
    /// location prompt from firing underneath the intro sheet.
    @AppStorage("hasSeenIntro") private var hasSeenIntro: Bool = false

    var body: some View {
        NavigationStack {
            rootContent
                .modifier(RideViewNavModifier(title: appState.loadedRide?.title ?? "BumpyRide", toolbar: { toolbarContent }))
                .modifier(RideViewLifecycleModifier(
                    recorder: recorder,
                    loadedId: appState.loadedRide?.id,
                    onAppearAction: {
                        // Not while the first-launch intro is still up.  The
                        // Ride tab is the default tab, so on a fresh install
                        // this `onAppear` fires underneath `IntroView` and
                        // drops a location dialog on top of the welcome page,
                        // before the rider has read a word — and before the
                        // account step they are supposed to be deciding on.
                        // IntroView says in as many words that onboarding
                        // spends no system prompt; this is what made that
                        // false.  Skipping it here costs nothing: `start()`
                        // requests authorization itself when the status is
                        // still undetermined, so the prompt simply arrives on
                        // the first Start Ride tap, which is where the copy
                        // has always claimed it arrives.
                        if hasSeenIntro { recorder.requestPermissions() }
                    },
                    onStateChange: { _ in },
                    onLoadedChange: { scrubIndex = 0; windowStart = 0; windowEnd = 1 },
                    onDisappearAction: { }
                ))
                .sheet(isPresented: $showingSaveSheet, onDismiss: {
                    pendingRide = nil
                    // One sheet at a time: the New Route sheet goes up once
                    // the save card is fully down.
                    if let ride = routeAfterSave {
                        routeAfterSave = nil
                        routeCreationRide = ride
                    }
                }) { saveSheet }
                .sheet(item: $routeCreationRide) { ride in
                    RouteCreateSheet(ride: ride, routeStore: routes, rideStore: store)
                }
                // v2.0 Q2: the editor is a dedicated full-screen surface
                // (map preview + range selection need the room a sheet
                // doesn't give), entered from the ellipsis menu so the
                // ride summary itself stays uncluttered.
                .fullScreenCover(isPresented: $showingEditSheet) { editSheet }
                // v2.0 M5: system share sheet for the ride photo.
                .sheet(item: $sharePayload) { payload in
                    ActivityShareSheet(items: [payload.image])
                        .presentationDetents([.medium, .large])
                }
                .task {
                    // ContentView.task sets recoveredRide on launch (before this view
                    // first renders, usually).  .onChange won't fire for already-set
                    // values, so check here on appear too.  No-op if already nil.
                    if appState.recoveredRide != nil {
                        showingRecoveryAlert = true
                    }
                }
                .onChange(of: appState.recoveredRide?.id) { _, newID in
                    if newID != nil {
                        showingRecoveryAlert = true
                    }
                }
                .alert("Recover unfinished ride?", isPresented: $showingRecoveryAlert, presenting: appState.recoveredRide) { recovered in
                    Button("Recover") {
                        acceptRecovery()
                    }
                    Button("Discard", role: .destructive) {
                        declineRecovery()
                    }
                } message: { recovered in
                    Text("BumpyRide found an unfinished recording from \(Formatters.dateTime(recovered.startedAt)) with \(recovered.points.count) sample\(recovered.points.count == 1 ? "" : "s"). The recording was interrupted before it was saved — recover it now, or discard.")
                }
                .modifier(RideViewAlertsModifier(
                    showingRename: $showingRenameAlert,
                    renameText: $renameText,
                    onRenameSave: commitRename,
                    showingDelete: $showingDeleteConfirm,
                    onDelete: commitDelete,
                    showingStartOver: $showingStartOverConfirm,
                    onStartOver: startOver,
                    showingExport: $showExportAlert,
                    exportTitle: exportAlertTitle,
                    exportMessage: exportAlertMessage
                ))
        }
    }

    @ViewBuilder
    private var rootContent: some View {
        if let ride = appState.loadedRide {
            viewerContent(for: ride)
        } else {
            liveContent
        }
    }

    @ViewBuilder
    private var editSheet: some View {
        if let ride = appState.loadedRide {
            EditRideView(original: ride, settings: settings) { updated, newSecond in
                // Trim/split changes the points array, which invalidates any
                // pre-existing brakeEvents (they may reference timestamps
                // outside the new bounds).  Re-detect on both halves before
                // saving so the brake map and Ride view stay consistent
                // with the edited points.
                let updatedWithBrakes = updated.withDetectedBrakeEvents()
                store.save(updatedWithBrakes)
                if let second = newSecond {
                    store.save(second.withDetectedBrakeEvents())
                }
                appState.loadedRide = updatedWithBrakes
                // v2.0 Q2: content changed → the cached per-ride score
                // is stale.  Drop it so the viewer re-fetches after the
                // re-upload lands and the server re-scores.  (The split
                // second half has a fresh id — nothing cached to drop.)
                rideScoreCache.invalidate(updated.id)
            }
        }
    }

    /// Open the save sheet pre-populated for `ride` — running the auto-detect to
    /// prime the pocket-mode toggle.  Called from both the Stop button (freshly-
    /// recorded ride) and the recovery accept path (ride reconstructed from the
    /// on-disk journal).
    private func presentSaveSheet(for ride: Ride) {
        pendingRide = ride
        // v2.4 T1: if this ride's path is one of the rider's routes, the
        // save card starts with that route chosen.
        suggestedRouteID = routes.suggestion(for: ride)?.id
        saveRouteChoice = suggestedRouteID.map { .existing($0) } ?? .none
        editableTitle = ride.title
        let detection = MountStyleDetector.analyze(ride)
        pendingMountDetection = detection
        pendingPocketMode = (detection?.verdict == .likelyPocket)
        showingSaveSheet = true
    }

    /// User tapped "Recover" in the recovery alert.  Route the recovered ride
    /// into the save sheet, identical to a just-stopped ride.
    private func acceptRecovery() {
        guard let recovered = appState.recoveredRide else { return }
        appState.recoveredRide = nil
        presentSaveSheet(for: recovered)
        // The save sheet's Save / Discard paths both call `recorder.reset()`,
        // which in turn calls `journal.clear()`, so we don't have to do
        // anything extra to clean up the on-disk journal here.
    }

    /// User tapped "Discard" in the recovery alert.  Drop the recovered ride
    /// and clear the on-disk journal.
    private func declineRecovery() {
        appState.recoveredRide = nil
        RideJournal.clearAny()
    }

    private func commitRename() {
        let t = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, var ride = appState.loadedRide else { return }
        ride.title = t
        store.save(ride)
        appState.loadedRide = ride
    }

    /// Binding for the toolbar's Recording mode submenu picker.  Reading returns the
    /// loaded ride's current `pocketMode` (including `nil` for legacy untagged rides,
    /// which means no Picker option is checked).  Writing updates the ride in place,
    /// recomputes bumpiness through the appropriate filter (for v2 rides where the
    /// raw accelWindow is preserved), and re-saves — which fans out to the sync
    /// queue (re-uploads with new tag + recomputed values) and the calibration store
    /// (recomputes with the corrected mode bucket).
    private var pocketModeBinding: Binding<Bool?> {
        Binding(
            get: { appState.loadedRide?.pocketMode },
            set: { newValue in
                guard let new = newValue, var ride = appState.loadedRide, ride.pocketMode != new else { return }
                ride.pocketMode = new
                // For v2 rides we have the raw accelWindow on disk, so we can
                // recompute bumpiness in either direction without information loss.
                // For v1 rides the accelWindow was already filtered when the
                // original tag was pocket — we can't undo that, so just flip the
                // tag and accept the slight inconsistency.
                if ride.schemaVersion >= 2 {
                    ride = new ? ride.reprocessedWithPocketHPF() : ride.reprocessedAsMounted()
                }
                store.save(ride)
                appState.loadedRide = ride
            }
        )
    }

    private func commitDelete() {
        if let ride = appState.loadedRide {
            store.delete(id: ride.id)
            // Drop any cached score for this id so a re-restore of the
            // same UUID later doesn't surface stale data.
            rideScoreCache.invalidate(ride.id)
            // Same "return to where you came from" semantic as the X
            // button — after deleting, the user wants to see the
            // updated list, which is the Saved tab.
            appState.dismissLoaded()
        }
    }

    private func startOver() {
        appState.clearLoaded()
        recorder.reset()
        recorder.start()
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if appState.loadedRide != nil {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    // dismissLoaded restores the tab the user was on
                    // when they opened the ride (typically Saved).
                    // clearLoaded would leave them on the now-idle Ride
                    // tab, which was the original bug.
                    appState.dismissLoaded()
                } label: {
                    Label("Clear", systemImage: "xmark")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        renameText = appState.loadedRide?.title ?? ""
                        showingRenameAlert = true
                    } label: { Label("Rename", systemImage: "pencil") }

                    Picker(selection: pocketModeBinding) {
                        Text("Mounted").tag(Bool?.some(false))
                        Text("Pocket").tag(Bool?.some(true))
                    } label: {
                        Label("Recording mode", systemImage: "wave.3.right.circle")
                    }

                    Button {
                        showingEditSheet = true
                    } label: { Label("Edit Ride…", systemImage: "scissors") }

                    Button {
                        shareCurrentRide()
                    } label: { Label(isExporting ? "Preparing…" : "Share Ride Photo", systemImage: "square.and.arrow.up") }
                        .disabled(isExporting)

                    Divider()

                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: { Label("Delete", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    // MARK: Live recording / idle content

    /// Current GPS speed in m/s, or `nil` if there's no fresh fix.
    /// `CLLocation.speed` is non-optional but uses negative values to
    /// signal "no valid speed" — collapse that into `nil` here so the
    /// SeismographView's optional-handling kicks in.
    private var liveCurrentSpeedMps: Double? {
        guard let loc = recorder.currentLocation else { return nil }
        return loc.speed >= 0 ? loc.speed : nil
    }

    private var liveContent: some View {
        VStack(spacing: 12) {
            // v2.0 N6: the seismograph + map collapse entirely in
            // reporting mode; the freed vertical space goes to the
            // report buttons.  (Tearing the MKMapView down while in
            // reporting mode also stops its rendering — a small
            // battery bonus during heads-down riding.)
            if !reportingMode {
            // v2.1 U2: LiveSeismograph reads the 17 Hz motion buffers inside
            // its own body.  Reading them here instead invalidated the whole
            // ride screen — map included — at 17 Hz.  See LiveSeismograph.
            LiveSeismograph(
                recorder: recorder,
                settings: settings,
                currentSpeed: liveCurrentSpeedMps
            )
            .frame(height: 160)
            .padding(.horizontal)
            // N6: entry gesture into reporting mode.
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.6) {
                toggleReportingMode()
            }

            // v1.7 K21: live map is the MKMapView-backed LiveRouteMapView
            // (not the SwiftUI RouteMapView used in playback) so it can
            // host the visited-cells tile overlay and heading-up tracking.
            // Weather chip + the three map buttons are SwiftUI overlays on
            // top of it here, rather than inside the representable.
            ZStack {
                LiveRouteMapView(
                    // Full route, not a trailing window.  The old
                    // 1000-point cap (~5 mi) was a SwiftUI-Map limitation
                    // (one MapPolyline *view* per segment); the MKMapView
                    // live map coalesces into a bounded set of banded
                    // overlays, so showing the whole route is cheap — and
                    // necessary, so doubled-back segments don't vanish.
                    points: recorder.points,
                    brakeEvents: liveBrakeEvents,
                    closeCalls: recorder.closeCalls,
                    settings: settings,
                    visitedGrid: bumpMap.grid,
                    visitedVersion: bumpMap.dataVersion,
                    showVisitedCells: showVisitedCells,
                    visitedOpacity: settings.visitedCellsOpacity,
                    headingUp: headingUp,
                    headingTrackingAllowed: isLiveRecording,
                    recenterTrigger: liveRecenterTrigger,
                    rideIsOver: recorder.state == .finished
                )

                // Weather chip, top-trailing (same placement RouteMapView
                // used).  Hidden until a fetch lands.
                #if canImport(WeatherKit)
                if let weather = weatherCoordinator.current {
                    VStack {
                        HStack {
                            Spacer()
                            WeatherChip(weather: weather, bikeHeading: reliableBikeHeading)
                                .padding(8)
                        }
                        Spacer()
                    }
                }
                #endif

                // Map controls, bottom-trailing: visited-cells toggle,
                // orientation toggle, recenter — stacked above the system
                // compass/scale.
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            mapToggleButton(
                                systemImage: "square.grid.2x2.fill",
                                on: showVisitedCells,
                                onColor: Color(red: 0.55, green: 0.25, blue: 0.85),
                                label: "Toggle visited cells"
                            ) { showVisitedCells.toggle() }
                            mapToggleButton(
                                systemImage: headingUp ? "location.north.line.fill" : "location.north.fill",
                                on: headingUp,
                                onColor: .blue,
                                label: headingUp ? "Heading up" : "North up"
                            ) { headingUp.toggle() }
                            mapToggleButton(
                                systemImage: recorder.state == .finished
                                    ? "arrow.up.left.and.arrow.down.right" : "location.fill",
                                on: false,
                                onColor: .blue,
                                label: recorder.state == .finished ? "Fit route" : "Recenter on my location"
                            ) { liveRecenterTrigger += 1 }
                        }
                        .padding(12)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal)
            // Populate the visited-cells grid from all rides when the
            // overlay is switched on.  rebuildIfNeeded is signature-gated
            // (no-op if already current) and the overlay only cares which
            // cells exist, so the default (uncalibrated) gain is fine —
            // calibration scales bumpiness values, not the cell set.
            .onChange(of: showVisitedCells) { _, on in
                if on {
                    Task { await bumpMap.rebuildIfNeeded(from: store.rides, store: store) }
                }
            }
            } // end if !reportingMode (N6)

            // Live recording stats — always in bumps mode regardless of the
            // user's saved-ride view-mode preference.  Brake detection runs
            // post-hoc at save time, so there are no live brake events to
            // surface here.  Close-call event count is also intentionally
            // omitted from the live stats per the v1.3 design — the user
            // is logging them via the button below; surfacing a running
            // count would tempt mid-ride attention.
            //
            // TimelineView ticks the stats bar at 1 Hz independently of
            // the recorder's data-driven re-renders so the elapsed-time
            // readout keeps advancing even when the user has paused, the
            // GPS is between fixes, etc.  When the recorder hasn't been
            // started yet (`startedAt == nil`) we pass 0, giving a
            // "0:00" display rather than a stale jump.
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let elapsed = recorder.startedAt
                    .map { max(0, context.date.timeIntervalSince($0)) } ?? 0
                statsBar(
                    pointsCount: recorder.points.count,
                    distance: recorder.totalDistanceMeters,
                    maxBump: recorder.maxRecordedBumpiness,
                    brakeEvents: [],
                    closeCalls: [],
                    mode: .bumps,
                    elapsedTime: elapsed
                )
            }
            .padding(.horizontal)
            // N6: the stats bar is the reliable toggle surface in BOTH
            // modes (it stays visible when the map/seismograph are
            // collapsed) — long-press to switch views.
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.6) {
                toggleReportingMode()
            }

            if let banner = permissionBanner() {
                banner
                    .padding(.horizontal)
            }

            // Event logging — visible only during recording or pause.
            // v2.0 M2: two buttons side by side — Log Event on the
            // LEFT (opens the kind picker), Log Close Call on the
            // RIGHT (unchanged one-tap behavior; muscle memory from
            // v1.x carries over since it keeps the trailing position
            // under the thumb).  Banners stack under the row so the
            // layout doesn't jump as they show/hide.
            if recorder.state == .recording || recorder.state == .paused {
                VStack(spacing: 8) {
                    if reportingMode {
                        // N6: huge stacked slabs filling the space the
                        // map/seismograph vacated.
                        reportingModeHint
                        bigReportButtons
                    } else {
                        HStack(spacing: 8) {
                            logEventButton
                            logCloseCallButton
                        }
                    }
                    if let pending = pendingCloseCall {
                        closeCallUndoBanner(for: pending)
                    }
                    if let pendingEvent = pendingOtherEvent {
                        otherEventUndoBanner(for: pendingEvent)
                    }
                    // v2.4 R1: the city-report offer for what was just
                    // logged. Under the Undo banner, and outliving it: Undo
                    // is 5 s, this stays long enough to tap at a light.
                    if let offer = cityReports.draft(cityReports.offerID), offer.state != .dismissed {
                        CityReportOfferBanner(store: cityReports, draft: offer)
                    }
                }
                .padding(.horizontal)
                // N6: let the block absorb the freed space in
                // reporting mode; natural height otherwise.
                .frame(maxHeight: reportingMode ? .infinity : nil)
                // Smooth slide-in/out for the banners.
                .animation(.easeInOut(duration: 0.2), value: pendingCloseCall?.id)
                .animation(.easeInOut(duration: 0.2), value: pendingOtherEvent?.id)
                .animation(.easeInOut(duration: 0.2), value: cityReports.offerID)
            }

            controlButtons
                .padding(.horizontal)
                .padding(.bottom, 8)
        }
        // v1.7 weather polling.  Independent of the brake-event
        // polling so they can have different cadences (brake at 1 Hz,
        // weather refresh is gated internally and never burns the
        // network even at 1 Hz call rate).  Drives the
        // top-trailing chip on the route map via the
        // `weatherCoordinator.current` binding.
        //
        // v1.8 L7: apply the rider's saved map defaults when a FRESH
        // ride starts.  `oldState != .paused` excludes resume-from-
        // pause — a paused ride is still in flight and must keep any
        // mid-ride overrides the rider made with the on-map buttons.
        .onChange(of: recorder.state) { oldState, newState in
            if newState == .recording && oldState != .paused {
                showVisitedCells = settings.defaultShowVisitedCells
                headingUp = settings.defaultHeadingUp
            }
            // v2.0 N6: reporting mode is a mid-ride posture — restore
            // the full layout when the recording ends so the save flow
            // and the next idle screen are never entered collapsed.
            if newState == .idle || newState == .finished {
                reportingMode = false
            }
        }
        // K25: weather polls in *every* state, not just .recording, so
        // the chip stays populated and keeps slowly refreshing when the
        // rider is stopped (a light, a rest, before the ride starts).
        // Cadence is 1 Hz while recording — responsive as movement
        // crosses the coordinator's 2-mi freshness gate — and a slow
        // 60 s heartbeat otherwise.  Actual WeatherKit calls stay capped
        // by the coordinator's 15-min / 2-mi freshness gate regardless
        // of poll rate, so the idle heartbeat only sips quota.
        //
        // When not recording we poll against the last known fix
        // (`lastLocation` persists after stopUpdating), so the chip
        // survives a pause and stays current after a ride.  On a truly
        // cold start (never moved this session) there's no fix yet; the
        // chip appears once the first location lands.
        .task(id: recorder.state) {
            // Log the weather gate state once at poll start so the
            // sidecar shows whether we're attempting fetches at all —
            // helps tell "WeatherKit is erroring" apart from "gated by
            // backoff / fresh cache / no GPS fix yet."
            weatherCoordinator.logDiagnosticState()
            let recording = recorder.state == .recording
            let interval: UInt64 = recording ? 1_000_000_000 : 60_000_000_000
            while !Task.isCancelled {
                if let loc = recorder.location.lastLocation {
                    weatherCoordinator.refresh(near: loc)
                }
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { break }
            }
        }
        // Live brake-event detection.  Re-runs whenever the recorder
        // changes state — task body checks state on each tick and
        // either polls (while recording) or clears (otherwise).
        //
        // Inherent ~1.5 s latency from the centered finite-difference
        // smoothing window: a brake at the absolute tail of the
        // points buffer can't be resolved until a couple of GPS fixes
        // arrive after it.  Markers pop in slightly delayed and stay
        // put once the window settles around them — same fidelity as
        // the post-hoc detector at save time.
        .task(id: recorder.state) {
            guard recorder.state == .recording else {
                liveBrakeEvents = []
                // Don't clear seenBrakeTimestamps here — if the
                // user pauses then resumes, brakes seen pre-pause
                // shouldn't re-prompt categorization.  The set is
                // cleared at next .start() via the recorder's
                // reset path.
                return
            }
            // Compute immediately on transition into .recording so
            // the first marker doesn't wait a full second after a
            // resume from pause.
            updateLiveBrakes()
            // 1 Hz poll.  Cooperative cancellation via Task.isCancelled
            // when SwiftUI tears the task down (state change, view
            // disappear).  Re-check state every wake so a stale task
            // can't keep running past a pause.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, recorder.state == .recording else { break }
                updateLiveBrakes()
            }
        }
        // v1.7 J2 / v1.8 L5: brake categorization sheet.  One brake at
        // a time via `activeBrakeCategorization`; the next queued brake
        // is promoted only in onDismiss, after the previous sheet has
        // fully dismissed.  See the state var's doc for why the old
        // queue-head item binding got stuck.
        .sheet(item: $activeBrakeCategorization, onDismiss: {
            // Give the dismissal animation a beat to settle before
            // presenting the next sheet — presenting during the
            // teardown is exactly the identity-swap glitch we're
            // avoiding.  `brakeSheetIsSettling` (S3) holds every OTHER
            // promotion path off until this completes.
            Self.brakeLog.info("onDismiss fired")
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                brakeSheetIsSettling = false
                presentNextBrakeIfIdle()
            }
        }) { brake in
            BrakeCategorizationSheet(brake: brake) { category in
                Self.brakeLog.info("commit id=\(brake.id) category=\(category?.rawValue ?? "timeout")")
                if let category {
                    recorder.setBrakeCategory(category, at: brake.timestamp)
                }
                // nil (timer expired) leaves the brake uncategorized.
                dismissActiveBrakeSheet(reason: category.map { "chose \($0.rawValue)" } ?? "timeout")
            }
            // S3: force a fresh view identity per brake.  `.sheet(item:)`
            // is *supposed* to rebuild on identity change, but the
            // stuck-sheet reports are consistent with SwiftUI reusing
            // the view — which would carry the previous brake's
            // `committed = true` into the new sheet, making every
            // button a no-op from the moment it appeared.  An explicit
            // .id() guarantees fresh @State even if that happens.
            .id(brake.id)
        }
        // v1.7 J3: close-call categorization sheet.  Single-slot
        // (not a queue) because each modal blocks further taps; the
        // user can't accumulate uncategorized close calls.
        .sheet(item: $pendingCloseCallCategorization) { call in
            CloseCallCategorizationSheet(closeCall: call) { category in
                // No-op against an undone close call (recorder's
                // setCloseCallCategory has an id-not-found guard).
                recorder.setCloseCallCategory(category, for: call.id)
                pendingCloseCallCategorization = nil
            }
        }
        // v2.0 M2: Log Event kind picker.  Rider-initiated (no
        // timeout); selection logs immediately and dismisses.
        .sheet(isPresented: $showingLogEventSheet) {
            LogEventSheet(
                customKinds: settings.customEventKinds,
                // v2.0 S4: in reporting mode the picker scales up too,
                // so the whole log-an-event flow stays no-look — not
                // just the button that opens it.
                bigButtons: reportingMode,
                onSelect: { kind, isCustom in
                    showingLogEventSheet = false
                    handleEventSelection(kind: kind, isCustom: isCustom)
                },
                onCancel: { showingLogEventSheet = false }
            )
        }
    }

    /// Run the brake detector on the latest points buffer, publish
    /// the result for the route-map overlay, AND queue any
    /// previously-unseen brakes for the categorization sheet.
    /// Dedup is by `timestamp` because the detector's UUID is fresh
    /// each call but `timestamp` (peak-decel moment) is stable
    /// across re-runs once the smoothing window resolves.
    private func updateLiveBrakes() {
        let detected = BrakeEventDetector.detect(in: recorder.points)
        for brake in detected where !seenBrakeTimestamps.contains(brake.timestamp) {
            seenBrakeTimestamps.insert(brake.timestamp)
            pendingBrakeQueue.append(brake)
        }
        presentNextBrakeIfIdle()
        // Only publish (and thereby force a RouteMapView re-render of
        // the whole polyline + overlays) when the detected set actually
        // changed.  `detect()` mints a fresh `id` UUID on every call, so
        // a plain `detected != liveBrakeEvents` would compare unequal
        // every second even when nothing moved — which was redrawing the
        // map at 1 Hz for the entire ride and getting more expensive as
        // the route grew.  Compare on the stable fields instead so we
        // keep the existing array (and its annotation identities) until
        // a brake genuinely appears or its peak refines.
        if !Self.brakesEquivalent(detected, liveBrakeEvents) {
            liveBrakeEvents = detected
        }
    }

    /// v1.8 L5: promote the queue head into the active-sheet slot,
    /// but only when no sheet is currently up.  Called from
    /// `updateLiveBrakes` (new brake arrived) and from the sheet's
    /// onDismiss (previous brake resolved).  The one-at-a-time
    /// discipline is what prevents the stuck-sheet identity-swap
    /// glitch — see `activeBrakeCategorization`'s doc.
    private func presentNextBrakeIfIdle() {
        guard !pendingBrakeQueue.isEmpty else { return }
        // The settling guard is the S3 fix — see brakeSheetIsSettling.
        guard activeBrakeCategorization == nil else {
            Self.brakeLog.debug("present skipped: a sheet is already up (queue=\(pendingBrakeQueue.count))")
            return
        }
        guard !brakeSheetIsSettling else {
            Self.brakeLog.debug("present skipped: previous sheet still dismissing (queue=\(pendingBrakeQueue.count))")
            return
        }
        let next = pendingBrakeQueue.removeFirst()
        Self.brakeLog.info("present brake id=\(next.id) peak=\(String(format: "%.2f", next.peakDecelerationMPS2)) queue-remaining=\(pendingBrakeQueue.count)")
        activeBrakeCategorization = next
    }

    /// Clear the active brake and enter the settling window.  Single
    /// funnel for every dismissal cause (button, Skip, timeout) so the
    /// guard can't be bypassed.
    private func dismissActiveBrakeSheet(reason: String) {
        Self.brakeLog.info("dismissing brake sheet (\(reason))")
        brakeSheetIsSettling = true
        activeBrakeCategorization = nil
        // Watchdog: if onDismiss never arrives (the SwiftUI edge case
        // this whole mechanism exists to survive), don't strand the
        // queue in a permanently-settling state.
        brakeSettleGeneration += 1
        let generation = brakeSettleGeneration
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard generation == brakeSettleGeneration, brakeSheetIsSettling else { return }
            Self.brakeLog.notice("settle watchdog fired — onDismiss never arrived; clearing")
            brakeSheetIsSettling = false
            presentNextBrakeIfIdle()
        }
    }

    /// Content-equality for live brake arrays, ignoring the per-call
    /// `id` UUID that `BrakeEventDetector.detect` regenerates each run.
    /// Two arrays are equivalent when they have the same brakes in the
    /// same order with matching timestamp / peak / duration / location.
    /// Used to suppress no-op `liveBrakeEvents` reassignments that would
    /// otherwise re-render the route map every second.
    private static func brakesEquivalent(_ a: [BrakeEvent], _ b: [BrakeEvent]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.timestamp != y.timestamp
                || x.peakDecelerationMPS2 != y.peakDecelerationMPS2
                || x.durationSeconds != y.durationSeconds
                || x.latitude != y.latitude
                || x.longitude != y.longitude {
                return false
            }
        }
        return true
    }

    /// v1.7 K21: one of the three round controls floating over the live
    /// map (visited-cells toggle, orientation toggle, recenter).  `on`
    /// tints the glyph with `onColor` when active; the recenter button
    /// passes `on: false` since it's momentary, not a toggle state.
    /// Matches the look of RouteMapView's recenter button for continuity.
    private func mapToggleButton(
        systemImage: String,
        on: Bool,
        onColor: Color,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            // v1.8 L6: solid background instead of ultraThinMaterial.
            // Translucent materials were the #1 contrast killer in
            // direct sunlight — the basemap bled through and the
            // glyphs washed out.  An opaque systemBackground disc
            // with a bolder glyph + shadow stays legible in glare.
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(on ? onColor : Color.primary)
                .frame(width: 42, height: 42)
                .background(Color(.systemBackground), in: Circle())
                .overlay(Circle().stroke(Color.black.opacity(0.15)))
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
        }
        .accessibilityLabel(label)
    }

    /// Full-width "Log close call" button.  Purple tint matches the
    /// violet diamonds used for close-call markers on the route map and
    /// the close-call tile-overlay diamonds on the Bump Map tab —
    /// consistent visual identity across surfaces.  Still distinct from
    /// the green Start/Resume and red Stop so a thumb stab during a
    /// stressful moment can't easily hit the wrong action.  Disabled
    /// while we don't yet have a GPS fix — the button stays visible so
    /// the user knows where to find it once a fix arrives, rather than
    /// appearing-and-disappearing.
    private var logCloseCallButton: some View {
        Button {
            handleCloseCallTap()
        } label: {
            Label("Log Close Call", systemImage: "exclamationmark.triangle.fill")
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(.purple)
        .controlSize(.large)
        .disabled(!recorder.canLogCloseCall)
    }

    /// v2.0 M2/N5: opens the kind picker for "other" events (Blocked
    /// Lane + custom kinds).  Blue flag — visually distinct from the
    /// purple close-call and the green/red ride controls.  Same
    /// enablement gate as close calls (recording-or-paused + GPS fix).
    private var logEventButton: some View {
        Button {
            showingLogEventSheet = true
        } label: {
            Label("Log Event", systemImage: "flag.fill")
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(.blue)
        .controlSize(.large)
        .disabled(!recorder.canLogCloseCall)
    }

    // MARK: Reporting mode (v2.0 N6)

    /// Toggle in/out of reporting mode with a haptic.  Only meaningful
    /// mid-ride — the gesture no-ops from idle/finished so a long-press
    /// on the stats bar before starting can't strand the UI in a mode
    /// with nothing to report into.
    private func toggleReportingMode() {
        guard recorder.state == .recording || recorder.state == .paused else { return }
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        withAnimation(.easeInOut(duration: 0.25)) {
            reportingMode.toggle()
        }
    }

    /// One-line reminder of the exit gesture — the collapsed layout
    /// gives no other clue that the full view still exists.
    private var reportingModeHint: some View {
        Label("Hold the stats bar to switch view", systemImage: "hand.tap.fill")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
    }

    /// The two report actions as large stacked slabs — each takes half
    /// the freed vertical space, with oversized glyphs + titles so
    /// they're hittable without looking.  Same actions and enablement
    /// gate as the compact buttons.
    private var bigReportButtons: some View {
        VStack(spacing: 12) {
            bigReportButton(
                title: "Log Event",
                systemImage: "flag.fill",
                tint: .blue
            ) { showingLogEventSheet = true }
            bigReportButton(
                title: "Log Close Call",
                systemImage: "exclamationmark.triangle.fill",
                tint: .purple
            ) { handleCloseCallTap() }
        }
    }

    private func bigReportButton(
        title: String,
        systemImage: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 48, weight: .bold))
                Text(title)
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint)
        .disabled(!recorder.canLogCloseCall)
    }

    /// v2.0 M2: 5 s confirmation + undo for a just-logged event —
    /// same glanceable design as the close-call banner, orange flavor,
    /// names the kind so the rider can confirm the right one landed.
    private func otherEventUndoBanner(for event: OtherEvent) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.blue)
            Text("\(event.displayName) logged")
                .font(.callout.weight(.medium))
                .lineLimit(1)
            Spacer()
            Button("Undo") {
                undoPendingOtherEvent(event)
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.blue)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.blue.opacity(0.4), lineWidth: 1)
        )
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// v2.0 M2: rider picked a kind in the Log Event sheet.  Log at
    /// the current fix, haptic, show the undo banner for 5 s.
    private func handleEventSelection(kind: String, isCustom: Bool) {
        guard let event = recorder.logOtherEvent(kind: kind, isCustom: isCustom) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        pendingOtherEvent = event
        otherEventTapGeneration += 1
        scheduleOtherEventBannerDismiss(generation: otherEventTapGeneration)
    }

    private func undoPendingOtherEvent(_ event: OtherEvent) {
        recorder.undoOtherEvent(id: event.id)
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        pendingOtherEvent = nil
    }

    private func scheduleOtherEventBannerDismiss(generation: Int) {
        Task {
            try? await Task.sleep(for: .seconds(5))
            guard generation == otherEventTapGeneration else { return }
            pendingOtherEvent = nil
        }
    }

    /// Brief confirmation + undo affordance shown for 5 s after a tap.
    /// One row: checkmark + "Close call logged" + "Undo" button.  Designed
    /// to be glanceable — a rider should not need to read it carefully.
    /// Matches the button's purple tint for visual continuity with the
    /// preceding tap.
    private func closeCallUndoBanner(for call: CloseCall) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.purple)
            Text("Close call logged")
                .font(.callout.weight(.medium))
            Spacer()
            Button("Undo") {
                undoPendingCloseCall(call)
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.purple)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.purple.opacity(0.4), lineWidth: 1)
        )
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Tap handler: capture the call, run haptic, show the banner, queue
    /// auto-dismiss for 5 s out.  Multiple taps in quick succession show
    /// the *latest* call's banner — the generation counter invalidates
    /// stale dismiss tasks so the most recent banner gets its full window.
    private func handleCloseCallTap() {
        guard let call = recorder.logCloseCall() else { return }
        // Light tactile feedback — distinct enough to register through
        // gloves without being startling on a quiet road.
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        pendingCloseCall = call
        closeCallTapGeneration += 1
        scheduleCloseCallBannerDismiss(generation: closeCallTapGeneration)
        // v1.7 J3: also drive the categorization sheet.  The undo
        // banner (above) and the modal (this) coexist — the banner
        // gives a 5 s "wait, that was a misclick" affordance while
        // the modal sits in front asking the rider to categorize.
        // If the rider undoes via the banner, the modal's commit
        // becomes a no-op against the now-removed close call (see
        // setCloseCallCategory's id-not-found guard).
        pendingCloseCallCategorization = call
    }

    /// User tapped Undo within the 5 s window.  Remove the call from the
    /// recorder, hide the banner immediately.  Idempotent in case the
    /// banner is still on-screen but the user double-taps Undo.
    private func undoPendingCloseCall(_ call: CloseCall) {
        recorder.undoCloseCall(id: call.id)
        // Light feedback so the cancel registers as confirmed.
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        pendingCloseCall = nil
    }

    /// Fire-and-forget task that clears `pendingCloseCall` after 5 s
    /// *unless* a newer Log tap has already taken over (generation
    /// mismatch).  Doesn't cancel the recorder's stored call — the user
    /// affirmed it by letting the banner expire.
    private func scheduleCloseCallBannerDismiss(generation: Int) {
        Task {
            try? await Task.sleep(for: .seconds(5))
            // If another tap happened between now and the sleep, leave
            // its banner alone — only the latest tap's dismiss task
            // should fire.
            guard generation == closeCallTapGeneration else { return }
            pendingCloseCall = nil
        }
    }

    /// Banner rendered above the Start/Stop button when the app can't actually
    /// record because of a permission state.  Currently surfaces:
    ///   - Location denied / restricted: a Settings shortcut.
    ///   - Motion unavailable: explanatory text (no Settings action since the
    ///     iOS Motion & Fitness privacy toggle doesn't deep-link easily and
    ///     unavailability is rare in practice).
    /// Returns nil when everything is good — caller doesn't render anything.
    private func permissionBanner() -> AnyView? {
        let locationStatus = recorder.location.authorizationStatus
        if locationStatus == .denied || locationStatus == .restricted {
            return AnyView(permissionBannerRow(
                icon: "location.slash.fill",
                title: "Location access is off",
                subtitle: "BumpyRide needs your location to record routes. Tap to open Settings and re-enable it.",
                actionLabel: "Open Settings",
                action: openAppSettings
            ))
        }
        if !recorder.motion.isAvailable {
            return AnyView(permissionBannerRow(
                icon: "exclamationmark.triangle.fill",
                title: "Motion sensing unavailable",
                subtitle: "This device doesn't report accelerometer data, so bumpiness can't be measured.",
                actionLabel: nil,
                action: nil
            ))
        }
        return nil
    }

    private func permissionBannerRow(
        icon: String,
        title: String,
        subtitle: String,
        actionLabel: String?,
        action: (() -> Void)?
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.orange)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionLabel, let action {
                    Button(action: action) {
                        Text(actionLabel)
                            .font(.callout.weight(.medium))
                    }
                    .padding(.top, 2)
                }
            }
            Spacer()
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.3))
        )
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// Whether the Start Ride button should be enabled.  Disabled when we know
    /// for sure recording can't produce useful data.  `.notDetermined` is allowed
    /// because the first tap will trigger the system permission prompt.
    private var canStartRecording: Bool {
        let status = recorder.location.authorizationStatus
        let locationOK = status == .authorizedAlways
            || status == .authorizedWhenInUse
            || status == .notDetermined
        #if targetEnvironment(simulator)
        // The iOS Simulator has no accelerometer, so
        // CMMotionManager.isDeviceMotionAvailable is permanently false
        // there.  Bypass the motion gate in simulator builds so we can
        // exercise downstream paths (watch sync, save flow, sync queue,
        // brake detector) without a physical device.  MotionManager's
        // own start() no-ops when the sensor isn't available, so a
        // simulator "ride" produces bumpiness=0 throughout — still
        // useful for testing every code path that depends on a ride
        // being in flight.  No-op on a physical iPhone.
        return locationOK
        #else
        return locationOK && recorder.motion.isAvailable
        #endif
    }

    /// Live-recording control surface.  Three layouts, one per recorder state:
    ///
    /// - `.idle` / `.finished`: a single big green **Start Ride** button.
    /// - `.recording`: a single orange **Pause Ride** button.  Tapping it doesn't
    ///   end the ride — it just halts sampling so the user can lock in a break
    ///   without losing the points so far.
    /// - `.paused`: two buttons side-by-side, **Resume** (green) and **Stop Ride**
    ///   (red, opens the save sheet).
    ///
    /// The "Stop is reached only from a pause" pattern is borrowed from the
    /// Apple Fitness / Strava convention — it makes accidentally ending a ride
    /// a two-tap action and matches the request the user made when promoting
    /// this to v1.1.
    private var controlButtons: some View {
        HStack(spacing: 12) {
            switch recorder.state {
            case .idle, .finished:
                Button { recorder.start() } label: {
                    Label("Start Ride", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)
                .disabled(!canStartRecording)

            case .recording:
                Button { recorder.pause() } label: {
                    Label("Pause Ride", systemImage: "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.large)

            case .paused:
                VStack(spacing: 8) {
                    // Tell the rider *why* they're paused when it wasn't
                    // them — otherwise an auto-pause looks like a bug.
                    if recorder.autoPausedAt != nil {
                        Label("Paused automatically — no movement for \(RideRecorder.autoPauseAfterMinutes) min. GPS is off; tap Resume to continue.",
                              systemImage: "moon.zzz.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: 12) {
                        Button { recorder.resume() } label: {
                            Label("Resume", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .controlSize(.large)

                        Button(role: .destructive) {
                            if let ride = recorder.stop() {
                                presentSaveSheet(for: ride)
                            } else {
                                recorder.reset()
                            }
                        } label: {
                            Label("Stop Ride", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                    }
                }
            }
        }
    }

    // MARK: Viewer content

    private func viewerContent(for ride: Ride) -> some View {
        let mode = settings.mapViewMode
        let brakeEvents = ride.brakeEvents ?? []
        let closeCalls = ride.closeCallEvents ?? []
        // v1.8 L4: the viewer scrolls.  The fixed VStack was squeezing
        // every section — most visibly the map — as rows accumulated
        // (score breakdown, Apple Health, event lists).  Inside a
        // ScrollView each section gets its natural height and the map
        // holds a generous fixed height instead of being crushed.
        return ScrollView {
            VStack(spacing: 12) {
            // Bumpiness / Brakes / Calls toggle.  Reuses the same
            // AppSettings flag as the Bump Map tab — toggling on one
            // surface follows through to the other.
            playbackModeChip
                .padding(.horizontal)

            // Chart area swaps content based on mode.  Same vertical
            // real estate (~160 pt) regardless so the layout below
            // doesn't reflow on toggle.
            chartArea(for: ride, mode: mode, brakeEvents: brakeEvents, closeCalls: closeCalls)
                .frame(height: 160)
                .padding(.horizontal)

            RouteMapView(
                points: ride.points,
                followUser: false,
                highlightIndex: clampedScrub(for: ride),
                settings: settings,
                brakeEvents: mode == .brakes ? brakeEvents : [],
                closeCalls: mode == .closeCalls ? closeCalls : [],
                // Colored polyline in bumps mode only.  In brakes /
                // close-calls modes, the polyline is neutral context so
                // the pins / diamonds carry the visual weight.
                colorRoute: mode == .bumps
            )
            // Fixed height inside the ScrollView — a Map with no
            // frame collapses in a scroll context, and this is the
            // "don't squish the map" guarantee the L4 change is for.
            .frame(height: 340)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal)

            scrubberSection(for: ride)
                .padding(.horizontal)

            statsBar(
                pointsCount: ride.points.count,
                distance: ride.distanceMeters,
                maxBump: ride.maxBumpiness,
                brakeEvents: brakeEvents,
                closeCalls: closeCalls,
                mode: mode
            )
            .padding(.horizontal)

            // Per-ride score row — only renders when the cache has a
            // .loaded entry for this ride.  Loading, ineligible, and
            // failed all collapse to no row so the layout doesn't
            // flicker.  Request kicked off in .task below.
            rideScoreRow(for: ride)
                .padding(.horizontal)

            // v2.4 T1: which route this ride is on, and a menu to change it.
            RideRouteRow(rideID: ride.id, routeStore: routes) { routeCreationRide = ride }
                .padding(.horizontal)

            // v2.4 R1: this ride's city reports, sent and waiting. Nothing
            // renders for a ride that has none.
            CityReportsCard(store: cityReports, eventIDs: Self.reportableEventIDs(of: ride))
                .padding(.horizontal)

            // Per-ride Apple Health row.  Three visual states — already
            // in Health (✓), currently exporting (spinner), or
            // not-yet-in-Health (Add button).  Hidden entirely on
            // devices without HealthKit.  See `appleHealthRow` doc.
            appleHealthRow(for: ride)
                .padding(.horizontal)

            Button {
                showingStartOverConfirm = true
            } label: {
                Label("Start New Ride", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .controlSize(.large)
            .padding(.horizontal)
            .padding(.bottom, 8)
            }
        }
        // Kick off the score fetch when the viewer opens / the loaded
        // ride changes.  Idempotent — `requestScore` is a no-op when an
        // entry already exists for this id.  Also reset the per-ride
        // Apple Health row's transient state so a stale spinner or
        // error from a previously-viewed ride doesn't carry over.
        .task(id: ride.id) {
            rideScoreCache.requestScore(for: ride.id)
            isExportingToHealth = false
            healthExportError = nil
            scoreBreakdownExpanded = false
        }
    }

    /// Every event on a ride that a city report could hang off.
    private static func reportableEventIDs(of ride: Ride) -> Set<UUID> {
        Set((ride.closeCallEvents ?? []).map(\.id) + (ride.otherEvents ?? []).map(\.id))
    }

    /// "Points earned: N" row shown only when the per-ride score is
    /// available and the ride was eligible.  See `RideScoreCache.Entry`
    /// for the state breakdown; loading / ineligible / failed all
    /// render nothing.
    @ViewBuilder
    private func rideScoreRow(for ride: Ride) -> some View {
        if case .loaded(let data) = rideScoreCache.entry(for: ride.id) {
            VStack(spacing: 0) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        scoreBreakdownExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "trophy.fill")
                            .font(.callout)
                            .foregroundStyle(.yellow)
                        Text("Points earned")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(data.earnedPoints)")
                            .font(.callout.monospacedDigit().weight(.bold))
                            .foregroundStyle(.primary)
                        // v1.7 H4: disclosure chevron.  Rotates 180°
                        // on expansion so the visual state of the
                        // breakdown is obvious at a glance.
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(scoreBreakdownExpanded ? 180 : 0))
                    }
                }
                .buttonStyle(.plain)

                if scoreBreakdownExpanded {
                    breakdownDetails(for: data)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    /// v1.7 H4 / v1.7 stale-refresh: breakdown disclosure rows.
    /// Mirrors the four-tier split the web app shows on its Score page,
    /// scoped to this ride's contribution.  Rows ordered by descending
    /// multiplier (×10, ×5, ×3, ×1) so the table reads as "rarest /
    /// most valuable" first.  Multipliers + per-tier subtotals let the
    /// user see why a ride scored what it did — fresh cells vs catching
    /// up on already-known ones vs refreshing stale measurements.
    ///
    /// The "Refreshed" row is hidden when the server returns no
    /// `staleRefresh` key (older deployments pre-migration 0016) — the
    /// field is decoded as nil and we drop the row rather than showing
    /// a misleading "0 cells" line.
    @ViewBuilder
    private func breakdownDetails(for data: WebSyncClient.RideScoreData) -> some View {
        let breakdown = data.breakdown
        VStack(spacing: 4) {
            Divider()
                .padding(.top, 8)
                .padding(.bottom, 6)
            breakdownLine(
                label: "First-ever cells",
                multiplier: 10,
                count: breakdown.firstEver
            )
            breakdownLine(
                label: "New to you",
                multiplier: 5,
                count: breakdown.firstForYou
            )
            if let staleRefresh = breakdown.staleRefresh {
                breakdownLine(
                    label: "Refreshed",
                    multiplier: 3,
                    count: staleRefresh
                )
            }
            // v2.3 S1: home turf, nil-guarded like Refreshed.
            if let homeTurf3 = breakdown.homeTurf3 {
                breakdownLine(label: "Home turf", multiplier: 3, count: homeTurf3)
            }
            if let homeTurf2 = breakdown.homeTurf2 {
                breakdownLine(label: "Home turf", multiplier: 2, count: homeTurf2)
            }
            breakdownLine(
                label: "Revisited",
                multiplier: 1,
                count: breakdown.repeats
            )
            // Reports aren't cells; shown from the server's total so the
            // lines always add up to "Points earned" above.
            if let reportPoints = data.reportPoints, let reportCount = data.reportCount, reportCount > 0 {
                breakdownLine(
                    label: "Reports",
                    multiplier: reportPoints / reportCount,
                    count: reportCount,
                    unit: "report",
                    total: reportPoints
                )
            }
        }
    }

    private func breakdownLine(label: String, multiplier: Int, count: Int,
                               unit: String = "cell", total: Int? = nil) -> some View {
        let points = total ?? count * multiplier
        return HStack(spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("×\(multiplier)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            Spacer()
            Text("\(count) \(unit)\(count == 1 ? "" : "s")")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            Text("\(points)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .frame(minWidth: 32, alignment: .trailing)
        }
    }

    /// Per-ride Apple Health row.  Three visual states, all sharing the
    /// same outer chrome so the layout doesn't shift between them:
    ///
    ///  - **Exporting**: spinner + "Adding to Apple Health…"
    ///  - **Already in Health** (`ride.healthKitWorkoutUUID != nil`):
    ///    green ✓ + "In Apple Health"
    ///  - **Not in Health, idle**: tappable Button "Add to Apple Health"
    ///
    /// Hidden entirely on devices without HealthKit.  Stale-on-cross-
    /// device-restore is a known limitation (see `Ride.healthKitWorkoutUUID`
    /// doc): the badge may briefly say ✓ for a restored ride that isn't
    /// actually in this device's HealthKit, until the user taps and the
    /// exporter's idempotency check writes fresh.
    @ViewBuilder
    private func appleHealthRow(for ride: Ride) -> some View {
        if healthKitAuth.isAvailable {
            VStack(alignment: .leading, spacing: 6) {
                Group {
                    if isExportingToHealth {
                        HStack(spacing: 10) {
                            Image(systemName: "heart.text.square.fill")
                                .font(.callout)
                                .foregroundStyle(.pink)
                            Text("Adding to Apple Health…")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    } else if ride.healthKitWorkoutUUID != nil {
                        HStack(spacing: 10) {
                            Image(systemName: "heart.text.square.fill")
                                .font(.callout)
                                .foregroundStyle(.pink)
                            Text("In Apple Health")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(.green)
                        }
                    } else {
                        Button {
                            addRideToHealth(ride)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "heart.text.square.fill")
                                    .font(.callout)
                                    .foregroundStyle(.pink)
                                Text("Add to Apple Health")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "plus.circle.fill")
                                    .font(.callout)
                                    .foregroundStyle(.blue)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                if let message = healthExportError {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
            }
        }
    }

    /// Drive a manual Apple Health export for the given ride.  Handles
    /// the auth-then-export sequence as one logical operation: spinner
    /// goes up immediately on tap, comes down once the whole thing has
    /// either succeeded or failed.  On success patches the loaded ride
    /// with the resulting HKWorkout UUID and re-saves — the row then
    /// re-renders into the ✓ state from the updated struct.
    private func addRideToHealth(_ ride: Ride) {
        healthExportError = nil
        isExportingToHealth = true
        Task {
            defer { isExportingToHealth = false }

            // Auth-on-demand.  If the user enabled auto-export earlier
            // this branch is skipped; if they're using the manual button
            // as a first touch, prompt now.
            if !healthKitAuth.canWrite {
                let granted = await healthKitAuth.requestAuthorization()
                guard granted else {
                    // .denied is a hard error (e.g. missing entitlement);
                    // anything else is "user dismissed without granting,"
                    // which is a soft no — phrase the message accordingly.
                    if case .denied = healthKitAuth.state {
                        healthExportError = "Couldn't enable Apple Health access."
                    } else {
                        healthExportError = "Apple Health access not granted."
                    }
                    return
                }
            }

            do {
                let result = try await healthKitExporter.export(ride)
                switch result {
                case .written(let uuid), .alreadyPresent(let uuid):
                    // Quiet save: the stamp is device-local, and
                    // running through onRideSaved would re-enqueue a
                    // multi-MB upload to bumpyride.me for a field the
                    // server doesn't interpret.  See RideStore's
                    // updateHealthKitWorkoutUUID doc for details.
                    await store.updateHealthKitWorkoutUUID(uuid, forRideId: ride.id)
                    // Also patch appState so the viewer renders the
                    // updated struct (its `ride` parameter is a value
                    // type; we need to push the new copy through).
                    var updated = ride
                    updated.healthKitWorkoutUUID = uuid
                    appState.loadedRide = updated
                case .unavailable:
                    healthExportError = "Apple Health isn't available on this device."
                }
            } catch {
                // Underlying cause already logged by HealthKitExporter.
                // User-visible message stays generic; tapping again
                // will retry.
                healthExportError = "Couldn't add to Apple Health. Try again."
            }
        }
    }

    /// Dispatch the chart-area content for the current view mode.
    /// Extracted so `viewerContent` stays readable and the per-mode
    /// branches don't repeat the `.frame` / `.padding` chrome.
    @ViewBuilder
    private func chartArea(for ride: Ride, mode: MapViewMode, brakeEvents: [BrakeEvent], closeCalls: [CloseCall]) -> some View {
        switch mode {
        case .bumps:
            SessionBumpinessChart(
                points: ride.points,
                scrubIndex: clampedScrub(for: ride),
                windowStart: windowStart,
                windowEnd: windowEnd,
                settings: settings
            )
        case .brakes:
            brakeEventList(for: ride, events: brakeEvents)
        case .closeCalls:
            closeCallEventList(for: ride, calls: closeCalls)
        }
    }

    /// Bumpiness / Brakes picker, shown above the chart area.  Same style as
    /// the Bump Map tab's view-mode chip for visual consistency.
    private var playbackModeChip: some View {
        Picker("View", selection: $settings.mapViewMode) {
            ForEach(MapViewMode.allCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    /// Scrollable list of brake events in this ride.  Each row jumps the
    /// scrubber to the matching point when tapped, which in turn moves the
    /// route map's highlight pin to that location.  Empty-state messages
    /// handle the two zero-events cases distinctly:
    /// - `brakeEvents == nil`: detection hasn't run yet.  Most likely the
    ///   user opened a legacy ride before the reprocessor finished.  Tell
    ///   them it's pending.
    /// - `brakeEvents == []`: detection ran and found nothing.  Celebrate it.
    @ViewBuilder
    private func brakeEventList(for ride: Ride, events: [BrakeEvent]) -> some View {
        if ride.brakeEvents == nil {
            emptyBrakesPanel(
                icon: "hourglass",
                title: "Detecting…",
                subtitle: "Brake detection runs in the background on rides recorded before this feature existed. Check back in a moment."
            )
        } else if events.isEmpty {
            emptyBrakesPanel(
                icon: "hand.thumbsup",
                title: "No hard brakes",
                subtitle: "Nice and smooth — no decelerations above the threshold on this ride."
            )
        } else {
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(events.enumerated()), id: \.element.id) { idx, event in
                        brakeEventRow(index: idx + 1, event: event, ride: ride)
                    }
                }
                .padding(.vertical, 8)
            }
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func emptyBrakesPanel(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.callout.weight(.semibold))
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    /// One row in the brake event list.  Tapping snaps the scrubber to the
    /// nearest ride point in time to the event's timestamp.
    private func brakeEventRow(index: Int, event: BrakeEvent, ride: Ride) -> some View {
        Button {
            scrubIndex = nearestPointIndex(to: event.timestamp, in: ride.points)
        } label: {
            HStack(spacing: 12) {
                Text("\(index)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 24, alignment: .trailing)

                VStack(alignment: .leading, spacing: 2) {
                    Text(elapsedLabel(for: event, in: ride))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.primary)
                    HStack(spacing: 4) {
                        Text(durationLabel(for: event))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let category = event.category {
                            brakeCategoryBadge(for: category)
                        }
                    }
                }

                Spacer()

                Text(decelLabel(for: event))
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(decelColor(for: event))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .contextMenu {
            // v1.7 J4: edit category on long-press.  Mirror of the
            // live J2 modal but available retroactively for any
            // saved brake, including legacy events whose category
            // is nil.
            Menu {
                ForEach(BrakeEventCategory.allCases, id: \.self) { cat in
                    Button {
                        updateBrakeCategory(event, to: cat)
                    } label: {
                        if event.category == cat {
                            Label(cat.displayLabel, systemImage: "checkmark")
                        } else {
                            Text(cat.displayLabel)
                        }
                    }
                }
                if event.category != nil {
                    Divider()
                    Button("Clear category") {
                        updateBrakeCategory(event, to: nil)
                    }
                }
            } label: {
                Label("Category", systemImage: "tag")
            }
        }
    }

    /// Small badge view for the brake event's category in the row.
    /// Tinted by category for at-a-glance scanning.
    private func brakeCategoryBadge(for category: BrakeEventCategory) -> some View {
        Text("· \(category.displayLabel)")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(brakeCategoryColor(for: category))
    }

    private func brakeCategoryColor(for category: BrakeEventCategory) -> Color {
        switch category {
        case .safety: return .red
        case .other: return .blue
        case .error: return .gray
        case .unknown: return .secondary
        }
    }

    /// v1.7 J4: persist a brake event's category change.  Mutates the
    /// loaded ride's brakeEvents array and writes back through
    /// store.save so the change syncs to bumpyride.me on the next
    /// drain.  Updates appState.loadedRide so the row re-renders with
    /// the new badge immediately.
    private func updateBrakeCategory(_ event: BrakeEvent, to category: BrakeEventCategory?) {
        guard var ride = appState.loadedRide,
              var events = ride.brakeEvents,
              let idx = events.firstIndex(where: { $0.id == event.id }) else { return }
        events[idx].category = category
        ride.brakeEvents = events
        store.save(ride)
        appState.loadedRide = ride
    }

    /// "mm:ss into the ride" timestamp display for an event.
    private func elapsedLabel(for event: BrakeEvent, in ride: Ride) -> String {
        let elapsed = max(0, event.timestamp.timeIntervalSince(ride.startedAt))
        return Formatters.duration(elapsed)
    }

    /// "sustained 1.2 s" subtext.
    private func durationLabel(for event: BrakeEvent) -> String {
        String(format: "sustained %.1f s", event.durationSeconds)
    }

    /// Peak deceleration formatted as g-units.  Converting m/s² → g
    /// (÷ 9.80665) keeps the readout consistent with the bumpiness display,
    /// which is already in g across the app.
    private func decelLabel(for event: BrakeEvent) -> String {
        let g = event.peakDecelerationMPS2 / 9.80665
        return String(format: "%.2f g", g)
    }

    /// Color the peak-decel readout on a count-style scale.  Mirrors the
    /// brake-map tile colors: yellow → orange → red → purple as severity
    /// rises.  Thresholds in m/s² are picked to be slightly looser than
    /// the detector's 2.5 m/s² floor so a borderline event renders
    /// distinguishably from a moderate one.
    private func decelColor(for event: BrakeEvent) -> Color {
        let d = event.peakDecelerationMPS2
        if d < 3.0 { return Color(red: 0.85, green: 0.70, blue: 0.10) }      // yellow
        if d < 4.0 { return Color(red: 0.95, green: 0.45, blue: 0.10) }      // orange
        if d < 5.0 { return Color(red: 0.85, green: 0.15, blue: 0.15) }      // red
        return Color(red: 0.55, green: 0.20, blue: 0.80)                      // purple
    }

    /// Scrollable list of user-reported close calls in this ride.  Same
    /// interaction as the brake-event list — tapping a row jumps the
    /// scrubber to the nearest ride point in time.  Empty-state messages
    /// distinguish the two zero-call cases:
    /// - `closeCallEvents == nil`: ride predates the feature.  Nothing to
    ///   log because the button didn't exist when it was recorded.
    /// - `closeCallEvents == []`: feature was available, no calls logged.
    @ViewBuilder
    private func closeCallEventList(for ride: Ride, calls: [CloseCall]) -> some View {
        if ride.closeCallEvents == nil {
            emptyBrakesPanel(
                icon: "calendar.badge.exclamationmark",
                title: "Predates this feature",
                subtitle: "Close-call reporting was added after this ride was recorded — the button didn't exist yet."
            )
        } else if calls.isEmpty {
            emptyBrakesPanel(
                icon: "hand.thumbsup",
                title: "No close calls",
                subtitle: "You didn't log any close calls on this ride."
            )
        } else {
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(calls.enumerated()), id: \.element.id) { idx, call in
                        closeCallEventRow(index: idx + 1, call: call, ride: ride)
                    }
                }
                .padding(.vertical, 8)
            }
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    /// One row in the close-call list.  Simpler than the brake row (no
    /// peak / duration since close calls only carry time + location), but
    /// same tap-to-scrub interaction.  Long-press surfaces a Delete option
    /// in a context menu — the way to remove an accidental tap that
    /// slipped through the 5 s live undo window.
    ///
    /// Brake-event rows are intentionally NOT given a Delete option:
    /// brakes are auto-detected, so any deletion would be re-applied next
    /// time the detector runs.  Only user-initiated events make sense to
    /// edit; the rest are derived from the underlying points.
    private func closeCallEventRow(index: Int, call: CloseCall, ride: Ride) -> some View {
        Button {
            scrubIndex = nearestPointIndex(to: call.timestamp, in: ride.points)
        } label: {
            HStack(spacing: 12) {
                Text("\(index)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 24, alignment: .trailing)

                VStack(alignment: .leading, spacing: 2) {
                    Text(elapsedLabel(for: call, in: ride))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.primary)
                    HStack(spacing: 4) {
                        Text("close call")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let category = call.category {
                            closeCallCategoryBadge(for: category)
                        }
                    }
                }

                Spacer()

                // Violet diamond matching the close-call map's color so
                // the visual identity stays consistent across surfaces.
                Image(systemName: "diamond.fill")
                    .font(.callout)
                    .foregroundStyle(Color(red: 0.55, green: 0.25, blue: 0.85))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .contextMenu {
            // v1.7 J4: edit category on long-press.  Same shape as
            // brake row's contextMenu.
            Menu {
                ForEach(CloseCallCategory.allCases, id: \.self) { cat in
                    Button {
                        updateCloseCallCategory(call, to: cat)
                    } label: {
                        if call.category == cat {
                            Label(cat.displayLabel, systemImage: "checkmark")
                        } else {
                            Text(cat.displayLabel)
                        }
                    }
                }
                if call.category != nil {
                    Divider()
                    Button("Clear category") {
                        updateCloseCallCategory(call, to: nil)
                    }
                }
            } label: {
                Label("Category", systemImage: "tag")
            }
            Button(role: .destructive) {
                deleteCloseCall(call)
            } label: {
                Label("Delete close call", systemImage: "trash")
            }
        }
    }

    /// Remove a single close call from the currently-loaded ride and
    /// persist.  Re-saves through `store.save(_:)` so the standard fan-out
    /// happens — the sync queue picks up the updated payload, and the
    /// in-memory store + iCloud both reflect the deletion.  If the
    /// closeCallEvents array becomes empty, we leave it as `[]` rather
    /// than nilling it — the user did intentionally have close-call
    /// reporting active on this ride, and `[]` is the truthful state.
    private func deleteCloseCall(_ call: CloseCall) {
        guard var ride = appState.loadedRide else { return }
        guard var events = ride.closeCallEvents else { return }
        events.removeAll { $0.id == call.id }
        ride.closeCallEvents = events
        store.save(ride)
        appState.loadedRide = ride
    }

    /// Small badge view for the close call's category in the row.
    private func closeCallCategoryBadge(for category: CloseCallCategory) -> some View {
        Text("· \(category.displayLabel)")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(closeCallCategoryColor(for: category))
    }

    private func closeCallCategoryColor(for category: CloseCallCategory) -> Color {
        switch category {
        case .vehicle: return .red
        case .bike: return .blue
        case .pedestrian: return .green
        }
    }

    /// v1.7 J4: persist a close call's category change.  Mirrors
    /// updateBrakeCategory's shape.  store.save fans out to the
    /// sync queue so the new category reaches bumpyride.me.
    private func updateCloseCallCategory(_ call: CloseCall, to category: CloseCallCategory?) {
        guard var ride = appState.loadedRide,
              var events = ride.closeCallEvents,
              let idx = events.firstIndex(where: { $0.id == call.id }) else { return }
        events[idx].category = category
        ride.closeCallEvents = events
        store.save(ride)
        appState.loadedRide = ride
    }

    /// "mm:ss into the ride" timestamp for a close-call row.
    private func elapsedLabel(for call: CloseCall, in ride: Ride) -> String {
        let elapsed = max(0, call.timestamp.timeIntervalSince(ride.startedAt))
        return Formatters.duration(elapsed)
    }

    /// Find the index of the ride point whose timestamp is closest to
    /// `target`.  Linear scan — fine for typical ride sizes.  Returns 0 for
    /// an empty array (defensive; callers should already guard).
    private func nearestPointIndex(to target: Date, in points: [RidePoint]) -> Int {
        guard !points.isEmpty else { return 0 }
        var bestIdx = 0
        var bestDelta = abs(points[0].timestamp.timeIntervalSince(target))
        for i in 1..<points.count {
            let delta = abs(points[i].timestamp.timeIntervalSince(target))
            if delta < bestDelta {
                bestDelta = delta
                bestIdx = i
            }
        }
        return bestIdx
    }

    private func scrubberSection(for ride: Ride) -> some View {
        let maxIdx = max(0, ride.points.count - 1)
        // Guard against degenerate slider ranges.  A ride with 0 or 1
        // points (which the watch-initiated auto-save flow can
        // produce if Stop lands before more than one GPS fix arrives,
        // and which the legacy save sheet flow could also produce
        // via an immediate stop) would otherwise crash SwiftUI's
        // Slider — `0...0` with step 1 evaluates to a stride of 0,
        // which trips "max stride must be positive" inside
        // SwiftUI/Slider.swift.  Skip the scrub slider entirely in
        // that case; the rest of the playback view still renders
        // correctly with whatever single point exists.
        let hasScrubRange = ride.points.count >= 2
        return VStack(spacing: 8) {
            HStack {
                Text(scrubTimeLabel(for: ride))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if ride.points.indices.contains(clampedScrub(for: ride)) {
                    let p = ride.points[clampedScrub(for: ride)]
                    Text(String(format: "%.2f g", p.bumpiness))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(settings.color(for: p.bumpiness))
                }
            }
            if hasScrubRange {
                Slider(
                    value: Binding(
                        get: { Double(clampedScrub(for: ride)) },
                        set: { scrubIndex = Int($0.rounded()) }
                    ),
                    in: 0...Double(maxIdx),
                    step: 1
                )
                // v2.0 S2: two-handle view window.  Each edge is set
                // independently, so you can frame any span — the last
                // mile, a middle stretch — not just "how wide, centered
                // near the scrubber."
                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.left.and.right.square")
                            .foregroundStyle(.secondary)
                        Text(windowSpanLabel(for: ride))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if isWindowed {
                            Button("Reset") {
                                windowStart = 0
                                windowEnd = 1
                            }
                            .font(.caption2)
                        }
                    }
                    // Mutually clamped so the handles can't cross and
                    // the span stays at least minVisiblePoints wide.
                    Slider(
                        value: Binding(
                            get: { windowStart },
                            set: { windowStart = min($0, windowEnd - minWindowFraction(for: ride)) }
                        ),
                        in: 0...1
                    )
                    .accessibilityLabel("View window start")
                    Slider(
                        value: Binding(
                            get: { windowEnd },
                            set: { windowEnd = max($0, windowStart + minWindowFraction(for: ride)) }
                        ),
                        in: 0...1
                    )
                    .accessibilityLabel("View window end")
                    // Pan the framed span without re-dragging both
                    // handles — width preserved, scrubber pulled along
                    // so the map keeps showing what's charted.
                    if isWindowed {
                        HStack(spacing: 8) {
                            windowButton("backward.end.fill", "Jump to ride start") { panWindow(toStart: true) }
                            windowButton("chevron.left", "Pan back") { panWindow(by: -1, ride: ride) }
                            Spacer()
                            windowButton("chevron.right", "Pan forward") { panWindow(by: 1, ride: ride) }
                            windowButton("forward.end.fill", "Jump to ride end") { panWindow(toStart: false) }
                        }
                    }
                }
            } else {
                // Single-point ride — show a minimal informative
                // placeholder instead of broken scrub controls.
                Text("Single-point ride — nothing to scrub.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 4)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// True when the chart is showing less than the whole ride.
    private var isWindowed: Bool {
        windowStart > 0.001 || windowEnd < 0.999
    }

    /// Compact button for the window pan row.
    private func windowButton(_ systemImage: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .frame(width: 32, height: 28)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(label)
    }

    /// Smallest fraction of the ride the window may cover — mirrors
    /// `SessionBumpinessChart.minVisiblePoints` so the slider clamping
    /// and the chart's backstop agree.
    private func minWindowFraction(for ride: Ride) -> Double {
        let n = max(1, ride.points.count)
        return min(1.0, Double(SessionBumpinessChart.minVisiblePoints) / Double(n))
    }

    /// Shift the framed span by whole windows, preserving its width.
    private func panWindow(by direction: Int, ride: Ride) {
        let width = windowEnd - windowStart
        var start = windowStart + Double(direction) * width
        start = min(max(0, start), 1 - width)
        windowStart = start
        windowEnd = start + width
        pullScrubIntoWindow(ride: ride)
    }

    /// Jump the span to either end of the ride, preserving its width.
    private func panWindow(toStart: Bool) {
        let width = windowEnd - windowStart
        windowStart = toStart ? 0 : 1 - width
        windowEnd = windowStart + width
        if let ride = appState.loadedRide { pullScrubIntoWindow(ride: ride) }
    }

    /// Keep the scrubber inside the framed span after a pan, so the
    /// map and the "current point" readout stay consistent with what
    /// the chart is showing.
    private func pullScrubIntoWindow(ride: Ride) {
        let n = ride.points.count
        guard n > 1 else { return }
        let last = Double(n - 1)
        let lower = Int((last * windowStart).rounded())
        let upper = Int((last * windowEnd).rounded())
        scrubIndex = min(max(scrubIndex, lower), upper)
    }

    /// "2:10–5:44" — the span the chart currently covers, so the rider
    /// knows where in the ride they're looking.
    private func windowSpanLabel(for ride: Ride) -> String {
        let pts = ride.points
        let n = pts.count
        guard n > 1 else { return "—" }
        let last = Double(n - 1)
        let lower = min(max(0, Int((last * windowStart).rounded())), n - 1)
        let upper = min(max(lower, Int((last * windowEnd).rounded())), n - 1)
        let from = pts[lower].timestamp.timeIntervalSince(ride.startedAt)
        let to = pts[upper].timestamp.timeIntervalSince(ride.startedAt)
        return "\(Formatters.duration(max(0, from)))–\(Formatters.duration(max(0, to)))"
    }

    private func scrubTimeLabel(for ride: Ride) -> String {
        let idx = clampedScrub(for: ride)
        guard ride.points.indices.contains(idx) else { return "—" }
        let elapsed = ride.points[idx].timestamp.timeIntervalSince(ride.startedAt)
        return "\(Formatters.duration(max(0, elapsed))) / \(Formatters.duration(ride.duration))"
    }

    private func clampedScrub(for ride: Ride) -> Int {
        let maxIdx = max(0, ride.points.count - 1)
        return min(max(0, scrubIndex), maxIdx)
    }

    // MARK: Stats

    /// Three-column ride summary at the bottom of the playback view.
    /// Three layouts, one per mode:
    ///
    /// - **Bumps**: Points / Distance / Max bumpiness.  Original.
    /// - **Brakes**: Events / Distance / Max decel — per-brake stats.
    /// - **Close Calls**: Calls / Distance / — — center column stays
    ///   useful (route length) but there's no third aggregate worth
    ///   showing (close calls have no magnitude), so we omit it
    ///   gracefully with an em-dash rather than inventing a metric.
    /// Stats bar at the bottom of the recording / playback views.
    ///
    /// `elapsedTime`, when non-nil, switches to the live-mode layout:
    ///   Time / Distance / Avg / Max
    /// where Avg is `distance / elapsedTime` converted to mph.  Playback
    /// callers omit `elapsedTime` and get the original three-column
    /// layout with mode-specific stats in the first and last slots.
    private func statsBar(
        pointsCount: Int,
        distance: Double,
        maxBump: Double,
        brakeEvents: [BrakeEvent],
        closeCalls: [CloseCall],
        mode: MapViewMode,
        elapsedTime: TimeInterval? = nil
    ) -> some View {
        HStack(spacing: 16) {
            if let elapsedTime {
                stat(label: "Time", value: Formatters.duration(elapsedTime))
            } else {
                switch mode {
                case .bumps:
                    stat(label: "Points", value: "\(pointsCount)")
                case .brakes:
                    stat(label: "Events", value: "\(brakeEvents.count)")
                case .closeCalls:
                    stat(label: "Calls", value: "\(closeCalls.count)")
                }
            }
            Divider().frame(height: 24)
            stat(label: "Distance", value: Formatters.distance(distance))
            // Average speed slot — live mode only.  Trip-average (total
            // distance / total elapsed including stops), not moving-
            // average; mirrors what most cycling apps default to.
            // Guards against zero elapsed (first frame after start) so
            // we don't flash NaN/Inf for a tick.
            if let elapsedTime, elapsedTime > 0 {
                Divider().frame(height: 24)
                let avgMps = distance / elapsedTime
                stat(label: "Avg", value: Formatters.speed(avgMps))
            }
            Divider().frame(height: 24)
            switch mode {
            case .bumps:
                stat(label: "Max", value: String(format: "%.2fg", maxBump))
            case .brakes:
                let maxDecelG = (brakeEvents.map(\.peakDecelerationMPS2).max() ?? 0) / 9.80665
                stat(label: "Max", value: brakeEvents.isEmpty ? "—" : String(format: "%.2fg", maxDecelG))
            case .closeCalls:
                // No intensity associated with a close call.  Show an
                // em-dash placeholder rather than forcing a meaningless
                // metric into the slot.
                stat(label: "—", value: "—")
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func stat(label: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit().weight(.medium))
        }
        .frame(maxWidth: .infinity)
    }

    // (Removed in K24: the live map fed off a 1000-point trailing window
    // to bound the old SwiftUI Map's per-segment view count.  The
    // MKMapView live map coalesces into a bounded set of banded overlays
    // regardless of length, so it now takes the full `recorder.points` —
    // see the LiveRouteMapView call site.)

    // MARK: Save sheet

    /// Caption shown under the Sensing toggle reflecting what `MountStyleDetector`
    /// concluded.  The toggle's initial state was primed from this verdict, so the
    /// caption explains *why* the toggle is in its current position.
    private var detectionCaption: String? {
        guard let detection = pendingMountDetection else { return nil }
        switch detection.verdict {
        case .likelyPocket:
            return "Auto-detected as pocket mode based on this ride's vibration signature."
        case .likelyMounted:
            return "Auto-detected as mounted based on this ride's vibration signature."
        case .ambiguous:
            return "Vibration signature was inconclusive — defaulting to mounted. Flip if needed."
        }
    }

    private var saveSheet: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Ride title", text: $editableTitle)
                        .textInputAutocapitalization(.sentences)
                }

                Section {
                    Toggle(isOn: $pendingPocketMode) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Recorded in pocket mode")
                            if let caption = detectionCaption {
                                Text(caption)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("Was the phone on your body during this ride?")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Sensing")
                } footer: {
                    Text("BumpyRide reads the 1–3 Hz cadence band against the 3+ Hz bump band and tags the ride accordingly. If pocket: the saved bumpiness gets recomputed through a 3 Hz high-pass before storage. You can edit the tag from the saved ride's menu later.")
                }

                // v2.4 T1
                Section {
                    Picker("Route", selection: $saveRouteChoice) {
                        Text("None").tag(SaveRouteChoice.none)
                        ForEach(routes.routes) { route in
                            Text(route.name).tag(SaveRouteChoice.existing(route.id))
                        }
                        Text("New route…").tag(SaveRouteChoice.new)
                    }
                } header: {
                    Text("Route")
                } footer: {
                    if let suggested = routes.route(suggestedRouteID) {
                        Text(saveRouteChoice == .existing(suggested.id)
                             ? "This ride follows “\(suggested.name)”, so it's been picked for you. Change it if that's wrong."
                             : "This ride follows “\(suggested.name)”.")
                    } else if saveRouteChoice == .new {
                        Text("You'll name the route after saving.")
                    } else if routes.routes.isEmpty {
                        Text("Choose New route to start comparing rides on the same path.")
                    }
                }

                if let ride = pendingRide {
                    Section("Summary") {
                        LabeledContent("Distance", value: Formatters.distance(ride.distanceMeters))
                        LabeledContent("Duration", value: Formatters.duration(ride.duration))
                        LabeledContent("Samples", value: "\(ride.points.count)")
                        LabeledContent("Max bumpiness", value: String(format: "%.2f g", ride.maxBumpiness))
                    }
                }
            }
            .navigationTitle("Save Ride")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard", role: .destructive) {
                        showingSaveSheet = false
                        recorder.reset()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if var ride = pendingRide {
                            ride.title = editableTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? Ride.defaultTitle(for: ride.startedAt)
                                : editableTitle
                            ride.pocketMode = pendingPocketMode
                            // v2 rides are recorded raw — if this is pocket-tagged,
                            // re-run each point's accelWindow through the HPF and
                            // recompute bumpiness so the saved values match the
                            // "pocket-mode RMS" semantic (no cadence noise).
                            if pendingPocketMode {
                                ride = ride.reprocessedWithPocketHPF()
                            }
                            // Brake detection runs after pocket-mode reprocessing
                            // because the algorithm itself doesn't depend on
                            // bumpiness — order doesn't actually matter, but
                            // semantically "all post-hoc analysis happens here,
                            // in one place" reads cleaner.  Always called: an
                            // empty result becomes brakeEvents = [], which is
                            // the "detected, no events" signal the reprocessor
                            // distinguishes from nil.
                            ride = ride.withDetectedBrakeEvents()
                            // v1.7 J2: apply any user-supplied brake
                            // categorizations gathered during live
                            // recording.  Each saved brake event gets
                            // its `category` stamped from the closest-
                            // timestamp match within 5 s.
                            ride = ride.applyingBrakeCategorizations(
                                recorder.brakeCategorizations
                            )
                            store.save(ride)
                            appState.loadedRide = ride
                            // v2.4 T1
                            switch saveRouteChoice {
                            case .existing(let id): routes.add(ride.id, to: id)
                            case .new: routeAfterSave = ride
                            case .none: break
                            }
                        }
                        showingSaveSheet = false
                        recorder.reset()
                    }
                }
            }
        }
    }

    // MARK: Share ride photo

    /// v2.0 M5: render the ride summary photo and hand it to the
    /// system share sheet.  Replaces the v1.x save-only flow —
    /// Save Image is one of the sheet's built-in activities, so
    /// saving is still one tap away, alongside Messages / Mail /
    /// AirDrop / social apps.  The success alert is gone (the sheet
    /// is its own confirmation); the failure alert stays for render
    /// errors.
    private func shareCurrentRide() {
        guard let ride = appState.loadedRide else { return }
        isExporting = true
        Task {
            do {
                let image = try await RideImageExporter.export(ride: ride, settings: settings)
                sharePayload = RidePhotoSharePayload(image: image)
            } catch {
                exportAlertTitle = "Share Failed"
                exportAlertMessage = "Couldn't build the ride image: \(error.localizedDescription)"
                showExportAlert = true
            }
            isExporting = false
        }
    }
}

private struct RideViewNavModifier<Toolbar: ToolbarContent>: ViewModifier {
    let title: String
    @ToolbarContentBuilder let toolbar: () -> Toolbar

    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar() }
    }
}

private struct RideViewLifecycleModifier: ViewModifier {
    let recorder: RideRecorder
    let loadedId: UUID?
    let onAppearAction: () -> Void
    let onStateChange: (RideRecorder.State) -> Void
    let onLoadedChange: () -> Void
    let onDisappearAction: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear(perform: onAppearAction)
            .onChange(of: recorder.state) { _, newState in onStateChange(newState) }
            .onChange(of: loadedId) { _, _ in onLoadedChange() }
            .onDisappear(perform: onDisappearAction)
    }
}

private struct RideViewAlertsModifier: ViewModifier {
    @Binding var showingRename: Bool
    @Binding var renameText: String
    let onRenameSave: () -> Void

    @Binding var showingDelete: Bool
    let onDelete: () -> Void

    @Binding var showingStartOver: Bool
    let onStartOver: () -> Void

    @Binding var showingExport: Bool
    let exportTitle: String
    let exportMessage: String

    func body(content: Content) -> some View {
        content
            .alert("Rename Ride", isPresented: $showingRename) {
                TextField("Title", text: $renameText)
                Button("Cancel", role: .cancel) {}
                Button("Save", action: onRenameSave)
            }
            .alert("Delete Ride?", isPresented: $showingDelete) {
                Button("Delete", role: .destructive, action: onDelete)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This ride will be permanently deleted.")
            }
            .alert("Start a new ride?", isPresented: $showingStartOver) {
                Button("Start New", role: .destructive, action: onStartOver)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The currently loaded ride will be cleared from view (it remains saved).")
            }
            .alert(exportTitle, isPresented: $showingExport) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(exportMessage)
            }
    }
}
