#!/usr/bin/env bash
#
# testflight-mac.sh — archive, export, and upload unMixer (MVDemixer) to TestFlight.
#
# Run this in a LOCAL Terminal on the Mac (NOT over SSH): code signing and
# the App Store Connect upload need the login keychain, which remote
# sessions cannot touch. Signing over SSH is a known dead end.
#
# Usage:
#   ./testflight-mac.sh              # bump build, archive, export, upload
#   ./testflight-mac.sh --no-bump    # keep the current build number
#   ./testflight-mac.sh --check-only # preflight only: no bump, no archive, no upload
#
# Prerequisites — the upload will fail until these exist:
#   1. An App Store Connect app record for bundle ID
#      com.coresapian.unMixer. The API cannot create app records
#      (403 on POST /v1/apps, confirmed 2026-10-18), so if the upload
#      fails with "no app record", create it by hand in App Store
#      Connect > My Apps > + (platform macOS, name unMixer,
#      bundle ID com.coresapian.unMixer, SKU the same ID),
#      then re-run with --no-bump.
#   2. A Mac App Store distribution provisioning profile for that bundle
#      ID. No such profile was installed as of 2026-10-25 (the 9 installed
#      profiles cover the other *.mac apps, not mvdemixer). With automatic
#      signing enabled in Xcode for the MVDemixer target (team F567VF9J9R),
#      -allowProvisioningUpdates below can create it once the app record exists.
#   3. An app-specific-password keychain item for the upload
#      (default name below). Override with ASC_KEYCHAIN_ITEM.
#   4. The project currently has no DEVELOPMENT_TEAM / CODE_SIGN_STYLE in
#      its hand-written pbxproj (Debug builds use CODE_SIGNING_ALLOWED=NO).
#      Before the first archive, open the project in Xcode, set the target's
#      Signing to Automatic with team F567VF9J9R, and save.
#
set -euo pipefail

BUMP=1
CHECK_ONLY=0
if [[ "${1:-}" == "--no-bump" ]]; then BUMP=0; fi
if [[ "${1:-}" == "--check-only" ]]; then CHECK_ONLY=1; BUMP=0; fi

SCHEME="MVDemixer"
PROJECT="macos/MVDemixer/MVDemixer.xcodeproj"
BUNDLE_ID="com.coresapian.unMixer"
ASC_USERNAME="${ASC_USERNAME:-daviddelaurier55degrees@gmail.com}"
KEYCHAIN_ITEM="${ASC_KEYCHAIN_ITEM:-visionvend-asc-appspecific}"
TEAM_ID="${ASC_TEAM_ID:-F567VF9J9R}"

cd "$(dirname "$0")"

if [[ -n "${SSH_CONNECTION:-}" ]]; then
  echo "warning: running over SSH — code signing and the upload need the local" >&2
  echo "login keychain and will fail. Run this in a local Terminal instead." >&2
fi

PBXPROJ="${PROJECT}/project.pbxproj"
[[ -f "$PBXPROJ" ]] || { echo "error: no ${PBXPROJ} in $PWD" >&2; exit 1; }

current_build() {
  grep -o 'CURRENT_PROJECT_VERSION = [0-9]*' "$PBXPROJ" \
    | grep -o '[0-9]*' | sort -n | tail -1
}

current_version() {
  grep -o 'MARKETING_VERSION = [^;]*' "$PBXPROJ" \
    | head -1 | sed 's/MARKETING_VERSION = //'
}

BUILD_NUM="$(current_build)"
VERSION="$(current_version)"
[[ -n "$BUILD_NUM" ]] || { echo "error: no CURRENT_PROJECT_VERSION in ${PBXPROJ}" >&2; exit 1; }
[[ -n "$VERSION" ]] || { echo "error: no MARKETING_VERSION in ${PBXPROJ}" >&2; exit 1; }

echo "app:       unMixer (${BUNDLE_ID})"
echo "version:   ${VERSION} (build ${BUILD_NUM})"
echo "team:      ${TEAM_ID}"
echo "upload as: ${ASC_USERNAME} via keychain item ${KEYCHAIN_ITEM}"

if [[ "$CHECK_ONLY" == 1 ]]; then
  echo "check-only: preflight passed, nothing bumped, archived, or uploaded."
  exit 0
fi

if [[ "$BUMP" == 1 ]]; then
  NEXT=$((BUILD_NUM + 1))
  sed -i "" "s/CURRENT_PROJECT_VERSION = ${BUILD_NUM};/CURRENT_PROJECT_VERSION = ${NEXT};/g" "$PBXPROJ"
  BUILD_NUM="$NEXT"
  echo "build number: bumped to ${BUILD_NUM} (pbxproj only; this project has no project.yml)"
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
ARCHIVE="/tmp/MVDemixer-build${BUILD_NUM}-${STAMP}.xcarchive"
EXPORT_DIR="/tmp/MVDemixer-build${BUILD_NUM}-${STAMP}-export"
EXPORT_PLIST="$(mktemp "/tmp/ExportOptions-MVDemixer.plist.XXXXXX")"

cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>uploadSymbols</key>
    <true/>
</dict>
</plist>
EOF

echo "==> archiving MVDemixer ${VERSION} (build ${BUILD_NUM})..."
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=macOS' \
  -allowProvisioningUpdates -archivePath "$ARCHIVE" archive

echo "==> exporting..."
xcodebuild -allowProvisioningUpdates -exportArchive -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$EXPORT_PLIST" -exportPath "$EXPORT_DIR"

PKG="$(ls "$EXPORT_DIR"/*.pkg 2>/dev/null | head -1 || true)"
if [[ -z "$PKG" ]]; then
  echo "error: no .pkg in ${EXPORT_DIR}" >&2; exit 1
fi
echo "==> uploading ${PKG} to TestFlight..."
xcrun altool --upload-app --type osx -f "$PKG" \
  -u "$ASC_USERNAME" -p "@keychain:${KEYCHAIN_ITEM}"

echo "done: MVDemixer ${VERSION} build ${BUILD_NUM} uploaded."
echo "archive: ${ARCHIVE}"
echo "export:  ${EXPORT_DIR}"
echo "next: App Store Connect > TestFlight — wait for Apple processing, then"
echo "      install from the TestFlight app."
