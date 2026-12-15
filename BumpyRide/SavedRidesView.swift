import SwiftUI

/// The Saved tab.  Shows a list of all saved rides with summary metadata, a colored
/// bar reflecting average bumpiness, and a Pocket Mode badge for rides recorded with
/// the high-pass filter on.  Tapping a row loads the ride into the Ride tab for
/// playback; swipe-to-delete removes it from the store.
struct SavedRidesView: View {
    @Bindable var store: RideStore
    @Bindable var appState: AppState
    var settings: AppSettings
    /// Per-row cloud icons are derived from the coordinator's queue + state, and
    /// hidden entirely when the user isn't connected to a web account.
    @Bindable var syncCoordinator: SyncCoordinator
    @Bindable var webAccount: WebAccount
    /// Per-ride points for the row chip.  Shown only when connected to a
    /// web account — scoring is a server-side concept.  Rows request their
    /// score lazily as they scroll into view; the cache persists across
    /// launches so a settled list renders with no fetches at all.
    @Bindable var rideScoreCache: RideScoreCache
    /// v2.4 T1
    var routes: RouteStore

    /// v2.4 T1: the list by date (as always) or grouped into routes.
    /// Remembered, since a rider who thinks in routes wants to land there.
    @AppStorage("savedRidesGrouping") private var grouping: Grouping = .date

