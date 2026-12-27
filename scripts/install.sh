#!/bin/sh
# Install the Macker CLI prefix from a GitHub Release.
#
#   curl -fsSL https://raw.githubusercontent.com/macker-io/macker/main/scripts/install.sh | bash
#   curl -fsSL ... | bash -s -- 0.1.0-alpha.1
#   curl -fsSL ... | bash -s -- --uninstall
#
# Env:
#   MACKER_REPO      default macker-io/macker
#   MACKER_PREFIX    default ~/.macker
#   MACKER_VERSION   same as the version argument
#   MACKER_NO_SERVICE=1   skip LaunchAgent
#   MACKER_NO_PROFILE=1   do not edit ~/.zshrc / ~/.bashrc
set -euo pipefail

REPO="${MACKER_REPO:-macker-io/macker}"
PREFIX="${MACKER_PREFIX:-$HOME/.macker}"
LABEL="io.macker.daemon"
PLIST="${HOME}/Library/LaunchAgents/${LABEL}.plist"

usage() {
  cat <<EOF
usage: install.sh [VERSION] [--uninstall] [--no-service]

  VERSION     release without the leading v (default: newest GitHub release)
  --uninstall remove Macker package files, PATH entry, and the LaunchAgent
  --no-service  do not install or start the LaunchAgent
EOF
}

UNINSTALL=0
NO_SERVICE="${MACKER_NO_SERVICE:-0}"
VERSION="${MACKER_VERSION:-}"

while [ $# -gt 0 ]; do
  case "$1" in
  -h | --help)
    usage
    exit 0
    ;;
  --uninstall)
    UNINSTALL=1
    ;;
  --no-service)
    NO_SERVICE=1
    ;;
  --)
    shift
    break
    ;;
  -*)
    echo "unknown option: $1" >&2
    usage >&2
    exit 1
    ;;
  *)
    if [ -n "$VERSION" ]; then
      echo "unexpected argument: $1" >&2
      exit 1
    fi
    VERSION="$1"
    ;;
  esac
  shift
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Macker is macOS only (got $(uname -s))" >&2
  exit 1
fi
if [ "$(uname -m)" != "arm64" ]; then
  echo "Macker is Apple Silicon only (got $(uname -m))" >&2
  exit 1
fi

macos_major="$(sw_vers -productVersion | awk -F. '{ print $1 }')"
if [ "$macos_major" -lt 15 ]; then
  echo "macOS 15+ is required (found $(sw_vers -productVersion))" >&2
  exit 1
fi

uid="$(id -u)"
gui="gui/${uid}"

bootout_service() {
  launchctl bootout "$gui/${LABEL}" >/dev/null 2>&1 || true
}

stop_service() {
  bootout_service
  rm -f "$PLIST"
}

remove_profile_line() {
  file="$1"
  [ -f "$file" ] || return 0
  grep -F "macker — CLI prefix" "$file" >/dev/null 2>&1 || return 0
  tmp="$(mktemp)"
  awk -v line="export PATH=\"${PREFIX_ABS}/bin:\$PATH\"" '
    pending {
      if ($0 == line) { pending=0; next }
      print "# macker — CLI prefix"
      pending=0
    }
    $0 == "# macker — CLI prefix" { pending=1; next }
    { print }
    END { if (pending) print "# macker — CLI prefix" }
  ' "$file" >"$tmp"
  cat "$tmp" >"$file"
  rm -f "$tmp"
}

# Only the two wrappers and private Macker directories belong to the CLI package.
check_prefix() {
  for path in bin libexec share bin/macker bin/mackerd libexec/macker share/macker; do
    if [ -L "$PREFIX/$path" ]; then
      echo "refusing linked install target: $PREFIX/$path" >&2; return 1
    fi
  done
  if [ -f "$PREFIX/share/macker/.cli-install" ] ||
     { [ -x "$PREFIX/libexec/macker/mackerd" ] &&
       [ -f "$PREFIX/share/macker/launchd/io.macker.daemon.plist.in" ] &&
       [ -f "$PREFIX/share/macker/runtime/RuntimePin.json" ]; }; then
    return 0 # Marked install, or the legacy packaged layout.
  fi
  for path in bin/macker bin/mackerd libexec/macker share/macker; do
    if [ -e "$PREFIX/$path" ]; then
      echo "refusing to replace unowned install target: $PREFIX/$path" >&2; return 1
    fi
  done
  [ "$UNINSTALL" != "1" ] || { echo "no Macker installation in $PREFIX" >&2; return 1; }
}

