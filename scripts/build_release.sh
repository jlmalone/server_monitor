#!/bin/bash
# Canonical Server Monitor release pipeline: build, sign nested code inside-out,
# package a DMG, and optionally notarize/staple it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
XCODE_PROJECT="$PROJECT_ROOT/app/ServerMonitor/ServerMonitor.xcodeproj"
SCHEME="ServerMonitor"
BUILD_ROOT="$PROJECT_ROOT/build/release"
DIST_DIR="$PROJECT_ROOT/dist"
NOTARIZE=0
UNSIGNED_APP=""

usage() {
  echo "Usage: ./scripts/build_release.sh [--notarize] [--unsigned-app PATH]" >&2
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --notarize) NOTARIZE=1 ;;
    --unsigned-app)
      shift
      [[ $# -gt 0 ]] || { usage; exit 2; }
      UNSIGNED_APP="$1"
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
  shift
done

if [[ -f "$PROJECT_ROOT/.env" ]]; then
  set -a; source "$PROJECT_ROOT/.env"; set +a
elif [[ -f "$SCRIPT_DIR/.env" ]]; then
  set -a; source "$SCRIPT_DIR/.env"; set +a
fi

IDENTITY="${DEVELOPER_ID_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | sed -n '1p')"
fi
[[ -n "$IDENTITY" ]] || {
  echo "ERROR: no Developer ID Application identity found; set DEVELOPER_ID_IDENTITY" >&2
  exit 1
}

IDENTITY_TEAM="$(sed -n 's/.*(\([A-Z0-9][A-Z0-9]*\))$/\1/p' <<<"$IDENTITY")"
TEAM_ID="${APPLE_TEAM_ID:-$IDENTITY_TEAM}"
[[ -n "$TEAM_ID" ]] || {
  echo "ERROR: unable to derive Team ID; set APPLE_TEAM_ID" >&2
  exit 1
}

if [[ -n "$UNSIGNED_APP" ]]; then
  UNSIGNED_APP="$(cd "$(dirname "$UNSIGNED_APP")" && pwd)/$(basename "$UNSIGNED_APP")"
fi
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
if [[ -n "$UNSIGNED_APP" ]]; then
  BUILT_APP="$UNSIGNED_APP"
else
  rm -rf "$BUILD_ROOT"
  mkdir -p "$BUILD_ROOT"
  xcodebuild \
    -project "$XCODE_PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$BUILD_ROOT" \
    CODE_SIGNING_ALLOWED=NO \
    clean build
  BUILT_APP="$BUILD_ROOT/Build/Products/Release/ServerMonitor.app"
fi
[[ -d "$BUILT_APP" ]] || { echo "ERROR: build product missing: $BUILT_APP" >&2; exit 1; }
cp -R "$BUILT_APP" "$DIST_DIR/ServerMonitor.app"
APP="$DIST_DIR/ServerMonitor.app"
AGENT="$APP/Contents/Resources/InfrastructureAgent"
AGENT_PLIST="$APP/Contents/Library/LaunchAgents/vision.salient.InfrastructureAgent.plist"

[[ -x "$AGENT" ]] || { echo "ERROR: embedded InfrastructureAgent missing" >&2; exit 1; }
[[ -f "$AGENT_PLIST" ]] || { echo "ERROR: embedded LaunchAgent plist missing" >&2; exit 1; }
# Xcode's generated Info.plist omits CFBundleIconFile even though the build
# setting is present. Add it before signing so Finder and Login Items use the
# bundled icon instead of a generic executable glyph.
/usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string AppIcon' "$APP/Contents/Info.plist" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c 'Set :CFBundleIconFile AppIcon' "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" "$AGENT_PLIST"

for executable in "$APP/Contents/MacOS/ServerMonitor" "$AGENT"; do
  # Remove linker debug maps from the staged copy before signing either slice.
  xcrun strip -S "$executable"
  architectures=" $(lipo -archs "$executable") "
  if [[ "$architectures" != *" arm64 "* || "$architectures" != *" x86_64 "* ]]; then
    echo "ERROR: release executable is missing a required architecture: $executable" >&2
    exit 1
  fi
done

# Inspect binary strings as well as resources. Never print a matching path.
if LC_ALL=C /usr/bin/grep -raE '/Users/[^/[:space:][:cntrl:]]+/' "$APP" >/dev/null; then
  echo "ERROR: staged app contains a local home directory path" >&2
  exit 1
elif [[ $? -ne 1 ]]; then
  echo "ERROR: could not inspect staged app for local paths" >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
ICON_FILE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$APP/Contents/Info.plist")"
[[ "$BUNDLE_ID" == "vision.salient.ServerMonitor" ]] || {
  echo "ERROR: unexpected bundle identifier: $BUNDLE_ID" >&2
  exit 1
}
[[ "$ICON_FILE" == "AppIcon" && -f "$APP/Contents/Resources/AppIcon.icns" ]] || {
  echo "ERROR: app icon metadata/resource is incomplete" >&2
  exit 1
}

# Nested code must be sealed before the containing app. Do not use --deep for
# signing: it can hide an incorrectly signed nested payload.
codesign --force --sign "$IDENTITY" --options runtime --timestamp "$AGENT"
codesign --force --sign "$IDENTITY" --options runtime --timestamp "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

for item in "$AGENT" "$APP"; do
  actual_team="$(codesign -dv --verbose=4 "$item" 2>&1 \
    | sed -n 's/^TeamIdentifier=//p')"
  [[ "$actual_team" == "$TEAM_ID" ]] || {
    echo "ERROR: signing team mismatch for $item (got '$actual_team', expected '$TEAM_ID')" >&2
    exit 1
  }
done

STAGING="$(mktemp -d "${TMPDIR:-/tmp}/server-monitor-dmg.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
DMG="$DIST_DIR/ServerMonitor-$VERSION.dmg"
hdiutil create -quiet -volname "ServerMonitor" -srcfolder "$STAGING" -ov -format UDZO "$DMG"
codesign --force --sign "$IDENTITY" --timestamp "$DMG"
codesign --verify --verbose=2 "$DMG"

if [[ "$NOTARIZE" == 1 ]]; then
  if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  elif [[ -n "${NOTARY_KEY:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER:-}" ]]; then
    xcrun notarytool submit "$DMG" \
      --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait
  else
    : "${APPLE_ID:?Set NOTARY_PROFILE, NOTARY_KEY credentials, or APPLE_ID for notarization}"
    : "${APPLE_APP_PASSWORD:?Set APPLE_APP_PASSWORD for Apple ID notarization}"
    xcrun notarytool submit "$DMG" \
      --apple-id "$APPLE_ID" \
      --password "$APPLE_APP_PASSWORD" \
      --team-id "$TEAM_ID" \
      --wait
  fi
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl -a -t open --context context:primary-signature -vv "$DMG"
fi

echo "Signed app: $APP"
echo "Signed DMG: $DMG"
if [[ "$NOTARIZE" == 0 ]]; then
  echo "Notarization skipped; rerun with --notarize for a distributable release."
fi
