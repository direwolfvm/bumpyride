# Web handoff: paired routes (the same trip in both directions)

**iOS side: built** (v3.0 T4, `docs/ROUTES.md` › "Pairs"). The app can
pair two routes that run opposite ways, the ride in and the ride home,
and show one, the other, or both together. This is what bumpyride.me
needs to do for it. Checked against `main` at `f80c56e` (PR 109), run
locally.

Four asks, in the order the app needs them:

1. Stop refusing a route that has no `reference`. This is a bug today.
2. Check the pair link on `PUT /api/me/routes`.
3. Statistics for a pair's two routes together.
4. Show pairs on the website.

Please answer the way the last two went: a `docs/ROUTE_PAIRS_IOS_HANDOFF.md`
in this repo with the final contract. The shapes in ask 3 are a
proposal; change what doesn't suit the code and say what you changed.

## What the app sends now

One new optional key on a route object:

```json
{ "id": "A…", "name": "To work", "pairedRouteID": "B…", "…": "…" }
{ "id": "B…", "name": "Home",    "pairedRouteID": "A…", "…": "…" }
```

- A pair is two routes that each name the other. A route has at most
  one partner. The key is absent when a route isn't paired.
- Ids are uppercase as elsewhere; compare case-insensitively.
- A pair is still two routes. Rides never move between them, and each
  keeps its own name, `reference` and ride list.
- The app only pairs routes whose ends are swapped (each starts within
  400 m of where the other ends). The paths in between can differ: the
  way home is often on other streets.
- Order: wherever a pair is shown, the app puts the older route first
  (`createdAt`, then `id` as an uppercase string). Using the same order
  on the website keeps the two in step.

The server already stores this key, because it keeps keys it doesn't
know: a paired routes file round trips identical through `main` today,
and a second device receives the pair. Nothing has to ship before the
app does for pairing itself to sync.

## 1. A route without a `reference` is refused (bug)

The app lets a rider make a route from a ride too short to have a path
(under 800 m, or under 20 fixes). That route is saved with no
`reference` key. `routeSchema` requires `reference`, so the whole `PUT`
fails with 400, and from then on none of that rider's routes sync until
they delete the short one. Confirmed against `main`: the app's client
gets a validation failure for a routes file with one such route in it.

Ask: make `reference` optional in `routeSchema`. Nothing on the server
reads it. A route without one simply has no path of its own; its rides
and statistics work as for any other.

## 2. Check the link on `PUT /api/me/routes`

Today a link held by only one route is accepted and stored. Please
refuse, with the existing 400 `problems` list, a body where:

| Rule | |
|---|---|
| `pairedRouteID` | optional; a UUID in any case (treat `null` as absent) |
| It names | another route in the same body, not the route itself |
| It is mutual | the named route's `pairedRouteID` is this route's `id` |

Whether two routes really run opposite ways is the app's judgment; the
server doesn't need to check geometry.

The app never sends a link that breaks these rules (its merge drops any
link not held by both routes before writing; 1,200 rounds of random
two-device changes against a stand-in server enforcing exactly this
table produced no refused write), so this is a guard, not a behaviour
change for it.

Clearing data and deleting the account need nothing new: the link is
part of the route.

## 3. Statistics for both directions together

The app's route page has a switch: one route, the other, or Both. For
one route it uses `GET /api/me/routes/{id}/stats` as now. For Both it
needs one answer about the two routes' rides together, from the same
code that feeds the website, so the two can't disagree.

### Proposed request

```
GET /api/me/routes/{id}/stats?pair=1
```

- `{id}` is either route of the pair; the answer is the same for both.
- 404 as today when the route isn't the caller's, and also when it
  isn't paired (the app then shows no server sections).
- Without `pair=1` nothing changes.

### Proposed answer

The single-route shape, computed over both routes' rides, with these
additions. Everything not listed means what it means today.