uninstall() {
  check_prefix
  PREFIX_ABS="$(CDPATH= cd -- "$PREFIX" && pwd)"
  # --no-service / MACKER_NO_SERVICE: leave LaunchAgent alone even if it matches.
  if [ "$NO_SERVICE" != "1" ] &&
     [ -f "$PLIST" ] &&
     [ "$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$PLIST" 2>/dev/null || true)" = "$PREFIX_ABS/libexec/macker/mackerd" ]; then
    stop_service
  fi
  rm -f "$PREFIX/bin/macker" "$PREFIX/bin/mackerd"
  rm -rf "$PREFIX/libexec/macker" "$PREFIX/share/macker"
  remove_profile_line "$HOME/.zshrc"
  remove_profile_line "$HOME/.bashrc"
  echo "removed Macker package files from $PREFIX"
}

if [ "$UNINSTALL" = "1" ]; then
  uninstall
  exit 0
fi

if [ "$macos_major" -lt 26 ]; then
  echo "warning: bridge/host networking needs macOS 26+ (found $(sw_vers -productVersion))" >&2
fi

require_python3() {
  if ! command -v python3 >/dev/null 2>&1; then
    echo "python3 is required to install Macker" >&2
    exit 1
  fi
}

# latest_version + LaunchAgent serialization use python3 (plistlib) — only when invoked.
latest_version() {
  python3 - "$REPO" <<'PY'
import json, sys, urllib.request
repo = sys.argv[1]
req = urllib.request.Request(
    f"https://api.github.com/repos/{repo}/releases?per_page=10",
    headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "macker-install",
    },
)
with urllib.request.urlopen(req) as resp:
    releases = json.load(resp)
for rel in releases:
    if rel.get("draft"):
        continue
    tag = rel["tag_name"]
    print(tag[1:] if tag.startswith("v") else tag)
    break
else:
    sys.exit("no GitHub releases found")
PY
}

if [ -z "$VERSION" ]; then
  require_python3
  VERSION="$(latest_version)"
fi
VERSION="${VERSION#v}"

TARBALL="macker-${VERSION}-darwin-arm64.tar.gz"
BASE="https://github.com/${REPO}/releases/download/v${VERSION}"
WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/macker-install.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT INT TERM

echo "installing macker ${VERSION} → ${PREFIX}"
curl -fsSL "${BASE}/${TARBALL}" -o "${WORKDIR}/${TARBALL}"
curl -fsSL "${BASE}/SHA256SUMS" -o "${WORKDIR}/SHA256SUMS"

(
  cd "$WORKDIR"
  awk -v name="$TARBALL" '$2 == name { print }' SHA256SUMS | shasum -a 256 -c -
)

check_prefix
stage="$WORKDIR/prefix"
mkdir "$stage"
tar -C "$stage" -xzf "${WORKDIR}/${TARBALL}"
for path in bin/macker bin/mackerd libexec/macker/mackerd libexec/macker/macker share/macker/runtime/RuntimePin.json; do
  [ -f "$stage/$path" ] || { echo "incomplete CLI package: $path" >&2; exit 1; }
done
mv "$stage/LICENSE" "$stage/share/macker/LICENSE"
touch "$stage/share/macker/.cli-install"
xattr -dr com.apple.quarantine "$stage" 2>/dev/null || true
mkdir -p "$PREFIX/bin" "$PREFIX/libexec" "$PREFIX/share"
PREFIX_ABS="$(CDPATH= cd -- "$PREFIX" && pwd)"

# Serialize with plistlib so PREFIX_ABS XML metacharacters (& < > " ') stay well-formed.
write_plist() {
  dest="$1"
  program="${PREFIX_ABS}/libexec/macker/mackerd"
  python3 - "$dest" "$LABEL" "$program" <<'PY'
import plistlib
import sys

dest, label, program = sys.argv[1:]
payload = {
    "Label": label,
    "ProgramArguments": [program],
    "RunAtLoad": True,
    "KeepAlive": True,
}
with open(dest, "wb") as fh:
    plistlib.dump(payload, fh, fmt=plistlib.FMT_XML)
PY
}

