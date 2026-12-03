# BumpyRide Ride Schema

This document is the canonical wire-format specification for a BumpyRide ride record. The iOS app's on-disk storage format (one JSON file per ride at `<Documents>/Rides/<UUID>.json`) is identical to what a future server should expect to receive over the network.

Implementations in any language can target this spec without depending on the Swift source.

The Swift source of truth lives in [`BumpyRide/Models.swift`](../BumpyRide/Models.swift). The JSON keys are locked via explicit `CodingKeys`, so they will not silently change if a Swift property is renamed during a refactor.

## File-level conventions

| Aspect | Value |
|--------|-------|
| Encoding | UTF-8 JSON |
| Top-level | Single object — one ride per file/payload |
| Dates | ISO-8601 strings with timezone, e.g. `"2026-04-23T19:09:00Z"` |
| UUIDs | Uppercase canonical form, e.g. `"55E9B0BB-7CBE-4F23-9E0A-1D2C3F4A5B6C"` |
| Numbers | JSON numbers; coordinates and bumpiness are decimal, point counts are integer |
| Unknown fields | Consumers MUST ignore fields they don't recognize |
| Missing optional fields | Treat as the documented default; do not error |
| On-device file | `<UUID>.json`, or `<UUID>.json.xz` for rides older than two weeks (iOS v2.3). The `.xz` form is a standard xz stream of the identical JSON — `xz -d` or Python's `lzma` reads it. If both exist for one ride, the plain file is newer and wins. Wire payloads are always uncompressed JSON; this affects only files on disk. |

## Versioning

Each `Ride` carries a `schemaVersion` integer. The current emitted value is `3`. Records written before the field existed decode as `1` via the iOS `init(from:)` shim.

Consumers should be prepared to accept **`1`, `2`, and `3`** concurrently — old iOS installs that haven't updated continue to emit their original version, and edited / re-uploaded historical rides keep theirs.

### What's new in v3

Additive only — all new fields are optional and existing decoders that ignore unknown keys read v3 records without any code change.

