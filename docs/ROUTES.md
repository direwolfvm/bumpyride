# Routes (v3.0 T1)

A route is a named path the rider takes more than once. Rides are put on a
route so they can be compared with each other: points earned, bumpiness,
time and reports, ride by ride.

## For the rider

- **Make a route** from any ride: the ride's summary › Route › Save as New
  Route, or "New route…" on the save card. The ride's path becomes what the
  route means.
- **Creating a route asks a question.** "Add my other rides on this route"
  goes through the rides that are not on a route yet and adds every one
  that follows the same path in the same direction. It says so, and says
  how many rides it will look through. Rides already on a route are never
  moved. Nothing classifies rides without being asked.
- **New rides are suggested a route.** If a ride just recorded follows one
  of the rider's routes, the save card starts with that route chosen.
- **Saved Rides › By Route** lists routes (busiest first) and "Not on a
  route". A route's page shows totals, a ride-by-ride chart (bumpiness,
  points, time, reports) and one row per ride.
- A ride is on at most one route. Rides can be moved, removed, and routes
  renamed, merged or deleted; deleting a route never deletes a ride.

## How two rides are judged the same route

`RouteSignature` reduces a ride to its start, its end, and the set of 150 m
squares it passed through (about 100 integers for a 12 km ride). Two rides
match when they start within 400 m of each other, end within 400 m of each
other, and share at least 60% of their squares (intersection over union).
Direction matters: the ride in and the ride home are two routes.

A route is defined by the one ride it was created from (`reference`). Tested
on the reference library, any ride on the main commute found the same set
of rides, so there is no averaging or re-fitting as a route grows, and a
route means the same thing on every device.

## Where it is stored

| What | Where | Why |
|---|---|---|
| Routes and their rides | `Routes/routes.json`, beside `Rides/` (iCloud Drive when on) | Carried to the rider's other devices with the rides |
| Each ride's signature | `Application Support/Routes/route-signatures.json` | A cache; derived from the ride, recomputable, device-local |

Routes are deliberately **not** a field on the ride. A ride's file is what
is hashed and uploaded to bumpyride.me; stamping a route onto a hundred
rides would re-upload a hundred rides.

`RideStore.onRideSaved` refreshes a ride's signature (new ride, trim,
split) and `onRideDeleted` takes it off its route. The first "add my other
rides" has to read each unassigned ride once to take its signature (25 s
for 380 rides on a Mac; longer on a phone, shown with progress); after
that every search is immediate.

## Syncing with bumpyride.me (v3.0 T2)

For a rider connected to bumpyride.me, routes are kept in step with the
account so the website can show them (read-only: Rides › By route, a
route's page, a link on a ride's page). The contract is
`docs/ROUTES_IOS_HANDOFF.md`; the web side is bumpyride-web PR 108.
Routes are private to the account. A rider who isn't connected sends
nothing.

`RouteSync` runs on launch, on returning to the foreground, on
connecting, and two seconds after the last route change (so adding a
hundred matching rides is one write). Each run:

1. `GET /api/me/routes` with `If-None-Match` (a 304 when nothing changed).
2. Reconcile the server's routes with this phone's (`RideRoute.merge`),
   using the copy both last agreed on as the common ancestor.
3. Keep the result here, and `PUT` it with `If-Match` if the server's copy
   differs. A 412 (another device wrote first) starts the run again.

The merge rule, per route: made on either side → kept; deleted on either
side → deleted (a delete beats an edit); renamed here → this name,
otherwise the server's; rides → everything either side has, less what
either side removed. A ride ends up on one route. Order follows the
server, so two devices settle on identical bytes and stop writing.

iCloud Drive still carries `routes.json` between the rider's own devices.
The two don't fight: whichever arrives first, the merge finds nothing left
to do.

**Clearing data.**
- *From the app* (Clear my data, Delete account): the server's routes go
  with the rides, and so do the phone's (`RideStore.onLibraryCleared`).
- *From the website*, with the phone keeping its rides: the server's
  version goes back to 0. The phone notices, keeps its routes, and does
  **not** send them back by itself. They are sent again the next time the
  rider changes a route.