```jsonc
{
  "statsVersion": 1,
  "scope": "pair",

  // The two routes, older first. directions[0] is also the route that
  // "distance from the start" is measured along.
  "directions": [
    { "route":   { "id": "A…", "name": "To work", "ridesListed": 102, "ridesSynced": 96 },
      "typical": { /* exactly today's `typical`, for this route alone */ } },
    { "route":   { "id": "B…", "name": "Home", "ridesListed": 95, "ridesSynced": 90 },
      "typical": { /* … */ } }
  ],

  "route":   { /* today's fields over both: ridesListed and ridesSynced summed,
                  first and last ride of either; id and name of directions[0] */ },
  "typical": { /* over all rides of both */ },
  "totals":  { /* over all rides of both */ },

  "events": [
    { /* today's fields, over all rides of both */
      "byRoute": [ { "routeId": "A…", "total": 31, "ridesWith": 20, "ridesCounted": 96 },
                   { "routeId": "B…", "total": 21, "ridesWith": 15, "ridesCounted": 90 } ] }
  ],

  "along": {
    "axisRouteId": "A…",
    /* lengthM, binM, sampleRides, bins, events: as today, along the
       axis route, from both directions' rides */
    "hotspots": [
      { /* today's fields, counting both directions */
        "byRoute": [ { "routeId": "A…", "rides": 9, "events": 10 },
                     { "routeId": "B…", "rides": 3, "events": 3 } ] }
    ],
    // Events too far from the shared line to place on it, e.g. on
    // streets only the way home uses.
    "unplaced": [ { "key": "hard-brake", "routeId": "B…", "events": 4 } ]
  },

  "rides": [ { /* today's fields */ "routeId": "A…" } ]
}
```

### What the app does with it

- **A typical ride:** each direction's time and speed side by side, from
  `directions[].typical`. Times differ by direction (hills, lights), so
  one combined median would describe neither.
- **What happens:** the combined totals and rates, with the split from
  `byRoute` ("31 to work, 21 home").
- **Along the route:** one profile, one map, one list of places, from
  `along`. The point of Both is that a corner where the rider brakes in
  both directions shows up as one place with both directions' rides
  behind it. What can't be placed on the shared line is reported from
  `unplaced`, with a pointer to that direction's own view, instead of
  being left out silently.

### Notes on `along`

- The two directions don't follow exactly the same streets. On real
  commute routes they shared 73% of their 150 m squares. Events and
  bumpiness from the other direction that are within today's snap
  distances of the axis track belong on it; the rest go to `unplaced`
  (events) or are left out (bumpiness).
- Bumpiness is positional, so both directions' recent rides can feed the
  same stretches. If mixing them is wrong for a reason I can't see from
  here (opposite sides of a divided road), say so and return it for the
  axis direction only.
- `ridesCounted` on a combined hotspot is the two routes' counts added.
- The profile cache is keyed by one route id today; a pair's profile has
  different inputs and needs its own entry.

## 4. Pairs on the website

Mirror the app, read-only as now:

- **Routes list:** a pair is one row, both names with "⇄" between, both
  routes' rides counted together.
- **Route page:** a paired route's page gets the same three-way switch:
  this route, the other, both. Both shows the combined statistics above;
  each direction's own page is unchanged apart from the switch.
- **A ride's page** keeps linking to its own route.

## Verified on the iOS side (2026-12-15)

Against `main` at `f80c56e`, run locally on a scratch database, through
the app's real `WebSyncClient`, with a copy of a real routes file (two
commute routes, about 100 rides each):

- pairing is sent, both links come back, and the whole routes file is
  returned identical;
- a second device receives the pair without writing; unpairing there
  travels back and leaves the first device byte-identical to where it
  started;
- two devices pairing the same route with different partners end the
  same, with one pair held by both its routes;
- `GET /api/me/routes/{id}/stats` still answers for a paired route;
- another account sees none of it;
- a link held by only one route is accepted today (ask 2);
- a route with no `reference` gets the whole file refused today (ask 1).

Not checked: production. Nothing was written to a real account.
