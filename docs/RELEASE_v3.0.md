# Release v3.0

Build **35**. MARKETING_VERSION `3.0` (all four configs: iOS and watch,
Debug and Release).

A major version because the app does two things it did not do before:
it groups the rides a rider repeats into **routes** and analyses them,
and it can **file what a rider reports with their city**. This work was
labelled 2.4 while it was being built; commit messages and code comments
still say "v2.4", and mean this release.

The web side shipped first for routes: bumpyride-web PRs 108 (routes
sync), 109 (route statistics) and 110 (pairs), all deployed. Nothing in
3.0 waits on a web change. One small web follow-up: the website's routes
page tells riders they need "version 2.4 or later", which should say
3.0.

> **Note on the doc**: the three sections below are what gets pasted
> into App Store Connect — release notes, product description, and
> App Review notes. Description and review notes are *cumulative*
> (complete text as of 3.0, not deltas). Measure with
> `node scripts/asc.mjs check`; review notes are close to the
> 4,000-character limit, so any addition needs a matching cut.

## Before submitting

Not done yet, and each is Jordan's to do or approve:

- **City reporting has never been signed in to or filed for real.**
  The emailed-code sign-in, the silent session renewal and a real
  request to the City need a real email and the production service
  (`docs/CITY_REPORTING.md` › Not verified). Do this on a phone before
  the build goes to review.
- **Alex311 Reborn's limits change** (the "caps" prompt) is still to
  run on that project.
- **Routes on a real phone**: creating, the "add my other rides"
  pass, sync with a real account, the statistics, and pairing have
  been checked in the simulator and against the web app run locally,
  not on a device with a real account.
- **Account deletion is built, and not yet tried on a real account.**
  City reporting can create an Alex311 Reborn account from inside the
  app (the emailed code makes one if there is none), so Apple's
  guideline 5.1.1(v) asks for deletion in the app too. Settings › City
  Reporting now has "Delete account…", which calls the service's own
  `DELETE /submit/api/account`. Checked against the service's code run
  locally, where there is no Firebase; removing the sign-in record in
  the production tenant has not been seen to work from this app.
- **Screenshots.** The App Store screenshots show neither feature.
  This script does not touch them.

---

## 1. What's New

```
BumpyRide 3.0 turns the rides you repeat into routes, and can send
what you report straight to your city.

ROUTES
• Save any ride as a route. BumpyRide offers to add your other
  rides along the same path, and suggests the route the next time
  you ride it.
• Saved Rides › By Route lists your routes. Each one shows its
  totals, a ride-by-ride chart of bumpiness, time, points and
  reports, and every ride on it.
• Pair the ride in with the ride home, and look at one direction,
  the other, or both together.
• Sync with bumpyride.me and a route also shows what a typical
  ride looks like, how often you brake hard or log a close call
  on it, and where along the way the road is roughest and those
  things keep happening.

REPORT TO YOUR CITY
• Link a report type — a close call, a blocked lane, or one of
  your own — to a city service request. Log it on a ride and
  BumpyRide offers to send it with one tap, with the address,
  the time and your answers already filled in. Or set it to send
  on its own.
• Nothing is sent that you didn't ask for, and anything unsent
  waits for you after the ride.
• The first city is Alexandria, Virginia, through Alex311 Reborn.
  Set it up in Settings › City Reporting.
```

---

## 2. Updated Description (cumulative)

> Changes from 2.3: two feature bullets (routes, city reporting) and
> one sentence in the privacy paragraph saying when a city report is
> sent.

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
• Send a report to your city with one tap — a real service
  request with the address and details filled in (Alexandria,
  Virginia to start)
• Automatic hard-brake detection, taggable as safety, other, or
  a false trigger
• Reporting mode — collapse the map for oversized, no-look
  report buttons mid-ride
