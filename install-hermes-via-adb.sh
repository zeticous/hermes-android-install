#!/usr/bin/env bash
#
# Install Hermes Agent on an Android phone from a computer with adb.
#
# This script pushes install-hermes-android.sh to the phone and runs it in
# Termux. You can choose the dashboard username and password.
#
# Usage:
#   bash install-hermes-via-adb.sh --user hermes --password my-password
#   bash install-hermes-via-adb.sh            (asks for the password)
#
# Settings:
#   ADB=/path/to/adb        adb program to use (default: adb on PATH)
#   HERMES_WEBAPP_USER      default username (default: hermes)
#   HERMES_WEBAPP_PASSWORD  default password (asks if not set)
#
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLER="$SELF_DIR/install-hermes-android.sh"
ADB="${ADB:-adb}"
SERIAL=""
USER_NAME="${HERMES_WEBAPP_USER:-hermes}"
PASSWORD="${HERMES_WEBAPP_PASSWORD:-}"
WAIT_MIN=60

usage() {
  cat <<'EOF'
Install Hermes Agent on an Android phone from a computer with adb.

Usage: bash install-hermes-via-adb.sh [options]

Options:
  -u, --user NAME        Dashboard username (default: hermes)
  -p, --password PASS    Dashboard password (asks if not given)
  -s, --serial SERIAL    Phone serial from "adb devices" (needed with 2+ phones)
      --script FILE      Installer script to push (default: install-hermes-android.sh)
  -w, --wait MINUTES     Minutes to wait for the install (default: 60)
  -h, --help             Show this help

Environment:
  ADB                    Path to the adb program (default: adb)
  HERMES_WEBAPP_USER     Default username
  HERMES_WEBAPP_PASSWORD Default password

The phone must have USB debugging on, and Termux from F-Droid installed.
When Windows asks you to allow USB debugging, tap Allow.
The phone screen must stay on during the install.
EOF
}

die() { printf '[x] %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    -u|--user)     [ $# -ge 2 ] || die "Missing value for $1"; USER_NAME="$2"; shift 2 ;;
    -p|--password) [ $# -ge 2 ] || die "Missing value for $1"; PASSWORD="$2"; shift 2 ;;
    -s|--serial)   [ $# -ge 2 ] || die "Missing value for $1"; SERIAL="$2"; shift 2 ;;
    --script)      [ $# -ge 2 ] || die "Missing value for $1"; INSTALLER="$2"; shift 2 ;;
    -w|--wait)     [ $# -ge 2 ] || die "Missing value for $1"; WAIT_MIN="$2"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *)             usage >&2; die "Unknown option: $1" ;;
  esac
done

case "$WAIT_MIN" in
  ''|*[!0-9]*) die "Invalid wait time: $WAIT_MIN. Use minutes, for example 60." ;;
esac
[ "$WAIT_MIN" -ge 1 ] || die "Invalid wait time: $WAIT_MIN. Use at least 1 minute."

[ -f "$INSTALLER" ] || die "Installer not found: $INSTALLER. Keep this script next to install-hermes-android.sh, or use --script."

if [ -z "$PASSWORD" ]; then
  if [ -t 0 ]; then
    printf 'Dashboard password for "%s": ' "$USER_NAME"
    read -r -s PASSWORD
    printf '\n'
  else
    die "No password given. Use --password, or set HERMES_WEBAPP_PASSWORD."
  fi
fi

[ -n "$USER_NAME" ] || die "The username is empty."
[ -n "$PASSWORD" ] || die "The password is empty."
case "$USER_NAME$PASSWORD" in
  *$'\n'*|*$'\r'*) die "The username and password must be on one line." ;;
esac
case "$USER_NAME" in
  *[!A-Za-z0-9._@-]*) die "The username can use only letters, numbers, . _ @ -" ;;
esac

shq() {
  local v=${1//\'/\'\\\'\'}
  printf "'%s'" "$v"
}

ADB_ARGS=()
[ -n "$SERIAL" ] && ADB_ARGS=(-s "$SERIAL")
adb_() { MSYS_NO_PATHCONV=1 "$ADB" ${ADB_ARGS[@]+"${ADB_ARGS[@]}"} "$@"; }

# On Windows (Git Bash), adb needs Windows paths for local files.
local_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s' "$1"
  fi
}

command -v "$ADB" >/dev/null 2>&1 || [ -x "$ADB" ] \
  || die "adb not found. Install Android platform-tools, or set ADB to the adb program path."

