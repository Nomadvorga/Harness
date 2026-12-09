#!/usr/bin/env bash
# Run on a Mac with Xcode 26+ and XcodeGen. No signing credentials are needed.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
for required_tool in xcodegen xcodebuild xcrun ditto; do
  if ! command -v "$required_tool" >/dev/null 2>&1; then
    printf 'Required tool is missing: %s\n' "$required_tool" >&2
    exit 1
  fi
done

mkdir -p build/logs build/artifacts
xcodebuild -version | tee build/logs/xcode-version.log
xcrun --sdk iphoneos --show-sdk-version | tee build/logs/iphoneos-sdk.log
xcodegen generate --spec project.yml

xcodebuild \
  -project Harness.xcodeproj \
  -scheme Harness \
  -configuration Release \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build/DerivedData-Simulator \
  CODE_SIGNING_ALLOWED=NO \
  build 2>&1 | tee build/logs/simulator-build.log

xcodebuild \
  -project Harness.xcodeproj \
  -scheme Harness \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData-Device \
  -archivePath build/Harness.xcarchive \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY='' \
  SKIP_INSTALL=NO \
  archive 2>&1 | tee build/logs/device-archive.log

app_path="$repo_root/build/Harness.xcarchive/Products/Applications/Harness.app"
if [[ ! -d "$app_path" ]]; then
  printf 'Archive does not contain the expected app: %s\n' "$app_path" >&2
  exit 1
fi

# Preserve the archive for local inspection and provide a directly accessible .app.
ditto -c -k --sequesterRsrc --keepParent build/Harness.xcarchive build/artifacts/Harness-unsigned.xcarchive.zip
ditto -c -k --sequesterRsrc --keepParent "$app_path" build/artifacts/Harness-unsigned.app.zip

# This is only a standard Payload wrapper. It is deliberately unsigned and not installable.
payload_root="$(mktemp -d "${TMPDIR:-/tmp}/harness-payload.XXXXXX")"
mkdir -p "$payload_root/Payload"
ditto "$app_path" "$payload_root/Payload/Harness.app"
ditto -c -k --sequesterRsrc --keepParent "$payload_root/Payload" build/artifacts/Harness-unsigned.ipa
printf 'Unsigned archive, app zip, and IPA are in %s/build/artifacts\n' "$repo_root"
