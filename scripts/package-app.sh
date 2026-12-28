#!/bin/sh
# Self-contained Macker.app release packaging and DMG creation.
#
#   ./scripts/package-app.sh [app|dmg|dist] [--version VERSION] [--build-number BUILD]
#   ./scripts/package-app.sh dist --version v0.1.0-alpha.1 --build-number 42
#
# Release signing / notarization (aligned with MetriX / package-cli.sh):
#   CERT_NAME='Developer ID Application: …' \
#   APPLE_ID=… APPLE_TEAM_ID=… APPLE_APP_SPECIFIC_PASSWORD=… \
#   SIGNING_KEYCHAIN_PATH=… NOTARIZE=1 ./scripts/package-app.sh dist --version v0.1.0-alpha.1
set -euo pipefail
. "$(dirname "$0")/lib.sh"
cd "$DAEMON_ROOT"

MODE="app"
MODE_SET=0
VERSION_ARG=""
BUILD_ARG=""

usage() {
  echo "usage: $0 [app|dmg|dist] [--version VERSION] [--build-number BUILD]" >&2
}

while [ $# -gt 0 ]; do
  case "$1" in
  -h | --help)
    usage
    exit 0
    ;;
  app | dmg | dist)
    if [ "$MODE_SET" -eq 1 ]; then
      echo "unexpected mode argument: $1" >&2
      usage
      exit 1
    fi
    MODE="$1"
    MODE_SET=1
    ;;
  --version)
    if [ $# -lt 2 ] || [ -z "$2" ] || [ -n "$VERSION_ARG" ]; then
      echo "expected one --version value" >&2
      exit 1
    fi
    VERSION_ARG="$2"
    shift
    ;;
  --build-number)
    if [ $# -lt 2 ] || [ -z "$2" ] || [ -n "$BUILD_ARG" ]; then
      echo "expected one --build-number value" >&2
      exit 1
    fi
    BUILD_ARG="$2"
    shift
    ;;
  -*)
    echo "unknown option: $1" >&2
    usage
    exit 1
    ;;
  *)
    if [ -n "$VERSION_ARG" ]; then
      echo "unexpected positional argument: $1" >&2
      usage
      exit 1
    fi
    VERSION_ARG="$1"
    ;;
  esac
  shift
done

if [ "$(uname -m)" != "arm64" ]; then
  echo "Macker.app packages are Apple Silicon only (got $(uname -m))" >&2
  exit 1
fi

RAW_VERSION="${VERSION_ARG:-${VERSION:-${MACKER_VERSION:-${TAG_VERSION:-${GITHUB_REF_NAME:-0.0.0}}}}}"
VERSION="${RAW_VERSION#v}"
DEFAULT_BUILD_NUMBER="${BUILD_NUMBER:-${APP_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}}"
BUILD_NUMBER="${BUILD_ARG:-$DEFAULT_BUILD_NUMBER}"

case "$BUILD_NUMBER" in
*[!0-9.]* | "" | .* | *.)
  echo "build number must be a positive integer or dotted numeric version (got $BUILD_NUMBER)" >&2
  exit 1
  ;;
esac

CONTAINERIZATION="$(pin_field containerization)"
APP="$DAEMON_ROOT/dist/Macker.app"
DERIVED_DATA="$DAEMON_ROOT/.build/desktop-release"
DMG_NAME="Macker-${VERSION}-darwin-arm64.dmg"
DMG="$DAEMON_ROOT/dist/$DMG_NAME"

sign_dmg() {
  dmg_target="$1"
  identity="$(sign_identity)"
  [ "$identity" = "-" ] && return 0
  set -- --force --sign "$identity" --timestamp --identifier io.macker.app.dmg
  if [ -n "${SIGNING_KEYCHAIN_PATH:-}" ]; then
    set -- "$@" --keychain "$SIGNING_KEYCHAIN_PATH"
  fi
  codesign "$@" "$dmg_target"
  codesign --verify --verbose=2 "$dmg_target"
}

update_sha256sums() {
  filename="$1"
  sums="$DAEMON_ROOT/dist/SHA256SUMS"
  tmp="$(mktemp "$DAEMON_ROOT/dist/.SHA256SUMS.XXXXXX")"
  if [ -f "$sums" ]; then
    grep -Fv "  $filename" "$sums" >"$tmp" || true
  fi
  (
    cd "$DAEMON_ROOT/dist"
    shasum -a 256 "$filename"
  ) >>"$tmp"
  mv "$tmp" "$sums"
}

