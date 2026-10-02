# Releasing BumpyRide

Two scripts. `scripts/release.sh` makes the binary; `scripts/asc.mjs` fills in
App Store Connect. Adapted from the Rosemont Club kit — same Apple team
(`LAKT4757H4`), so the same App Store Connect API key works for both.

## What you need once

An App Store Connect API key (App Store Connect → Users and Access → Integrations
→ App Store Connect API). Three values:

| Env var | Where it comes from |
|---|---|
| `ASC_KEY_ID` | the key's ID, also in the `.p8` filename |
| `ASC_ISSUER_ID` | shown once at the top of the Integrations page |
| `ASC_KEY_PATH` | where you saved the `.p8` |

`xcrun altool` ignores `ASC_KEY_PATH` and looks only in
`~/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8`, so put a copy there.

## The release

Version and build live in `project.pbxproj` (`MARKETING_VERSION`,
`CURRENT_PROJECT_VERSION`) across all four configs — iOS and watch, Debug and
Release. Bump them together; the watch app must match or upload fails.

```sh
node scripts/asc.mjs check        # lengths vs App Store Connect's limits, no network
./scripts/release.sh              # archive + Store-signed IPA in build/
./scripts/release.sh --upload     # the same, then upload
node scripts/asc.mjs status       # wait for the build to finish processing
node scripts/asc.mjs metadata     # Description + What's New
node scripts/asc.mjs review       # App Review notes
node scripts/asc.mjs attach-build 33
ASC_CONFIRM=yes node scripts/asc.mjs submit
```

## Why it is shaped this way

**The release doc is the source of truth.** `asc.mjs` parses the three fenced
blocks out of `docs/RELEASE_v<version>.md` rather than holding its own copy of
the text. The review-notes block is budgeted against the 4,000-character limit
by hand and has historically had under 30 characters spare; a second copy in a
script would drift from it silently. `check` re-measures all three and refuses
to send anything that is over, which is cheaper than a failed PATCH halfway
through a release.

**It writes less than the Rosemont script does.** No name, subtitle, categories,
age rating, keywords, promotional text or URLs. BumpyRide is an established app
and those are already right in App Store Connect; a half-filled constant here
would quietly overwrite good data. Only the version's Description, What's New
and review notes are version-specific, so those are all it touches.

**`release.sh` checks the signature.** An archive signed "Apple Development"
exports and uploads happily, then fails in App Store Connect processing some
minutes later. The script reads the exported app's authority and its profile's
`get-task-allow` and stops if either says development. It deliberately inspects
the top-level `.app` — a glob over `Payload/*.app` also matches the watch app
nested inside, which carries its own profile.

Note that `security find-identity` does **not** list the Apple Distribution
certificate on this machine; Xcode manages it outside the default keychain
search list. An empty-looking identity list is not evidence that distribution
signing is unavailable — export and read the authority instead.

**`submit` is gated behind `ASC_CONFIRM=yes`.** Everything before it is editable
in App Store Connect afterwards. Submitting hands the build to Apple.