# Owned package targets; backups live outside WORKDIR so EXIT cannot lose them.
# Functions below are often called under `if ! ...` (errexit disabled) — check every status.
OWNED_PATHS="libexec/macker share/macker bin/macker bin/mackerd"
PAYLOAD_BACKUP=""
PLIST_BACKUP=""
# Set when start_service has replaced (or removed) the live plist; guides fresh cleanup.
SERVICE_PLIST_REPLACED=0
# Captured via launchctl print before bootout; guides rollback load without enable.
PRIOR_SERVICE_LOADED=0

backup_owned_payload() {
  PAYLOAD_BACKUP=""
  any=0
  for path in $OWNED_PATHS; do
    if [ -e "$PREFIX/$path" ] || [ -L "$PREFIX/$path" ]; then
      any=1
      break
    fi
  done
  [ "$any" = 1 ] || return 0
  # Assign only after mktemp succeeds with a nonempty directory path — never copy into "".
  bak="$(mktemp -d "${TMPDIR:-/tmp}/macker-payload-bak.XXXXXX")" || {
    echo "failed to create package backup directory" >&2
    return 1
  }
  if [ -z "$bak" ] || [ ! -d "$bak" ]; then
    echo "failed to create package backup directory" >&2
    return 1
  fi
  PAYLOAD_BACKUP="$bak"
  for path in $OWNED_PATHS; do
    if [ -e "$PREFIX/$path" ] || [ -L "$PREFIX/$path" ]; then
      if ! mkdir -p "$PAYLOAD_BACKUP/$(dirname "$path")"; then
        echo "failed to backup prior package files (partial backup left at $PAYLOAD_BACKUP)" >&2
        return 1
      fi
      if ! cp -R "$PREFIX/$path" "$PAYLOAD_BACKUP/$path"; then
        echo "failed to backup prior package files (partial backup left at $PAYLOAD_BACKUP)" >&2
        return 1
      fi
    fi
  done
  return 0
}

# Remove one live owned path; require it absent afterward (no nesting on later mv).
clear_owned_destination() {
  target="$1"
  kind="$2"
  if [ -e "$target" ] || [ -L "$target" ]; then
    if [ "$kind" = "dir" ]; then
      if ! rm -rf "$target"; then
        echo "failed to remove $target during rollback (backup left at ${PAYLOAD_BACKUP:-none})" >&2
        return 1
      fi
    else
      if ! rm -f "$target"; then
        echo "failed to remove $target during rollback (backup left at ${PAYLOAD_BACKUP:-none})" >&2
        return 1
      fi
    fi
  fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    echo "failed to clear $target before restore (backup left at ${PAYLOAD_BACKUP:-none})" >&2
    return 1
  fi
  return 0
}

# Restore prior owned files, or remove newly placed targets on a fresh install.
# On any failure leaves PAYLOAD_BACKUP intact for manual recovery.
restore_owned_payload() {
  if ! clear_owned_destination "$PREFIX/bin/macker" file; then
    return 1
  fi
  if ! clear_owned_destination "$PREFIX/bin/mackerd" file; then
    return 1
  fi
  if ! clear_owned_destination "$PREFIX/libexec/macker" dir; then
    return 1
  fi
  if ! clear_owned_destination "$PREFIX/share/macker" dir; then
    return 1
  fi
  if [ -z "$PAYLOAD_BACKUP" ] || [ ! -d "$PAYLOAD_BACKUP" ]; then
    PAYLOAD_BACKUP=""
    return 0
  fi
  for path in $OWNED_PATHS; do
    if [ -e "$PAYLOAD_BACKUP/$path" ] || [ -L "$PAYLOAD_BACKUP/$path" ]; then
      if ! mkdir -p "$PREFIX/$(dirname "$path")"; then
        echo "failed to restore prior package files (backup left at $PAYLOAD_BACKUP)" >&2
        return 1
      fi
      # Exact destination must be absent — otherwise mv nests into an existing directory.
      if [ -e "$PREFIX/$path" ] || [ -L "$PREFIX/$path" ]; then
        echo "failed to restore prior package files: $PREFIX/$path still present (backup left at $PAYLOAD_BACKUP)" >&2
        return 1
      fi
      if ! mv -f "$PAYLOAD_BACKUP/$path" "$PREFIX/$path"; then
        echo "failed to restore prior package files (backup left at $PAYLOAD_BACKUP)" >&2
        return 1
      fi
    fi
  done
  rm -rf "$PAYLOAD_BACKUP"
  PAYLOAD_BACKUP=""
  return 0
}

