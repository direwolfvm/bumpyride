# iOS handoff: save ride weather (for weather achievements)

**Status: web side built**, landing with bumpyride-web PR #105.
Once that deploys, the server accepts, stores and round-trips the field
described here and awards the achievements below.

**Ship order: web first.** If an app that sends `weatherSamples`
reaches a server that predates the field, the server silently drops the
readings. The ride's content hash still matches, so the app never
re-sends them, and those rides lose their weather for good. Ship the
iOS change only after the web change is live.

## Mixed app versions

Riders won't all upgrade at once, so the server is built for a mix:

- **Apps that don't save weather** keep working exactly as before.
  Their rides have no readings and earn no weather achievements.
- **An older app re-uploading a ride a newer app recorded** (a rename,
  a second device, an on-device trim) sends no `weatherSamples`. The
  server keeps the stored readings and re-measures the ride against its
  new track.
- **Restore** includes `weatherSamples` only for rides that carried it.
  Older apps ignore the unknown key.
- **A bad reading never fails a sync.** Readings that don't parse are
  dropped and the rest of the ride is stored. This covers out-of-range
  values, missing fields, and a `weatherSamples` value that isn't an
  array (treated as omitted). Extra keys inside a reading are ignored.
- **Unknown `condition` values** are stored verbatim but don't count
  toward weather achievements until the server learns them.
- **New achievements** arrive in the existing `/api/me/achievements`
  registry under a new `"weather"` category. Current apps already show
  unknown categories in their own section with a default icon.

## The ask

Save the WeatherKit readings that the live weather chip already fetches
during recording into the ride JSON. **No new WeatherKit calls**: keep
the current freshness gate (15 min or 2 mi). Each successful
observation used while recording becomes one entry.

The server uses these readings to award weather achievements (below).
Nothing else changes on iOS: the new achievements arrive in the
existing `/api/me/achievements` registry and sync responses, which iOS
already renders generically.

## Wire format

New optional top-level ride field, additive on `schemaVersion` 3 (no
version bump):

```json
"weatherSamples": [
  {
    "timestamp": "2026-12-02T12:30:00Z",
    "temperatureC": 3.1,
    "apparentTemperatureC": -0.4,
    "windSpeedMps": 4.2,
    "windDirectionDeg": 310.0,
    "windGustMps": 7.5,
    "condition": "drizzle"
  }
]
```

| Field | Type | Required | Notes |
|---|---|---|---|
| `timestamp` | ISO 8601 | yes | `CurrentWeather.date`: when the observation applies, **not** when it was fetched |
| `temperatureC` | number | yes | `temperature`, in °C |
| `apparentTemperatureC` | number | yes | `apparentTemperature` (feels-like), in °C |
| `windSpeedMps` | number | yes | `wind.speed`, in m/s (same unit as `RidePoint.speed`) |
| `windDirectionDeg` | number | yes | `wind.direction` in compass degrees, the direction the wind comes **from**. This is Apple's convention, the same one `WindRelation` uses. |
| `windGustMps` | number | no | `wind.gust`, in m/s; null or missing when WeatherKit has none |
| `condition` | string | yes | `WeatherCondition` raw value, verbatim (`clear`, `drizzle`, `rain`, `heavyRain`, `snow`, `thunderstorms`, ...). This is an open set: the server stores whatever it gets and treats values it doesn't know as "does not count" |

Same three states as `closeCallEvents`:

- **omitted / null**: the ride predates the feature
- **`[]`**: feature present, but no fetch succeeded during the ride
  (e.g. WeatherKit failed). The server awards nothing.
- **`[...]`**: the readings, in time order, one per distinct `timestamp`

Rules:

- **Start of ride.** If the coordinator already holds an observation
  that is still fresh when recording starts, include it, so short rides
  get at least one reading.
- **Trim / split on device.** Keep the readings whose `timestamp` falls
  inside the new ride's span. Also keep the last reading before the new
  start, since it still describes the weather at that point.
- **Bounds the server will enforce:**
  - at most 500 readings per ride
  - all numbers finite
  - temperatures −80 to 70 °C
  - wind 0 to 120 m/s
  - direction 0 to 360

## What the server does with it

For every moving stretch of the ride (≥ 1 m/s), the server takes the
nearest reading in time and works out:

- **feels-like temperature**, from `apparentTemperatureC`
- **head-on wind**: `windSpeed × cos(windDirection − heading)`. This is
  positive for a headwind and negative for a tailwind. A strong
  crosswind counts as neither, which is stricter than the chip's ±60°
  label.

Achievements (100 / 200 / 400 points, like the existing ones):

| Achievement | Kind | Counts | Rungs / tiers |
|---|---|---|---|
| Frost Line | lifetime ladder | miles at feels-like ≤ 40 °F | 25 / 100 / 250 / 500 / 1,000 mi |
| Dog Days | lifetime ladder | miles at feels-like 86–100 °F | 25 / 100 / 250 / 500 / 1,000 mi |
| Into the Wind | lifetime ladder | miles into a head-on wind of 8+ mph | 10 / 25 / 50 / 100 / 250 mi |
| Wind at Your Back | lifetime ladder | miles with a tailwind of 8+ mph | 10 / 25 / 50 / 100 mi |
| All-Weather | one-time | first rung of all four ladders | 400 |
| Gale Force | per ride | at least 2 mi into a head-on wind of 6 / 8 / 10 mph | 100 / 200 / 400 |

Guardrails. These achievements reward riding in a band of conditions,
never severity:

- There is no extra for colder or hotter.
- Nothing counts above 100 °F feels-like.
- Nothing counts in rain, heavy rain, snow, sleet, hail, freezing
  drizzle or rain, or thunderstorms. Drizzle does count.

The thresholds were calibrated against 353 real rides (Apr–Dec 2026, DC)
and last winter's weather.

## Things to check on the iOS side

- **WeatherKit token failure** (`WEATHERKIT_SUPPORT.md`). Until fetches
  succeed on device, every ride will carry `[]` and earn nothing.
- **WeatherKit terms.** Confirm they allow sending observations to our
  server and showing them on the web. If the web displays ride weather,
  it must show the Apple Weather attribution there too.
- **App privacy policy** should say that ride weather readings upload
  with the ride. The website policy is updated on the web side.
