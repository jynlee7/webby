#!/usr/bin/env bash
# Check the microphone and speech-recognition usage descriptions in Info.plist and the
# app-only audio-input entitlement. When dist/Webby.app is present, also verify its
# signature carries audio-input while the nested bridge does not.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
info_plist="$root/mac/Resources/Info.plist"
entitlements="$root/mac/Resources/Webby.entitlements"
build_script="$root/scripts/build-app.sh"

fail() {
  echo "test-audio-entitlements: $*" >&2
  exit 1
}

plutil -lint "$info_plist" "$entitlements" > /dev/null \
  || fail "plist lint failed"

for key in NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
  value="$(plutil -extract "$key" raw -o - "$info_plist" 2> /dev/null || true)"
  [[ -n "${value//[[:space:]]/}" ]] || fail "$key must be a non-empty string in Info.plist"
done

audio_input="$(plutil -extract com.apple.security.device.audio-input raw -o - "$entitlements" 2> /dev/null || true)"
[[ "$audio_input" == "true" ]] || fail "Webby.entitlements must set com.apple.security.device.audio-input to true"

# The app is signed with Webby.entitlements; the nested bridge is signed without it.
grep -Eq 'codesign[^#]*--entitlements[^#]*Webby\.entitlements[^#]*"\$app"' "$build_script" \
  || fail "build-app.sh must sign the app with Webby.entitlements"
if grep -Eq 'codesign[^#]*--entitlements[^#]*webby-bridge' "$build_script"; then
  fail "build-app.sh must not sign webby-bridge with --entitlements"
fi

app="$root/dist/Webby.app"
if [[ -d "$app" ]]; then
  bridge="$app/Contents/MacOS/webby-bridge"
  app_entitlements="$(codesign -d --entitlements - --xml "$app" 2> /dev/null || true)"
  grep -Eq '<key>com\.apple\.security\.device\.audio-input</key>' <<< "$app_entitlements" \
    || fail "$app lacks com.apple.security.device.audio-input"
  bridge_entitlements="$(codesign -d --entitlements - --xml "$bridge" 2> /dev/null || true)"
  if grep -Eq 'com\.apple\.security\.device\.audio-input' <<< "$bridge_entitlements"; then
    fail "$bridge carries com.apple.security.device.audio-input"
  fi
  echo "test-audio-entitlements: plist and built-app checks OK"
else
  echo "test-audio-entitlements: skipping built-app checks (dist/Webby.app not built)"
fi