discard_payload_backup() {
  if [ -n "$PAYLOAD_BACKUP" ] && [ -d "$PAYLOAD_BACKUP" ]; then
    rm -rf "$PAYLOAD_BACKUP"
  fi
  PAYLOAD_BACKUP=""
}

start_prior_service() {
  # Only reload if launchctl print showed the agent was loaded before bootout.
  if [ "$PRIOR_SERVICE_LOADED" != "1" ]; then
    return 0
  fi
  if ! launchctl bootstrap "$gui" "$PLIST"; then
    echo "restored package files and LaunchAgent plist but failed to load prior ${LABEL}" >&2
    return 1
  fi
  # Do not enable on rollback — preserve prior disabled/enabled domain state.
  launchctl kickstart -k "$gui/${LABEL}" 2>/dev/null || true
  return 0
}

# After a failed live swap or failed bootstrap: payload first, then plist, then old agent.
rollback_install() {
  if ! restore_owned_payload; then
    if [ -n "$PLIST_BACKUP" ] && [ -f "$PLIST_BACKUP" ]; then
      echo "prior LaunchAgent plist backup left at $PLIST_BACKUP" >&2
    fi
    return 1
  fi
  if [ -n "$PLIST_BACKUP" ] && [ -f "$PLIST_BACKUP" ]; then
    if [ -e "$PLIST" ] || [ -L "$PLIST" ]; then
      if ! rm -f "$PLIST"; then
        echo "failed to restore prior LaunchAgent plist (backup left at $PLIST_BACKUP)" >&2
        return 1
      fi
    fi
    if [ -e "$PLIST" ] || [ -L "$PLIST" ]; then
      echo "failed to restore prior LaunchAgent plist: destination still present (backup left at $PLIST_BACKUP)" >&2
      return 1
    fi
    if ! mv -f "$PLIST_BACKUP" "$PLIST"; then
      echo "failed to restore prior LaunchAgent plist (backup left at $PLIST_BACKUP)" >&2
      return 1
    fi
    PLIST_BACKUP=""
    if ! start_prior_service; then
      return 1
    fi
    return 0
  fi
  PLIST_BACKUP=""
  # Fresh install that already replaced the plist: drop the new agent file.
  # If start_service failed before touching the live plist, leave it alone.
  if [ "$SERVICE_PLIST_REPLACED" = "1" ]; then
    if ! rm -f "$PLIST"; then
      echo "failed to remove LaunchAgent plist after failed install" >&2
      return 1
    fi
  fi
  return 0
}

# Install an already-prepared+linted staged plist. Does not write or lint.
# On failure leaves PLIST_BACKUP set for rollback_install (no bootstrap of old agent here).
start_service() {
  staged="$1"
  if ! mkdir -p "$HOME/Library/LaunchAgents"; then
    echo "failed to create LaunchAgents directory" >&2
    return 1
  fi
  PLIST_BACKUP=""
  SERVICE_PLIST_REPLACED=0
  PRIOR_SERVICE_LOADED=0
  if launchctl print "$gui/${LABEL}" >/dev/null 2>&1; then
    PRIOR_SERVICE_LOADED=1
  fi
  if [ -f "$PLIST" ]; then
    # Backup stays outside WORKDIR so EXIT trap cannot lose the sole copy.
    # Assign PLIST_BACKUP only after mktemp yields a nonempty path.
    bak="$(mktemp "${TMPDIR:-/tmp}/macker-plist-bak.XXXXXX")" || {
      echo "failed to backup LaunchAgent plist" >&2
      return 1
    }
    if [ -z "$bak" ] || [ ! -f "$bak" ]; then
      echo "failed to backup LaunchAgent plist" >&2
      return 1
    fi
    if ! cp "$PLIST" "$bak"; then
      rm -f "$bak"
      echo "failed to backup LaunchAgent plist" >&2
      return 1
    fi
    PLIST_BACKUP="$bak"
  fi
  bootout_service
  if ! mv -f "$staged" "$PLIST"; then
    rm -f "$staged"
    # bootout already ran; restore from backup via rollback_install when present.
    SERVICE_PLIST_REPLACED=1
    echo "failed to install LaunchAgent plist" >&2
    return 1
  fi
  SERVICE_PLIST_REPLACED=1
  if ! launchctl bootstrap "$gui" "$PLIST"; then
    echo "failed to load LaunchAgent ${LABEL}" >&2
    return 1
  fi
  rm -f "$PLIST_BACKUP"
  PLIST_BACKUP=""
  launchctl enable "$gui/${LABEL}" 2>/dev/null || true
  launchctl kickstart -k "$gui/${LABEL}" 2>/dev/null || true
  return 0
}

