import SwiftUI

/// Root view: a `TabView` hosting Ride, Saved, Bump Map, and Settings tabs.  Owns the
/// long-lived state objects (recorder, store, settings, app state, bump map, sync
/// queue, sync coordinator, web account) and passes references down — this is the
/// single source of truth for the running app.
///
/// The sync stack is built eagerly in `init` so child views can take a non-optional
/// `SyncCoordinator` via `@Bindable`.  Callbacks (`RideStore.onRideSaved`, etc.) are
/// wired in `.task` since those want to run once per appearance, not once per view
/// rebuild.
struct ContentView: View {
    @State private var recorder: RideRecorder
    @State private var settings: AppSettings
    @State private var appState: AppState
    @State private var bumpMap = BumpMapStore()
    @State private var brakeMap = BrakeMapStore()
    @State private var closeCallMap = CloseCallMapStore()

    @State private var store: RideStore
    @State private var webAccount: WebAccount
    @State private var syncQueue: SyncQueue
    @State private var syncCoordinator: SyncCoordinator
    @State private var calibration: CalibrationStore
    @State private var reachability = NetworkReachability()
    /// Resolves iCloud vs. local storage for rides.  Created before RideStore
    /// because RideStore needs its `ridesDirectoryURL`.  Also owns the
    /// one-shot migration from legacy local Documents into iCloud.
    @State private var cloudStorage: CloudStorage
    /// Lazy cache of per-ride score data fetched from
    /// `/api/rides/{id}/score`.  Lives at the ContentView level so it
    /// survives RideView teardown (e.g., switching tabs and coming
    /// back) — cached scores persist across the playback session.
    @State private var rideScoreCache: RideScoreCache
    @State private var energyMetrics: EnergyMetricsCollector
    @State private var syncLedger: SyncLedger
    /// v2.1 U8: owned here so it is constructed once, rather than on every
    /// rebuild of the Bump Map tab.  See `BumpMapTabView.locationHint`.
    @State private var bumpMapLocationHint = BumpMapLocationHint()

    /// v1.7 H3 level-up monitor.  Polls `/api/me/score` after each
    /// user-initiated ride upload and surfaces a celebration sheet
    /// when the user crosses a level threshold.  Stores the
    /// last-seen level index in UserDefaults so first-run doesn't
    /// fire a false-positive celebration for the level the user
    /// was already at on upgrade.
    @State private var levelMonitor: LevelProgressionMonitor

    /// v1.7 WeatherKit cache.  Owned at the ContentView level so
    /// the same fetched observation is reused across recording
    /// resumes, tab switches, etc.  RideView's live-recording
    /// polling calls `refresh(near:)` at 1 Hz; the coordinator's
    /// freshness gate makes most calls no-ops.
    @State private var weatherCoordinator: WeatherCoordinator
    /// v2.4 R1: city reporting — setups, contact details, and every report
    /// from offer to case number.
    @State private var cityReports: CityReportStore
    /// v2.4 T1: the rider's routes and which rides are on them.
    @State private var routes: RouteStore
    /// v2.4 T2: keeps routes on bumpyride.me in step, when connected.
    @State private var routeSync: RouteSync

    /// Owns the app's single `HKHealthStore` and tracks user
    /// authorization for the Apple Health integration.  Read by the
    /// Settings toggle and the per-ride "Add to Apple Health" button
    /// (Phase E) to gate UI on availability + auth state.
    @State private var healthKitAuth: HealthKitAuthManager

    /// MET-based active-energy estimator for the Apple Health write
    /// path.  Caches the user's most-recent bodyMass sample once per
    /// process so we don't re-query HealthKit on every export.
    @State private var healthKitEnergyEstimator: HealthKitEnergyEstimator

    /// Writes individual rides to Apple Health.  Idempotent — re-export
    /// of an already-written ride returns `.alreadyPresent` with the
    /// existing HKWorkout UUID.
    @State private var healthKitExporter: HealthKitExporter

    /// iOS side of the watchOS companion's WatchConnectivity session.
    /// Phase A wires the WCSession lifecycle and surfaces reachability;
    /// Phase C drives the 1 Hz snapshot push from the injected
    /// `RideRecorder`.  Phase D will wire incoming commands back into
    /// the recorder via `handle(command:)`.
    @State private var watchCoordinator: WatchCoordinator

