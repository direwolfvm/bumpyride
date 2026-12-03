import SwiftUI

/// Detail view for the user's `/api/me/score` gamification state.  Pushed
/// from `WebAccountView`'s Score row.  Mirrors the web's `/score` page
/// layout — hero card, breakdown, rules, ladder — adapted to a SwiftUI
/// Form-style scrollable layout that feels native on iPhone.
///
/// Renders one of three states based on what `fetchScore` returns:
///
/// - **Loaded + eligible**: full hero/breakdown/rules/ladder.
/// - **Loaded + !eligible**: empty state with a callout linking back to
///   the Web Account view's sharing toggle.  The server still responds
///   200 in this case; we just hide the misleading "0 points" numbers.
/// - **Loading / failed**: spinner or error row.  Pull-to-refresh on
///   either to retry.
struct ScoreView: View {
    @Bindable var account: WebAccount
    /// Local ride store, source of the lifetime distance + time totals
    /// shown at the top.  These are device-local aggregates over every
    /// saved ride — independent of score eligibility, so they render
    /// even when the user isn't sharing or the score fetch is still
    /// loading.
    @Bindable var store: RideStore

    @State private var data: WebSyncClient.ScoreData?
    @State private var isLoading: Bool = false
    @State private var loadError: String?

    /// Sum of every saved ride's distance, in meters.
    private var totalDistanceMeters: Double {
        store.rides.reduce(0) { $0 + $1.distanceMeters }
    }

    /// Sum of every saved ride's elapsed time, in seconds.
    private var totalDurationSeconds: TimeInterval {
        store.rides.reduce(0) { $0 + $1.duration }
    }

    var body: some View {
        Form {
            lifetimeStatsSection
            if let data {
                if data.eligible {
                    heroSection(for: data)
                    breakdownSection(for: data)
                    // v2.0 N2: achievements entry — only when the server
                    // reports achievement support (old servers omit the
                    // field, and the screen behind the link would 404).
                    if data.achievementPoints != nil {
                        achievementsSection(for: data)
                    }
                    rulesSection
                    ladderSection(for: data)
                } else {
                    notEligibleSection
                }
            } else if isLoading {
                Section {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("Loading score…")
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let loadError {
                Section {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Button("Try again") {
                        Task { await refresh() }
                    }
                }
            }
        }
        .navigationTitle("Score")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await refresh()
        }
        .task {
            // Initial load on appear.  Pull-to-refresh handles subsequent
            // manual refreshes; ContentView triggers a re-fetch after a
            // ride syncs (Phase C).
            await refresh()
        }
    }

    // MARK: - Sections

    /// Lifetime totals at the very top — total distance ridden and total
    /// time in the saddle, summed across every saved ride.  Always
    /// shown (it's local data), so the sheet has something concrete even
    /// before the score fetch lands or when the user isn't eligible for
    /// scoring.
    private var lifetimeStatsSection: some View {
        Section {
            HStack(spacing: 0) {
                lifetimeStat(
                    icon: "bicycle",
                    value: Formatters.distance(totalDistanceMeters),
                    label: "Total distance"
                )
                Divider().frame(height: 44)
                lifetimeStat(
                    icon: "clock",
                    value: Self.formattedTotalTime(totalDurationSeconds),
                    label: "Total ride time"
                )
            }
        }
    }

    private func lifetimeStat(icon: String, value: String, label: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.green)
            Text(value)
                .font(.title3.monospacedDigit().weight(.bold))
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    /// Compact "Xh Ym" formatting for a lifetime total — `Formatters.duration`'s
    /// "h:mm:ss" form gets unwieldy at tens or hundreds of hours.  Drops the
    /// hours field entirely for sub-hour totals ("45m").
    private static func formattedTotalTime(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    /// Hero card at the top: level name + index, total points, progress
    /// bar toward the next level.  Modeled on the web's hero card but
    /// adapted to a Form section.
    private func heroSection(for data: WebSyncClient.ScoreData) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Level \(data.level.index)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(data.level.name)
                            .font(.title2.bold())
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        // v2.0 N2: the big number is the COMBINED total
                        // (discovery + achievements) — that's what the
                        // server computes the level from now.  Falls
                        // back to discovery-only on old servers.
                        Text(Self.formattedPoints(data.combinedPoints ?? data.totalPoints))
                            .font(.title.monospacedDigit().weight(.bold))
                            .foregroundStyle(.green)
                        // v2.3 S1: every part of the big number, so the
                        // parts always add up to it.  Reports joined the
                        // combined total in migration 0025.
                        let parts = [
                            (data.totalPoints, "discovery"),
                            (data.achievementPoints ?? 0, "achievements"),
                            (data.reportPoints ?? 0, "reports"),
                        ].filter { $0.0 > 0 || $0.1 == "discovery" }
                        if parts.count > 1 {
                            Text(parts.map { "\(Self.formattedPoints($0.0)) \($0.1)" }.joined(separator: " + "))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("points")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Progress bar.  At max level the server sends progress=1.0
                // and nextThreshold==threshold; we show "Max level" instead
                // of pretending there's more to go.
                if data.level.nextThreshold > data.level.threshold {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: max(0, min(1, data.level.progress)))
                            .progressViewStyle(.linear)
                            .tint(.green)
                        HStack {
                            // v2.0 N2: compare combined against the next
                            // threshold — level thresholds are on the
                            // combined scale now.
                            Text(Self.formattedPoints(data.combinedPoints ?? data.totalPoints))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Self.formattedPoints(data.level.nextThreshold)) to next")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Label("Max level reached", systemImage: "crown.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
            }
            .padding(.vertical, 4)
        }
    }