build_app() {
  swift build --product mackerd -c release
  swift build --product macker -c release
  swift build --product macker-helper -c release
  BIN_DIR="$(swift_bin_dir release)"

  if ! is_regular_file .runtime/vmlinux || ! is_regular_file .runtime/initfs.ext4; then
    ./scripts/fetch-runtime.sh .runtime
  fi

  xcodebuild \
    -project "$REPO_ROOT/App/Macker.xcodeproj" \
    -scheme Macker \
    -configuration Release \
    -destination "platform=macOS,arch=arm64" \
    -derivedDataPath "$DERIVED_DATA" \
    -skipPackagePluginValidation \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    build

  BUILT_APP="$DERIVED_DATA/Build/Products/Release/Macker.app"
  if [ ! -d "$BUILT_APP" ]; then
    echo "xcodebuild did not produce $BUILT_APP" >&2
    exit 1
  fi

  mkdir -p "$DAEMON_ROOT/dist"
  rm -rf "$APP"
  ditto "$BUILT_APP" "$APP"

  HELPERS="$APP/Contents/Helpers"
  RESOURCES="$APP/Contents/Resources"
  RUNTIME="$RESOURCES/runtime"
  mkdir -p "$HELPERS" "$RUNTIME"

  cp "$BIN_DIR/mackerd" "$HELPERS/mackerd"
  cp "$BIN_DIR/macker" "$HELPERS/macker"
  cp "$BIN_DIR/macker-helper" "$HELPERS/macker-helper"
  chmod 755 "$HELPERS/mackerd" "$HELPERS/macker" "$HELPERS/macker-helper"

  ./scripts/stage-compose-tools.sh "$HELPERS/compose-tools"
  ./scripts/stage-kubectl.sh "$HELPERS/k3s-tools"

  cp .runtime/vmlinux .runtime/initfs.ext4 "$RUNTIME/"
  if [ -n "${MACKER_K3S_KERNEL:-}" ]; then
    cp "$MACKER_K3S_KERNEL" "$RUNTIME/vmlinux-k3s"
  fi
  cp "$PIN" "$RUNTIME/RuntimePin.json"
  printf '%s\n' "$VERSION" >"$RESOURCES/VERSION"
  cp "$REPO_ROOT/LICENSE" "$RESOURCES/LICENSE"
  cp "$REPO_ROOT/scripts/compose-NOTICE" "$RESOURCES/compose-NOTICE"
  cp "$REPO_ROOT/LICENSE" "$RESOURCES/compose-LICENSE"
  cp "$REPO_ROOT/scripts/kubectl-NOTICE" "$RESOURCES/kubectl-NOTICE"
  cp "$REPO_ROOT/LICENSE" "$RESOURCES/kubectl-LICENSE"

  # Remove Finder/quarantine attributes before sealing the bundle signature.
  xattr -cr "$APP"

  if [ -d "$APP/Contents/Frameworks" ]; then
    sign_macho_tree "$APP/Contents/Frameworks"
  fi
  sign_macho_tree "$HELPERS"
  sign_bin "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"

  echo "signed $APP with $(sign_identity)"
  echo "app $APP ($VERSION / build $BUILD_NUMBER, containerization $CONTAINERIZATION)"
}

require_app() {
  if [ ! -d "$APP" ] || [ ! -x "$APP/Contents/MacOS/Macker" ]; then
    echo "Macker.app missing; run: $0 app" >&2
    exit 1
  fi
}

package_dmg() {
  require_app
  STAGE="$(mktemp -d -t macker-dmg.XXXXXX)"
  trap 'rm -rf "$STAGE"' EXIT
  ditto "$APP" "$STAGE/Macker.app"
  ln -s /Applications "$STAGE/Applications"

  # Compute apparent byte size (not allocated blocks) because initfs.ext4 is sparse.
  DMG_SIZE_MB="$(python3 - "$STAGE" <<'PY'
import os, sys
total = 0
for root, _dirs, files in os.walk(sys.argv[1]):
    for name in files:
        path = os.path.join(root, name)
        if not os.path.islink(path):
            total += os.path.getsize(path)
print((total // (1024 * 1024)) + 128)
PY
)"

  mkdir -p "$DAEMON_ROOT/dist"
  rm -f "$DMG"
  hdiutil create \
    -volname "Macker" \
    -srcfolder "$STAGE" \
    -size "${DMG_SIZE_MB}m" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG"
  rm -rf "$STAGE"
  trap - EXIT

  sign_dmg "$DMG"

  # Apple notarizes the enclosed app when scanning the outermost DMG container.
  if [ "${NOTARIZE:-}" = "1" ]; then
    ./scripts/notarize-app.sh "$DMG"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
  fi

  update_sha256sums "$DMG_NAME"
  sha="$(awk -v name="$DMG_NAME" '$2 == name { print $1; exit }' "$DAEMON_ROOT/dist/SHA256SUMS")"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "dmg=dist/$DMG_NAME" >>"$GITHUB_OUTPUT"
    echo "dmg_path=$DMG" >>"$GITHUB_OUTPUT"
  fi
  echo "dmg $DMG"
  echo "sha256 $sha"
}

case "$MODE" in
app) build_app ;;
dmg) package_dmg ;;
dist)
  build_app
  package_dmg
  ;;
esac
