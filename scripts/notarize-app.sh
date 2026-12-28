#!/bin/sh
# Notarize and staple a signed Macker.app bundle or .dmg disk image.
#
#   CERT_NAME='Developer ID Application: …' \
#   APPLE_ID=… APPLE_TEAM_ID=… APPLE_APP_SPECIFIC_PASSWORD=… \
#   ./scripts/notarize-app.sh dist/Macker.app
#   ./scripts/notarize-app.sh dist/Macker-0.1.0-darwin-arm64.dmg
set -euo pipefail
. "$(dirname "$0")/lib.sh"
cd "$DAEMON_ROOT"

TARGET="${1:-$DAEMON_ROOT/dist/Macker.app}"

if [ -z "${APPLE_ID:-}" ]; then
  echo "missing required environment variable: APPLE_ID" >&2
  exit 1
fi
if [ -z "${APPLE_TEAM_ID:-}" ]; then
  echo "missing required environment variable: APPLE_TEAM_ID" >&2
  exit 1
fi
if [ -z "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]; then
  echo "missing required environment variable: APPLE_APP_SPECIFIC_PASSWORD" >&2
  exit 1
fi

identity="$(sign_identity)"
if [ "$identity" = "-" ]; then
  echo "notarization requires CERT_NAME or APPLE_CERT_NAME (Developer ID Application)" >&2
  exit 1
fi

if [ ! -e "$TARGET" ]; then
  echo "notarization target not found: $TARGET" >&2
  exit 1
fi

case "$TARGET" in
*.app)
  if [ ! -d "$TARGET" ]; then
    echo "expected .app directory: $TARGET" >&2
    exit 1
  fi
  codesign --verify --deep --strict --verbose=2 "$TARGET"
  TMP_DIR="$(mktemp -d -t macker-app-notarize.XXXXXX)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  TMP_ZIP="$TMP_DIR/Macker.zip"
  ditto -c -k --keepParent "$TARGET" "$TMP_ZIP"
  echo "notarytool submit $TMP_ZIP for $TARGET (identity $identity)"
  notarize_submit "$TMP_ZIP"
  rm -rf "$TMP_DIR"
  trap - EXIT
  xcrun stapler staple "$TARGET"
  xcrun stapler validate "$TARGET"
  echo "notarized and stapled $TARGET"
  ;;
*.dmg)
  if [ ! -f "$TARGET" ]; then
    echo "expected .dmg file: $TARGET" >&2
    exit 1
  fi
  codesign --verify --verbose=2 "$TARGET"
  echo "notarytool submit $TARGET (identity $identity)"
  notarize_submit "$TARGET"
  xcrun stapler staple "$TARGET"
  xcrun stapler validate "$TARGET"
  echo "notarized and stapled $TARGET"
  ;;
*)
  echo "unsupported notarization target (expected .app or .dmg): $TARGET" >&2
  exit 1
  ;;
esac
