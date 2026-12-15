# iOS handoff: syncing routes with bumpyride.me

**Web side: built** (bumpyride-web PR "Routes on bumpyride.me"). This is
the contract for the iOS half of `docs/ROUTES.md`'s "if bumpyride.me
wants routes" section. Ship the iOS sync only after the web change is
deployed; until then the endpoints below return 404.

## What the website does with routes

Shows them, read-only. Routes are made and edited in the app; the site
never changes one.

- **Rides › By route** (`/routes`) lists routes, busiest first, plus
  "Not on a route".
- **A route's page** (`/routes/{id}`) has totals, a ride-by-ride chart
  (points, bumpiness, time, reports) and one row per ride.
- **A ride's page** links to its route.

Points on those pages are cells plus scored reports, the same as the
app's "earned" since v2.3 S1.

Routes are **private to the account**. They never reach a public surface.
Clearing server data or deleting the account removes them, including
when the rider keeps their rides on the public map.

## Endpoints

All take the existing bearer token (`Authorization: Bearer br_…`).

### `GET /api/me/routes`

Returns the routes array: the same shape as `routes.json`, in the order
it was sent.

- `ETag: "<version>"` on every response. Version `"0"` means nothing has
  ever been sent.
- Send `If-None-Match: "<version>"` to get `304 Not Modified` when
  nothing changed.

### `PUT /api/me/routes`

The body is the whole `routes.json` array. It **replaces** the account's
routes.

- Send `If-Match: "<the version you last saw>"`.
  - **200** `{ "version": 6, "routeCount": 2 }`, with `ETag: "6"`.
  - **412** `{ "error": …, "version": 7 }`, with `ETag: "7"`: another
    device wrote first. GET, apply your merge rule, and PUT again with
    the new version.
  - `If-Match` takes the `ETag` value as given (`"6"`) or the bare
    number (`6`).
- Without `If-Match` (or with `If-Match: *`) the write is unconditional.
  Use that only when overwriting is what you mean.

Suggested client flow:

- **After any route change:** PUT with `If-Match`.
- **On launch or foreground:** GET with `If-None-Match`, and apply the
  result if it isn't a 304.
- **After a reinstall with no iCloud:** GET restores the routes.
- **After the rider clears server data:** the version resets to `"0"`,
  so the next PUT with an old tag gets a 412. The following GET returns
  `[]`. Whether to re-upload the phone's routes then is the app's call;
  the phone still has them.

### `POST /api/rides/scores` (batch points for the route page)

Replaces one `GET /api/rides/{id}/score` call per ride.

```
POST /api/rides/scores
{ "rideIds": ["UUID", "..."] }                    1–500 ids, any case

200 { "scores":  [ { …exactly the shape of GET /api/rides/{id}/score… } ],
      "missing": ["uuid", "..."] }
```

- `scores` follows request order, with duplicates removed.
- `rideId` comes back lowercase.
- `missing` holds rides the server doesn't have, and rides that belong
  to someone else. They are indistinguishable on purpose.
- Over 500 ids, or an empty list, is a 400.

## Validation

A `PUT` that fails validation changes nothing and returns 400 with the
reasons: `issues` for shape errors, `problems` for the rules below.

| Rule | Limit |
|---|---|
| Body size | 5 MB (413 over it) |
| Routes | at most 500 |
| `id`, every `rideIDs` entry | UUID, any case |
| Route ids | unique (case-insensitive) |
| A ride | on at most one route, listed once |
| `name` | 1–100 characters, not blank |
| `createdAt` | ISO 8601 with offset |
| `rideIDs` per route | at most 10,000 |
| `reference` | lat/lon in range, `lengthMeters` ≥ 0, `cells` integers (at most 20,000) |

## What comes back

- **Unchanged:** route objects come back as sent. Unknown keys a newer
  app adds, on the route or inside `reference`, are kept. Ids keep their
  case, and `createdAt` is the exact string sent.
- **Normalised JSON:** key order may differ from `routes.json`'s sorted
  order, and a whole-number double loses its `.0` (`12650.0` comes back
  as `12650`). `JSONDecoder` reads both.
- **Unsynced rides:** `rideIDs` may name rides the server doesn't have
  (not synced yet, or local-only). They are kept, and the route page says
  how many are still on the phone.

## Verified (2026-12-14, local prod build)

- **Real routes:** two routes built from the 380-ride library with
  `RouteSignature`'s rule. "To work" (102 rides) and "Home" (98) round
  trip exactly.
- **Versions:** current `If-None-Match` returns 304; a stale `If-Match`
  returns 412 with the current tag; a correct one bumps the version.
- **Validation:** every rule above is rejected without changing stored
  routes.
- **Privacy:** no token returns 401; another account sees only its own
  routes. Clear-data (all three modes) and delete-account remove routes.
- **Batch scores:** every entry equals the single endpoint, and missing
  or foreign ids land in `missing`.
- **Pages:** the list, a route page with 96 synced rides plus 6 unsynced,
  the off-route ride list, and the ride page link all render.
