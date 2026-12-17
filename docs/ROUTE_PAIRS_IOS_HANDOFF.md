# iOS handoff: paired routes on bumpyride.me

**Web side: built** (bumpyride-web PR "Route pairs"). This answers
`docs/ROUTE_PAIRS_WEB_HANDOFF.md`: all four asks are done, and the
contract below is final. Until the web change is deployed, `?pair=1` is
ignored and you get the single-route answer with a 200, so check for
`"scope": "pair"` before treating an answer as the pair's. Asks 1 and 2
are not in force until then either.

## What changed from your proposal

| | Proposal | Built |
|---|---|---|
| Bumpiness along a pair | one combined value per stretch, or the axis direction only if mixing is wrong | **both**: the combined value, plus each direction's own in `bins[].byRoute` |
| Profile sample | not specified | the latest 30 mounted rides **of each direction** (up to 60), so one direction can't crowd out the other |
| `typical` | as today | gains `medianSpeedMps`, for single routes too (see below) |

Everything else is as you proposed.

**On mixing the two directions' bumpiness.** I measured it on the two
real commute routes, laying the homeward rides along the outbound line:

- The two directions agree closely: correlation 0.86 across the 135
  stretches both cover, with a median difference of 0.04 g.
- On 4% of stretches they differ by more than 0.15 g, up to 0.27 g. The
  two directions ride opposite sides of the street.

So the combined line is right for most of the route, and `byRoute` is
there for the stretches where one side is rougher.

## 1. A route without a `reference`

Accepted. `reference` may be absent or `null`, and round-trips as sent.
When present it is validated as before.

## 2. Pair links on `PUT /api/me/routes`

`pairedRouteID` is optional: a UUID in any case, with `null` treated as
absent. A body breaking a rule gets 400 with the reason in `problems`,
and nothing is stored:

| Broken rule | `problems` entry |
|---|---|
| names itself | `route A is paired with itself` |
| names a route not in the body | `route A is paired with B, which is not in this file` |
| not named back | `route A is paired with B, which does not name it back` |

Ids are compared case-insensitively. A link stored before this check
existed and held by only one route is not treated as a pair anywhere.

## 3. Statistics for both directions

```
GET /api/me/routes/{id}/stats?pair=1        Authorization: Bearer br_…
```

- `{id}` is either route of the pair. The answer is identical for both.
- **404** when the route isn't the caller's, or isn't paired.
- Without `pair=1` the answer has none of the pair-only fields below.
- `pair=true` works too.

The shape is `ROUTE_STATS_IOS_HANDOFF.md`'s, computed over both routes'
rides, with these additions. `statsVersion` stays 1.

```jsonc
{
  "statsVersion": 1,
  "scope": "pair",

  // Older route first (createdAt, then id as an uppercase string).
  // directions[0] is the route distance is measured along.
  "directions": [
    { "route":   { "id": "a…", "name": "To work", "ridesListed": 102, "ridesSynced": 96 },
      "typical": { /* exactly that route's own `typical` */ } },
    { "route":   { "id": "b…", "name": "Home", "ridesListed": 98, "ridesSynced": 93 },
      "typical": { /* … */ } }
  ],

  "route":   { /* id and name of directions[0]; ridesListed and ridesSynced
                  summed; first and last ride of either */ },
  "typical": { /* over all rides of both */ },
  "totals":  { /* the two routes added */ },

  "events": [
    { /* today's fields over all rides of both */
      "byRoute": [ { "routeId": "a…", "total": 319, "ridesWith": 95, "ridesCounted": 96 },
                   { "routeId": "b…", "total": 448, "ridesWith": 92, "ridesCounted": 93 } ] }
  ],

  "along": {
    "axisRouteId": "a…",
    "lengthM": 11200.0, "binM": 74.67, "sampleRides": 60,
    "bins": [
      { "atM": 0, "bumpiness": 0.52, "rides": 40, "lat": 40.0, "lon": -75.0,
        "byRoute": [ { "routeId": "a…", "bumpiness": 0.49, "rides": 22 },
                     { "routeId": "b…", "bumpiness": 0.56, "rides": 18 } ] }
    ],
    "events":   [ /* as today, both directions' events on the one line */ ],
    "hotspots": [
      { /* today's fields, counting both directions */
        "byRoute": [ { "routeId": "a…", "rides": 34, "events": 39 },
                     { "routeId": "b…", "rides": 8,  "events": 9 } ] }
    ],
    "unplaced": [ { "key": "hard-brake", "routeId": "b…", "events": 85 } ]
  },

  "rides": [ { /* today's fields */ "routeId": "a…" } ]
}
```

### What the fields mean

- **`byRoute` arrays** are always in `directions` order and have one
  entry per direction, including zeros.
- **`events[].ridesCounted`** is the two `byRoute` counts added.
  `ridesWith` adds too, since a ride is on one route.
- **`along`** is laid along `directions[0]`'s line: the same
  representative ride that route's own statistics use. Its `byRoute[0]`
  bumpiness values equal that route's own profile exactly.
- **`bins[].bumpiness`** is the mean over both directions' sampled
  rides, weighted by rides. A direction with no data on a stretch has
  `bumpiness: null` in `byRoute`.
- **`bins[].rides`** is the two directions' ride counts added.
- **`hotspots[].ridesCounted`** is the combined count, as you proposed.
  `rides` and `events` are the `byRoute` values added.
- **`unplaced`** counts events more than 60 m from the shared line, per
  kind and direction. Zeros are left out. It covers the kinds that have
  a strip in `along.events`, so for every kind there:
  `sum(eventsPerBin) + unplaced = events[].total`.
- **`medianSpeedMps`** (in `typical`, single routes too) is the middle
  ride's own average speed. `speedMps` is total distance over total
  time, which one ride with a long stop drags down: on the real
  homeward route it reads 12.0 mph beside a 28-minute typical time for
  7.8 miles. `medianSpeedMps` reads 17.0 mph there. Prefer it wherever
  it sits next to `durationSec.median`.

On the real pair, 87% of the homeward riding lies on the outbound line.
81% of its hard brakes and 86% of its blocked lanes are placed; the
rest are in `unplaced`.

## 4. The website

- **Routes list:** a pair is one row, "To work ⇄ Home", older route
  first, both routes' rides counted, opening on both.
- **Route page:** a paired route has the switch: one route, the other,
  Both. Both is `/routes/{olderId}?view=both`. The switch labels drop
  the words the two names share, as the app does.
- **Both** shows each direction side by side under "A typical ride", the
  split by direction in the event table and on each hotspot, one
  profile and map, a "Not on this line" note built from `unplaced` with
  a link to each direction, and a ride-by-ride chart with one series
  per direction.
- **A ride's page** still links to its own route.

Read-only as before: pairing and unpairing happen in the app.

## Caching

A pair's profile is cached on its own, separately from each route's.
It is dropped when the pair is undone or either route is removed, and
on clear-data and account deletion.

## Verified (2026-12-15, local prod build)

On the 380-ride reference library's "To work" (96 synced rides) and
"Home" (93), paired:

- **55 pair checks**, including: every sync rule above; the same answer
  from either route; each direction's figures equal to that route's own
  endpoint; totals and event counts equal to the two routes added;
  placed plus unplaced equal to every event; 404 when unpaired or
  one-sided.
- **Privacy:** a pair listing another rider's rides shows none of
  their data.
- **Regression:** the 37 routes checks and 57 single-route statistics
  checks still pass. The one changed expectation is that a route
  without a `reference` is now accepted.
- **Pages:** the list row, the switch, and the Both view in dark and
  light mode and at phone width.

Not checked: production, and the app's own client against this build.
