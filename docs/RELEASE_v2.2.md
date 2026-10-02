# Release v2.2

Build **33**. MARKETING_VERSION `2.2`.

**Build 32 never shipped.** 2.1 went to the App Store as build 31; the
U13 background-backfill work was committed as build 32 and then overtaken
by this release. So U13 reaches users for the first time here, and 2.2's
What's New carries the line about backups continuing while the app is
closed — the *shipped* 2.1 notes stop at "waits for Wi-Fi by default",
which was accurate for build 31. `docs/RELEASE_v2.1.md` describes build
32 and so does not match what users received; left as-is rather than
rewritten, since it is the engineering record of that work.

A feature release with a privacy thread running through it. The
account offer moves out of Settings and into first launch, the
public-map privacy threshold becomes a choice the rider can see at
the moment it matters, and the app stops spending a system location
prompt before the rider has read a word.

The location change was not planned. It surfaced while testing the
new onboarding: `IntroView` has always carried a comment saying
onboarding asks for no system permission, and that comment was
false — on a fresh install the location dialog landed on top of the
welcome page. Two independent causes, both pre-existing, both now
fixed (V3).

> **Note on the doc**: the three sections below are what gets pasted
> into App Store Connect — release notes, product description, and
> App Review notes. Description and review notes are *cumulative*
> (complete text as of 2.2, not deltas). **The review notes fit App
> Store Connect's 4,000-character limit** — the block below measures
> **3982**, leaving ~18. Any addition needs a matching cut.
> Re-measure with:
> `python3 -c "s=open('docs/RELEASE_v2.2.md').read();i=s.index('ABOUT'+chr(10)*2+'BumpyRide records');print(len(s[i:s.index(chr(10)+'\`\`\`',i)]))"`

---

## 1. What's New

```
BumpyRide 2.2 is about the choices you make when you first open
the app — and about not asking for things before they're needed.

GETTING STARTED
• A free account is now offered when you first open the app,
  instead of being buried in Settings. It stays optional: "Not
  now" goes straight into a fully working app, and you can set
  one up later from Settings › Web Account.
• Signing up takes a username and a password. An email address
  is optional — bumpyride.me never sends email.
• If you choose to share your rides on the public bump map, that
  choice is on the same screen, off by default, with what does
  and doesn't get published spelled out.
• The 3-rider threshold that keeps your own routes from being
  picked out of the public map can now be switched off from that
  screen too, not just from Settings.

PERMISSIONS
• The app no longer asks for your location the moment you first
  open it. It asks when you tap Start Ride, which is when it
  actually needs it.

SYNC
• Backing up your older rides now keeps going while the app is
  closed, so a long backlog finishes on its own instead of only
  moving while you have the app open.
```

---

## 2. Updated Description (cumulative)

> One change from 2.1, in the closing Privacy paragraph. It described
> sync as using "a pairing code", which it never did — it is a web
> sign-in — and it claimed "no email" in a way that only meant *not
> stored on the device*. Signup genuinely requires no email address
> now (V5), which is worth stating plainly. The rest is unchanged:
> nothing in 2.2 alters what the app does during a ride.

