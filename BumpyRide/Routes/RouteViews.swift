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
    /// v2.4 T4: pair the new route with the one that runs the other way.
    @State private var pairWithReverse = true
    @State private var phase: Phase = .asking
    @FocusState private var nameFocused: Bool
    /// This ride's path, taken once: it is read on every keystroke of the
    /// name otherwise.
    private let signature: RouteSignature?

    init(ride: Ride, routeStore: RouteStore, rideStore: RideStore, onCreated: @escaping (RideRoute) -> Void = { _ in }) {
        self.ride = ride
        self.routeStore = routeStore
        self.rideStore = rideStore
        self.onCreated = onCreated
        signature = RouteSignature(points: ride.points)
    }

    private enum Phase: Equatable {
        case asking
        case working
        case done(routeName: String, added: Int, pairedWith: String?)
    }

    /// The rides a search would look through: everything not on a route,
    /// less this ride itself.
    private var unassignedOthers: Int {
        let assigned = routeStore.assignedRideIDs
        return rideStore.rides.filter { $0.id != ride.id && !assigned.contains($0.id) }.count
    }

    /// A ride too short to have a path can be a route, but nothing can be
    /// matched to it.
    private var hasPath: Bool { signature != nil }

    /// An unpaired route that runs the other way from this ride: the ride
    /// in, when this is the ride home.
    private var reverse: RideRoute? {
        signature.flatMap { routeStore.pairCandidates(for: $0).first }
    }

    var body: some View {
        NavigationStack {
            Form {
                switch phase {
                case .asking: asking
                case .working: working
                case .done(let routeName, let added, let pairedWith): done(routeName, added, pairedWith)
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

        if let reverse {
            Section {
                Toggle("Pair with “\(reverse.name)”", isOn: $pairWithReverse)
            } header: {
                Text("Other direction")
            } footer: {
                Text("This ride runs the other way from “\(reverse.name)”: it starts where that route ends. Paired routes stay two routes, and you can look at either one or both together.")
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

    @ViewBuilder private func done(_ routeName: String, _ added: Int, _ pairedWith: String?) -> some View {
        Section {
            Label {
                Text(added == 0
                     ? "No other rides matched. “\(routeName)” has this ride for now; new rides on the same path will be suggested for it."
                     : "Added \(added) other ride\(added == 1 ? "" : "s") to “\(routeName)”.")
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            if let pairedWith {
                Label("Paired with “\(pairedWith)”.", systemImage: "arrow.left.arrow.right")
            }
        }
        Section {
            Button("Done") { dismiss() }
        }
    }

    private func create() async {
        let reverse = pairWithReverse ? reverse : nil
        let route = routeStore.createRoute(named: name, from: ride)
        if let reverse { routeStore.pair(route.id, with: reverse.id) }
        onCreated(route)
        guard addMatching, hasPath, unassignedOthers > 0 else {
            dismiss()
            return
        }
        phase = .working
        let added = await routeStore.addMatchingRides(to: route.id, among: rideStore.rides, reading: rideStore)
        phase = .done(routeName: route.name, added: added, pairedWith: reverse?.name)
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
    /// v2.4 T4: open a paired route on both directions together.
    var startOnBoth = false

    @Environment(\.dismiss) private var dismiss
    /// Which of a pair's routes the page is showing. Nil until the rider
    /// picks: then `startOnBoth` decides.
    @State private var picked: Showing?
    /// Pairings the rider said "not now" to, so the suggestion isn't made
    /// again on this phone. "idA|idB" entries, comma-separated.
    @AppStorage("routePairsDeclined") private var declinedPairs = ""
    @State private var metric: Metric = .bumpiness
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmingDelete = false
    /// The route a merge was asked into. Kept after the dialog closes so
    /// its words don't change while it animates away.
    @State private var mergeTarget: RideRoute?
    @State private var confirmingMerge = false
    @State private var searching = false
    @State private var searchResult: String?
    /// v2.4 T3: this route's statistics from bumpyride.me, while the page
    /// is up. Nil until (and unless) the server answers.
    @State private var serverStats: RouteStatsData?
    /// What `serverStats` is about: one route, or the pair together.
    @State private var serverStatsFor: Showing?

    enum Showing: Hashable {
        case one(UUID)
        case both
    }

    enum Metric: String, CaseIterable, Identifiable {
        case bumpiness = "Bumpiness"
        case points = "Points"
        case time = "Time"
        case reports = "Reports"
        var id: String { rawValue }
    }

    /// The route this page was opened for and the one paired with it, in
    /// the order a pair is always shown. Nil when it isn't paired.
    private var pair: (RideRoute, RideRoute)? {
        guard let mine = routeStore.route(routeID), let other = routeStore.partner(of: routeID) else { return nil }
        return RideRoute.inPairOrder(mine, other)
    }

    private var showing: Showing {
        guard let pair else { return .one(routeID) }
        switch picked {
        case .both: return .both
        case .one(let id) where id == pair.0.id || id == pair.1.id: return .one(id)
        default: return startOnBoth ? .both : .one(routeID)
        }
    }

    /// The one route being shown; nil while both are.
    private var route: RideRoute? {
        if case .one(let id) = showing { return routeStore.route(id) }
        return nil
    }

    /// One route, or a pair's two.
    private var shownRoutes: [RideRoute] {
        if let route { return [route] }
        return pair.map { [$0.0, $0.1] } ?? []
    }

    /// What a pair's two routes are called on this page, where there is
    /// little room: their names without what the two have in common.
    private var directionNames: [UUID: String] {
        guard let pair else { return [:] }
        let short = RideRoute.shortNames(pair.0.name, pair.1.name)
        return [pair.0.id: short.0, pair.1.id: short.1]
    }

    /// Newest first. Rides not on this phone (not yet downloaded) are
    /// simply absent.
    private var stats: [RouteRideStats] {
        let names = directionNames
        var routeOf: [UUID: UUID] = [:]
        for route in shownRoutes { for ride in route.rideIDs { routeOf[ride] = route.id } }
        return rideStore.rides.filter { routeOf[$0.id] != nil }
            .sorted { $0.startedAt > $1.startedAt }
            .map { ride in
                var points: Int?
                if case .loaded(let data) = rideScoreCache.entry(for: ride.id) { points = data.earnedPoints }
                return RouteRideStats(ride, points: points, routeName: routeOf[ride.id].flatMap { names[$0] } ?? "")
            }
    }

    /// What reloads the page's figures from bumpyride.me: which routes,
    /// and how many rides are on them.
    private var loadKey: [String] {
        shownRoutes.map { "\($0.id.uuidString):\($0.rideIDs.count)" }
    }

    /// An unpaired route that runs the other way from the one shown, if
    /// the rider hasn't already turned the pairing down.
    private var suggestedPartner: RideRoute? {
        guard pair == nil, let route, let other = routeStore.pairCandidates(for: route.id).first,
              !declinedPairs.split(separator: ",").contains(Substring(Self.pairKey(route.id, other.id))) else { return nil }
        return other
    }

    private static func pairKey(_ a: UUID, _ b: UUID) -> String {
        [a.uuidString, b.uuidString].sorted().joined(separator: "|")
    }

    var body: some View {
        let stats = stats
        let totals = RouteTotals(stats)
        let both = showing == .both
        List {
            if let pair {
                Section { directionPicker(pair) }
            }
            if let other = suggestedPartner, let route {
                Section { pairSuggestion(route, other) }
            }
            if stats.isEmpty {
                ContentUnavailableView(both ? "No rides on these routes" : "No rides on this route",
                    systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                    description: Text("Add a ride from its summary, or look for matching rides from the menu."))
            } else {
                Section { summary(totals) } footer: {
                    if both, let pair {
                        // Counted from the rides shown, so the two numbers
                        // add up to the one above them.
                        let first = stats.filter { $0.routeName == directionNames[pair.0.id] }.count
                        Text("“\(pair.0.name)” and “\(pair.1.name)” together: \(first) and \(stats.count - first) rides.")
                    }
                }
                if let serverStats, serverStatsFor == showing {
                    RouteStatsSections(stats: serverStats, settings: settings, directionNames: directionNames)
                        .id(showing)
                }
                if stats.count >= 2 {
                    Section {
                        Picker("Compare", selection: $metric) {
                            ForEach(availableMetrics(totals)) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        chart(stats, split: both)
                            .frame(height: both ? 200 : 170)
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
                            rideRow(s, showsRoute: both)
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
        .navigationTitle(route?.name ?? (pair == nil ? "Route" : "Both Directions"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { menu }
        }
        .alert("Rename route", isPresented: $renaming) {
            TextField("Route name", text: $newName)
            Button("Save") { if let route { routeStore.rename(route.id, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this route?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete route", role: .destructive) {
                guard let route else { return }
                routeStore.delete(route.id)
                leave(route.id)
            }
        } message: {
            Text(pair == nil ? "The rides on it are kept. They just won't be on a route."
                 : "The rides on it are kept. They just won't be on a route, and the other direction will no longer be paired.")
        }
        .confirmationDialog(mergeTitle, isPresented: $confirmingMerge, titleVisibility: .visible) {
            if let route, let target = mergeTarget {
                let caution = routeStore.mergeCaution(route.id, into: target.id)
                if caution == .oppositeDirections {
                    Button("Pair Them Instead") { routeStore.pair(route.id, with: target.id) }
                }
                Button(caution == .none ? "Merge" : "Merge Anyway", role: .destructive) {
                    routeStore.merge(route.id, into: target.id)
                    leave(route.id)
                }
                Button("Cancel", role: .cancel) {}
            }
        } message: {
            Text(mergeMessage)
        }
        .task(id: loadKey) { await loadScores() }
        .task(id: loadKey) { await loadServerStats() }
    }

    private var mergeTitle: String {
        guard let route, let target = mergeTarget else { return "Merge routes?" }
        return routeStore.mergeCaution(route.id, into: target.id) == .oppositeDirections
            ? "Pair these instead?" : "Merge into “\(target.name)”?"
    }

    private var mergeMessage: String {
        guard let route, let target = mergeTarget else { return "" }
        // Short: this is read in a narrow popover, and the names are long.
        let mixed = "Merging leaves one route with both directions mixed, and has no undo."
        switch routeStore.mergeCaution(route.id, into: target.id) {
        case .none:
            let count = route.rideIDs.count
            return "“\(route.name)” is removed and its \(count) ride\(count == 1 ? " moves" : "s move") there. There is no undo."
        case .oppositeDirections:
            return "These look like one trip in opposite directions. Pairing keeps both routes and lets you view either, or both together. \(mixed)"
        case .pairedTogether:
            return "These are paired as the two directions of one trip. \(mixed)"
        }
    }

    /// A route shown here is gone (deleted, or merged away). If it was the
    /// one this page was opened for, the page goes with it; if it was the
    /// other direction, the page falls back to its own route.
    private func leave(_ goneID: UUID) {
        if goneID == routeID { dismiss() } else { picked = nil }
    }

    /// One direction, the other, or both. A three-way switch when the
    /// names are short enough to be read in a third of the screen each;
    /// otherwise a menu, which has room for any name.
    @ViewBuilder
    private func directionPicker(_ pair: (RideRoute, RideRoute)) -> some View {
        let names = directionNames
        let first = names[pair.0.id] ?? pair.0.name, second = names[pair.1.id] ?? pair.1.name
        let selection = Binding(get: { showing }, set: { picked = $0 })
        if max(first.count, second.count) <= 14 {
            Picker("Show", selection: selection) {
                Text(first).tag(Showing.one(pair.0.id))
                Text(second).tag(Showing.one(pair.1.id))
                Text("Both").tag(Showing.both)
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } else {
            Picker("Show", selection: selection) {
                Text(pair.0.name).tag(Showing.one(pair.0.id))
                Text(pair.1.name).tag(Showing.one(pair.1.id))
                Text("Both directions").tag(Showing.both)
            }
        }
    }

    private func pairSuggestion(_ route: RideRoute, _ other: RideRoute) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("“\(other.name)” runs the other way", systemImage: "arrow.left.arrow.right")
                .font(.callout.weight(.semibold))
            Text("Pair them to look at either direction on its own or both together. They stay two routes.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 20) {
                Button("Pair") { routeStore.pair(route.id, with: other.id) }
                    .fontWeight(.semibold)
                Button("Not Now") {
                    declinedPairs = (declinedPairs.split(separator: ",").map(String.init) + [Self.pairKey(route.id, other.id)]).joined(separator: ",")
                }
                .foregroundStyle(.secondary)
            }
            // Borderless, so each button takes its own tap instead of the
            // whole row taking both.
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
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

    /// With `split`, a pair's two directions are drawn as two series (two
    /// lines, or one bar a day in two parts) and told apart by colour and
    /// a legend, instead of by what is being measured.
    @ViewBuilder
    private func chart(_ stats: [RouteRideStats], split: Bool) -> some View {
        if split {
            Chart(stats) { s in
                let way = PlottableValue.value("Direction", s.routeName)
                switch metric {
                case .bumpiness:
                    LineMark(x: .value("Ride", s.startedAt), y: .value("Average g", s.averageBumpiness))
                        .foregroundStyle(by: way)
                    PointMark(x: .value("Ride", s.startedAt), y: .value("Average g", s.averageBumpiness))
                        .foregroundStyle(by: way)
                        .symbolSize(18)
                case .points:
                    if let p = s.points {
                        BarMark(x: .value("Ride", s.startedAt, unit: .day), y: .value("Points", p))
                            .foregroundStyle(by: way)
                    }
                case .time:
                    LineMark(x: .value("Ride", s.startedAt), y: .value("Minutes", s.duration / 60))
                        .foregroundStyle(by: way)
                    PointMark(x: .value("Ride", s.startedAt), y: .value("Minutes", s.duration / 60))
                        .foregroundStyle(by: way)
                        .symbolSize(18)
                case .reports:
                    BarMark(x: .value("Ride", s.startedAt, unit: .day), y: .value("Reports", s.reports))
                        .foregroundStyle(by: way)
                }
            }
            .chartForegroundStyleScale(domain: shownRoutes.compactMap { directionNames[$0.id] }, range: [Color.blue, Color.orange])
            .chartYAxisLabel(yLabel)
        } else {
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
    }

    private var yLabel: String {
        switch metric {
        case .bumpiness: "average bumpiness (g)"
        case .points: "points earned"
        case .time: "minutes"
        case .reports: "reports logged"
        }
    }

    private func rideRow(_ s: RouteRideStats, showsRoute: Bool) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 5)
                .fill(settings.color(for: s.averageBumpiness))
                .frame(width: 6, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(Formatters.dateTime(s.startedAt)).font(.callout.weight(.medium))
                    if showsRoute {
                        Text(s.routeName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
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

    /// The menu acts on the one route being shown. With both shown there
    /// is no one route to rename or delete, so it only offers to unpair.
    private var menu: some View {
        Menu {
            if let route {
                Button {
                    newName = route.name
                    renaming = true
                } label: { Label("Rename", systemImage: "pencil") }

                if route.reference != nil {
                    Button {
                        Task { await findMatches(route.id) }
                    } label: { Label("Add Matching Rides", systemImage: "sparkle.magnifyingglass") }
                        .disabled(searching)
                }

            }

            if let pair {
                let other = route.map { $0.id == pair.0.id ? pair.1 : pair.0 }
                Button {
                    routeStore.unpair(routeID)
                    picked = nil
                } label: {
                    Label(other.map { "Unpair from “\(directionNames[$0.id] ?? $0.name)”" } ?? "Unpair", systemImage: "minus.circle")
                }
            } else if let route {
                let candidates = routeStore.pairCandidates(for: route.id)
                if !candidates.isEmpty {
                    Menu {
                        ForEach(candidates) { other in
                            Button(other.name) { routeStore.pair(route.id, with: other.id) }
                        }
                    } label: { Label("Pair With…", systemImage: "arrow.left.arrow.right") }
                }
            }

            // Below pairing, and never done on the tap: a merge removes a
            // route and has no undo, and the two sit side by side here.
            if let route {
                let others = routeStore.routes.filter { $0.id != route.id }
                if !others.isEmpty {
                    Menu {
                        ForEach(others) { other in
                            Button(other.name) {
                                mergeTarget = other
                                confirmingMerge = true
                            }
                        }
                    } label: { Label("Merge Into…", systemImage: "arrow.triangle.merge") }
                }
            }

            if route != nil {
                Divider()
                Button(role: .destructive) { confirmingDelete = true } label: { Label("Delete Route", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    private func findMatches(_ id: UUID) async {
        searching = true
        searchResult = nil
        let added = await routeStore.addMatchingRides(to: id, among: rideStore.rides, reading: rideStore)
        searching = false
        searchResult = added == 0 ? "No more rides match this route." : "Added \(added) ride\(added == 1 ? "" : "s")."
    }

    /// v2.4 T3: ask bumpyride.me for this route's statistics, or (T5) for
    /// a pair's two routes together. Any failure just leaves those
    /// sections off; the page's own figures don't need it.
    private func loadServerStats() async {
        let asked = showing
        let both = asked == .both
        // Either route of a pair gives the same answer for both.
        guard let id = both ? pair?.0.id : route?.id else {
            serverStats = nil
            serverStatsFor = nil
            return
        }
        #if DEBUG
        // Render the sections from a saved server answer (simulator).
        let saved = ProcessInfo.processInfo.environment[both ? "BUMPYRIDE_ROUTE_PAIR_STATS_FILE" : "BUMPYRIDE_ROUTE_STATS_FILE"]
        if let saved, let data = try? Data(contentsOf: URL(fileURLWithPath: saved)) {
            serverStats = both ? RouteStatsData.decodePair(data) : RouteStatsData.decode(data)
            serverStatsFor = asked
            return
        }
        #endif
        guard webAccount.isConnected else {
            serverStats = nil
            serverStatsFor = nil
            return
        }
        if serverStatsFor != asked {
            serverStats = nil
            serverStatsFor = nil
        }
        for attempt in 0..<2 {
            do {
                let answer = try await webAccount.fetchRouteStats(routeId: id, pair: both)
                // The rider may have switched direction while it loaded.
                guard !Task.isCancelled, showing == asked else { return }
                serverStats = answer
                serverStatsFor = asked
                return
            } catch WebSyncClient.ClientError.http(status: 404) {
                // Not on the server yet: a route made, changed or paired a
                // moment ago is sent a couple of seconds later. One more try.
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
        guard webAccount.isConnected else { return }
        // v2.4 T2: one call for the whole route (or a pair's two).
        let rides = shownRoutes.flatMap(\.rideIDs)
        guard !rides.isEmpty else { return }
        await rideScoreCache.requestScores(for: rides)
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