    /// v1.7 watch HealthKit handoff coordinator.  Calls
    /// `HKHealthStore.startWatchApp(toHandle:)` on iPhone-app
    /// foreground when the user has opted in via Settings.  Gates
    /// itself on paired watch + HK availability — see its
    /// `considerLaunchingWatchApp()`.
    @State private var watchLaunchCoordinator: WatchLaunchCoordinator

    /// v2.0 N4: post-sync achievement toast.  Non-nil while showing;
    /// the generation counter invalidates a replaced toast's dismiss
    /// task (banner pattern).
    @State private var achievementToast: AchievementToastPayload?
    @State private var achievementToastGeneration: Int = 0

    /// Drives the scenePhase → foreground watch-app launch trigger.
    /// `.onChange(of: scenePhase)` only fires on changes, so we
    /// also call `considerLaunchingWatchApp()` from the existing
    /// `.task` block to handle cold-start (when scenePhase is
    /// already `.active` at first render).
    @Environment(\.scenePhase) private var scenePhase

    /// Last calibration value we successfully PUT to the server.  Used to short-circuit
    /// no-op pushes on triggers like reachability returning while nothing has changed.
    @State private var lastPushedCalibration: WebSyncClient.ServerCalibration?

    /// One-shot flag flipped to `true` after the user dismisses the first-launch
    /// `IntroView`.  Persisted in `UserDefaults` so the sheet appears at most once
    /// per install.  Stored as `@AppStorage` (not `AppSettings`) because it's a
    /// pure UI lifecycle flag, not a user-tunable preference — there's no
    /// "Show intro again" surface anywhere.
    @AppStorage("hasSeenIntro") private var hasSeenIntro: Bool = false
    @State private var showingIntro = false

    /// Last `BrakeEventDetector.revision` we applied across the whole
    /// store.  Stored in `@AppStorage` so it survives launches.  When it's
    /// behind the current revision, the `.task` block force-re-detects
    /// every ride (not just nil-brakeEvents ones) so tuning changes show
    /// up on existing data without requiring the user to re-record.
    @AppStorage("lastAppliedBrakeDetectorRev") private var lastAppliedBrakeDetectorRev: Int = 0