**Failures.** Offline, a server error, or a server copy this app can't
read: the phone's routes are left alone and the next run tries again. A
server without the routes API (404) is skipped quietly.

**Points on a route's page** come from `POST /api/rides/scores` in one
call (up to 500 rides), falling back to one call per ride on a server
without it.

Known limits:
- Keys a newer app adds to a route are kept by the server but dropped when
  this version next writes.
- If the rider clears data on the website and another device then writes
  more times than this phone had seen versions, this phone can't tell the
  clear happened, and treats routes missing from the server as deleted.
  Rides are never affected.

## Statistics from bumpyride.me (v3.0 T3)

A connected rider's route page adds three sections from
`GET /api/me/routes/{id}/stats` (contract:
`docs/ROUTE_STATS_IOS_HANDOFF.md`; web side: bumpyride-web PR 109). The
server has every ride's track and events in one place, so it can say
what the phone would have to read a hundred ride files for.

- **A typical ride**: the median time, the range most rides fall in
  (10th to 90th percentile), and average speed. It says how many of the
  route's rides the server has.
- **What happens on this route**: each kind of event that has happened
  (hard brakes, close calls, logged kinds, the rider's own labels), with
  how many, on how many rides, and a rate in words ("3.5 per ride",
  "about 1 ride in 4"). Rates count only rides recorded since the app
  could log that kind. Hard brakes marked as false alarms are left out,
  and the footer says how many.
- **Along the route**: bumpiness from start to finish, the chosen kind
  of event as dots above it, a map of the route coloured by bumpiness,
  and up to five numbered places where that kind happened on at least
  two rides.

The figures at the top of the page and the ride-by-ride chart are still
the phone's own, from every ride on the route, and need no account.

The answer is fetched when the page opens and kept only while it is up
(`RouteDetailView.serverStats`); nothing is written to disk. It holds
the route's coordinates and the rider's labels. Any failure leaves the
three sections off. A 404 (the route isn't on the server yet) is tried
once more after four seconds, since a route just made is sent two
seconds later. An answer whose `statsVersion` isn't 1 is not shown
rather than shown wrongly.

Screens: `docs/route-stats-screens.png`.

Checked 2026-12-15 against bumpyride-web `main` (PR 109) run locally on
a scratch database, with 31 real rides uploaded and both routes sent
through the app's client (21 checks): the answer decodes; typical,
fastest and slowest time, average speed, hard-brake, close-call and
every logged kind's totals equal the same figures worked out from the
ride files; rates are total over rides counted; the line runs from the
route's start to its end; another account and an unknown route get 404;
a bad token 401; a newer `statsVersion` is not shown. The page was then
rendered in the simulator from that answer, scrolled, and the kind
picker used. Not checked: the fetch inside the running app with a real
account (the simulator read the saved answer from a file). Production
was checked only without a token: once PR 109 was deployed the address
answered 401.

## Pairs: the same trip in both directions (v3.0 T4)

The ride in and the ride home are two routes, because direction matters
to times and to which side of the street the potholes are on. Pairing
says they are the same trip, so they can be looked at one at a time or
together. A pair is still two routes: rides never move between them, and
each keeps its own name, path and statistics.

**What can be paired.** Two routes where each starts within 400 m of
where the other ends (`RouteSignature.isReverse(of:)`). The ground in
between is not compared: the way home is often on different streets. A
route has at most one partner, and a route without a path has none.

**Where it is offered.**

- The New Route sheet, when the ride runs the other way from an
  unpaired route: "Pair with …", on by default.
- A route's page, as a one-line suggestion when an unpaired route runs
  the other way. "Not Now" is remembered on that phone.
- The route's menu: "Pair With…" lists the unpaired routes that run the
  other way, best match first; "Unpair from …" ends it.

Deleting a route, or merging it into another, unpairs its partner.

**Looking at a pair.** In the routes list a pair is one row with both
names and both routes' rides, and opens on both directions. The route
page has a switch at the top: one route, the other, or Both. The names
on the switch, the chart legend and the ride rows drop the words the two
names share ("Trail north" and "Trail south" become "north" and
"south"); names too long for a third of the screen get a menu instead.

With Both chosen, the summary covers both routes' rides, the
ride-by-ride chart draws one series per direction, and each ride row
says which way it went. The menu then only offers to unpair, since there
is no one route to rename or delete.

**Merging asks first (v3.0 T6).** "Merge Into…" used to merge on the tap
of a route's name, one row away from "Pair With…" in the same menu, with
no undo. A rider trying to pair their two commute directions merged them
instead. Now:

- A merge always shows a dialog saying the route is removed, how many
  rides move, and that there is no undo.
- When the two routes run opposite ways (`RouteStore.mergeCaution` ›
  `.oppositeDirections`, the same test as pairing), the dialog is titled
  "Pair these instead?", offers **Pair Them Instead** first, and says
  what merging would do: one route with both directions mixed.
- When they are already paired with each other, it says so before
  "Merge Anyway".
- "Pair With…" sits above "Merge Into…" in the menu.

Undoing a merge that has already happened means putting back an earlier
`routes.json` (iCloud Drive keeps earlier versions of the file); the app
rereads the file when it comes to the front and sends the result on.

**Statistics from bumpyride.me for both together (v3.0 T5).** With Both
chosen the page asks for the pair as one
(`GET /api/me/routes/{id}/stats?pair=1`, `docs/ROUTE_PAIRS_IOS_HANDOFF.md`;
web side: bumpyride-web PR 110) and shows the same three sections:

- **A typical ride, each way:** each direction's own time, range and
  speed, one under the other. Times differ by direction, so one figure
  for both would describe neither.
- **What happens on these routes:** each kind's total and rate over both
  routes' rides, with how many were in each direction.
- **Along the route:** one profile, one map and one list of places,
  measured along the older route's line, with both directions' rides on
  it. A corner where the rider brakes both ways is one place, with each
  direction's rides beside it. The two directions don't follow exactly
  the same streets, so the footer says how many of the chosen kind were
  off the line, by direction, rather than leaving them out silently.

The speed shown beside the typical time, for one route too, is now the
middle ride's own average (`medianSpeedMps`) when the server gives it;
total distance over total time is dragged down by one long stop.

A server from before pairs ignores `pair=1` and answers about the one
route; the app shows nothing in that case rather than one route's
figures under "Both" (`RouteStatsData.decodePair`). 404 means the
server doesn't have the two as a pair yet, and is tried once more after
4 s, as for one route.

**Stored and synced** as one optional field on each route,
`pairedRouteID`, naming the other. A link counts only when both routes
hold it (`RideRoute.withMutualPairs`). The server already keeps fields
it does not know, so the link syncs without a server change. In a merge
the link follows the name's rule (this phone's if it changed it here,
otherwise the server's), and then any link not held by both routes is
dropped: if two phones pair a route with different partners, the later
write stands and the other partner is left unpaired.

Checked 2026-12-15, with the app's sources compiled as they are:

- **On a copy of a rider's real routes file** (two commute routes, about
  100 rides each): the two are each other's reverse (ends 52 m and 138 m
  apart, 73% of the ground shared) and each is the other's only
  suggestion; pairing links both, changes nothing else and is one
  change to sync; unpairing gives back the original file byte for byte;
  same-direction and pathless routes cannot be paired; a new partner
  ends the old pairing; delete and merge unpair the partner; a link held
  by one route only is not a pair (47 checks with the two below).
