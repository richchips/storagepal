#!/bin/zsh
set -euo pipefail

SCRIPT_DIR=${0:A:h}
PROJECT_DIR=${SCRIPT_DIR:h}
DIST_DIR="$PROJECT_DIR/dist"
BUILD_DIR="$PROJECT_DIR/.build_release"
APP_DIR="$BUILD_DIR/StoragePal.app"
ZIP_PATH="$DIST_DIR/Storage Pal.zip"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MODULE_CACHE="$BUILD_DIR/ModuleCache"

mkdir -p "$MODULE_CACHE" "$MACOS_DIR" "$RESOURCES_DIR" "$DIST_DIR"

BUILD_ARGS=(--package-path "$PROJECT_DIR" -c release --scratch-path "$BUILD_DIR" --disable-sandbox)
if [[ -n "${SDKROOT_OVERRIDE:-}" ]]; then
  env \
    SDKROOT="$SDKROOT_OVERRIDE" \
    CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" \
    SWIFTPM_MODULECACHE_OVERRIDE="$MODULE_CACHE" \
    swift build "${BUILD_ARGS[@]}"
else
  env \
    CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" \
    SWIFTPM_MODULECACHE_OVERRIDE="$MODULE_CACHE" \
    swift build "${BUILD_ARGS[@]}"
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp -X "$BUILD_DIR/release/StoragePal" "$MACOS_DIR/StoragePal"
cp -X "$PROJECT_DIR/AppResources/Info.plist" "$CONTENTS_DIR/Info.plist"
chmod +x "$MACOS_DIR/StoragePal"

find "$APP_DIR" -type f -name "._*" -delete 2>/dev/null || true
find "$APP_DIR" -exec xattr -c {} + 2>/dev/null || true
xattr -c "$APP_DIR" 2>/dev/null || true
xattr -d com.apple.FinderInfo "$APP_DIR" 2>/dev/null || true
ENTITLEMENTS="$PROJECT_DIR/AppResources/StoragePal.entitlements"

# Signing
#   DEVELOPER_ID_APPLICATION  e.g. "Developer ID Application: Your Name (TEAMID1234)"
#                             Required for any build you give to other people.
#   NOTARY_PROFILE            keychain profile saved with:
#                             xcrun notarytool store-credentials <profile> --apple-id … --team-id …
# Without DEVELOPER_ID_APPLICATION the app is ad-hoc signed for local testing only:
# Gatekeeper will block it on other Macs and the in-app updater will refuse to install updates.
if [[ -n "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  codesign --force --timestamp --options runtime \
    --entitlements "$ENTITLEMENTS" \
    --sign "$DEVELOPER_ID_APPLICATION" "$APP_DIR"
  codesign --verify --deep --strict --verbose=2 "$APP_DIR"
else
  echo "warning: DEVELOPER_ID_APPLICATION not set; ad-hoc signing a LOCAL TEST build. Do not distribute it." >&2
  codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign - "$APP_DIR"
  codesign -v "$APP_DIR"
fi

make_zip() {
  rm -f "$ZIP_PATH"
  COPYFILE_DISABLE=1 ditto -c -k --norsrc --keepParent "$APP_DIR" "$ZIP_PATH"
}

make_zip

if [[ -n "${DEVELOPER_ID_APPLICATION:-}" && -n "${NOTARY_PROFILE:-}" ]]; then
  echo "Submitting for notarization…"
  xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_DIR"
  xcrun stapler validate "$APP_DIR"
  spctl --assess --type execute --verbose "$APP_DIR"
  # Re-zip so the published archive contains the stapled ticket.
  make_zip
elif [[ -n "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  echo "warning: NOTARY_PROFILE not set; this build is signed but NOT notarized." >&2
fi

# Publish this file next to the zip on the GitHub release ("Storage Pal.zip.sha256").
# The in-app updater checks the download against it.
(cd "$DIST_DIR" && shasum -a 256 "Storage Pal.zip" > "Storage Pal.zip.sha256")

echo "Packaged: $ZIP_PATH"
echo "Checksum: $ZIP_PATH.sha256"
