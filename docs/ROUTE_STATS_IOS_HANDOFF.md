# iOS handoff: route statistics from bumpyride.me

**Web side: built** (bumpyride-web PR "Route analytics"). One endpoint
returns everything the website's route page shows, so the app can show
the same numbers without recomputing them. Optional for iOS: nothing
breaks if the app never calls it. Until the web change is deployed it
returns 404.

## Endpoint

```
GET /api/me/routes/{routeId}/stats        Authorization: Bearer br_…
```

- **200** with the JSON below.
- **404** when the route isn't on the server for this account. That
  covers a route not synced yet, someone else's route, and a malformed
  id.
- **401** without a valid token.

It reflects the routes last sent to `PUT /api/me/routes`, and only
rides that have synced. In local testing the first call after a
route's rides change took about half a second, and repeat calls about a
tenth. There is no ETag; fetch it when the route page opens.

## Response

All distances are meters, durations seconds, speeds m/s, bumpiness g.
Dates are ISO 8601 with fractional seconds, so use
`tolerantISO8601Decoder()`. Ride ids are lowercase.

```json
{
  "statsVersion": 1,
  "route": {
    "id": "…", "name": "To work",
    "ridesListed": 102, "ridesSynced": 96,
    "firstRideAt": "2026-05-19T12:36:57.000Z",
    "lastRideAt": "2026-12-02T13:20:05.000Z"
  },
  "typical": {
    "durationSec": { "median": 1706, "fastest": 1516, "slowest": 2455, "p10": 1607, "p90": 1909.5 },
    "distanceM": 12662.4,
    "speedMps": 7.217,
    "avgBumpiness": 0.414,
    "bumpinessRides": 96,
    "pointsPerRide": 3655.7,
    "scoredRides": 96
  },
  "totals": { "distanceM": 1215586.7, "durationSec": 168427, "points": 350944 },
  "events": [
    {
      "key": "hard-brake", "label": "Hard brakes", "custom": false,
      "total": 319, "ridesWith": 95, "ridesCounted": 96,
      "perRide": 3.32, "share": 0.99,
      "breakdown": [ { "label": "Not tagged", "count": 306 }, { "label": "Safety", "count": 9 } ],
      "excluded": 8
    }
  ],
  "along": {
    "lengthM": 11200.0, "binM": 74.67, "sampleRides": 30,
    "bins":   [ { "atM": 0, "bumpiness": 0.31, "rides": 30, "lat": 40.0, "lon": -75.0 } ],
    "events": [ { "key": "hard-brake", "label": "Hard brakes", "custom": false,
                  "ridesPerBin": [0, 2, 0], "eventsPerBin": [0, 2, 0] } ],
    "hotspots": [ { "key": "hard-brake", "label": "Hard brakes", "atM": 4023.1,
                    "lat": 40.04, "lon": -75.0, "rides": 34, "events": 36, "ridesCounted": 96 } ]
  },
  "rides": [
    { "id": "…", "title": "…", "startedAt": "…", "durationSec": 2294, "distanceM": 12427.5,
      "avgBumpiness": 0.383, "points": 5368,
      "hardBrakes": 1, "closeCalls": 0, "blockedLanes": 0, "otherReports": 0 }
  ]
}
```

### What the fields mean

**`typical`**
- `durationSec` is `null` when no ride has synced. `p10` to `p90` is
  the "most rides take" range.
- `speedMps` is total distance over total time, stops included.
- `avgBumpiness` is the mean over mounted rides (`bumpinessRides` of
  them). Pocket-mode rides are filtered and not comparable, so they are
  left out when any mounted ride exists.
- `pointsPerRide` is cells plus scored reports, averaged over
  `scoredRides`. It is `null` when sharing is off.

**`events`**: one entry per kind, in this order: hard brakes, close
calls, built-in logged kinds, then the rider's own labels.
- `key` is `hard-brake`, `close-call`, `other:<kind>` (for example
  `other:blocked-lane`) or `custom:<label>`.
- `ridesCounted` is the number of rides recorded after the app could
  log that kind: brake detection had run, or the ride carried a
  close-call or logged-event array. Rates use it, so older rides don't
  understate them.
- `perRide` is `total / ridesCounted`, and `share` is
  `ridesWith / ridesCounted`. Both are `null` when `ridesCounted` is 0.
- Hard brakes tagged `error` (a false trigger) are not counted.
  `excluded` says how many were left out, and is absent when none.
- `breakdown` holds the tags: Safety, Other or Not tagged for brakes;
  Vehicle, Bike, Pedestrian or Not tagged for close calls. It is empty
  for logged events.

**`along`**: positions measured from the route's start. It is `null`
when no ride has synced or the track is under 100 m.
- Distance is measured along one representative ride: the ride of most
  typical length among the latest 30.
- `bins` cuts the route into about 150 equal stretches of `binM`
  meters. `bumpiness` is the mean over the latest `sampleRides` mounted
  rides (moving samples only), and `null` where none has data.
  `lat`/`lon` is the stretch's midpoint.
- `events[].ridesPerBin[i]` is how many rides had that event in stretch
  `i`; `eventsPerBin[i]` is the raw count. Both arrays are as long as
  `bins`. Events count **every** ride, not just the latest 30. Kinds
  included: hard brakes, close calls, built-in kinds, and the rider's
  three most-used labels.
- `hotspots` lists up to five places per kind where the event happened
  on at least two rides within 100 m, busiest first. `rides` of
  `ridesCounted` is the headline ("blocked on 10 of 70 rides").
- An event more than 60 m from the track is in `events[].total` but not
  in `along`.

**`rides`**: every synced ride on the route, oldest first. `points` is
cells plus scored reports. `otherReports` is every logged event that
isn't a blocked lane.

## Notes

- **Private.** This is the rider's own data, including their custom
  labels and the route's coordinates. Don't share it anywhere another
  account could see.
- **`statsVersion`** goes up if a field changes meaning. New fields may
  appear without a bump.
- **Web page for reference:** `https://bumpyride.me/routes/{routeId}`
  shows the same numbers. It has a typical-ride summary, the event
  table, a bumpiness profile with an event strip per kind, a map and
  the hotspot list.

## Verified (2026-12-15, local prod build)

On the 380-ride reference library's "To work" (96 synced rides) and
"Home" (93) routes:

- **Numbers:** every total, rate, median and per-ride count matches
  independent SQL (57 checks).
- **Privacy:** another account gets 404. A route that lists someone
  else's ride ids shows none of their rides, events or track.
- **Cache:** the bumpiness profile is recomputed when one of the latest
  30 rides changes, and dropped when the route is removed or the rider
  clears their data.
