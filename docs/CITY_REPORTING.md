# City reporting (v2.4 R1)

Link a BumpyRide report type (a close call, Blocked Lane, a custom kind such
as "Scooter") to a request type on a city reporting service. Logging that
report type inside the service's area then offers a real request to the city
with one tap, or sends it automatically, with everything filled in ahead of
time.

The first service is **Alex311 Reborn** (`alex311-reborn.com`), an
independent mirror of Alexandria, VA's 311 system that can file requests
with the City on a resident's behalf. Its API contract lives in its own repo
(`direwolfvm/alex311-visibility`): `docs/app-registry.md` for the form and
`dashboard/submit.py` for sign-in and filing. Its iOS app
(`direwolfvm/alex311-visibilit-ios`) is the reference client this was ported
from.

## How it works for the rider

1. **Settings › City Reporting.** Connect Alex311 Reborn with an emailed
   six-digit code (this creates the account if there isn't one). Enter the
   contact details the City asks for: name, email, phone.
2. **Set up a report.** Pick the report types that should produce it, pick
   the City's request type (suggested from what was picked: "Scooter" finds
   "Scooters and Dockless Mobility"), answer the City's questions once, and
   write the description. `[address]`, `[time]`, `[date]`, `[type]` and
   `[coordinates]` are filled in per report; date questions answer
   themselves with the time of the report.
3. **Ride.** Tapping a linked report type inside the service area shows
   "Report to Alexandria 311? **Send**" under the Undo banner for 20 s.
   Setups switched to automatic send 7 s after the tap instead, so Undo
   (5 s) always wins.
4. **After.** Anything not sent waits on the ride's summary and under
   Settings › City Reporting › Reports, with Send, Send all, and Dismiss.
   Sent reports show their status and the City's case number.

## Rules the code holds to

- **Nothing is sent that the rider didn't ask for.** A warning from the
  service (a likely repeat, a daily limit) is never accepted on the rider's
  behalf, in either mode: the report is held with the service's own words
  and a "Send anyway" button.
- **A report is filed once.** The service's handle for a prepared report is
  saved before it is sent. A retry, a lost response, or a relaunch sends or
  resumes that same report; it never prepares a second.
- **The service decides.** The app mirrors the form's rules so a setup is
  right when saved, and checks it with the server at save time, but every
  report is validated again by the server against the form it holds then.
- **Geofenced.** Outside a service's area nothing is offered. Alex311's area
  is the box its own form uses (lat 38.760–38.860, lon −77.170 to −77.020).
  The 14th Street Bridge and Gravelly Point are outside it.

## Where things live

`BumpyRide/CityReporting/`:

| File | What it is |
|---|---|
| `CityReportModels.swift` | Pure: the city's form as data, `CityFormLogic`, placeholders, setups, drafts, service area |
| `CityReportProvider.swift` | The protocol a reporting service implements, and its value types |
| `Alex311Client.swift` | The Alex311 HTTP API and Firebase REST sign-in |
| `Alex311Provider.swift` | Alex311 as a `CityReportProvider`: session, silent renewal, form cache, filing |
| `CityReportStore.swift` | Setups, contact, drafts, and the one pipeline that files |
| `CityReport*View*.swift`, `CityReportSetupEditor.swift` | Settings, sign-in, the editor, the ride-screen offer, the report lists |
| `CityReportingDebug.swift` | Debug-only screen hooks (below) |

`RideRecorder` exposes `onReportableEvent` / `onReportableEventUndone`;
`ContentView` wires them to the store. The recorder knows nothing else.

**Adding a city or another app** is a new `CityReportProvider` added to the
list in `ContentView`. Nothing above the protocol knows what an "attempt" or
a "registry" is.

## Things that are easy to get wrong

- **Sessions last 14 days.** The provider keeps Firebase's refresh token and
  buys a new session silently; without that, one-tap reporting would stop
  every two weeks. Offline is not signed out: a failed renewal for a
  transient reason keeps everything.
- **`whoami` answers 200 with `user: null`** for a dead session, and does
  not return the email. `restore()` renews on the null, and the label shown
  is the address signed in with.
- **The City's form changes without notice.** It is fetched and cached with
  its ETag; nothing about it is compiled in. An unknown `schema` disables
  new setups rather than guessing. A `hard_stop` rule with `when` blocks
  only on that path.
- **The daily and weekly limits are warnings, not refusals.** The server
  returns `review`, which the rider may acknowledge. Only `block` is final.
- **Storage.** Setups and drafts are in Application Support (never iCloud:
  a draft holds a location). Contact details, the session and the refresh
  token are in the Keychain, `AfterFirstUnlockThisDeviceOnly`, because
  reports go out with the phone locked in a pocket.
- **Close calls arrive twice**: at the tap, then again with a category. One
  draft per setup per event; an unsent draft picks up the category.

## Debug hooks (compiled out of Release)

- `BUMPYRIDE_ALEX311_URL` — point at a local copy of the backend.
- `BUMPYRIDE_ALEX311_SESSION` — a session minted on that copy (there is no
  email to sign in with locally). Never stored.
- `BUMPYRIDE_CITY_SCREEN=settings|signin|editor|picker|reports|ride` — open
  one screen at launch for screenshots.

## What was verified (2026-12-14)

- **Form logic**: replayed the Alex311 project's own parity fixture, 30 real
  request types and 180 answer sets with what its server said about each.
  0 disagreements.
- **Pipeline** against a stub service, 26 checks: nothing reaches the
  service until tapped; the geofence; Undo; warnings held in both modes and
  through Send all; "Send anyway" sends the same prepared report; a lost
  response and an offline retry never file twice; automatic waits out Undo;
  drafts survive a relaunch and pick up the case number.
- **The real client and provider against the real backend code**, run
  locally from `origin/main` with a scratch database and the City relay off:
  form download (109 types), setup validation, the City's address for a
  point, precheck, queue, status, and the server's own repeat rule producing
  the held → "Send anyway" path.
- **Screens** rendered in the simulator with the real form.

## Not verified

- **Sign-in.** The emailed-code flow and the silent renewal need a real
  email and the production Firebase tenant; neither ran here.
- **A real filing.** Nothing was sent to the City. The first real report is
  the rider's to send.
- **Taps.** The ride-screen offer was rendered, not tapped during a ride.
- Google and Apple sign-in, and photos on reports, are not built.
