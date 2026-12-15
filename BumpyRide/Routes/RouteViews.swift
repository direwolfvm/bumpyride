import SwiftUI
import Charts

// v2.4 T1: the screens for routes — creating one, and a route's page.

/// Create a route from a ride, and ask whether to look for the other rides
/// on it.
///
/// The question is asked every time and says what will happen, because
/// "create a route" quietly sweeping a hundred old rides into it is not
/// something a rider should discover afterwards. Rides already on a route
/// are never part of that sweep.
struct RouteCreateSheet: View {
    let ride: Ride
    let routeStore: RouteStore
    let rideStore: RideStore
    var onCreated: (RideRoute) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var addMatching = true
    @State private var phase: Phase = .asking
    @FocusState private var nameFocused: Bool

    private enum Phase: Equatable {
        case asking
        case working
        case done(routeName: String, added: Int)
    }

    /// The rides a search would look through: everything not on a route,
    /// less this ride itself.
    private var unassignedOthers: Int {
        let assigned = routeStore.assignedRideIDs
        return rideStore.rides.filter { $0.id != ride.id && !assigned.contains($0.id) }.count
    }

    /// A ride too short to have a path can be a route, but nothing can be
    /// matched to it.
    private var hasPath: Bool { RouteSignature(points: ride.points) != nil }

