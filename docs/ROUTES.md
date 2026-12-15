# Routes (v2.4 T1)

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

## Handoff: if bumpyride.me wants routes

Nothing is sent to the server today. Points per ride on a route's page come
from the existing `GET /api/rides/{id}/score`, one ride at a time.

`routes.json` is an array, ISO 8601 dates, keys sorted:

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

`cells` packs each square as `(y << 32) | (x & 0xFFFFFFFF)`, where
`y = floor(lat / (150 / 111320))` and
`x = floor(lon / ((150 / 111320) / cos(round(lat) degrees)))`.

A server-side version would most naturally be its own small resource
(`/api/me/routes`, the same array) rather than a field on rides, for the
re-upload reason above. A route's endpoints are effectively a home and a
workplace: treat the file as private to the account, never public.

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
summary were not exercised by hand), points on the route page (needs a
signed-in account), and iCloud carrying `routes.json` between two devices.
