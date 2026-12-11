#!/bin/zsh
# Shared signing / notarization helpers. Source this file; do not run it.
#
# Settings (environment variables, all optional):
#   MM_SIGN_IDENTITY       "Developer ID Application: Name (TEAMID)"  — auto-detected
#   MM_INSTALLER_IDENTITY  "Developer ID Installer: Name (TEAMID)"    — auto-detected
#   MM_NOTARY_PROFILE      notarytool keychain profile (default: macmanager-notary)
#   MM_SKIP_NOTARIZE=1     sign but do not notarize
#
# One-time notary setup (needs an app-specific password from appleid.apple.com):
#   xcrun notarytool store-credentials macmanager-notary \
#     --apple-id YOU@example.com --team-id TEAMID --password xxxx-xxxx-xxxx-xxxx

_find_identity() {
  security find-identity -v -p "$1" 2>/dev/null \
    | sed -n "s/.*\"\($2: .*\)\"/\1/p" | head -n 1
}

: "${MM_SIGN_IDENTITY:=$(_find_identity codesigning 'Developer ID Application')}"
: "${MM_INSTALLER_IDENTITY:=$(_find_identity basic 'Developer ID Installer')}"
: "${MM_NOTARY_PROFILE:=macmanager-notary}"
: "${MM_SKIP_NOTARIZE:=0}"

has_developer_id() { [[ -n "$MM_SIGN_IDENTITY" ]]; }

can_notarize() {
  has_developer_id && [[ "$MM_SKIP_NOTARIZE" != 1 ]] \
    && xcrun notarytool history --keychain-profile "$MM_NOTARY_PROFILE" >/dev/null 2>&1
}

# sign_app <path.app>
sign_app() {
  local app="$1"
  if has_developer_id; then
    echo "Signing app with: $MM_SIGN_IDENTITY"
    codesign --force --timestamp --options runtime \
      --sign "$MM_SIGN_IDENTITY" "$app/Contents/MacOS/MacManagerPlus"
    codesign --force --timestamp --options runtime \
      --sign "$MM_SIGN_IDENTITY" "$app"
    codesign --verify --strict --verbose=2 "$app"
  else
    echo "No Developer ID Application certificate found — ad-hoc signing."
    codesign --force --deep --sign - "$app"
  fi
}

# sign_dmg <path.dmg>
sign_dmg() {
  has_developer_id || return 0
  codesign --force --timestamp --sign "$MM_SIGN_IDENTITY" "$1"
}

# sign_pkg <path.pkg>   (replaces the file in place)
sign_pkg() {
  local pkg="$1"
  if [[ -n "$MM_INSTALLER_IDENTITY" ]]; then
    echo "Signing pkg with: $MM_INSTALLER_IDENTITY"
    productsign --timestamp --sign "$MM_INSTALLER_IDENTITY" "$pkg" "$pkg.signed"
    mv "$pkg.signed" "$pkg"
  else
    echo "No Developer ID Installer certificate found — pkg left unsigned."
  fi
}

# notarize <file (.zip|.dmg|.pkg)> [staple-target]
notarize() {
  local file="$1" target="${2:-$1}"
  can_notarize || return 0
  echo "Notarizing $(basename "$file") (this can take a few minutes)…"
  xcrun notarytool submit "$file" --keychain-profile "$MM_NOTARY_PROFILE" --wait
  xcrun stapler staple "$target"
}