    init() {
        // Cloud storage must be created BEFORE RideStore so RideStore can be
        // initialized with the resolved directory URL.  Migration of existing
        // local rides into iCloud happens after view appearance (in .task),
        // not here, so init stays synchronous and we can still load the rides
        // that are already in the chosen directory immediately.
        let cloud = CloudStorage()
        // Point the debug-log sidecar at the same folder rides live in
        // so a per-ride <rideId>-debug.log lands next to <rideId>.json.
        // Fire-and-forget — sink is an actor, configure hops to its
        // executor.  Safe pre-toggle: configure also runs the 14-day
        // log GC even when the toggle is off, which keeps stale files
        // from accumulating if the user later turns it on.
        Task { await DebugLogSink.shared.configure(directory: cloud.ridesDirectoryURL) }
        // v2.1 T6: daily MetricKit energy payloads land next to the ride
        // files (when the debug-log toggle is on).  Held for the app's
        // lifetime; MXMetricManager keeps a strong reference too.
        _energyMetrics = State(initialValue: EnergyMetricsCollector(directory: cloud.ridesDirectoryURL))
        let store = RideStore(directoryURL: cloud.ridesDirectoryURL)
        // v2.4 T1: routes sit beside the rides (so iCloud carries them to
        // the rider's other devices) in their own folder, never inside a
        // ride file. The path signatures are a cache and stay on this phone.
        let routes = RouteStore(
            directory: cloud.ridesDirectoryURL.deletingLastPathComponent().appendingPathComponent("Routes", isDirectory: true),
            cacheDirectory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Routes", isDirectory: true))
        let webAccount = WebAccount()
        let queue = SyncQueue()
        let ledger = SyncLedger()
        _syncLedger = State(initialValue: ledger)
        let coordinator = SyncCoordinator(
            queue: queue,
            ledger: ledger,
            rideStore: store,
            webAccount: webAccount
        )
        let calibration = CalibrationStore()
        let scoreCache = RideScoreCache(account: webAccount)
        let levelMonitor = LevelProgressionMonitor(account: webAccount)
        // HealthKit stack: auth manager owns the HKHealthStore, which
        // estimator and exporter both need.  All three are MainActor
        // and have no inter-init dependencies beyond the store handle,
        // so ordering here is fine.
        let healthAuth = HealthKitAuthManager()
        let healthEstimator = HealthKitEnergyEstimator(store: healthAuth.store)
        let healthExporter = HealthKitExporter(store: healthAuth.store, energyEstimator: healthEstimator)
        // Recorder must be constructed explicitly (rather than inline
        // on the @State) so the WatchCoordinator can be initialized
        // with a reference to it.  No semantic change for the rest of
        // the app — recorder behaves the same as before.
        let recorder = RideRecorder()
        // v2.3 W1: readings the weather chip fetches are saved with the
        // ride.  Wired here, where both are built, so the pair SwiftUI
        // keeps in @State is always a pair that was wired together.
        let weather = WeatherCoordinator()
        weather.onObservation = { [weak recorder] sample in recorder?.noteWeather(sample) }
        recorder.freshWeather = { [weak weather] location in weather?.freshSample(near: location) }
        // v2.4 R1: the recorder says what was logged; the reporting layer
        // decides whether any of it is a city report.
        let cityReports = CityReportStore(providers: [Alex311Provider()])
        recorder.onReportableEvent = { [weak cityReports] event in cityReports?.eventLogged(event) }
        recorder.onReportableEventUndone = { [weak cityReports] id in cityReports?.eventUndone(id) }
        // appState is constructed inline on its @State property; we
        // need an explicit reference for WatchCoordinator init too,
        // so promote it here.
        let appState = AppState()
        let watchCoordinator = WatchCoordinator(
            recorder: recorder,
            store: store,
            appState: appState
        )
        // Same lift for settings — WatchLaunchCoordinator gates on
        // `settings.openWatchAppOnLaunch` so it needs a reference,
        // and the construction order means we have to promote
        // settings out of inline @State.
        let settings = AppSettings()
        let watchLaunchCoordinator = WatchLaunchCoordinator(
            settings: settings,
            watchCoordinator: watchCoordinator,
            healthKitAuth: healthAuth
        )
        _cloudStorage = State(initialValue: cloud)
        _store = State(initialValue: store)
        _webAccount = State(initialValue: webAccount)
        _syncQueue = State(initialValue: queue)
        _syncCoordinator = State(initialValue: coordinator)
        _calibration = State(initialValue: calibration)
        _rideScoreCache = State(initialValue: scoreCache)
        _levelMonitor = State(initialValue: levelMonitor)
        _healthKitAuth = State(initialValue: healthAuth)
        _healthKitEnergyEstimator = State(initialValue: healthEstimator)
        _healthKitExporter = State(initialValue: healthExporter)
        _recorder = State(initialValue: recorder)
        _weatherCoordinator = State(initialValue: weather)
        _cityReports = State(initialValue: cityReports)
        _routes = State(initialValue: routes)
        _routeSync = State(initialValue: RouteSync(
            store: routes, transport: webAccount,
            directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Routes", isDirectory: true)))
        _watchCoordinator = State(initialValue: watchCoordinator)
        _watchLaunchCoordinator = State(initialValue: watchLaunchCoordinator)
        _appState = State(initialValue: appState)
        _settings = State(initialValue: settings)
    }

    var body: some View {
        TabView(selection: Binding(
            get: { appState.selectedTab },
            set: { appState.selectedTab = $0 }
        )) {
            RideView(
                recorder: recorder,
                appState: appState,
                store: store,
                settings: settings,
                rideScoreCache: rideScoreCache,
                healthKitAuth: healthKitAuth,
                healthKitExporter: healthKitExporter,
                weatherCoordinator: weatherCoordinator,
                bumpMap: bumpMap,
                cityReports: cityReports,
                routes: routes
            )
            .tabItem { Label("Ride", systemImage: "bicycle") }
            .tag(AppState.Tab.ride)

            SavedRidesView(
                store: store,
                appState: appState,
                settings: settings,
                syncCoordinator: syncCoordinator,
                webAccount: webAccount,
                rideScoreCache: rideScoreCache,
                routes: routes
            )
            .tabItem { Label("Saved", systemImage: "list.bullet.rectangle") }
            // Badge shows only user-initiated unsynced rides — not the backfill
            // catch-up after pairing.  Otherwise a freshly-paired user with 50
            // historical rides would see a "50" badge for the entire upload
            // burst (potentially hours), which makes the tab feel broken.
            // See SyncQueue for the two-bucket structure.
            .badge(syncQueue.userInitiatedCount)
            .tag(AppState.Tab.saved)

            BumpMapTabView(
                store: store,
                bumpMap: bumpMap,
                brakeMap: brakeMap,
                closeCallMap: closeCallMap,
                settings: settings,
                calibration: calibration,
                locationHint: bumpMapLocationHint
            )
            .tabItem { Label("Bump Map", systemImage: "square.grid.3x3.fill") }
            .tag(AppState.Tab.bumpMap)

            SettingsView(
                settings: settings,
                webAccount: webAccount,
                syncCoordinator: syncCoordinator,
                syncQueue: syncQueue,
                calibration: calibration,
                store: store,
                cloudStorage: cloudStorage,
                healthKitAuth: healthKitAuth,
                healthKitExporter: healthKitExporter,
                watchCoordinator: watchCoordinator,
                cityReports: cityReports
            )
            .tabItem { Label("Settings", systemImage: "gear") }
            .tag(AppState.Tab.settings)
        }
        .modifier(CityReportingDebugCover(store: cityReports, settings: settings))
        .modifier(RouteDebugCover(routes: routes, store: store, appState: appState, settings: settings,
                                  webAccount: webAccount, rideScoreCache: rideScoreCache))
        .sheet(isPresented: $showingIntro) {
            // Dismissing the sheet through Get Started flips both flags
            // together — hasSeenIntro persists across launches so we never show
            // the intro again, and showingIntro tears down this sheet.  We do
            // not set hasSeenIntro on .onDismiss because the sheet is
            // interactive-dismiss-disabled; the only way out is the button.
            IntroView(account: webAccount) {
                hasSeenIntro = true
                showingIntro = false
            }
        }
        // v1.7 H3 level-up celebration.  Sheet item-binding: the
        // monitor sets pendingCelebration when a level-up is
        // detected; user dismissal (Continue button or swipe-down)
        // resolves the item-binding's setter back to nil, which
        // routes through `acknowledgeCelebration` to clear the
        // monitor's published state.
        .sheet(item: Binding(
            get: { levelMonitor.pendingCelebration },
            set: { _ in levelMonitor.acknowledgeCelebration() }
        )) { celebration in
            LevelUpCelebrationSheet(celebration: celebration)
        }
        .task {
            // First-launch intro: present once per install.  Checked before any
            // other launch work since this is the user's first impression and
            // anything else surfacing on top of it would look chaotic.
            if !hasSeenIntro {
                showingIntro = true
            }
            // Resolve HealthKit auth state from `.unknown` → either
            // `.unavailable` (device can't do HealthKit) or one of the
            // user-facing states.  Has to run before any UI reads the
            // state — cheap and synchronous so it's fine here.
            healthKitAuth.checkOnLaunch()
            // v1.8 L3: apply the persisted screen-wake mode at launch
            // (the onChange hooks only fire on subsequent changes).
            applyScreenWakePolicy()
            // Activate the WatchConnectivity session.  Cheap to call on
            // devices without a paired watch — the session resolves to
            // `.unavailable` and downstream code (Phase B+) gates on
            // `sessionState`.  Idempotent on repeated invocations.
            watchCoordinator.activate()
            // v1.7: consider auto-launching the watch app.  All gates
            // are evaluated inside the coordinator — this is a no-op
            // for users without the toggle on, without a paired watch,
            // or without HealthKit auth granted.  The same call is
            // also made via .onChange(of: scenePhase) below for
            // re-foregrounding.
            await watchLaunchCoordinator.considerLaunchingWatchApp()
            // Migrate any rides still sitting in legacy local Documents into
            // iCloud (no-op when iCloud is unavailable, or when there's
            // nothing local to migrate), THEN run the one library load —
            // sequenced this way so a single pass sees migrated files.
            //
            // v2.0 O1: this is the app's only ride load, and it decodes
            // off the main thread (see RideStore.reload).  The old
            // design loaded synchronously in RideStore.init AND re-loaded
            // here — two full main-thread parses of a 500+ MB corpus,
            // the second of which froze the just-rendered UI for 10-15 s.
            // Everything below that needs rides (recovery-save flow,
            // brake reprocessor, sync kicks) already runs after this
            // await, so ordering is preserved.
            cloudStorage.migrateLocalRidesIfNeeded()
            await store.reload()
            // Check for a recoverable ride journal first — this is the recovery
            // path for users whose last session ended abruptly (OS kill, crash,
            // force-quit).  Has to happen before anything else might touch the
            // recorder.  RideView watches `appState.recoveredRide` and shows the
            // alert.  We deliberately don't force-switch tabs here; if a user is
            // on Saved Rides and there's a recovered ride, they'll see the
            // recovery alert when they next visit Ride.
            if let recoverable = RideJournal.loadRecoverable() {
                let endedAt = recoverable.points.last?.timestamp ?? recoverable.header.startedAt
                appState.recoveredRide = Ride(
                    id: recoverable.header.rideId,
                    title: Ride.defaultTitle(for: recoverable.header.startedAt),
                    startedAt: recoverable.header.startedAt,
                    endedAt: endedAt,
                    points: recoverable.points,
                    pocketMode: nil,
                    schemaVersion: recoverable.header.schemaVersion,
                    // Surface any close calls captured before the crash so the
                    // user doesn't lose them.  Empty for pre-v3 recoveries
                    // (Recoverable falls back to []).
                    closeCallEvents: recoverable.closeCalls.isEmpty ? nil : recoverable.closeCalls
                )
                appState.selectedTab = .ride
            }

            // v1.7 H2 + H3: when a user-initiated ride uploads,
            // (a) kick the score cache to fetch the per-ride score
            //     with retry/backoff so it lands in the Saved tab
            //     without the user opening the ride; and
            // (b) check whether the user crossed a level threshold,
            //     presenting the H3 celebration sheet if so.
            // Backfill uploads don't fire either path — see
            // SyncCoordinator.onUserRideUploaded.
            syncCoordinator.onUserRideUploaded = { [rideScoreCache, levelMonitor] rideId in
                rideScoreCache.requestScoreWithRetry(for: rideId)
                Task { await levelMonitor.checkAfterRideUpload() }
            }
            // v2.0 N4: post-sync achievement toast.  The coordinator
            // already gates to fresh inserts (updated != true), so this
            // fires once per genuinely-new upload.  During a long
            // first-time backfill, successive drains replace the toast
            // (latest wins) rather than queueing a parade.
            syncCoordinator.onAchievementsAwarded = { awards in
                showAchievementToast(awards)
            }
            // v2.0 R1: a web-side edit won the editedAt conflict and the
            // server copy was adopted locally.  The cached score is for
            // the pre-edit content, and the viewer (if showing this
            // ride) is rendering the stale copy.
            syncCoordinator.onServerCopyAdopted = { [rideScoreCache] id in
                rideScoreCache.invalidate(id)
                if appState.loadedRide?.id == id {
                    Task { appState.loadedRide = await store.fullRide(id: id) }
                }
            }
            // Connect RideStore save/delete to the sync queue + calibration recompute.
            // Idempotent — re-running just overwrites the same closure references.
            store.onRideSaved = { ride in
                // The body changed, so whatever the server accepted before is
                // stale; drop the ledger entry and let the upload re-record it.
                syncLedger.forget(ride.id)
                syncCoordinator.enqueue(ride.id)
                syncCoordinator.kick()
                // Fold the new ride into the visited-cells / bump grid in
                // place (and refresh its disk cache) so the next ride's
                // purple overlay is current without re-reading the library.
                bumpMap.noteRideSaved(ride, rides: store.rides)
                // v2.4 T1: a new or edited ride's path, kept so it can be
                // matched to a route without re-reading the ride.
                routes.rideSaved(ride)
                // v2.0 P1: recompute streams full rides off-main now.
                Task { await calibration.recompute(summaries: store.rides, store: store) }
                // Auto-export to Apple Health.  Gated on three things
                // so this stays cheap and doesn't loop:
                //  - user has opted in via Settings,
                //  - auth has been granted (we don't surprise-prompt
                //    here; the toggle did that earlier),
                //  - ride hasn't already been stamped on this device.
                // The third condition is the loop guard: a successful
                // export below re-saves the ride with the stamp set,
                // which fires this callback again — without the nil
                // check we'd re-export forever.
                if settings.autoExportToAppleHealth,
                   healthKitAuth.canWrite,
                   ride.healthKitWorkoutUUID == nil {
                    Task {
                        do {
                            let result = try await healthKitExporter.export(ride)
                            switch result {
                            case .written(let uuid), .alreadyPresent(let uuid):
                                // Quiet save: the stamp is device-local,
                                // and going through onRideSaved here
                                // would re-upload the whole ride to
                                // bumpyride.me and re-push calibration
                                // for a 36-byte field nobody else
                                // interprets.
                                await store.updateHealthKitWorkoutUUID(uuid, forRideId: ride.id)
                            case .unavailable:
                                break
                            }
                        } catch {
                            // The exporter already logged the cause.
                            // Failures are non-fatal: the user can
                            // retry via the per-ride button added in
                            // Phase E.
                        }
                    }
                }
            }
            // v2.1 U13: keep a backfill advancing across background relaunches.
            BackgroundUploadClient.shared.onBackgroundUploadCompleted = { rideId, bodyHash in
                syncCoordinator.noteBackgroundUploadCompleted(rideId: rideId, bodyHash: bodyHash)
            }
            store.onRideDeleted = { id in
                syncCoordinator.remove(id)
                syncLedger.forget(id)
                routes.rideDeleted(id)
                Task { await calibration.recompute(summaries: store.rides, store: store) }
            }
            // v2.4 T2: clearing data clears routes too (a route's ends are
            // a home and a workplace), and route changes go to the server.
            store.onLibraryCleared = { routes.removeAll() }
            routes.onLocalChange = { routeSync.localChange() }
            // Recompute on launch in case rides were added on another device and
            // synced down (currently no such path; future-proofing) or for users
            // who saved rides under an older build that didn't have calibration yet.
            await calibration.recompute(summaries: store.rides, store: store)
            // If the user was already paired in a prior session (token in Keychain →
            // WebAccount.init() set state to .connected before the view was even built),
            // .onChange(of: isConnected) won't fire — SwiftUI only observes transitions.
            // Without this, any locally saved rides would silently sit outside the
            // queue, and status(forRide:) would return .synced for them ("not in queue"
            // is its current definition of synced), producing a false "everything
            // synced" UI with zero actual POSTs to /api/sync/ride.  Server upserts are
            // idempotent on Ride.id, so re-seeding on every launch is safe — at most
            // one duplicate-but-successful POST per ride per launch.
            // Feed the coordinator the live network posture so it can hold
            // backfill off cellular (v2.1 U1).
            syncCoordinator.isOnExpensiveNetwork = { reachability.isExpensive }
            syncCoordinator.backfillOnWiFiOnly = { settings.backfillOnWiFiOnly }
            syncLedger.prune(keeping: Set(store.rides.map(\.id)))
            if webAccount.isConnected {
                if let id = webAccount.connectedIdentifier { syncLedger.setOwner(id) }
                syncCoordinator.backfillAll(rideIds: store.rides.map(\.id))
            }
            // Drain anything queued from prior sessions / paired devices.
            syncCoordinator.kick()
            // Pull server calibration on launch (covers the multi-device case: a fresh
            // install on an already-paired account adopts the value the user computed
            // on their other phone).  Then push, in case the local recompute above
            // produced a meaningfully different value.
            await pullThenPushCalibration()
            // Backfill brake-event detection.  Two cases land in the same code
            // path:
            //
            // 1. Steady state — only rides with `brakeEvents == nil` need work
            //    (legacy v1/v2 rides, or v3 rides synced down from another
            //    device before that device had brake detection).
            //
            // 2. Detector-revision bump — when the constants or algorithm
            //    change meaningfully (see BrakeEventDetector.revision), we
            //    re-detect every ride one more time so the new tuning shows
            //    up on existing data without forcing the user to re-record.
            //    Triggered when the stored last-applied rev is behind the
            //    detector's current rev.
            //
            // Both modes yield between rides so the UI stays responsive, and
            // saves go through the quiet path so the Saved-tab badge doesn't
            // inflate.  Touched IDs get enqueued as backfill afterward so the
            // updated payloads reach the server without looking like fresh
            // user activity.
            let forceReDetect = lastAppliedBrakeDetectorRev < BrakeEventDetector.revision
            let reprocessed = await BrakeReprocessor.reprocessLegacyRides(in: store, forceReDetect: forceReDetect)
            if forceReDetect {
                lastAppliedBrakeDetectorRev = BrakeEventDetector.revision
            }
            if !reprocessed.isEmpty {
                syncCoordinator.backfillAll(rideIds: reprocessed)
                syncCoordinator.kick()
            }
            // v2.4 R1: confirm the city-reporting sign-in, refresh the
            // city's form, and pick up any report a previous run left
            // mid-flight. A no-op for riders who never set it up.
            await cityReports.resume()
            // v2.4 T2: pick up route changes from another device.
            Task { await routeSync.sync() }
            // v2.3 C1: compress a batch of rides older than two weeks.  Last
            // in launch work, background priority, and a no-op in Low Power
            // Mode or on a warm phone — see `RideStore.compressOldRides`.
            await store.compressOldRides()
        }
        .onChange(of: webAccount.isConnected) { _, isConnected in
            // When a user pairs (or re-pairs after disconnect), seed the queue with
            // every existing local ride so their back catalog gets backed up.  Server
            // upserts are idempotent on Ride.id, so this is safe to call every time
            // and a no-op for rides already in the queue or already synced earlier.
            if isConnected {
                if let id = webAccount.connectedIdentifier { syncLedger.setOwner(id) }
                syncCoordinator.backfillAll(rideIds: store.rides.map(\.id))
                syncCoordinator.kick()
                Task { await pullThenPushCalibration() }
                Task { await routeSync.sync() }
            } else {
                // Disconnect: any cached per-ride scores belonged to the
                // now-defunct token's owner.  Wipe so a re-pair to a
                // different account doesn't surface the old account's
                // points.
                rideScoreCache.invalidateAll()
                // Deliberately NOT clearing syncLedger here.  `isConnected`
                // drops on any 401 — an expired token, a server blip — and
                // wiping the ledger for that re-uploaded the whole library on
                // the next drain.  `setOwner` handles a genuine account switch
                // when we reconnect and know who we are.
            }
        }
        // v2.1 U1: getting onto Wi-Fi is the signal that held-back backfill
        // can go.  `isReachable` doesn't change on a cellular→Wi-Fi switch,
        // so this needs its own observer.
        .onChange(of: reachability.isExpensive) { _, expensive in
            if !expensive { syncCoordinator.kick() }
        }
        .onChange(of: reachability.isReachable) { _, isReachable in
            // The network coming back is another implicit "do it now" signal — kick the
            // coordinator so a queued upload doesn't sit on its 30 s+ backoff timer
            // while we're already online again.  The kick is idempotent; if we're not
            // paused it's a no-op.  We don't react to going offline because the
            // coordinator's existing transport-error path already handles that.
            if isReachable {
                syncCoordinator.kick()
                // Retry any calibration push that may have failed while offline.
                Task { await pushCalibrationIfChanged() }
            }
        }
        .onChange(of: calibration.calibration) { _, _ in
            // Every meaningful local change triggers a push.  Idempotent on the server
            // and short-circuited locally if the value matches our last successful PUT.
            Task { await pushCalibrationIfChanged() }
        }
        .onChange(of: scenePhase) { _, newPhase in
            // v1.7: re-foregrounding triggers another considerLaunchingWatchApp pass.
            // SwiftUI's .onChange doesn't fire on the initial value, so cold-start
            // is covered by the same call in the existing .task block above.  Both
            // paths route through the same idempotent coordinator method.
            // v1.8 L3: re-assert the wake policy on every phase change
            // (before the .active guard — reapplying is harmless and
            // keeps the flag correct after any system reset).
            applyScreenWakePolicy()
            guard newPhase == .active else { return }
            // v2.4 T1: another device may have changed the routes file.
            routes.reload()
            Task { await routeSync.sync() }
            Task { @MainActor in
                await watchLaunchCoordinator.considerLaunchingWatchApp()
            }
        }
        // v1.7 K7: react to the toggle flipping on while the iPhone
        // app is foreground.  Without this, the user flips Settings →
        // Apple Watch → "Open watch app with this app" from off to
        // on, then waits for the watch to launch — which never
        // happens until they background + foreground the app.  Same
        // idempotent path as the scenePhase trigger; coordinator's
        // first gate is the toggle itself so a toggle off→on→off
        // flicker just lands in `.skipped` cleanly.
        .onChange(of: settings.openWatchAppOnLaunch) { _, newValue in
            guard newValue else { return }
            Task { @MainActor in
                await watchLaunchCoordinator.considerLaunchingWatchApp()
            }
        }
        // v1.7 K7: react to the watch app finishing install while
        // the iPhone app is foreground.  Catches the case where the
        // user opens iPhone first, then installs the BumpyRide watch
        // app from the Watch app → "Show on Apple Watch."  WCSession
        // fires sessionWatchStateDidChange which updates our
        // isWatchAppInstalled flag; observing it here closes the
        // loop without forcing a foreground/background dance.
        .onChange(of: watchCoordinator.isWatchAppInstalled) { _, newValue in
            guard newValue else { return }
            Task { @MainActor in
                await watchLaunchCoordinator.considerLaunchingWatchApp()
            }
        }
        // v1.8 L3: centralized screen-wake (idle-timer) policy.  One
        // owner, re-evaluated on every input that can change the
        // answer: tab switches, recorder state transitions, and the
        // Settings picker itself.  scenePhase re-application lives in
        // the scenePhase onChange above; launch-time application in
        // the startup .task.
        .onChange(of: appState.selectedTab) { _, _ in applyScreenWakePolicy() }
        .onChange(of: recorder.state) { _, _ in applyScreenWakePolicy() }
        .onChange(of: settings.screenWakeMode) { _, _ in applyScreenWakePolicy() }
        // v2.0 N4: achievement toast floats over whatever tab is up.
        .overlay(alignment: .top) {
            if let toast = achievementToast {
                AchievementToastView(payload: toast) {
                    achievementToast = nil
                }
                .padding(.horizontal)
                .padding(.top, 4)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.35), value: achievementToast?.id)
    }

    /// v2.0 N4: show the achievement toast for 6 s, replacing any
    /// toast currently up (the generation counter invalidates the old
    /// toast's dismiss task, same pattern as the ride banners).
    private func showAchievementToast(_ awards: [WebSyncClient.AwardedAchievement]) {
        achievementToast = AchievementToastPayload(awards: awards)
        achievementToastGeneration += 1
        let generation = achievementToastGeneration
        Task {
            try? await Task.sleep(for: .seconds(6))
            guard generation == achievementToastGeneration else { return }
            achievementToast = nil
        }
    }

    /// v1.8 L3: apply the user's screen-wake mode to the system idle
    /// timer.  `whileRecording` reproduces the pre-v1.8 behavior;
    /// `rideTab` and `always` are the field-testing asks ("keep the
    /// screen active on the ride page or whenever the app is open").
    /// iOS ignores the flag while the app is backgrounded, so `always`
    /// can't burn the screen from the background.
    private func applyScreenWakePolicy() {
        let disabled: Bool
        switch settings.screenWakeMode {
        case .always: disabled = true
        case .rideTab: disabled = appState.selectedTab == .ride
        case .whileRecording: disabled = recorder.state == .recording
        }
        UIApplication.shared.isIdleTimerDisabled = disabled
    }

    /// GET the server's calibration, adopt if it has more overlap data than us, then
    /// push our (possibly newly-adopted, possibly newly-recomputed) value back.
    private func pullThenPushCalibration() async {
        guard webAccount.isConnected else { return }
        if let remote = try? await webAccount.fetchCalibration() {
            calibration.applyRemoteIfBetter(remote)
        }
        await pushCalibrationIfChanged()
    }

    /// PUT the current local calibration to the server if it differs from the last
    /// value we successfully pushed.  Silent on failure — the next triggering event
    /// (ride save, reconnect, reachability return) will retry.
    private func pushCalibrationIfChanged() async {
        guard webAccount.isConnected else { return }
        let snapshot = calibration.toServerCalibration()
        if snapshot == lastPushedCalibration { return }
        do {
            try await webAccount.setCalibration(snapshot)
            lastPushedCalibration = snapshot
        } catch {
            // Will retry on the next triggering event.  Failures are common during
            // network blips; not worth surfacing.
        }
    }
}

#Preview {
    ContentView()
}
