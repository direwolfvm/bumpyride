# Release v2.3

Build **34**. MARKETING_VERSION `2.3` (all four configs: iOS and watch,
Debug and Release).

A scoring-and-weather release. The web side shipped first, as it had
to: bumpyride.me revision `bumpyride-web-00092-822` (web PRs #103 and
#105, deployed 2026-12-03) added home turf, report points and the
weather achievements, and started accepting `weatherSamples`. Home turf
and report points already apply to every app version; 2.3 is what lets
riders see them, and what starts sending the weather.

> **Note on the doc**: the three sections below are what gets pasted
> into App Store Connect — release notes, product description, and
> App Review notes. Description and review notes are *cumulative*
> (complete text as of 2.3, not deltas). Measure with
> `node scripts/asc.mjs check`; review notes had ~18 characters spare
> in 2.2, so any addition needs a matching cut.

---

## 1. What's New

```
BumpyRide 2.3 rewards the rides you take every day, and puts the
weather you ride through to work.

SCORING
• Home turf: your regular routes now earn more. Once you've ridden
  a stretch of road on 25 different days it pays 2 points a visit,
  and 3 points from 50 days. It counts once a day, so it rewards
  showing up rather than riding in circles.
• Reports now earn points: 25 for each close call, blocked lane or
  custom event you log on a ride.
• The Score screen and each ride's breakdown show both.

WEATHER ACHIEVEMENTS
• The temperature and wind BumpyRide already shows while you ride
  are now saved with the ride, and earn new achievements on
  bumpyride.me: Frost Line and Dog Days for miles in the cold and
  the heat, Into the Wind and Wind at Your Back for headwinds and
  tailwinds, Gale Force for a hard ride into the wind, and
  All-Weather for all four.
• They reward distance, never danger: nothing counts in rain,
  snow, ice or storms, or above 100 °F feels-like.

STORAGE
• Rides older than two weeks are now stored compressed and take
  about a tenth of the space on your phone. Nothing about them
  changes, and it happens gradually in the background.
```

---

## 2. Updated Description (cumulative)

> One change from 2.2: the achievements bullet now names what scoring
> rewards, including regular routes, reports and riding in the weather.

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
• Points and achievements through the free bumpyride.me
  companion web app — for new roads, your regular routes, and
  reports, plus bonuses for distance, smooth roads, and riding
  in the cold, the heat, and the wind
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

> Changed from 2.2:
> - **WeatherKit** now says the readings the map already fetches are
>   saved with the ride and, for riders who sync, used by
>   bumpyride.me for weather achievements — with no extra queries and
>   never shown to other users. This is new data leaving the device,
>   so a reviewer should hear it from us.
>
> Paid for by tightening wording in the motion, background-location,
> HealthKit, user-content and accounts paragraphs; no substantive
> claim was dropped.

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

"Always" is needed for one reason: Significant Location Change
only delivers to backgrounded apps holding Always, and we use SLC
purely to recover if iOS suspends our continuous updates
mid-ride. Without it, long rides develop unusable GPS gaps. We do
not track users who aren't recording.

Recording is always started and stopped by the user, on the
Ride tab or watch, with the background-location indicator
visible throughout.

A recording with no movement for 15 minutes pauses itself,
stopping location and motion until the rider taps Resume, and
every launch clears any SLC registration left by a force-quit
mid-ride. Outside a recording the app holds no location
registration at all.

MOTION

CMDeviceMotion at 50 Hz, only while recording; vertical
acceleration gives bumpiness. No background-only access.

HEALTHKIT (optional, opt-in)

Enabled from Settings → Apple Health, which presents the standard
authorization sheet. Nothing is written unless the user opts in.

Write: HKWorkout (cycling/outdoor), workout route, cycling
distance, active energy, and heart rate — the last solely to
associate the watch's existing samples, never to write new ones.
Read: body mass (to estimate calories) and heart rate.

With "Open watch app with this app" on, the watch runs an
HKWorkoutSession so heart rate is sampled at workout rate, then
DISCARDS its own workout. Only the iPhone writes an HKWorkout,
one per ride. Samples are associated, never duplicated; each
workout carries the ride's UUID, so re-export is idempotent.

WEATHERKIT

The recording map shows temperature and wind, queried at most
every ~15 minutes or ~2 miles from the ride's GPS fixes, with
"Apple Weather" attribution. Those readings are saved with the
ride (no extra queries) and, only if the rider syncs, used by
bumpyride.me for weather achievements, never shown to other
users.

USER-GENERATED CONTENT

Riders may define their own event type labels in Settings. These
stay private to their account, never shown to other users or on
community maps. Only a fixed, app-defined list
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

First launch offers an account; "Not now" skips it into a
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

## Changes since 2.2 (engineering index)

Series letters match commit prefixes.

- **W1** `081ffbb` Save ride weather readings (`weatherSamples`) — the
  iOS half of `docs/WEATHER_IOS_HANDOFF.md`. Safe to ship: the web side
  is live, so readings are not dropped.
- **C1** `d5289fb` Store rides older than two weeks as `.json.xz`
  (1.45 GB → 142 MB on the reference library), 25 per launch.
- **S1** `e1f022b` Score screen and per-ride breakdown: home turf
  (`homeTurf3`, `homeTurf2`) and reports (`reportPoints`, `reportCount`);
  per-ride "earned" includes reports; the caption under the big number
  names every part; weather achievements get their own section and icon;
  "How scoring works" covers home turf, reports and achievements; the
  per-ride score cache is versioned so old totals don't stick.

Server-side, live for every app version since 2026-12-03: home turf
(2–3 pts on cells ridden on 25+/50+ days, once per day), report points
(25 per close call or logged event; logged events need the rider
moving, close calls don't; one per 20 ft cell per ride; at most 2 per
km), and the weather achievements (Gale Force per ride; Frost Line,
Dog Days, Into the Wind, Wind at Your Back and All-Weather ladders).
