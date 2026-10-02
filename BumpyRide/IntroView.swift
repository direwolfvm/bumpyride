import SwiftUI

/// First-launch welcome / orientation sheet.  Presented once per install by
/// `ContentView`, gated on the `hasSeenIntro` AppStorage flag.
///
/// **Two steps.** The first is the original orientation: three feature rows,
/// the most important being the third — telling the rider up front that
/// mounted recordings produce the cleanest data is the single biggest
/// predictor of whether they end up with a useful Bump Map.
///
/// The second (v2.2 V1) offers an account. It used to live only in
/// Settings → Web Account, where almost nobody found it; backup, scoring and
/// the community map are the parts of the product people never discovered.
///
/// **The account is optional and the UI has to keep saying so.** Recording,
/// the Bump Map, event reporting, ride editing, Apple Health and the watch app
/// all work fully signed-out — that is a claim the App Review notes make
/// explicitly. So "Not now" is a peer of the primary button, not a buried
/// link, and skipping lands the rider in a working app.
///
/// We still do *not* ask for Location or Motion here — iOS prompts for those
/// the first time the rider taps Start Ride, and asking preemptively, with no
/// context yet, measurably hurts grant rates. An account is different: it
/// costs the rider nothing to decline and there is no system prompt to spend.
struct IntroView: View {
    @Bindable var account: WebAccount
    /// Called when the rider finishes (or skips) the whole flow. ContentView
    /// wires this to flip `hasSeenIntro`.
    let onContinue: () -> Void

    private enum Step { case welcome, account }
    @State private var step: Step = Self.launchStep
    /// Set once pairing succeeds, so the account step can swap to the
    /// "you're connected — want to share?" state without re-rendering the
    /// pitch underneath it.
    @State private var justConnected = Self.launchConnected
    @State private var shareToPublicMap = Self.launchSharing
    @State private var sharingUpdating = false
    @State private var sharingError: String?
    /// The 3-rider threshold opt-out.  Only meaningful while
    /// `shareToPublicMap` is on, and the server enforces that — see
    /// `WebSyncClient.SharingSettings`.
    @State private var publicMapEager = false
    @State private var eagerUpdating = false

    // Debug-only entry points so each onboarding state can be rendered and
    // screenshotted directly in the simulator. The pairing leg runs inside an
    // ASWebAuthenticationSession system sheet, which no automated harness can
    // drive, so the later steps are otherwise unreachable without a human tap.
    // Both are compiled out of Release — same approach as
    // `WebSyncClient.defaultBaseURL`'s BUMPYRIDE_BASE_URL override.
    private static var launchStep: Step {
        #if DEBUG
        if ProcessInfo.processInfo.environment["BUMPYRIDE_INTRO_STEP"] == "account" { return .account }
        #endif
        return .welcome
    }