- **Merge rules**, case by case: paired or unpaired on either side, a
  partner deleted on either side, no common ancestor, and two phones
  choosing different partners.
- **Two devices through sync against a stand-in server** that refuses
  any link not held by both routes: 1,200 rounds of random changes
  including pairing and unpairing. Both devices and the server always
  end identical, every link is mutual, no ride is on two routes, nothing
  is written once settled, and the server never refused a write.
- **Against the merged web app** (bumpyride-web `main` at PR 109, run
  locally on a scratch database), through the app's real client (15
  checks): the links come back and the whole file is identical; a second
  phone receives the pair without writing; unpairing travels back; two
  phones pairing differently end the same; statistics for a paired route
  still answer; another account sees nothing.
- **In the simulator**, with a copy of those routes and 36 of their
  rides: the suggestion and its Pair button, the switch (each direction
  and Both), the two-series chart, ride rows, both menus, the paired row
  in the list, and the New Route sheet creating a route, adding 17
  matching rides and pairing it.

- **Both together, against the merged web app with PR 110** (run
  locally, 32 copies of real rides uploaded through the app's client;
  33 checks): the pair's answer decodes and is the same from either
  route's id; directions come in the app's order; each direction's
  typical ride equals that route's own answer, and its typical, fastest
  and slowest time equal the ride files; close calls and logged events
  equal the ride files; every kind's split adds up to its total and each
  share equals that route's own count; the line is the first direction's
  own; every place that stands out has its two directions adding up, and
  at least one has rides from both; a one-route answer is not shown as
  both; another account and an unpaired route get 404, a bad token 401.
  The same run confirms the web side's two fixes: a link held by one
  route only is refused, and a route without a path is accepted and
  read back. The Both view was then rendered in the simulator from that
  answer, scrolled, and switched to one direction and back.

