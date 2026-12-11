#!/bin/zsh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/Info.plist")"
DIST="$ROOT/dist"
STAGE="$ROOT/.build/installer"
DMG_STAGE="$STAGE/dmg"
PKG_ROOT="$STAGE/pkgroot"
SCRIPTS="$STAGE/scripts"

"$ROOT/scripts/build-app.sh"

APP="$DIST/Mac Manager +.app"
[[ -d "$APP" ]] || { echo "Missing $APP" >&2; exit 1; }

source "$ROOT/scripts/signing.sh"

# Notarize the app itself and staple the ticket, so every format below
# (DMG, ZIP, PKG) carries an app that opens offline without warnings.
if can_notarize; then
  mkdir -p "$ROOT/.build"
  APP_ZIP="$ROOT/.build/notarize-app.zip"
  rm -f "$APP_ZIP"
  ditto -c -k --keepParent "$APP" "$APP_ZIP"
  notarize "$APP_ZIP" "$APP"
  rm -f "$APP_ZIP"
fi

rm -rf "$STAGE"
mkdir -p "$DMG_STAGE" "$PKG_ROOT" "$SCRIPTS"

cp -R "$APP" "$DMG_STAGE/Mac Manager +.app"
ln -s /Applications "$DMG_STAGE/Applications"
cp "$ROOT/scripts/installer/How to Install.txt" "$DMG_STAGE/How to Install.txt"

DMG="$DIST/MacManagerPlus-$VERSION.dmg"
rm -f "$DMG"
hdiutil create \
  -volname "Mac Manager + $VERSION" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG" >/dev/null
sign_dmg "$DMG"
notarize "$DMG"

ZIP="$DIST/MacManagerPlus-$VERSION-macos.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

cp -R "$APP" "$PKG_ROOT/Mac Manager +.app"
cp "$ROOT/scripts/installer/postinstall" "$SCRIPTS/postinstall"
chmod +x "$SCRIPTS/postinstall"

COMPONENT="$STAGE/MacManagerPlus-component.pkg"
pkgbuild \
  --root "$PKG_ROOT" \
  --identifier com.macmanagerplus.app \
  --version "$VERSION" \
  --install-location /Applications \
  --scripts "$SCRIPTS" \
  "$COMPONENT" >/dev/null

RESOURCES="$STAGE/resources"
mkdir -p "$RESOURCES"
cp "$ROOT/scripts/installer/welcome.html" "$RESOURCES/"
cp "$ROOT/scripts/installer/conclusion.html" "$RESOURCES/"
cp "$ROOT/scripts/installer/distribution.xml" "$STAGE/distribution.xml"

PKG="$DIST/MacManagerPlus-$VERSION.pkg"
rm -f "$PKG"
productbuild \
  --distribution "$STAGE/distribution.xml" \
  --resources "$RESOURCES" \
  --package-path "$STAGE" \
  "$PKG" >/dev/null

sign_pkg "$PKG"
if [[ -n "$MM_INSTALLER_IDENTITY" ]]; then notarize "$PKG"; fi

(cd "$DIST" && shasum -a 256 "$(basename "$DMG")" "$(basename "$PKG")" "$(basename "$ZIP")" > "MacManagerPlus-$VERSION-SHA256.txt")

echo
echo "Installer files:"
echo "  $DMG"
echo "  $PKG"
echo "  $ZIP"
echo "  $DIST/MacManagerPlus-$VERSION-SHA256.txt"
echo
echo "Gatekeeper check:"
spctl -a -vv -t exec "$APP" 2>&1 | sed 's/^/  app: /' || true
spctl -a -vv -t open --context context:primary-signature "$DMG" 2>&1 | sed 's/^/  dmg: /' || true
spctl -a -vv -t install "$PKG" 2>&1 | sed 's/^/  pkg: /' || true
if can_notarize; then
  echo
  echo "Signed with Developer ID and notarized: anyone can install and open it."
else
  echo
  echo "NOT notarized: recipients must Control-click → Open the first time."
  echo "See the header of scripts/signing.sh to set up a Developer ID."
fi