    var body: some View {
        NavigationStack {
            Form {
                switch phase {
                case .asking: asking
                case .working: working
                case .done(let routeName, let added): done(routeName, added)
                }
            }
            .navigationTitle("New Route")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if phase == .asking {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Create") { Task { await create() } }
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .interactiveDismissDisabled(phase == .working)
            .onAppear { nameFocused = true }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var asking: some View {
        Section {
            TextField("Route name", text: $name)
                .textInputAutocapitalization(.words)
                .focused($nameFocused)
        } header: {
            Text("Name")
        } footer: {
            Text("This ride's path becomes the route: \(Formatters.distance(ride.distanceMeters)), from where it started to where it ended.")
        }

        if hasPath, unassignedOthers > 0 {
            Section {
                Toggle("Add my other rides on this route", isOn: $addMatching)
            } header: {
                Text("Other rides")
            } footer: {
                Text("BumpyRide will go through the \(unassignedOthers) ride\(unassignedOthers == 1 ? "" : "s") that \(unassignedOthers == 1 ? "isn't" : "aren't") on a route yet and add every one that follows this path in the same direction. Rides already on a route are left where they are. The first time, this reads each ride and can take a minute or two.")
            }
        } else if !hasPath {
            Section {
                Label("This ride is too short to match other rides to. You can still add rides to the route by hand.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var working: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                if let scan = routeStore.scan {
                    Text("Reading rides… \(scan.done) of \(scan.total)")
                } else {
                    Text("Looking for matching rides…")
                }
            }
            if let scan = routeStore.scan, scan.total > 0 {
                ProgressView(value: Double(scan.done), total: Double(scan.total))
            }
        } footer: {
            Text("Keep BumpyRide open until this finishes.")
        }
    }

    @ViewBuilder private func done(_ routeName: String, _ added: Int) -> some View {
        Section {
            Label {
                Text(added == 0
                     ? "No other rides matched. “\(routeName)” has this ride for now; new rides on the same path will be suggested for it."
                     : "Added \(added) other ride\(added == 1 ? "" : "s") to “\(routeName)”.")
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        Section {
            Button("Done") { dismiss() }
        }
    }

    private func create() async {
        let route = routeStore.createRoute(named: name, from: ride)
        onCreated(route)
        guard addMatching, hasPath, unassignedOthers > 0 else {
            dismiss()
            return
        }
        phase = .working
        let added = await routeStore.addMatchingRides(to: route.id, among: rideStore.rides, reading: rideStore)
        phase = .done(routeName: route.name, added: added)
    }
}

/// A route's page: what the rides on it add up to, how they compare, and
/// each one's figures.
struct RouteDetailView: View {
    let routeID: UUID
    let routeStore: RouteStore
    let rideStore: RideStore
    let appState: AppState
    let settings: AppSettings
    let webAccount: WebAccount
    let rideScoreCache: RideScoreCache

    @Environment(\.dismiss) private var dismiss
    @State private var metric: Metric = .bumpiness
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmingDelete = false
    @State private var searching = false
    @State private var searchResult: String?
    /// v2.4 T3: this route's statistics from bumpyride.me, while the page
    /// is up. Nil until (and unless) the server answers.
    @State private var serverStats: RouteStatsData?

    enum Metric: String, CaseIterable, Identifiable {
        case bumpiness = "Bumpiness"
        case points = "Points"
        case time = "Time"
        case reports = "Reports"
        var id: String { rawValue }
    }

    private var route: RideRoute? { routeStore.route(routeID) }

    /// Newest first. Rides not on this phone (not yet downloaded) are
    /// simply absent.
    private var stats: [RouteRideStats] {
        guard let route else { return [] }
        let ids = Set(route.rideIDs)
        return rideStore.rides.filter { ids.contains($0.id) }
            .sorted { $0.startedAt > $1.startedAt }
            .map { ride in
                var points: Int?
                if case .loaded(let data) = rideScoreCache.entry(for: ride.id) { points = data.earnedPoints }
                return RouteRideStats(ride, points: points)
            }
    }

    var body: some View {
        let stats = stats
        let totals = RouteTotals(stats)
        List {
            if stats.isEmpty {
                ContentUnavailableView("No rides on this route", systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                    description: Text("Add a ride from its summary, or look for matching rides from the menu."))
            } else {
                Section { summary(totals) }
                if let serverStats {
                    RouteStatsSections(stats: serverStats, settings: settings)
                }
                if stats.count >= 2 {
                    Section {
                        Picker("Compare", selection: $metric) {
                            ForEach(availableMetrics(totals)) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        chart(stats)
                            .frame(height: 170)
                            .padding(.vertical, 4)
                    } header: {
                        Text("Ride by ride")
                    }
                }
                Section {
                    ForEach(stats) { s in
                        Button {
                            let id = s.id
                            Task { if let full = await rideStore.fullRide(id: id) { appState.open(full) } }
                        } label: {
                            rideRow(s)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing) {
                            Button("Remove") { routeStore.removeFromRoute(s.id) }
                                .tint(.orange)
                        }
                    }
                } header: {
                    Text("\(stats.count) ride\(stats.count == 1 ? "" : "s")")
                } footer: {
                    Text("Swipe a ride to take it off the route. The ride itself is kept.")
                }
            }
            if searching || searchResult != nil {
                Section {
                    if searching {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(routeStore.scan.map { "Reading rides… \($0.done) of \($0.total)" } ?? "Looking for matching rides…")
                        }
                    } else if let searchResult {
                        Label(searchResult, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(route?.name ?? "Route")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { menu }
        }
        .alert("Rename route", isPresented: $renaming) {
            TextField("Route name", text: $newName)
            Button("Save") { routeStore.rename(routeID, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this route?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete route", role: .destructive) {
                routeStore.delete(routeID)
                dismiss()
            }
        } message: {
            Text("The rides on it are kept. They just won't be on a route.")
        }
        .task(id: route?.rideIDs.count) { await loadScores() }
        .task(id: route?.rideIDs.count) { await loadServerStats() }
    }

    // MARK: - Pieces

    private func availableMetrics(_ totals: RouteTotals) -> [Metric] {
        // No points column to compare when nobody's signed in.
        Metric.allCases.filter { $0 != .points || webAccount.isConnected }
    }

    private func summary(_ t: RouteTotals) -> some View {
        let columns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            figure("\(t.rides)", "rides")
            figure(Formatters.distance(t.totalDistanceMeters), "total")
            figure(String(format: "%.2f g", t.averageBumpiness), "avg bumpiness")
            figure(Formatters.duration(t.averageDuration), "avg time")
            figure(t.fastestDuration.map(Formatters.duration) ?? "–", "fastest")
            figure("\(t.totalReports)", "reports")
            if webAccount.isConnected {
                figure(t.scoredRides == 0 ? "–" : ScoreView.formattedPoints(t.totalPoints), "points earned")
                figure(t.averagePoints.map { ScoreView.formattedPoints(Int($0.rounded())) } ?? "–", "points per ride")
            }
        }
        .padding(.vertical, 4)
    }

    private func figure(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.headline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func chart(_ stats: [RouteRideStats]) -> some View {
        Chart(stats) { s in
            switch metric {
            case .bumpiness:
                LineMark(x: .value("Ride", s.startedAt), y: .value("Average g", s.averageBumpiness))
                    .foregroundStyle(.green)
                PointMark(x: .value("Ride", s.startedAt), y: .value("Average g", s.averageBumpiness))
                    .foregroundStyle(settings.color(for: s.averageBumpiness))
                    .symbolSize(24)
            case .points:
                if let p = s.points {
                    BarMark(x: .value("Ride", s.startedAt, unit: .day), y: .value("Points", p))
                        .foregroundStyle(.yellow)
                }
            case .time:
                LineMark(x: .value("Ride", s.startedAt), y: .value("Minutes", s.duration / 60))
                    .foregroundStyle(.blue)
                PointMark(x: .value("Ride", s.startedAt), y: .value("Minutes", s.duration / 60))
                    .foregroundStyle(.blue)
                    .symbolSize(18)
            case .reports:
                BarMark(x: .value("Ride", s.startedAt, unit: .day), y: .value("Reports", s.reports))
                    .foregroundStyle(.purple)
            }
        }
        .chartYAxisLabel(yLabel)
    }

    private var yLabel: String {
        switch metric {
        case .bumpiness: "average bumpiness (g)"
        case .points: "points earned"
        case .time: "minutes"
        case .reports: "reports logged"
        }
    }

    private func rideRow(_ s: RouteRideStats) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 5)
                .fill(settings.color(for: s.averageBumpiness))
                .frame(width: 6, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(Formatters.dateTime(s.startedAt)).font(.callout.weight(.medium))
                HStack(spacing: 10) {
                    Label(Formatters.duration(s.duration), systemImage: "clock")
                    Label(String(format: "%.2f g", s.averageBumpiness), systemImage: "waveform.path")
                    if s.reports > 0 {
                        Label("\(s.reports)", systemImage: "flag.fill")
                            .accessibilityLabel("\(s.reports) reports")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
            }
            Spacer()
            if webAccount.isConnected {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(s.points.map { ScoreView.formattedPoints($0) } ?? "–")
                        .font(.callout.monospacedDigit().weight(.semibold))
                    Text("pts").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private var menu: some View {
        Menu {
            Button {
                newName = route?.name ?? ""
                renaming = true
            } label: { Label("Rename", systemImage: "pencil") }

            if route?.reference != nil {
                Button {
                    Task { await findMatches() }
                } label: { Label("Add Matching Rides", systemImage: "sparkle.magnifyingglass") }
                    .disabled(searching)
            }

            let others = routeStore.routes.filter { $0.id != routeID }
            if !others.isEmpty {
                Menu {
                    ForEach(others) { other in
                        Button(other.name) {
                            routeStore.merge(routeID, into: other.id)
                            dismiss()
                        }
                    }
                } label: { Label("Merge Into…", systemImage: "arrow.triangle.merge") }
            }

            Divider()
            Button(role: .destructive) { confirmingDelete = true } label: { Label("Delete Route", systemImage: "trash") }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    private func findMatches() async {
        searching = true
        searchResult = nil
        let added = await routeStore.addMatchingRides(to: routeID, among: rideStore.rides, reading: rideStore)
        searching = false
        searchResult = added == 0 ? "No more rides match this route." : "Added \(added) ride\(added == 1 ? "" : "s")."
    }

    /// v2.4 T3: ask bumpyride.me for this route's statistics. Any failure
    /// just leaves those sections off; the page's own figures don't need it.
    private func loadServerStats() async {
        #if DEBUG
        // Render the sections from a saved server answer (simulator).
        if let path = ProcessInfo.processInfo.environment["BUMPYRIDE_ROUTE_STATS_FILE"],
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            serverStats = RouteStatsData.decode(data)
            return
        }
        #endif
        guard webAccount.isConnected else {
            serverStats = nil
            return
        }
        for attempt in 0..<2 {
            do {
                serverStats = try await webAccount.fetchRouteStats(routeId: routeID)
                return
            } catch WebSyncClient.ClientError.http(status: 404) {
                // Not on the server yet: a route made or changed a moment
                // ago is sent a couple of seconds later. One more try.
                guard attempt == 0 else { return }
                try? await Task.sleep(for: .seconds(4))
                if Task.isCancelled { return }
            } catch {
                return
            }
        }
    }

    /// Points come from bumpyride.me one ride at a time. A route can hold
    /// a hundred rides, so ask for the missing ones a few at a time rather
    /// than all at once.
    private func loadScores() async {
        guard webAccount.isConnected, let route else { return }
        // v2.4 T2: one call for the whole route.
        await rideScoreCache.requestScores(for: route.rideIDs)
    }
}

/// The route line on a ride's summary: which route it is on, and a menu to
/// change that.
struct RideRouteRow: View {
    let rideID: UUID
    let routeStore: RouteStore
    let onNewRoute: () -> Void

    var body: some View {
        let current = routeStore.route(forRide: rideID)
        Menu {
            if !routeStore.routes.isEmpty {
                Section("Add to route") {
                    ForEach(routeStore.routes) { route in
                        Button {
                            routeStore.add(rideID, to: route.id)
                        } label: {
                            if route.id == current?.id { Label(route.name, systemImage: "checkmark") } else { Text(route.name) }
                        }
                    }
                }
            }
            Button { onNewRoute() } label: { Label("Save as New Route…", systemImage: "plus") }
            if current != nil {
                Button(role: .destructive) { routeStore.removeFromRoute(rideID) } label: {
                    Label("Remove from Route", systemImage: "minus.circle")
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.callout).foregroundStyle(.teal)
                Text("Route").font(.caption.weight(.semibold)).foregroundStyle(Color.secondary)
                Spacer()
                Text(current?.name ?? "Not on a route")
                    .font(.callout.weight(current == nil ? .regular : .semibold))
                    .foregroundStyle(current == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }
}