Not checked: the running app syncing a pair or fetching its statistics
with a real account, two real devices, and production.

## The routes file

`routes.json`, and the body sent to bumpyride.me, is an array with ISO
8601 dates and sorted keys:

```json
[{
  "id": "UUID",
  "name": "To work",
  "createdAt": "2026-12-14T21:00:00Z",
  "rideIDs": ["UUID", "..."],
  "reference": {
    "startLatitude": 40.0, "startLongitude": -75.0,
    "endLatitude": 40.1,   "endLongitude": -75.0,
    "lengthMeters": 11200.0,
    "cells": [ 123456789012, "..." ]
  }
}]
```

A paired route also has `"pairedRouteID": "UUID"`, the other route's id;
the key is absent when the route is not paired.

A route's end points are effectively a home and a workplace: private to
the account, never public. The example's coordinates are made up; keep
real ones, and screenshots that show a route on a map, out of this
repository, which is public.

`cells` packs each square as `(y << 32) | (x & 0xFFFFFFFF)`, where
`y = floor(lat / (150 / 111320))` and
`x = floor(lon / ((150 / 111320) / cos(round(lat) degrees)))`.

## Verified (2026-12-14)

With the app's own ride reader on a clone of the 381-ride reference
library: a route made from one morning commute found 100 others, every one
a morning ride sharing at least 75% of the path and starting and ending
within 226 m; the evening direction did not match it and formed its own
route of 94; a second search used cached signatures (instant); re-running
adds nothing; a look-alike route takes no rides from an existing one;
merge, delete, ride deletion and relaunch behave (20 checks). The list,
route page and New Route sheet were rendered in the simulator with real
rides.

Not verified: taps (the save card's picker and the route menu on a ride's
summary were not exercised by hand), and iCloud carrying `routes.json`
between two devices.

### Sync (2026-12-14)

The app's sources, compiled as they are, in two runs:

- **Against the merged web app** (bumpyride-web `main` at PR 108, run
  locally with a scratch database), through the app's real
  `WebSyncClient`, with routes built from real rides: the server accepts
  the app's routes and returns them identical, path included; 304 on an
  unchanged version; a second device pulls and writes nothing; a stale
  write gets 412, is merged and retried; a ride on two routes is refused;
  a bad token gets 401; another account sees no routes and no scores; the
  batch score call matches the single-ride call for every ride; the app's
  clear-data call resets the version, after which the phone keeps its
  routes and holds them back until a route changes (20 checks).
- **Against a stand-in server** following the contract (30 checks):
  two-device edits, delete beats edit, moved rides, offline and
  unreadable-server cases, both kinds of clearing, switching account, a
  burst of 100 changes as one write, and 400 rounds of random changes on
  two devices, after which both devices and the server always agree, no
  ride is on two routes, and further syncs write nothing.

Not verified: the running app (the triggers in `ContentView` and the
Keychain-backed `WebAccount` wrappers were built, not exercised), and
production (nothing was written to a real account).
