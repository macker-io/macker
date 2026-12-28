# Shared helpers for scripts/*.sh. Source from those scripts only:
#   . "$(dirname "$0")/lib.sh"
# shellcheck shell=sh

_this="${BASH_SOURCE[0]:-$0}"
_scripts_dir="$(CDPATH= cd "$(dirname -- "$_this")" && pwd)"
ROOT="$(CDPATH= cd "$_scripts_dir/.." && pwd)"
DAEMON_ROOT="$ROOT"
REPO_ROOT="$ROOT"
PIN="$ROOT/Sources/ContainerEngine/RuntimePin.json"
ENTITLEMENTS="$ROOT/Sources/Daemon/Daemon.entitlements"
STORE="${HOME}/Library/Application Support/io.macker.daemon"
SOCKET="$STORE/macker.sock"

product_version() {
  if [ -n "${VERSION:-}" ]; then
    printf '%s\n' "$VERSION"
  elif [ -n "${MACKER_VERSION:-}" ]; then
    printf '%s\n' "$MACKER_VERSION"
  else
    printf '%s\n' "0.0.0"
  fi
}

pin_field() {
  python3 -c "import json; print(json.load(open(r'''$PIN'''))['$1'])"
}

swift_bin_dir() {
  configuration="${1:-debug}"
  swift build -c "$configuration" --show-bin-path
}

is_regular_file() {
  [ -f "$1" ] && [ ! -L "$1" ]
}

is_macho() {
  file -b "$1" 2>/dev/null | grep -q "Mach-O"
}

# Developer ID identity for release signing. Same names as mediaforge CI:
# CERT_NAME (workflow) or APPLE_CERT_NAME. Unset → ad-hoc (`-`).
sign_identity() {
  if [ -n "${CERT_NAME:-}" ]; then
    printf '%s\n' "$CERT_NAME"
  elif [ -n "${APPLE_CERT_NAME:-}" ]; then
    printf '%s\n' "$APPLE_CERT_NAME"
  else
    printf '%s\n' "-"
  fi
}

sign_bin() {
  bin="$1"
  entitlements="${2:-}"
  identity="$(sign_identity)"
  if [ ! -f "$bin" ] && [ ! -d "$bin" ]; then
    echo "binary not found: $bin" >&2
    exit 1
  fi
  if [ "$identity" = "-" ]; then
    if [ -n "$entitlements" ]; then
      codesign --force --sign - --timestamp=none --entitlements="$entitlements" "$bin"
    else
      codesign --force --sign - --timestamp=none "$bin"
    fi
    return 0
  fi
  set -- --force --sign "$identity" --options runtime --timestamp
  if [ -n "${SIGNING_KEYCHAIN_PATH:-}" ]; then
    set -- "$@" --keychain "$SIGNING_KEYCHAIN_PATH"
  fi
  if [ -n "$entitlements" ]; then
    set -- "$@" --entitlements="$entitlements"
  fi
  codesign "$@" "$bin"
}

require_notary_auth() {
  if [ -n "${NOTARY_PROFILE:-}" ]; then
    return 0
  fi
  if [ -z "${APPLE_ID:-}" ]; then
    echo "missing required environment variable: APPLE_ID (or set NOTARY_PROFILE)" >&2
    exit 1
  fi
  if [ -z "${APPLE_TEAM_ID:-}" ]; then
    echo "missing required environment variable: APPLE_TEAM_ID (or set NOTARY_PROFILE)" >&2
    exit 1
  fi
  if [ -z "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]; then
    echo "missing required environment variable: APPLE_APP_SPECIFIC_PASSWORD (or set NOTARY_PROFILE)" >&2
    exit 1
  fi
}

_notarytool() {
  if [ -n "${NOTARY_PROFILE:-}" ]; then
    xcrun notarytool "$@" --keychain-profile "$NOTARY_PROFILE"
  else
    xcrun notarytool "$@" \
      --apple-id "$APPLE_ID" \
      --team-id "$APPLE_TEAM_ID" \
      --password "$APPLE_APP_SPECIFIC_PASSWORD"
  fi
}

# Submit an archive/DMG to Apple notarization, wait with timeout, and dump logs on failure.
notarize_submit() {
  artifact="$1"
  timeout="${NOTARIZE_TIMEOUT:-15m}"
  submission="$(_notarytool submit "$artifact" --output-format json)"
  submission_id="$(printf '%s' "$submission" | plutil -extract id raw -o - -)"
  echo "notarization submission: $submission_id (waiting up to $timeout)"
  if ! result="$(_notarytool wait "$submission_id" --timeout "$timeout" --output-format json)"; then
    echo "could not get a final notarization result for $submission_id" >&2
    exit 1
  fi
  status="$(printf '%s' "$result" | plutil -extract status raw -o - -)"
  if [ "$status" != "Accepted" ]; then
    echo "notarization status for $submission_id: $status" >&2
    if [ "$status" != "In Progress" ]; then
      _notarytool log "$submission_id" >&2 || true
    fi
    exit 1
  fi
}

# Sign Mach-O files under a prefix (deepest path first). `mackerd` gets Daemon.entitlements.
sign_macho_tree() {
  root="$1"
  if [ ! -d "$root" ]; then
    echo "sign tree missing: $root" >&2
    exit 1
  fi
  list="$(mktemp)"
  find "$root" -type f -print |
    awk '{ printf "%04d\t%s\n", length($0), $0 }' |
    sort -nr >"$list"
  while IFS="$(printf '\t')" read -r _len path; do
    [ -n "$path" ] || continue
    is_macho "$path" || continue
    case "$(basename "$path")" in
    mackerd) sign_bin "$path" "$ENTITLEMENTS" ;;
    *) sign_bin "$path" ;;
    esac
  done <"$list"
  rm -f "$list"
}