info "Looking for the phone"
STATE="$(adb_ get-state 2>/dev/null | tr -d '\r' || true)"
if [ "$STATE" != "device" ]; then
  adb_ devices || true
  die "No ready phone found. Connect the phone by USB, turn on USB debugging, and allow this computer on the phone. For 2 or more phones, add --serial."
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Settings file read by the installer in Termux.
{
  printf 'export HERMES_WEBAPP_USER=%s\n' "$(shq "$USER_NAME")"
  printf 'export HERMES_WEBAPP_PASSWORD=%s\n' "$(shq "$PASSWORD")"
} > "$TMP/hermes-install.env"

# Runner: reads the settings, runs the installer, saves the output to the
# phone's Download folder, and writes an end marker the computer can read.
cat > "$TMP/hermes-adb-run.sh" <<'RUNNER_EOF'
#!/data/data/com.termux/files/usr/bin/bash
LOG=/sdcard/Download/hermes-install.log
: > "$LOG"
. /sdcard/Download/hermes-install.env
# Do not leave the password in the shared Download folder.
rm -f /sdcard/Download/hermes-install.env
bash /sdcard/Download/install-hermes-android.sh 2>&1 | tee -a "$LOG"
rc=${PIPESTATUS[0]}
echo "__HERMES_ADB_EXIT__=$rc" >> "$LOG"
RUNNER_EOF

info "Copying files to the phone"
adb_ push "$(local_path "$INSTALLER")" /sdcard/Download/install-hermes-android.sh >/dev/null || die "Could not copy the installer to the phone."
adb_ push "$(local_path "$TMP/hermes-install.env")" /sdcard/Download/hermes-install.env >/dev/null || die "Could not copy the settings to the phone."
adb_ push "$(local_path "$TMP/hermes-adb-run.sh")" /sdcard/Download/hermes-adb-run.sh >/dev/null || die "Could not copy the runner to the phone."
adb_ shell rm -f /sdcard/Download/hermes-install.log >/dev/null 2>&1 || true

info "Opening Termux on the phone"
adb_ shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
adb_ shell am start -n com.termux/.app.TermuxActivity >/dev/null 2>&1 \
  || die "Could not open Termux. Is the Termux app installed?"
sleep 4

info "Starting the installer in Termux"
adb_ shell input text 'bash%s/sdcard/Download/hermes-adb-run.sh' >/dev/null 2>&1 \
  || die "Could not type the command in Termux."
sleep 1
adb_ shell input keyevent 66 >/dev/null 2>&1 || die "Could not press Enter in Termux."

info "Waiting for the installer. This can take 15 to 30 minutes on the first run."
DEADLINE=$(( $(date +%s) + WAIT_MIN * 60 ))
SHOWN=0
EXIT_CODE=""
while :; do
  LOGTEXT="$(adb_ shell cat /sdcard/Download/hermes-install.log 2>/dev/null | tr -d '\r' || true)"
  if [ -n "$LOGTEXT" ]; then
    TOTAL="$(printf '%s\n' "$LOGTEXT" | wc -l | tr -d ' ')"
    if [ "$TOTAL" -gt "$SHOWN" ]; then
      printf '%s\n' "$LOGTEXT" | tail -n "+$((SHOWN + 1))" | head -n "$((TOTAL - SHOWN))"
      SHOWN=$TOTAL
    fi
    if printf '%s\n' "$LOGTEXT" | grep -q '^__HERMES_ADB_EXIT__='; then
      EXIT_CODE="$(printf '%s\n' "$LOGTEXT" | sed -n 's/^__HERMES_ADB_EXIT__=//p' | tail -n 1)"
      break
    fi
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    break
  fi
  sleep 5
done

if [ -z "$EXIT_CODE" ]; then
  adb_ shell rm -f /sdcard/Download/hermes-adb-run.sh >/dev/null 2>&1 || true
  die "The installer did not finish in $WAIT_MIN minutes. Look at the phone's Termux screen, or read /sdcard/Download/hermes-install.log. You can run this script again with --wait with more minutes."
fi

# Remove the temporary files. They can contain the password.
adb_ shell rm -f /sdcard/Download/hermes-install.env /sdcard/Download/hermes-adb-run.sh /sdcard/Download/hermes-install.log >/dev/null 2>&1 || true

if [ "$EXIT_CODE" != "0" ]; then
  die "The installer failed on the phone (exit code $EXIT_CODE). Read the messages above."
fi

info "Done. Hermes is installed on the phone. Use the address and login shown above."
