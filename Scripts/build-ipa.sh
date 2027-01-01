#!/usr/bin/env bash
# Builds an UNSIGNED eLibrary.ipa (FlareStore or any sideloader signs it when you install).
set -uo pipefail
cd "$(dirname "$0")/.."

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
LOG=build-ipa.log

build() {   # $1 = spec, $2 = log
  rm -rf eLibrary.xcodeproj              # the build folder is kept (cached between runs) so only what changed is rebuilt
  xcodegen generate --spec "$1" || return 1
  xcodebuild \
    -project eLibrary.xcodeproj \
    -scheme eLibrary \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath build \
    -skipPackagePluginValidation -skipMacroValidation \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf SWIFT_COMPILATION_MODE=incremental \
    build 2>&1 | tee "$2"
  return ${PIPESTATUS[0]}
}

report() {
  {
    echo "## Build failed"
    echo ""
    echo "Copy the lines below and paste them to Claude. They are the first errors:"
    echo ""
    echo '```'
    grep -E "error:|fatal error|Resolve Package|could not resolve" "$1" | sort -u | head -40
    echo '```'
  } >> "$SUMMARY"
}

python3 Scripts/update-servers.py || true      # the plugin's current server lists

echo "::group::xcodebuild"
build project.yml "$LOG"
STATUS=$?
echo "::endgroup::"

# If only the RAR / 7-Zip libraries failed, build without them (CBR and CB7 then can't open; everything else works).
if [ "$STATUS" -ne 0 ] && grep -E "error:" "$LOG" | grep -qiE "unrar|sevenzip|7zip|lzma"; then
  echo "::warning::RAR/7z libraries failed to build - retrying without them"
  python3 - <<'PY'
import re
s = open("project.yml").read()
s = re.sub(r"  # Comics: CBR.*?\n(  Unrar:\n(?:    .*\n)+)(  SevenZip:\n(?:    .*\n)+)", "", s)
s = re.sub(r"    - package: (Unrar|SevenZip)\n      product: \w+\n", "", s)
open("project.lite.yml", "w").write(s)
PY
  build project.lite.yml build-lite.log
  STATUS=$?
  LOG=build-lite.log
fi

if [ "$STATUS" -ne 0 ]; then
  report "$LOG"
  exit 1
fi

APP="$(find build/Build/Products/Release-iphoneos -maxdepth 1 -name '*.app' | head -1)"
if [ -z "$APP" ]; then
  echo "Could not find the built .app" >&2
  exit 1
fi

# Work on a copy of the app, so the cached build folder is never modified.
rm -rf Payload eLibrary.ipa
mkdir Payload
cp -R "$APP" Payload/
APP="Payload/$(basename "$APP")"

# iPhone Duo (iOS 27) lays out apps linked against an older SDK with a blank strip on the right.
# Stamping the binary as linked against SDK 27.1 turns on the native full-screen layout (same trick as PanelSnap).
BIN="$APP/eLibrary"
MINOS=$(xcrun vtool -show-build "$BIN" 2>/dev/null | awk '/minos/{print $2; exit}')
if xcrun vtool -set-build-version ios "${MINOS:-17.0}" 27.1 -replace -output "$BIN.new" "$BIN"; then
  mv "$BIN.new" "$BIN" && chmod +x "$BIN"
  echo "Stamped SDK 27.1:"; xcrun vtool -show-build "$BIN" | grep -E "platform|minos|sdk" || true
else
  echo "::warning::Could not stamp the SDK version (layout may show a strip on iPhone Duo)"
fi

PL="$APP/Info.plist"
for kv in "DTPlatformVersion:27.1" "DTSDKName:iphoneos27.1"; do
  k="${kv%%:*}"; v="${kv#*:}"
  /usr/libexec/PlistBuddy -c "Set :$k $v" "$PL" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :$k string $v" "$PL" || true
done
# The build number is stamped here, not in project.yml, so it never forces a recompile.
if [ -n "${BUILD_NUMBER:-}" ]; then /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$PL" || true; fi
/usr/libexec/PlistBuddy -c "Print :UIFileSharingEnabled" "$PL" || true

zip -qry eLibrary.ipa Payload
ls -lh eLibrary.ipa