```
BumpyRide is for cyclists who want to know which streets are
smooth and which aren't — and to flag what they run into along
the way.

During every ride, BumpyRide records vibration through your
phone's motion sensors and pairs each reading with your GPS
location. After the ride, see a colored route map showing exactly
where the road was smooth (green) and where it was rough (yellow
→ red → purple).

Ride enough and your personal Bump Map fills in — a permanent
heat map of every street you've ever ridden. Pick smoother routes
for your commute. Avoid the worst potholes on your favorite loop.

Features:
• Live recording with route, bumpiness, and weather overlay
• Elapsed time, current speed, and average speed while you ride
• Live wind readout — headwind, tailwind, or crosswind relative
  to the way you're heading
• Report close calls (vehicle / bike / pedestrian), blocked
  lanes, and your own custom event types
• Automatic hard-brake detection, taggable as safety, other, or
  a false trigger
• Reporting mode — collapse the map for oversized, no-look
  report buttons mid-ride
• Apple Watch app — start, pause, resume, stop, and log close
  calls from your wrist; heart rate added to your Health workout
• Personal heat map of every road you've ridden, plus an overlay
  of your coverage on the live map
• Achievements and scoring — bonus points for distance,
  exploration, smooth roads, and safety reporting, through the
  free bumpyride.me companion web app
• Ride editor — trim or split a saved ride
• Auto-pause — a ride left running without movement pauses
  itself and switches off GPS
• Share a summary photo of any ride
• Adjustable color thresholds — tune what "rough" means to you
• Pocket mode — filters out pedaling cadence so your cranks
  don't register as bumpiness
• Apple Health integration — rides appear in Fitness and credit
  your activity rings
• iCloud Drive backup, and server-side restore after a reinstall
  or a new phone
• Optional sync with bumpyride.me for storage, scoring, and
  community heat maps

Privacy: rides are stored on your phone and, optionally, your
iCloud Drive. Sync to bumpyride.me is opt-in — you sign in
through a secure web window and no password is kept on the
device. Signing up needs no email address: a username works, and
bumpyride.me never sends email. Custom event types you define
stay private to your own account and never appear on community
maps.
```

---

## 3. App Review Information — Review Notes (cumulative)

> Changed from 2.1, all three because 2.2 made the previous text
> inaccurate rather than merely incomplete:
> - **Background location** said we request "When In Use" at first
>   launch. We no longer request anything at launch (V3), so the
>   paragraph now says the first request comes from Start Ride.
> - **User-generated content** stated flatly that a public map cell
>   needs three riders. With the new opt-out (V2) that is now
>   conditional, and the condition is disclosed.
> - **Data, sync and accounts** gains the first-launch account offer
>   and, importantly for a reviewer, that "Not now" skips it. The
>   "no test credentials" claim is unchanged and still true. It also
>   now states that signup needs no email address (V5) — relevant to
>   the data-collection questions, since an account may carry no
>   address at all.
>
> Paid for by tightening prose throughout — no substantive claim was
> dropped. Measures **3982**.

```
ABOUT

BumpyRide records cycling rides with the iPhone's accelerometer
and GPS, then shows where the road was rough or smooth and builds
a heat map across rides. Riders can also report close calls and
road events. An Apple Watch companion adds wrist controls and
heart rate.

BACKGROUND LOCATION — please read

Rides last 30+ minutes with the screen off or the phone in a
pocket, so location must continue in the background. Nothing is
requested at launch: "When In Use" is asked for on the first
Start Ride tap, and "Always" on that same path.

"Always" is needed for one specific reason: Significant Location
Change only delivers to backgrounded apps holding Always, and we
use SLC purely to recover if iOS suspends our continuous updates
mid-ride. Without it, long rides develop unusable GPS gaps. We do
not track users who aren't recording.

Recording is always explicitly started and stopped by the user,
on the Ride tab or watch, with the system background-location
indicator visible throughout.

Two further changes cut this. A recording with no movement for
15 minutes pauses itself, stopping location and motion until the
rider taps Resume, and every launch clears any SLC registration
left by a force-quit mid-ride. Outside a
recording the app holds no location registration at all.

MOTION

CMDeviceMotion at 50 Hz during recording only; vertical
acceleration gives bumpiness. Started and stopped with
the recording; no background-only access.

HEALTHKIT (optional, opt-in)

Enabled from Settings → Apple Health, which presents the standard
authorization sheet. Nothing is written unless the user opts in.

Write: HKWorkout (cycling/outdoor), workout route, cycling
distance, active energy, and heart rate — the last solely to
associate the watch's existing samples, never to write new ones.
Read: body mass (to estimate calories) and heart rate.

Heart rate detail: with "Open watch app with this app" on, the
watch runs an HKWorkoutSession so watchOS samples heart rate at
workout rate, then DISCARDS its own workout. Only the iPhone
writes an HKWorkout — one per ride, not two. Samples are
associated, never duplicated; each workout carries the ride's
UUID, so re-export is idempotent.

WEATHERKIT

The recording map shows temperature and wind, queried at most
once per ~15 minutes or ~2 miles, from the ride's own GPS fixes. "Apple Weather" attribution is always shown.

USER-GENERATED CONTENT

Riders may define their own event type labels in Settings. These
stay private to their account — never shown to other users,
never on community maps. Only a fixed, app-defined list
(currently "Blocked Lane") feeds public maps. A public map
cell needs three riders before anything shows, unless the rider
opts out of that threshold for their own data.

DIAGNOSTICS

Settings → Diagnostics has an off-by-default "Write Debug Log"
toggle. With it on the app stores a plain-text log of its own
events, plus the daily MetricKit payloads iOS gives every app
(power, memory, network), beside their ride files to send to us. No personal data beyond the rider's own ride IDs;
nothing goes to a third party. Logs are deleted
after 14 days, metrics after 60.

DATA, SYNC, AND ACCOUNTS

Rides are stored on-device, and in the user's iCloud Drive if
enabled. Sync to our companion web app (bumpyride.me) is opt-in:
the user signs in through a secure web window and a token is
returned; no password is ever entered in the app. Users can
unpair, clear server data, or delete the account from Settings.

First launch now offers an account; "Not now" skips it into a
fully working app. No account is required to review.
Recording, the bump map, event reporting, ride editing, Apple
Health and the watch all work offline and signed-out; an account
only adds backup, scoring and community maps. Hence no test
credentials.

Signup needs no email address — a username works, and we send
no email.

CONTACT

Happy to clarify anything — we reply within hours at the contact
email on this record.
```