    /// Four tier rows, one per scoring rule.  Counts and computed
    /// points shown together so the user can see both the quantity of
    /// cells touched and the points contributed.  Ordered by
    /// descending multiplier (10 → 5 → 3 → 1) so the rarest /
    /// most-valuable contribution reads first.
    ///
    /// The "Refreshed" row is omitted entirely when the server returns
    /// no `staleRefresh` key (older deployments pre-migration 0016) —
    /// same nil-guarded pattern used by the per-ride disclosure in
    /// RideView so the rolling deploy window stays clean.
    private func breakdownSection(for data: WebSyncClient.ScoreData) -> some View {
        let breakdown = data.breakdown
        return Section {
            tierRow(
                title: "First ever",
                count: breakdown.firstEver,
                pointsPerEvent: 10,
                color: .purple,
                detail: "Cells you were the first to map"
            )
            tierRow(
                title: "First for you",
                count: breakdown.firstForYou,
                pointsPerEvent: 5,
                color: .blue,
                detail: "Cells others mapped before you"
            )
            if let staleRefresh = breakdown.staleRefresh {
                tierRow(
                    title: "Refreshed",
                    count: staleRefresh,
                    pointsPerEvent: 3,
                    color: .orange,
                    detail: "Cells whose data was over 10 days old"
                )
            }
            // v2.3 S1: home turf.  Same nil-guard as Refreshed.
            if let homeTurf3 = breakdown.homeTurf3 {
                tierRow(
                    title: "Home turf",
                    count: homeTurf3,
                    pointsPerEvent: 3,
                    color: .green,
                    detail: "Cells you've ridden on 50 or more days"
                )
            }
            if let homeTurf2 = breakdown.homeTurf2 {
                tierRow(
                    title: "Home turf",
                    count: homeTurf2,
                    pointsPerEvent: 2,
                    color: .teal,
                    detail: "Cells you've ridden on 25 or more days"
                )
            }
            tierRow(
                title: "Repeat visits",
                count: breakdown.repeats,
                pointsPerEvent: 1,
                color: .gray,
                detail: "Re-rides of cells you've already mapped"
            )
            // Reports aren't a cell tier, but they are part of the big
            // number, so they belong in the list that explains it.  Shown
            // from the server's own total rather than count × 25, so a
            // change to the per-report value can't make the row wrong.
            if let reportPoints = data.reportPoints, let reportCount = data.reportCount {
                tierRow(
                    title: "Reports",
                    count: reportCount,
                    pointsPerEvent: reportCount > 0 ? reportPoints / reportCount : 25,
                    color: .red,
                    detail: "Close calls and events you logged while riding",
                    total: reportPoints
                )
            }
        } header: {
            Text("Breakdown")
        }
    }