- `RidePoint.horizontalAccel` (optional number, g-units): magnitude of user acceleration projected onto the plane perpendicular to gravity at sample time. Captures braking, accelerating, and cornering independently of phone orientation. Used by the iOS `BrakeEventDetector` as a refinement signal layered on top of GPS speed derivative.
- `Ride.brakeEvents` (optional array of `BrakeEvent`): sparse list of hard-braking events detected post-hoc on the saved points. `null` means detection hasn't run yet (legacy rides queued for auto-reprocessing on next launch); `[]` means it ran and found nothing.
- `Ride.closeCallEvents` (optional array of `CloseCall`): sparse list of user-reported close calls captured by the rider tapping the "Log close call" button during recording. `null` means the ride predates the feature (no backfill is possible — the data wasn't capturable); `[]` means the feature was available but no calls were logged. Both render as "no close calls."

### What's different between v1 and v2

The semantics of `accelWindow` and `bumpiness` differ depending on the recording-time pocket-mode setting:

| Version | `accelWindow` content | `bumpiness` |
|---|---|---|
| `1`, `pocketMode == true` | post-3 Hz-HPF vertical samples (cadence band stripped at record time) | RMS of the last 1 s of the same post-HPF signal |
| `1`, `pocketMode != true` | raw vertical samples | RMS of the last 1 s of raw |
| `2`, **any pocketMode** | **always raw vertical samples** | for `pocketMode == true`: RMS of the same window passed through a 3 Hz HPF at save time; for `pocketMode != true`: RMS of the raw window |

So in v2, the `accelWindow` always represents what the sensor actually saw, regardless of the user's pocket-mode tag, and `bumpiness` is a derived value that consumes the appropriate slice of frequency spectrum based on the tag. This lets the user retag a ride later in either direction without information loss — re-running `Ride.reprocessedWithPocketHPF()` or `Ride.reprocessedAsMounted()` on iOS recomputes `bumpiness` correctly from the preserved raw window.

For aggregation on the server side, this distinction mostly doesn't matter: the server reads `bumpiness` directly and applies the per-user `pocketGain` from `/api/me/calibration`. The `accelWindow` value is stored but not currently used in any server-side calculation.

Non-breaking additions (adding a new optional field, adding a new enum case) do NOT bump `schemaVersion`. Consumers should be tolerant of fields they don't recognize.

### Additive fields since v3

- `Ride.healthKitWorkoutUUID` (optional UUID string, iOS v1.5): the local HKWorkout UUID for the ride if it has been exported to Apple Health. Device-local; not meaningful to a server or any other device. Server should store opaquely and round-trip on restore without interpreting.
- `BrakeEvent.category` (optional string, iOS v1.7): user-supplied classification of the brake event. One of `safety`, `other`, `error`, `unknown`. See the BrakeEvent table for null semantics.
- `CloseCall.category` (optional string, iOS v1.7): user-supplied classification of the close call. One of `vehicle`, `bike`, `pedestrian`. See the CloseCall table for null semantics.
- `Ride.otherEvents` (optional array of `OtherEvent`, iOS v2.0): sparse list of user-reported "other" events (Blocked Lane + rider-defined custom kinds). `null` = ride predates the feature; `[]` = feature available, nothing logged. See the OtherEvent table — **note the `isCustom` privacy rule**.
- `Ride.editedAt` (optional ISO-8601 date, iOS v2.0): when the ride's content was last edited by the user (trim, split, rename). `null` = never edited. Conflict-ordering hook for multi-client editing — see `RIDE_EDIT_WEB_HANDOFF.md`.
- `Ride.weatherSamples` (optional array of `WeatherSample`, iOS v2.3): the WeatherKit readings the live weather chip used while recording. `null` = ride predates the feature (and the key is **omitted**, so existing rides keep their exact bytes and content hash); `[]` = feature present, no fetch succeeded. Used server-side for weather achievements — see `WEATHER_IOS_HANDOFF.md`.

## `Ride` object

The top-level object.

| Field | Type | Required | Notes |
|-------|------|----------|-------|
| `schemaVersion` | integer | no¹ | Wire-format version. New rides emit `3`; legacy on-disk records are `1` or `2`. Missing → treat as `1`. |
| `id` | UUID string | yes | Stable identity. Persists across edits (trim/split changes the second half's id). |
| `title` | string | yes | Human-readable. Default for new rides: `"Ride <date>"`. User-editable. |
| `startedAt` | ISO-8601 date | yes | When recording began (or, after a trim, the timestamp of the first kept point). |
| `endedAt` | ISO-8601 date | yes | When recording ended. `endedAt >= startedAt`. |
| `points` | array of `RidePoint` | yes | Ordered chronologically. May be empty for a discarded recording, but typically ≥1 element. |
| `pocketMode` | boolean | no² | `true` = phone was on the rider's body; `false` = phone was on a fixed bike mount; `null`/missing = mode not determined (legacy or undecided). Set at save time by `MountStyleDetector`, user-overridable. See the "Versioning" section for what this affects in `accelWindow` and `bumpiness`. |
| `brakeEvents` | array of `BrakeEvent` | no³ | Sparse list of hard-braking events detected post-hoc on this ride. Added in v3. `null`/missing = detection hasn't run yet (legacy rides queued for auto-reprocessing); `[]` = ran and found nothing. |
| `closeCallEvents` | array of `CloseCall` | no⁵ | Sparse list of user-reported close calls captured by tapping the "Log close call" button during recording. Added in v3. `null`/missing = ride predates the feature (no backfill possible); `[]` = feature available but nothing logged. |
| `otherEvents` | array of `OtherEvent` | no⁵ | Added in iOS v2.0. Sparse list of user-reported "other" events (built-in kinds like `blocked-lane`, plus rider-defined custom kinds). Same null semantics as `closeCallEvents`. |
| `weatherSamples` | array of `WeatherSample` | no⁵ | Added in iOS v2.3. WeatherKit readings used during recording, in time order, one per distinct `timestamp`, at most 500. Same null semantics as `closeCallEvents`. Trim keeps the readings inside the new span plus the last one before it; split does the same for each half, so unlike events the halves may share one reading. |
| `healthKitWorkoutUUID` | UUID string | no⁶ | Added in iOS v1.5. **Device-local**: the UUID of the `HKWorkout` we wrote to Apple Health on the iOS device that exported this ride. Only meaningful to the HealthKit store on that specific device; a server or a different device should treat it as opaque (round-trip it on storage but do not interpret). Used by the iOS app as a fast-path hint for the "✓ In Apple Health" badge; ground truth is always re-checked via `HKMetadataKeyExternalUUID == Ride.id` on the local HealthKit store. |

¹ Default: `1` for records lacking the field. ² Default: `null` (unknown). ³ Default: `null` (not detected). ⁵ Default: `null` (predates feature). ⁶ Default: `null` (not exported on this device).

### Derived values (NOT in the wire format)

The iOS app computes these on the fly; do not emit them:

- `duration` = `endedAt - startedAt`
- `distanceMeters` = sum of great-circle distances between consecutive `points` (`CLLocation.distance` in iOS)
- `maxBumpiness` / `averageBumpiness` = aggregates over `points[*].bumpiness`

A server doing aggregation may want to compute its own versions and store them.

## `RidePoint` object

One entry per emitted sample. The iOS app emits a sample each time CoreLocation reports the device has moved at least 3 m (≈10 ft) since the previous point — so spacing varies with rider speed.

| Field | Type | Required | Notes |
|-------|------|----------|-------|
| `id` | UUID string | yes | Stable per-point id, distinct from `Ride.id`. |
| `timestamp` | ISO-8601 date | yes | CoreLocation fix timestamp. Monotonically non-decreasing within a ride. |
| `latitude` | number | yes | Degrees, WGS-84. Range `[-90, 90]`. |
| `longitude` | number | yes | Degrees, WGS-84. Range `[-180, 180]`. |
| `speed` | number | yes | Meters per second. Always `>= 0` (CoreLocation's `-1` "unknown" is clamped to `0` on emit). |
| `bumpiness` | number | yes | RMS of vertical acceleration over the trailing 1.0 s window. Units: g (1 g ≈ 9.81 m/s²). Always `>= 0`. Typical observed range on a road bike: `0.05`–`2.5`. |
| `accelWindow` | array of numbers | yes | Recent vertical-acceleration samples used to redraw the seismograph in playback. See "accelWindow encoding" below. |
| `horizontalAccel` | number | no⁴ | Added in v3. Magnitude of user acceleration projected onto the horizontal plane (the plane perpendicular to gravity at sample time), in g-units. Captures braking, accelerating, and cornering independent of phone orientation. `null`/missing on v1/v2 records, and on v3 points sampled before the motion stream produced its first reading. |

⁴ Default: `null` (not captured at sample time).

## `BrakeEvent` object

Sparse — emitted by the iOS `BrakeEventDetector` post-hoc at ride save time. A typical ride has 0–10 events. Added in `schemaVersion 3`.

| Field | Type | Required | Notes |
|-------|------|----------|-------|
| `id` | UUID string | yes | Stable per-event id. |
| `timestamp` | ISO-8601 date | yes | Time of peak deceleration during the event. |
| `latitude` | number | yes | Location at the peak. WGS-84. |
| `longitude` | number | yes | Location at the peak. WGS-84. |
| `peakDecelerationMPS2` | number | yes | Peak rate of speed reduction, m/s² (positive = slowing). Typical threshold: detector flags events sustained above ≈2.5 m/s² (0.25g). |
| `durationSeconds` | number | yes | How long the rate stayed above the detector's threshold. |
| `category` | string | no⁷ | Added in v1.7. User-supplied classification of the brake. One of `safety`, `other`, `error`, `unknown`. `null`/missing on legacy events and on freshly-detected events whose live categorization modal timed out untouched. |

## `CloseCall` object

Sparse — captured live when the rider taps the "Log close call" button during recording. A typical ride has 0–5 events. Added in `schemaVersion 3`.

| Field | Type | Required | Notes |
|-------|------|----------|-------|
| `id` | UUID string | yes | Stable per-event id. |
| `timestamp` | ISO-8601 date | yes | Time of the tap (from `Date()`, ride-local). |
| `latitude` | number | yes | Location at the moment of the tap. WGS-84. |
| `longitude` | number | yes | Location at the moment of the tap. WGS-84. |
| `category` | string | no⁸ | Added in v1.7. User-supplied classification. One of `vehicle`, `bike`, `pedestrian`. Default at tap-time is `vehicle` if the user dismisses the categorization modal. `null`/missing on legacy close calls recorded before v1.7.

No severity or notes fields in the v1.0 of this feature. The design goal is one-handed, no-look tap-to-log while riding; richer metadata can be added later if the in-ride interaction model evolves.

## `WeatherSample` object

One WeatherKit observation. Added in iOS v2.3; full server contract in `WEATHER_IOS_HANDOFF.md`. No extra WeatherKit calls are made to produce these — they are the readings the live weather chip already fetched (15 min / 2 mi freshness gate), plus a still-fresh cached reading at ride start.

| Field | Type | Required | Notes |
|-------|------|----------|-------|
| `timestamp` | ISO-8601 date | yes | When the observation applies (`CurrentWeather.date`), not when it was fetched. May precede `Ride.startedAt` for a reading cached before the ride began. |
| `temperatureC` | number | yes | °C. |
| `apparentTemperatureC` | number | yes | Feels-like, °C. |
| `windSpeedMps` | number | yes | m/s — same unit as `RidePoint.speed`. |
| `windDirectionDeg` | number | yes | Compass degrees the wind blows **from** (WeatherKit's convention). |
| `windGustMps` | number | no | m/s. Omitted when WeatherKit reports none. |
| `condition` | string | yes | `WeatherCondition` raw value verbatim (`clear`, `drizzle`, `rain`, …). An open set. |

Readings outside the server's bounds (non-finite; temperatures outside −80…70 °C; wind outside 0…120 m/s; direction outside 0…360) are dropped on device rather than sent. Not crash-journaled: a ride recovered after a force-quit carries `null`, not `[]`.

## `OtherEvent` object

Sparse — captured live when the rider taps "Log Event" during recording and picks a kind. Added as an additive field in iOS v2.0. Full server-side contract in `OTHER_EVENTS_WEB_HANDOFF.md`.

| Field | Type | Required | Notes |
|-------|------|----------|-------|
| `id` | UUID string | yes | Stable per-event id. |
| `timestamp` | ISO-8601 date | yes | Time of the tap. |
| `latitude` | number | yes | Location at the moment of the tap. WGS-84. |
| `longitude` | number | yes | Location at the moment of the tap. WGS-84. |
| `kind` | string | yes | For built-in events: a stable registry identifier (`blocked-lane` is the only one at launch; the registry is append-only, identifiers never renamed). For custom events: the rider's label verbatim. |
| `isCustom` | boolean | yes | **Privacy switch.** `false` = built-in registry kind → community data, eligible for public map layers (same as close calls). `true` = rider-defined → private to the owning account; must NEVER appear in public tiles or any cross-account surface. Servers key on this flag, not on registry membership, so they don't need to track the registry to enforce privacy. |

### `accelWindow` encoding

- **Units:** g, signed (positive = upward in world frame).
- **Source:** scalar projection of `CMDeviceMotion.userAcceleration` onto the gravity unit vector.
  - In `schemaVersion 2`: **always raw** — no filtering at record time.
  - In `schemaVersion 1` with `pocketMode == true`: the raw signal was passed through a 3 Hz Butterworth HPF before storage.
  - In `schemaVersion 1` with `pocketMode != true`: raw (same as v2).
- **Order:** chronological, oldest-first / most-recent-last.
- **Length:** typically `250` (5 s × 50 Hz sample rate). May be shorter (`< 250`) at the very start of a ride, before the ring buffer has filled. Server consumers should not assume a fixed length.
- **Values:** finite numbers, typically in `[-1.5, 1.5]`. Outliers may exceed this — do not clamp on ingest.

This array is intentionally redundant with `bumpiness`. It exists so playback can redraw the seismograph waveform at any scrubbed point in a saved ride, and so the iOS app can retroactively recompute `bumpiness` if the user retags the ride (in v2, the raw signal is preserved, so retag in either direction is lossless).

## Sample

See [`sample-ride.json`](./sample-ride.json) for a minimal but representative example a server-side parser can use as a fixture.

## Forward-compatibility expectations for consumers

A server / aggregator implementation that accepts data from multiple iOS-app versions should:

1. **Always check `schemaVersion`.** Refuse versions you don't know how to read. Don't silently accept v2 records if you only understand v1.
2. **Tolerate missing optional fields.** `pocketMode` may be absent. Future versions may add more optional fields.
3. **Ignore unknown fields.** Forward-compat freebie — a client one version ahead may include keys you've never seen.
4. **Validate ranges but be permissive.** A bumpiness of `5.0 g` is plausible for an extreme pothole; a latitude of `100` is corrupt data and should be rejected.
5. **Treat `Ride.id` as the dedup key for re-uploads.** A given UUID names the same logical ride forever; receiving it twice should be idempotent.