    private enum Grouping: String, CaseIterable {
        case date = "By Date"
        case route = "By Route"
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.rides.isEmpty {
                    // v2.0 O1: the library loads asynchronously at
                    // startup — show a loading state until the first
                    // reload publishes, so a rider with 100+ rides
                    // doesn't see a misleading "No Saved Rides" flash.
                    if !store.initialLoadComplete {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("Loading rides…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                    ContentUnavailableView(
                        "No Saved Rides",
                        systemImage: "bicycle",
                        description: Text("Record a ride in the Ride tab and save it here.")
                    )
                    }
                } else if grouping == .route {
                    routesList
                } else {
                    List {
                        groupingPicker
                        ForEach(store.rides) { ride in
                            Button {
                                // v2.0 P1: rows are summaries; the
                                // viewer needs the full ride, loaded on
                                // demand (decode off-main, ~a few
                                // hundred ms for the largest rides).
                                let id = ride.id
                                Task {
                                    if let full = await store.fullRide(id: id) {
                                        appState.open(full)
                                    }
                                }
                            } label: {
                                rideRow(ride)
                            }
                            .buttonStyle(.plain)
                            .task(id: ride.id) {
                                if webAccount.isConnected {
                                    rideScoreCache.requestScore(for: ride.id)
                                }
                            }
                        }
                        .onDelete { indexSet in
                            for idx in indexSet { store.delete(store.rides[idx]) }
                        }
                    }
                }
            }
            .navigationTitle("Saved Rides")
            .toolbar {
                // v1.7 K12: Score entry point promoted from
                // Settings → Web Account into the Saved Rides
                // toolbar.  Trophy → ScoreView.  Hidden when the
                // user isn't connected to a web account (ScoreView
                // would have nothing to render — gamification is a
                // server-side concept gated on sharing).
                if webAccount.isConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink {
                            ScoreView(account: webAccount, store: store)
                        } label: {
                            Image(systemName: "trophy.fill")
                                .accessibilityLabel("Score")
                        }
                    }
                }
            }
        }
    }

    // MARK: - By route (v2.4 T1)

    /// The By Date / By Route switch, as the first row of whichever list is
    /// showing, so it scrolls with the rides and leaves the title alone.
    private var groupingPicker: some View {
        Section {
            Picker("Group rides", selection: $grouping) {
                ForEach(Grouping.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    /// Routes, busiest first, then everything that isn't on one.
    private var routesList: some View {
        let byID = Dictionary(uniqueKeysWithValues: store.rides.map { ($0.id, $0) })
        let assigned = routes.assignedRideIDs
        let unassigned = store.rides.filter { !assigned.contains($0.id) }
        return List {
            groupingPicker
            if routes.routes.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("No routes yet", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                            .font(.headline)
                        Text("Open a ride you take often and choose Route › Save as New Route. BumpyRide can then find your other rides on it, and compare them ride by ride.")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }
            } else {
                Section("Routes") {
                    ForEach(routeEntries) { entry in
                        NavigationLink {
                            RouteDetailView(routeID: entry.id, routeStore: routes, rideStore: store,
                                            appState: appState, settings: settings,
                                            webAccount: webAccount, rideScoreCache: rideScoreCache,
                                            startOnBoth: entry.isPair)
                        } label: {
                            routeRow(entry.name, rides: entry.rideIDs.compactMap { byID[$0] })
                        }
                    }
                }
            }
            if !unassigned.isEmpty {
                Section {
                    NavigationLink {
                        List {
                            ForEach(unassigned) { ride in rideButton(ride) }
                        }
                        .navigationTitle("Not on a Route")
                        .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        HStack {
                            Text("Not on a route")
                            Spacer()
                            Text("\(unassigned.count)").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
        }
    }

    /// One row of the routes list: a route, or (v2.4 T4) two paired routes
    /// as one row that opens on both directions together.
    private struct RouteEntry: Identifiable {
        /// The route the page opens for: a pair's first.
        let id: UUID
        let name: String
        let rideIDs: [UUID]
        let isPair: Bool
    }

    /// Busiest first.
    private var routeEntries: [RouteEntry] {
        var entries: [RouteEntry] = []
        var listed = Set<UUID>()
        for route in routes.routes where !listed.contains(route.id) {
            if let other = routes.partner(of: route.id) {
                let (first, second) = RideRoute.inPairOrder(route, other)
                listed.formUnion([first.id, second.id])
                entries.append(RouteEntry(id: first.id, name: "\(first.name) ⇄ \(second.name)",
                                          rideIDs: first.rideIDs + second.rideIDs, isPair: true))
            } else {
                listed.insert(route.id)
                entries.append(RouteEntry(id: route.id, name: route.name, rideIDs: route.rideIDs, isPair: false))
            }
        }
        return entries.sorted { $0.rideIDs.count > $1.rideIDs.count }
    }

    private func routeRow(_ name: String, rides: [RideSummary]) -> some View {
        let average = rides.isEmpty ? 0 : rides.reduce(0) { $0 + $1.averageBumpiness } / Double(rides.count)
        let typical = rides.map(\.distanceMeters).sorted().dropFirst(rides.count / 2).first
        let last = rides.map(\.startedAt).max()
        return HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6)
                .fill(rides.isEmpty ? Color.secondary.opacity(0.3) : settings.color(for: average))
                .frame(width: 8, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                // Two lines, for a pair's two names.
                Text(name).font(.headline).lineLimit(2)
                HStack(spacing: 8) {
                    Text("\(rides.count) ride\(rides.count == 1 ? "" : "s")")
                    if let typical {
                        Text("·")
                        Text(Formatters.distance(typical))
                    }
                    if let last {
                        Text("·")
                        Text(last, format: .dateTime.month(.abbreviated).day())
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    /// A ride row that opens the ride, as in the by-date list.
    private func rideButton(_ ride: RideSummary) -> some View {
        Button {
            let id = ride.id
            Task {
                if let full = await store.fullRide(id: id) { appState.open(full) }
            }
        } label: {
            rideRow(ride)
        }
        .buttonStyle(.plain)
        .task(id: ride.id) {
            if webAccount.isConnected { rideScoreCache.requestScore(for: ride.id) }
        }
    }

    private func rideRow(_ ride: RideSummary) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6)
                .fill(settings.color(for: ride.averageBumpiness))
                .frame(width: 8, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(ride.title)
                        .font(.headline)
                        .lineLimit(1)
                    if ride.pocketMode == true {
                        Image(systemName: "wave.3.right.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.tint)
                            .accessibilityLabel("Recorded in pocket mode")
                    }
                }
                HStack(spacing: 8) {
                    Text(Formatters.dateTime(ride.startedAt))
                    Text("·")
                    Text(Formatters.distance(ride.distanceMeters))
                    Text("·")
                    Text(Formatters.duration(ride.duration))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(String(format: "%.2fg", ride.maxBumpiness))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(settings.color(for: ride.maxBumpiness))
                Text("max")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            scoreChip(for: ride)

            syncIndicator(for: ride)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    /// Points earned by this ride, when the user is connected and the
    /// server has scored it.  Loading / ineligible / failed render nothing
    /// so the row doesn't flash a placeholder.  Same trophy + number the
    /// ride viewer's score row uses.
    @ViewBuilder
    private func scoreChip(for ride: RideSummary) -> some View {
        if webAccount.isConnected,
           case .loaded(let data) = rideScoreCache.entry(for: ride.id) {
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 3) {
                    Image(systemName: "trophy.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                    Text(ScoreView.formattedPoints(data.earnedPoints))
                        .font(.caption.monospacedDigit().weight(.semibold))
                }
                Text("pts")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("\(data.earnedPoints) points")
        }
    }

    @ViewBuilder
    private func syncIndicator(for ride: RideSummary) -> some View {
        // Hide entirely when the user has no web account — keep the row clean for
        // people who don't use sync.  Still show queued rides if the user paired
        // then disconnected (queue persists; reconnecting drains it).
        let status = syncCoordinator.status(forRide: ride.id)
        let shouldShow = webAccount.isConnected || status != .synced
        if shouldShow {
            switch status {
            case .synced:
                Image(systemName: "checkmark.icloud.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
                    .accessibilityLabel("Synced")
            case .queued:
                Image(systemName: "icloud.and.arrow.up")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Queued to sync")
            case .uploading:
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Uploading")
            case .paused:
                Image(systemName: "exclamationmark.icloud.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Sync paused — will retry")
            case .waitingForAuth:
                Image(systemName: "key.icloud.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Sign in to sync")
            }
        }
    }
}