---

## Changes since 2.1 (engineering index)

One series, **V1-V4**. Series letters match commit prefixes.

**Onboarding**
- V1 `IntroView` becomes two steps. Step one is the original
  orientation (three `FeatureRow`s, the mounted-phone row being the
  one that most predicts a useful Bump Map). Step two pitches the
  account: back-up/restore, points, community maps. "Not now" is a
  peer button with the same prominence as the primary action, not a
  buried link — the App Review notes claim the app is fully usable
  signed-out, and the UI has to look like it means it. Takes
  `@Bindable var account: WebAccount`; `ContentView` passes the
  existing instance so the connect path is the same one Settings
  uses, including `onChange(of: webAccount.isConnected)` seeding the
  sync-ledger owner and backfill (that observer lives on
  `ContentView`'s body, which stays alive under the sheet).
- V2 Post-connect sharing offer. `justConnected` swaps the pitch for
  a default-off public-map toggle, and turning it on reveals the
  3-rider threshold opt-out — the same control and the same copy
  `WebAccountView` uses, so the two surfaces cannot drift. Hidden
  rather than disabled when sharing is off, mirroring the server's
  force-off rule. Both writers adopt the server's returned
  `SharingSettings` for *both* fields rather than echoing what they
  sent, because turning sharing off clears `publicMapEager`
  server-side; `applyEager` reverts only eager on failure, since
  sharing never went near the wire in that call.

**Permissions**
- V3 Nothing requests location at launch any more. Two independent
  causes, both needed fixing, neither introduced by V1:
  (a) `RideView`'s `onAppear` called `recorder.requestPermissions()`,
  and the Ride tab is the default tab, so on a fresh install it fired
  underneath the intro sheet. Now gated on `hasSeenIntro`. Costs
  nothing: `start()` already requests when the status is undetermined,
  so the prompt arrives on the first Start Ride tap — which is what
  the copy always claimed.
  (b) MapKit's *own* `CLLocationManager`. Any follow `userTrackingMode`
  calls `startUpdatingLocation`, and with authorization undetermined
  MapKit raises the prompt itself. Gated at `effectiveTrackingMode`,
  the single chokepoint, because the orientation-toggle and recenter
  paths set the mode too and any one of them is enough. `BumpMapView`
  and `LiveRouteMapView` also hold `showsUserLocation` until the
  question is answered, and settle it on the next `updateUIView`.
  New `LocationAuthorization` (in `CLCallAudit.swift`) reads the
  status off a static idle manager — reading never prompts.

**Identity**
- V5 bumpyride.me split *sign-in identifier* from *email*: an account
  may be reached by a username, `/api/me` gained an always-present
  `identifier`, and `email` became nullable. Two consequences here.
  (a) A real bug, not a copy problem. `WebSyncClient.Me` declared
  `let email: String`, so a username-only account's `null` made the
  decode throw — `getMe` failed, `validateAndStore` failed, and the
  account could not pair *at all*. Since 2.2 puts account creation on
  the first screen, a new rider taking the site's advice to use a
  username would have hit this immediately. `Me` now has optional
  `identifier` / `email` / `username` plus a `displayIdentifier`
  mirroring the server's `identifierOf`; optional both ways, so a
  server predating the split still decodes.
  (b) The value is no longer an email, so the name stopped being
  true. `TokenStorage.Stored.email`, `WebAccount.State.connected`,
  `connectedEmail` and `WebAccountView`'s danger-zone plumbing are
  renamed to `identifier`. Keychain needs no migration — the
  attribute already held whatever `/api/me` returned.
  User-facing copy follows: the delete-account field is "Type your
  username or email to confirm" under a "Confirm account" header and
  no longer forces an `.emailAddress` keyboard, and `IntroView` says
  plainly that a username and password is all it takes.

**Testing**
- V4 Debug-only hooks, all compiled out of Release:
  `BUMPYRIDE_BASE_URL` on `WebSyncClient.defaultBaseURL` points the
  app at a local web stack; `BUMPYRIDE_INTRO_STEP`,
  `BUMPYRIDE_INTRO_CONNECTED` and `BUMPYRIDE_INTRO_SHARING` seed
  `IntroView`'s `@State` so each onboarding state can be rendered and
  screenshotted directly. They seed state only — no toggle setter,
  and therefore no PATCH, runs.

### What was verified, and what wasn't

Against a local instance of the web app, driving the same endpoints
the app does: `/ios-pair` rejects an unknown callback scheme (400)
and a missing `state` (400), redirects to `/login` when signed out,
and when signed in 302s to `bumpyride://pair` with the `state`
round-tripped byte-for-byte; the minted token validates on
`/api/me` (200) where a bogus one does not (401); a new account's
sharing state is off for both fields; eager toggles independently
while sharing is on; turning sharing off clears eager; sending eager
while sharing is off is clamped with `changed:false`. That last one
is what the hidden-when-off UI rests on.

V5's decode was checked by extracting the `Me` declaration verbatim
from `WebSyncClient.swift` and decoding four payloads: a username-only
account (`email: null`), an email account, a legacy payload with no
`identifier` key, and a username with no `identifier` key. All four
resolve `displayIdentifier` correctly. The 2.1 declaration was run
against the same username-only payload to confirm the bug was real
rather than theoretical — it throws `valueNotFound` on `email`.

On a fresh simulator install, with the device log asserted rather
than the screenshot trusted: zero `startUpdatingLocation` and zero
`AuthorizationRequest` for every onboarding state. After granting,
two `startUpdatingLocation` and zero MapKit provider errors, with
the dot and follow-mode back — so V3 suppresses the prompt without
costing the behaviour it gated.

**Not covered.** No button was actually tapped: the taps on
Continue / Create account / Not now / either toggle, the
`ASWebAuthenticationSession` sheet, and the in-app tap-to-connected
transition are inferred from code, not exercised. Rendering and the
server contract are each verified; the glue between them is not.
Closing that gap needs a UI-test target or simulator automation —
and the auth sheet is out-of-process, so XCUITest would struggle
with the pairing leg regardless.

One methodological note worth keeping: two intermediate screenshots
showed a location dialog that the log proved did not come from that
launch — a stale SpringBoard alert left over from uninstalling the
app while its prompt was on screen. Rebooting the simulator cleared
it. Screenshots alone would have reported a fixed bug as unfixed.
