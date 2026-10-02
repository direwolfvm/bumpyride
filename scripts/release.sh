#!/usr/bin/env bash
# Archive BumpyRide and export a Store-signed IPA.
#
#   scripts/release.sh            # archive + export to build/
#   scripts/release.sh --upload   # also upload to App Store Connect
#
# Upload needs ASC_KEY_ID and ASC_ISSUER_ID, and the .p8 at
# ~/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8 (where altool looks).
set -euo pipefail

cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

VERSION=$(xcodebuild -scheme BumpyRide -configuration Release -showBuildSettings 2>/dev/null \
  | awk -F' = ' '/ MARKETING_VERSION /{print $2}' | head -1)
BUILD=$(xcodebuild -scheme BumpyRide -configuration Release -showBuildSettings 2>/dev/null \
  | awk -F' = ' '/ CURRENT_PROJECT_VERSION /{print $2}' | head -1)
echo "BumpyRide $VERSION ($BUILD)"

ARCHIVE="build/BumpyRide-$VERSION.xcarchive"
EXPORT="build/export-$VERSION"
rm -rf "$ARCHIVE" "$EXPORT"
mkdir -p build

cat > build/ExportOptions.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>teamID</key><string>LAKT4757H4</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
  <key>destination</key><string>export</string>
</dict>
</plist>
PLIST

echo "==> archiving"
xcodebuild -scheme BumpyRide -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" archive | tail -3

echo "==> exporting"
xcodebuild -exportArchive -archivePath "$ARCHIVE" \
  -exportOptionsPlist build/ExportOptions.plist -exportPath "$EXPORT" | tail -3

IPA="$EXPORT/BumpyRide.ipa"

# An archive signed "Apple Development" uploads fine and is then silently
# rejected by App Store Connect processing, which is a slow way to find out.
# Inspect the TOP-LEVEL app's profile: a glob over Payload/*.app also matches
# the watch app nested inside, and that is not the one that matters here.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
unzip -q -o "$IPA" -d "$WORK" 'Payload/*'
APPDIR=$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)
security cms -D -i "$APPDIR/embedded.mobileprovision" > "$WORK/prof.plist" 2>/dev/null
PROFILE=$(plutil -extract Name raw "$WORK/prof.plist" 2>/dev/null || echo '?')
GTA=$(plutil -extract Entitlements.get-task-allow raw "$WORK/prof.plist" 2>/dev/null || echo '?')
# Via a file, not a pipe: `awk … exit` closes the pipe, codesign takes
# SIGPIPE, and `set -o pipefail` then kills the script right here — after
# every value has already been computed correctly.
codesign -dvvv "$APPDIR" > "$WORK/codesign.txt" 2>&1
AUTH=$(awk -F'=' '/^Authority=/{print $2}' "$WORK/codesign.txt" | head -1)

echo "==> $IPA"
echo "    authority:      $AUTH"
echo "    profile:        $PROFILE"
echo "    get-task-allow: $GTA"
case "$AUTH" in
  "Apple Distribution"*) ;;
  *) echo "    ERROR: not signed with an Apple Distribution certificate." >&2; exit 1 ;;
esac
if [ "$GTA" != "false" ]; then
  echo "    ERROR: get-task-allow is $GTA — this is a development build, not a Store build." >&2
  exit 1
fi

if [ "${1:-}" = "--upload" ]; then
  : "${ASC_KEY_ID:?set ASC_KEY_ID}" "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"
  echo "==> uploading to App Store Connect"
  xcrun altool --upload-app -f "$IPA" -t ios \
    --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID"
  echo "Uploaded. Processing takes a few minutes; then:"
  echo "  node scripts/asc.mjs attach-build $BUILD"
fi
