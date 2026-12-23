#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="HappyLauncher"
cd "$ROOT_DIR"
APP_DIR="$("$ROOT_DIR/scripts/package_app.sh" "$@")"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP_DIR/Contents/Info.plist")"
DIST_DIR="$ROOT_DIR/dist"
DMG_ROOT="$DIST_DIR/dmg-root"
RW_DMG="$DIST_DIR/$APP_NAME-$VERSION-rw.dmg"
FINAL_DMG="$DIST_DIR/$APP_NAME-$VERSION.dmg"
VOLUME_NAME="$APP_NAME $VERSION"

rm -rf "$DMG_ROOT" "$RW_DMG" "$FINAL_DMG"
mkdir -p "$DMG_ROOT"

ditto "$APP_DIR" "$DMG_ROOT/$APP_NAME.app"
ln -s /Applications "$DMG_ROOT/Applications"

hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$DMG_ROOT" \
    -ov \
    -format UDRW \
    "$RW_DMG"

hdiutil convert "$RW_DMG" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    -o "$FINAL_DMG"

rm -rf "$DMG_ROOT" "$RW_DMG"

shasum -a 256 "$FINAL_DMG" > "$FINAL_DMG.sha256"

echo "Built $FINAL_DMG"
cat "$FINAL_DMG.sha256"