    private static var launchConnected: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["BUMPYRIDE_INTRO_CONNECTED"] == "1"
        #else
        return false
        #endif
    }

    /// Renders the post-opt-in state (sharing on, threshold sub-toggle
    /// showing) without a round trip.  Seeds `@State` only — the toggle's
    /// setter, and therefore the PATCH, never runs.
    private static var launchSharing: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["BUMPYRIDE_INTRO_SHARING"] == "1"
        #else
        return false
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                switch step {
                case .welcome: welcomePage
                case .account: accountPage
                }
            }
            footer
        }
        // Block swipe-to-dismiss — the only way out is a button, which fires
        // our completion handler. A casual swipe-down would otherwise dismiss
        // without flipping the AppStorage flag and the sheet would reappear,
        // looking buggy.
        .interactiveDismissDisabled(true)
        .animation(.easeInOut(duration: 0.2), value: step)
        .animation(.easeInOut(duration: 0.2), value: justConnected)
        .animation(.easeInOut(duration: 0.2), value: shareToPublicMap)
    }

    // MARK: - Welcome

    private var welcomePage: some View {
        VStack(spacing: 28) {
            VStack(spacing: 12) {
                Image(systemName: "bicycle.circle.fill")
                    .font(.system(size: 72))
                    .foregroundStyle(.green)
                Text("Welcome to BumpyRide")
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)
                Text("Map the bumpiness of every road you ride.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(alignment: .leading, spacing: 24) {
                FeatureRow(
                    icon: "waveform.path.ecg",
                    tint: .green,
                    title: "Measure your road",
                    subtitle: "BumpyRide samples GPS and your phone's accelerometer to capture how bumpy each stretch of road feels."
                )
                FeatureRow(
                    icon: "square.grid.3x3.fill",
                    tint: .blue,
                    title: "Build your Bump Map",
                    subtitle: "Every ride feeds a personal heat map you can use to find smoother routes — and avoid the rough ones."
                )
                FeatureRow(
                    icon: "bicycle",
                    tint: .orange,
                    title: "Mount your phone for best results",
                    subtitle: "BumpyRide works most accurately when your phone is mounted on the bike. Pocket and jersey-pouch recordings still work, but the readings are softened by your clothing and body."
                )
            }
            .padding(.horizontal, 8)
        }
        .padding(.horizontal, 24)
        .padding(.top, 32)
        .padding(.bottom, 16)
    }

    // MARK: - Account

    private var accountPage: some View {
        VStack(spacing: 28) {
            VStack(spacing: 12) {
                Image(systemName: justConnected ? "checkmark.icloud.fill" : "icloud.and.arrow.up")
                    .font(.system(size: 64))
                    .foregroundStyle(justConnected ? .green : .blue)
                Text(justConnected ? "You're connected" : "Back up your rides?")
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)
                Text(justConnected
                     ? "Your rides will back up automatically from now on."
                     : "A free account at bumpyride.me adds a few things. It's optional — everything else works without one.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                // Belongs above the fold, not under the feature rows: the
                // usual reason to decline an account here is not wanting to
                // hand over an address, and you don't have to —
                // bumpyride.me sends no email at all.
                if !justConnected {
                    Text("A username and password is all it takes — no email address needed.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }

            if justConnected {
                sharingOffer
            } else {
                VStack(alignment: .leading, spacing: 24) {
                    FeatureRow(
                        icon: "arrow.clockwise.icloud",
                        tint: .blue,
                        title: "Back up and restore",
                        subtitle: "Your rides are saved off your phone, so a new phone or a reinstall doesn't lose them."
                    )
                    FeatureRow(
                        icon: "trophy.fill",
                        tint: .yellow,
                        title: "Points and achievements",
                        subtitle: "Earn points for distance, exploring new roads and reporting hazards."
                    )
                    FeatureRow(
                        icon: "map.fill",
                        tint: .purple,
                        title: "Community maps",
                        subtitle: "See the roads other riders have mapped. Sharing your own is a separate choice, and it's off unless you turn it on."
                    )
                }
                .padding(.horizontal, 8)

                if case .error(let message) = account.state {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 32)
        .padding(.bottom, 16)
    }

    /// Shown only after a successful connect.  Public sharing is a privacy
    /// decision, so it is a deliberate, default-off opt-in with the same
    /// explanation Settings gives — never bundled into "create an account".
    private var sharingOffer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(
                get: { shareToPublicMap },
                set: { newValue in
                    shareToPublicMap = newValue
                    // Drop the sub-toggle in lockstep rather than letting it
                    // linger until the PATCH lands.  The server clears eager
                    // when sharing goes off anyway, and we adopt its answer.
                    if !newValue { publicMapEager = false }
                    Task { await applySharing(newValue) }
                }
            )) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Share my rides on the public bump map")
                        .font(.headline)
                    Text("Adds your bumpiness readings to the public map at bumpyride.me/map. Routes, times and who rode where are never published — only the average for each stretch of road, and only once at least 3 different riders have covered it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(sharingUpdating || eagerUpdating)

            // The 3-rider threshold is the thing that keeps a shared ride from
            // being traceable back to the rider, so the opt-out belongs right
            // next to the opt-in rather than only in Settings — someone who
            // turns sharing on here should see, in the same breath, what the
            // threshold is doing for them and that they may switch it off.
            //
            // Hidden rather than disabled when sharing is off, mirroring
            // Settings and the server's force-off rule (eager is meaningless
            // without sharing).
            if shareToPublicMap {
                Divider()
                Toggle(isOn: Binding(
                    get: { publicMapEager },
                    set: { newValue in
                        publicMapEager = newValue
                        Task { await applyEager(newValue) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Show my data without the 3-rider threshold")
                            .font(.headline)
                        Text("Off (default): your cells stay hidden until at least 3 different riders have covered the same area, so your individual routes can't be picked out. On: your cells appear right away — a careful observer could trace where you ride.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(sharingUpdating || eagerUpdating)
            }

            if let sharingError {
                Label(sharingError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            Text("You can change any of this later in Settings.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 8)
    }

    private func applySharing(_ newValue: Bool) async {
        sharingUpdating = true
        sharingError = nil
        defer { sharingUpdating = false }
        do {
            let settings = try await account.setSharing(shareToPublicMap: newValue)
            // The server is canonical — adopt what it reports rather than
            // assuming our write stuck.  Both fields, because turning sharing
            // off also clears eager server-side.
            shareToPublicMap = settings.shareToPublicMap
            publicMapEager = settings.publicMapEager
        } catch {
            shareToPublicMap = !newValue
            sharingError = "Couldn't save that. You can set it later in Settings."
        }
    }

    /// Push a threshold opt-out change.  Reverts only `publicMapEager` on
    /// failure: sharing itself never went near the wire here, so it is still
    /// whatever the last successful write made it.
    private func applyEager(_ newValue: Bool) async {
        eagerUpdating = true
        sharingError = nil
        defer { eagerUpdating = false }
        do {
            let settings = try await account.setSharing(publicMapEager: newValue)
            shareToPublicMap = settings.shareToPublicMap
            publicMapEager = settings.publicMapEager
        } catch {
            publicMapEager = !newValue
            sharingError = "Couldn't save that. You can set it later in Settings."
        }
    }

    // MARK: - Footer

    @ViewBuilder
    private var footer: some View {
        VStack(spacing: 10) {
            switch step {
            case .welcome:
                Button { step = .account } label: {
                    Text("Continue")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)

            case .account where justConnected:
                Button(action: onContinue) {
                    Text("Start Riding")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)

            case .account:
                Button {
                    Task {
                        await account.connectViaPairing()
                        if account.isConnected { justConnected = true }
                    }
                } label: {
                    Group {
                        if case .connecting = account.state {
                            ProgressView().controlSize(.regular)
                        } else {
                            Text("Create account or sign in")
                        }
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
                .controlSize(.large)
                .disabled(isConnecting)

                // A peer of the primary button, not a buried link: the app is
                // fully usable without an account and must look that way.
                Button(action: onContinue) {
                    Text("Not now")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(isConnecting)
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
    }

    private var isConnecting: Bool {
        if case .connecting = account.state { return true }
        return false
    }
}

/// Row used by `IntroView` to lay out an icon + title + multi-line subtitle.
/// Kept private to this file because it's intentionally onboarding-styled
/// (large icons, generous spacing) and doesn't fit anywhere else in the app.
private struct FeatureRow: View {
    let icon: String
    let tint: Color
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: icon)
                .font(.title)
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#Preview("Welcome") {
    IntroView(account: WebAccount(), onContinue: {})
}