ensure_path() {
  bin="${PREFIX_ABS}/bin"
  case ":$PATH:" in
  *":${bin}:"*) return 0 ;;
  esac
  line="export PATH=\"${bin}:\$PATH\""
  if [ "${MACKER_NO_PROFILE:-0}" = "1" ]; then
    echo "add to PATH: $line"
    return 0
  fi
  shell="$(basename "${SHELL:-/bin/zsh}")"
  case "$shell" in
  bash) rc="$HOME/.bashrc" ;;
  *) rc="$HOME/.zshrc" ;;
  esac
  if [ -f "$rc" ] && grep -F "macker — CLI prefix" "$rc" >/dev/null 2>&1; then
    return 0
  fi
  {
    echo ""
    echo "# macker — CLI prefix"
    echo "$line"
  } >>"$rc"
  echo "added ${bin} to PATH in $rc (open a new terminal)"
}

# Prepare + lint LaunchAgent BEFORE live rm/mv so a bad plist cannot replace
# a working daemon payload. Staged file lives under WORKDIR (EXIT trap).
STAGED_PLIST=""
if [ "$NO_SERVICE" != "1" ]; then
  require_python3
  STAGED_PLIST="$WORKDIR/LaunchAgent.plist.staged"
  rm -f "$STAGED_PLIST"
  if ! write_plist "$STAGED_PLIST"; then
    rm -f "$STAGED_PLIST"
    echo "failed to write LaunchAgent plist" >&2
    exit 1
  fi
  if ! plutil -lint "$STAGED_PLIST" >/dev/null; then
    rm -f "$STAGED_PLIST"
    echo "invalid LaunchAgent plist for prefix: $PREFIX_ABS" >&2
    exit 1
  fi
fi

# Live payload swap — only after plist prepare/lint succeeded (or --no-service).
# Backup prior owned files first so failed swap/bootstrap can restore them.
if ! backup_owned_payload; then
  exit 1
fi

# Live rm/mv/chmod failures restore from PAYLOAD_BACKUP (keep backup if restore fails).
abort_live_payload() {
  echo "$1" >&2
  if ! restore_owned_payload; then
    echo "rollback incomplete after failed package install" >&2
    exit 1
  fi
  exit 1
}

if ! rm -rf "$PREFIX/libexec/macker" "$PREFIX/share/macker"; then
  abort_live_payload "failed to replace package directories in $PREFIX"
fi
for path in $OWNED_PATHS; do
  if ! mv -f "$stage/$path" "$PREFIX/$path"; then
    abort_live_payload "failed to install package files into $PREFIX"
  fi
done
if ! chmod 755 "$PREFIX/bin/macker" "$PREFIX/bin/mackerd"; then
  abort_live_payload "failed to set permissions on installed binaries"
fi
if ! chmod 755 "$PREFIX/libexec/macker/macker" "$PREFIX/libexec/macker/mackerd"; then
  abort_live_payload "failed to set permissions on installed binaries"
fi
if [ -f "$PREFIX/libexec/macker/macker-helper" ]; then
  if ! chmod 755 "$PREFIX/libexec/macker/macker-helper"; then
    abort_live_payload "failed to set permissions on macker-helper"
  fi
fi

if [ "$NO_SERVICE" != "1" ]; then
  if ! start_service "$STAGED_PLIST"; then
    if ! rollback_install; then
      echo "rollback incomplete after failed LaunchAgent load" >&2
      exit 1
    fi
    exit 1
  fi
  discard_payload_backup
  echo "LaunchAgent ${LABEL} loaded"
else
  discard_payload_backup
  echo "start the daemon: ${PREFIX_ABS}/bin/mackerd"
fi

ensure_path

echo ""
echo "next:"
echo "  ${PREFIX_ABS}/bin/macker doctor"
echo "  ${PREFIX_ABS}/bin/macker run --rm alpine echo hello"
echo "optional: sudo ${PREFIX_ABS}/bin/macker helper install"
echo "Compose project: macker compose up -d --build (no Docker CLI needed)"
echo "official docker CLI: run 'macker setup', then 'docker --context macker ...' (your active context is not changed)"
echo "uninstall: curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | bash -s -- --uninstall"