    private func tierRow(title: String, count: Int, pointsPerEvent: Int, color: Color, detail: String, total: Int? = nil) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(count) × \(pointsPerEvent)pt")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(Self.formattedPoints(total ?? count * pointsPerEvent))
                    .font(.callout.monospacedDigit().weight(.bold))
                    .foregroundStyle(color)
            }
        }
        .padding(.vertical, 2)
    }

    /// v2.0 N2: tap-through to the achievements screen, with the
    /// achievement-points rollup inline.  Only rendered when the server
    /// reports achievement support (see the call site's gate).
    private func achievementsSection(for data: WebSyncClient.ScoreData) -> some View {
        Section {
            NavigationLink {
                AchievementsView(account: account)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "rosette")
                        .font(.title3)
                        .foregroundStyle(.orange)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Achievements")
                            .font(.body)
                        Text("Bonus points for standout rides and lifetime milestones")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(Self.formattedPoints(data.achievementPoints ?? 0)) pts")
                        .font(.callout.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    /// Plain-language explanation of the scoring system.  Mirrors the
    /// rules card on the web's `/score` page.  Worth showing because
    /// without context the breakdown numbers don't explain themselves.
    private var rulesSection: some View {
        Section {
            ruleRow(symbol: "10", color: .purple, title: "First ever", body: "When you're the first person in the world to record bump data in a 20-ft cell, you earn 10 points.")
            ruleRow(symbol: "5", color: .blue, title: "First for you", body: "When you ride through a cell that other riders have already mapped, you earn 5 points the first time.")
            ruleRow(symbol: "3", color: .orange, title: "Refreshed", body: "When you ride a cell you've mapped before and its most recent data — from any rider — is more than 10 days old, you earn 3 points for bringing the map up to date.")
            // v2.3 S1: home turf, reports and weather, worded after the web's
            // "How it works" card so the two never explain the same rule
            // differently.
            ruleRow(symbol: "2–3", color: .green, title: "Home turf", body: "Your regular routes. Once you've recorded a cell on 25 different days, riding it earns 2 points, and 3 from 50 days. It counts once per cell per day, so a second ride through it that day earns the usual 1.")
            ruleRow(symbol: "1", color: .gray, title: "Repeat visits", body: "A return visit to a cell someone measured within the last 10 days.")
            ruleRow(symbol: "25", color: .red, title: "Reports", body: "Each close call or logged event, including your own custom ones. A report scores when it's your first within 20 ft on that ride, the ride hasn't used up its allowance of 2 reports per km, and — for everything except close calls — you were moving. Every report is still saved; these rules only decide which ones earn points.")
            ruleRow(symbol: "100+", color: .orange, title: "Achievements", body: "100-, 200- or 400-point bonuses for standout rides and lifetime milestones. Weather achievements reward riding in the cold, the heat and the wind — distance in a range of conditions, never how extreme it was: nothing counts above 100 °F feels-like, or in rain, snow, ice or storms. They need rides recorded with this version of the app or later, which saves the weather.")
        } header: {
            Text("How scoring works")
        } footer: {
            Text("You only earn points on rides where you're sharing publicly **and** the phone was mounted on the bike (not in your pocket). Toggle sharing in Settings → Web Account.")
        }
    }

    private func ruleRow(symbol: String, color: Color, title: String, body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(symbol)
                .font(.title3.monospacedDigit().bold())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: 44, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    /// Full 20-level ladder.  Current level is highlighted with the
    /// accent color and a checkmark; levels below are dimmed.  Future
    /// levels show the points threshold so the user knows what's coming.
    private func ladderSection(for data: WebSyncClient.ScoreData) -> some View {
        Section {
            ForEach(data.levels) { level in
                ladderRow(level: level, currentIndex: data.level.index)
            }
        } header: {
            Text("Level ladder")
        }
    }

    private func ladderRow(level: WebSyncClient.Level, currentIndex: Int) -> some View {
        let isCurrent = level.index == currentIndex
        let isPast = level.index < currentIndex
        return HStack(spacing: 12) {
            // Leading marker: checkmark for past/current, dot for future.
            if isPast {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green.opacity(0.6))
            } else if isCurrent {
                Image(systemName: "circle.inset.filled")
                    .foregroundStyle(.green)
            } else {
                Image(systemName: "circle")
                    .foregroundStyle(.secondary.opacity(0.4))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(level.name)
                    .font(.callout.weight(isCurrent ? .bold : .regular))
                    .foregroundStyle(isCurrent ? .primary : (isPast ? .secondary : .primary))
                Text("Level \(level.index)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(Self.formattedPoints(level.threshold))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 1)
    }

    /// Shown when the user isn't currently sharing publicly.  Sharing is
    /// the prerequisite for the scoring system, so we explain that
    /// directly and avoid the empty hero / "0 points" trap.
    private var notEligibleSection: some View {
        Section {
            VStack(spacing: 16) {
                Image(systemName: "trophy.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.secondary)
                Text("Score isn't enabled")
                    .font(.title3.bold())
                Text("To start earning points, turn on **Share my rides on the public bump map** in Settings → Web Account. Pocket-mode rides don't count toward scoring even when sharing is on.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }

    // MARK: - Refresh

    private func refresh() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            data = try await account.fetchScore()
        } catch WebSyncClient.ClientError.unauthorized {
            // WebAccount already transitioned to error state; parent view
            // will collapse the connected section.  No banner needed here.
            data = nil
        } catch WebSyncClient.ClientError.transport {
            loadError = "Couldn't reach bumpyride.me. Check your network and try again."
        } catch {
            loadError = "Couldn't load score. Try again later."
        }
    }

    // MARK: - Helpers

    /// Localized integer formatting with grouping separators
    /// ("12,345" instead of "12345").
    private static let pointsFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    static func formattedPoints(_ n: Int) -> String {
        pointsFormatter.string(from: NSNumber(value: n)) ?? "\(n)"
    }
}