• Routes — group the rides you repeat, compare them ride by
  ride, and pair the two directions of a commute; with
  bumpyride.me, see a typical ride and where along the route
  things keep happening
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
maps. City reporting is off until you set it up, and a report
goes to the city only when you tap Send or have set that kind of
report to send automatically.
```

---

## 3. App Review Information — Review Notes (cumulative)

> Changed from 2.3:
> - **CITY REPORTING** is new: what the service is, that we run it,
>   how sign-in works and where the account can be deleted, exactly
>   what leaves the device and when, and
>   that a reviewer outside Alexandria will see the setup but no offer
>   during a ride. This is new data going to a new place, so a
>   reviewer should hear it from us.
> - **User content** now says route names are private too.
>
> Paid for by tightening the background-location, HealthKit,
> WeatherKit, diagnostics and accounts paragraphs. Dropped outright:
> the CONTACT line (the email is on the record anyway), the list of
> what works signed-out (now "everything but…"), and the HealthKit
> detail that each workout carries the ride's UUID so re-export is
> idempotent.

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

Recording is always started and stopped by the user (Ride tab
or watch), with the background-location indicator visible.

A recording with no movement for 15 minutes pauses itself,
stopping location and motion until Resume. Every launch clears
any SLC registration left by a force-quit. Outside a recording
the app holds no location registration.

MOTION

CMDeviceMotion at 50 Hz, only while recording; vertical
acceleration gives bumpiness. No background-only access.

HEALTHKIT (optional, opt-in)

Enabled from Settings → Apple Health (the standard authorization
sheet). Nothing is written unless the user opts in.

Write: HKWorkout (cycling/outdoor), workout route, cycling
distance, active energy, and heart rate — the last solely to
associate the watch's existing samples, never to write new ones.
Read: body mass (to estimate calories) and heart rate.

With "Open watch app with this app" on, the watch runs an
HKWorkoutSession so heart rate is sampled at workout rate, then
DISCARDS its own workout. Only the iPhone writes an HKWorkout,
one per ride.

WEATHERKIT

The recording map shows temperature and wind, queried at most
every ~15 minutes or ~2 miles, with "Apple Weather" attribution.
Those readings are saved with the ride and, only if the rider
syncs, used by bumpyride.me for weather achievements, never
shown to other users.

USER-GENERATED CONTENT

Riders may define their own event type labels and name their
routes. These stay private to their account, never shown to
other users or on community maps. Only a fixed, app-defined list
(currently "Blocked Lane") feeds public maps. A public map
cell needs three riders before anything shows, unless the rider
opts out of that threshold for their own data.

CITY REPORTING (optional, off until set up)

In Settings → City Reporting a rider can connect Alex311 Reborn
(alex311-reborn.com), our own service, independent of the City,
that files 311 requests with Alexandria, VA. Sign-in is an
emailed code; Sign out and Delete account are on that screen. A
report (location, time, description and answers, plus the name,
email and phone the rider entered) is sent only when they tap
Send, or for types they set to send automatically. Offered only
in Alexandria; elsewhere you see setup but no ride offer.

DIAGNOSTICS

Settings → Diagnostics has an off-by-default "Write Debug Log"
toggle. With it on, the app keeps a log of its own events and
iOS's daily MetricKit payloads for the rider to send us. No
personal data beyond ride IDs; nothing goes to a third party.
Deleted after 14 days (metrics 60).

DATA, SYNC, AND ACCOUNTS

Rides are stored on-device, and in the user's iCloud Drive if
enabled. Sync to our companion web app (bumpyride.me) is opt-in:
the user signs in through a secure web window and a token is
returned; no password is ever entered in the app. Users can
unpair, clear server data, or delete the account from Settings.

First launch offers an account; "Not now" skips it into a
fully working app. No account is required to review: everything
but backup, scoring, route statistics and community maps works
signed-out.

Signup needs no email: a username works, and we send none.
```

---

## Changes since 2.3 (engineering index)

Series letters match commit prefixes.

- **R1** `6257d93` City reporting through Alex311 Reborn: link report
  types to a city request type, answer the City's questions once, send
  with one tap or automatically, geofenced, never filed twice.
  `docs/CITY_REPORTING.md`.
- **R2** (after the version bump; see `git log`) City reporting: Delete
  account beside Sign out; both clear the contact details; a sign-in
  that can't be renewed shows as signed out.
- **T1** `4e103c5` Routes: save a ride as a route, add the other rides
  on the same path when asked, suggest a route for a new ride, Saved
  Rides › By Route, and a route page with totals, a ride-by-ride chart
  and its rides. `docs/ROUTES.md`.
- **T2** `b9b2bc3` Routes kept in step with bumpyride.me (two devices
  merge; no ride ends up on two routes).
- **T3** `1bd2b95` Route statistics from bumpyride.me on the route
  page: a typical ride, what happens on the route, and along the route
  (profile, map, places that stand out).
- **T4** `c03d7a8` Pairs: two routes that are the same trip in opposite
  directions; view one, the other, or both; a pair is one row in the
  list.
- **T5** `1fd88b5` bumpyride.me statistics for a pair's two directions
  together, with each direction's share.
- **T6** (after the version bump; see `git log`) Merging asks first, and
  offers to pair two routes that run opposite ways instead.

Server-side, live: `GET/PUT /api/me/routes`, `POST /api/rides/scores`,
`GET /api/me/routes/{id}/stats` and its `?pair=1` form (bumpyride-web
PRs 108, 109, 110); the website shows routes, their statistics and
pairs read-only.
