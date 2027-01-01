#!/data/data/com.termux/files/usr/bin/bash
#
# Hermes Agent — one-command installer for Android / Termux
#
# Installs Hermes from the signed APT repository, sets a dashboard password,
# and starts the dashboard so this phone and other devices on the same Wi-Fi
# can open it. Providers, models and API keys are set from the dashboard
# itself once it is open.
#
# Usage:  curl -fsSL <url> | bash
#    or:  bash install-hermes-android.sh
#
set -euo pipefail

# Do not stop on dpkg config-file questions (keep the current file).
export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Published channels: "canary" is the only one currently published.
# Switch to "stable" once https://hermes-assets.nousresearch.com/releases/termux/stable/
# returns a key and a suite.
CHANNEL="${HERMES_CHANNEL:-canary}"
case "$CHANNEL" in
  canary) SUITE="hermes-canary" ;;
  stable) SUITE="hermes-stable" ;;
  *) echo "Unknown HERMES_CHANNEL: $CHANNEL (expected canary or stable)" >&2; exit 2 ;;
esac

REPO_BASE="https://hermes-assets.nousresearch.com/releases/termux/${CHANNEL}"
KEYRING="${PREFIX:-}/etc/apt/keyrings/hermes-agent.asc"
SOURCES="${PREFIX:-}/etc/apt/sources.list.d/hermes-agent.list"

# Official signing key fingerprint. Signature verification is mandatory.
EXPECTED_FPR="C572B5FDD1A29CCFA9A912B6840B0848E139156D"

WEBAPP_PORT="${HERMES_WEBAPP_PORT:-9120}"
WEBAPP_USER="${HERMES_WEBAPP_USER:-}"
# 0.0.0.0 lets other devices on the same Wi-Fi open the dashboard.
WEBAPP_HOST="${HERMES_WEBAPP_HOST:-0.0.0.0}"
HERMES_DIR="${HERMES_HOME:-$HOME/.hermes}"
CONFIG_FILE="$HERMES_DIR/config.yaml"
LOGIN_FILE="$HERMES_DIR/webapp-login.txt"
LAUNCHER="$HERMES_DIR/start-dashboard.sh"
BASHRC="$HOME/.bashrc"
BOOT_SCRIPT="$HOME/.termux/boot/hermes-dashboard.sh"

MIN_FREE_KB=$((2 * 1024 * 1024))   # 2 GB

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*" >&2; exit 1; }

# Print the phone's non-loopback IPv4 address. Print nothing when not found.
# `ip` needs a netlink socket, which Android denies to apps. `ifconfig` uses
# ioctl and still works on Android 15. This function never fails the caller.
detect_lan_ip() {
  local out=""
  if command -v ip >/dev/null 2>&1; then
    out="$( { ip -4 route get 1.1.1.1 2>/dev/null || true; } \
      | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}' )" || true
  fi
  if [ -z "$out" ] && command -v ifconfig >/dev/null 2>&1; then
    out="$( ifconfig 2>/dev/null | awk '
      /^[^ \t]+: flags=/ { iface = $1; sub(/:$/, "", iface) }
      $1 == "inet" && $2 !~ /^127\./ {
        if (iface ~ /^(wlan|swlan|eth|ap)/) { print $2; found = 1; exit }
        if (first == "") first = $2
      }
      END { if (!found && first != "") print first }' )" || true
  fi
  if [ -z "$out" ] && command -v termux-wifi-connectioninfo >/dev/null 2>&1; then
    out="$( termux-wifi-connectioninfo 2>/dev/null | tr -d ' ' \
      | grep -o '"ip":"[^"]*"' | head -n 1 | cut -d'"' -f4 )" || true
  fi
  if [ -z "$out" ] && command -v getprop >/dev/null 2>&1; then
    out="$(getprop dhcp.wlan0.ipaddress 2>/dev/null)" || true
  fi
  case "$out" in
    ""|0.0.0.0|127.0.0.1|localhost) out="" ;;
  esac
  printf '%s' "$out"
}

# Check settings before any change on the device.
case "$WEBAPP_PORT" in
  ''|*[!0-9]*) die "Invalid HERMES_WEBAPP_PORT: '$WEBAPP_PORT'. Use a number, for example 9120." ;;
esac
if [ "$WEBAPP_PORT" -lt 1 ] || [ "$WEBAPP_PORT" -gt 65535 ]; then
  die "Invalid HERMES_WEBAPP_PORT: $WEBAPP_PORT. Use a number from 1 to 65535."
fi

# ---------------------------------------------------------------------------
# 1. Preflight — refuse early rather than half-install
# ---------------------------------------------------------------------------

step "Checking device compatibility"

ARCH="$(uname -m)"
[ "$ARCH" = "aarch64" ] || die "Unsupported architecture: $ARCH. The Hermes Termux package is aarch64 (arm64-v8a) only."

EXPECTED_PREFIX="/data/data/com.termux/files/usr"
[ "${PREFIX:-}" = "$EXPECTED_PREFIX" ] || die "Unsupported Termux prefix: ${PREFIX:-<unset>}. The standard Termux app (prefix $EXPECTED_PREFIX) is required."

info "Architecture: $ARCH"
info "Prefix: $PREFIX"

AVAIL_KB="$(df -Pk "$HOME" | awk 'NR==2 {print $4}')"
[ "${AVAIL_KB:-0}" -ge "$MIN_FREE_KB" ] || die "Not enough free space: $((AVAIL_KB / 1024)) MB available, 2048 MB required."

info "Free space: $((AVAIL_KB / 1024)) MB"

# ---------------------------------------------------------------------------
# 2. Skip work that is already done
# ---------------------------------------------------------------------------

if command -v hermes >/dev/null 2>&1; then
  INSTALLED="$(hermes --version 2>/dev/null || true)"
  if [ -n "$INSTALLED" ]; then
    step "Hermes is already installed"
    info "$INSTALLED"
    SKIP_INSTALL=1
  else
    warn "hermes is on PATH but did not run; reinstalling."
    SKIP_INSTALL=0
  fi
else
  SKIP_INSTALL=0
fi

# ---------------------------------------------------------------------------
# 3. Repository key
# ---------------------------------------------------------------------------

step "Updating package lists and installing tools"
pkg update -y || die "Could not update the package lists. Check your internet connection and run the script again."

NEED=()
command -v curl >/dev/null 2>&1 || NEED+=(curl)
command -v gpg >/dev/null 2>&1 || NEED+=(gnupg)
command -v termux-wake-lock >/dev/null 2>&1 || NEED+=(termux-api)
command -v ip >/dev/null 2>&1 || NEED+=(iproute2)
command -v ifconfig >/dev/null 2>&1 || NEED+=(net-tools)
if [ ${#NEED[@]} -gt 0 ]; then
  info "Installing: ${NEED[*]}"
  pkg install -y "${NEED[@]}" || die "Could not install required tools: ${NEED[*]}"
fi
# gnupg 2.5 in Termux needs libgcrypt 1.12. An older libgcrypt is not
# upgraded by pkg install gnupg, so install the newer one here.
pkg install -y libgcrypt || die "Could not install libgcrypt. Run 'pkg upgrade' and run the script again."

if [ "$SKIP_INSTALL" -eq 0 ]; then
  step "Setting up the Hermes APT repository"

  mkdir -p "$PREFIX/etc/apt/keyrings" "$(dirname "$SOURCES")"
  info "Downloading signing key from $REPO_BASE/key.asc"
  curl -fsSL "$REPO_BASE/key.asc" -o "$KEYRING" \
    || die "Could not download the repository key. Check your connection, or try a different HERMES_CHANNEL."

  # Verify before trusting anything signed by this key.
  # Use a private keyring directory so the check works on a clean Termux.
  GPG_HOME="$HOME/.hermes/gnupg"
  mkdir -p "$GPG_HOME"
  chmod 700 "$GPG_HOME"
  GPG_OUT="$(gpg --homedir "$GPG_HOME" --batch --show-keys --with-fingerprint --with-colons "$KEYRING" 2>&1)" \
    || die "Could not read the signing key with gpg:
$GPG_OUT
Run 'pkg upgrade' and run the script again."
  ACTUAL_FPR="$(printf '%s\n' "$GPG_OUT" | awk -F: '$1 == "fpr" {print $10; exit}')"

  if [ "$ACTUAL_FPR" != "$EXPECTED_FPR" ]; then
    rm -f "$KEYRING"
    die "Repository key fingerprint mismatch.
    expected: $EXPECTED_FPR
    actual:   ${ACTUAL_FPR:-<none>}
    Refusing to install. Do not disable signature verification."
  fi

  info "Key fingerprint verified: $EXPECTED_FPR"

  printf '%s\n' \
    "deb [signed-by=$KEYRING] $REPO_BASE $SUITE main" \
    > "$SOURCES"

  info "Repository configured: $CHANNEL ($SUITE)"

  # Refresh the package lists so the new repository is visible.
  apt update || die "Could not update package lists from the Hermes repository. Check your internet connection and run the script again."

  # -------------------------------------------------------------------------
  # 4. Install
  # -------------------------------------------------------------------------

  step "Installing hermes-agent"
  pkg install -y hermes-agent \
    || die "Installation failed. Check the repository entry in $SOURCES and run 'pkg update' again."
fi

# ---------------------------------------------------------------------------
# 5. Verify the binary actually runs
# ---------------------------------------------------------------------------

step "Verifying the installation"

hash -r 2>/dev/null || true
command -v hermes >/dev/null 2>&1 || die "hermes is not on PATH. Expected a symlink in $PREFIX/bin."

VERSION="$(hermes --version 2>&1)" \
  || die "hermes is installed but failed to run:
$VERSION
This is a known problem with the current Termux package. Report '$VERSION' upstream."

info "$VERSION"

# ---------------------------------------------------------------------------
# 6. Keep the session alive while the dashboard runs
# ---------------------------------------------------------------------------

step "Preparing the session"

if command -v termux-wake-lock >/dev/null 2>&1; then
  if termux-wake-lock; then
    info "Wake lock acquired."
  else
    warn "Wake lock failed. Install the Termux:API app from F-Droid, then run the script again. Android may suspend the dashboard when the screen is off."
  fi
else
  warn "termux-wake-lock not found (install termux-api for it). Android may suspend the dashboard when the screen is off."
fi

# ---------------------------------------------------------------------------
# 7. Dashboard sign-in
# ---------------------------------------------------------------------------
# Remote access needs a sign-in method. Hermes refuses to serve a non-loopback
# host without one. Set a password: one user, one random password.

step "Setting the dashboard password"

WEBAPP_PASSWORD=""
SHOW_PASSWORD=0
LOGIN_KNOWN=0
PASSWORD_CHANGED=0

read_login() { sed -n "s/^$1=//p" "$LOGIN_FILE" 2>/dev/null | head -n 1; }

HAS_AUTH=0
grep -Eq 'basic_auth[[:space:]]*:' "$CONFIG_FILE" 2>/dev/null && HAS_AUTH=1

# Ask questions on the terminal when a person runs the installer in Termux.
# With `curl ... | bash`, the terminal is still on /dev/tty.
# Settings in the environment skip the questions (the adb installer uses them).
ASK=0
if [ -z "${HERMES_WEBAPP_USER:-}" ] && [ -z "${HERMES_WEBAPP_PASSWORD:-}" ]; then
  if [ -t 0 ] || [ -r /dev/tty ]; then
    ASK=1
  fi
fi

# ask PROMPT VARNAME SILENT (SILENT=1 hides the typed text)
ask() {
  local __v=""
  printf '%s' "$1"
  if [ -t 0 ]; then
    if [ "$3" = 1 ]; then IFS= read -r -s __v || true; printf '\n'; else IFS= read -r __v || true; fi
  else
    if [ "$3" = 1 ]; then IFS= read -r -s __v < /dev/tty || true; printf '\n'; else IFS= read -r __v < /dev/tty || true; fi
  fi
  printf -v "$2" '%s' "$__v"
}

random_string() { head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-"$1"; }

check_username() {
  case "$1" in
    *[!A-Za-z0-9._@-]*) die "The username can use only letters, numbers, . _ @ -" ;;
  esac
}

if [ "$HAS_AUTH" -eq 1 ] && [ -z "${HERMES_WEBAPP_PASSWORD:-}" ]; then
  if [ -n "${HERMES_WEBAPP_USER:-}" ]; then
    die "A dashboard password is already set. To change the username, set HERMES_WEBAPP_PASSWORD too."
  fi
  STORED_USER="$(read_login USERNAME)"
  STORED_PASS="$(read_login PASSWORD)"
  SHOW_PASSWORD="$(read_login SHOW_PASSWORD)"
  [ -n "$SHOW_PASSWORD" ] || SHOW_PASSWORD=1
  [ -n "$STORED_USER" ] && WEBAPP_USER="$STORED_USER"
  [ -n "$WEBAPP_USER" ] || WEBAPP_USER="hermes"
  if [ -n "$STORED_PASS" ]; then
    WEBAPP_PASSWORD="$STORED_PASS"
    LOGIN_KNOWN=1
    info "Dashboard sign-in is ready. The password stays the same."
  else
    info "Dashboard sign-in is already set up, but the password is not saved on this phone."
  fi
  if [ "$ASK" -eq 1 ]; then
    NEW_USER=""
    NEW_PASS=""
    echo
    echo "Dashboard login. Press Enter to keep the current value."
    ask "  Username [$WEBAPP_USER]: " NEW_USER 0
    ask "  Password [keep current]: " NEW_PASS 1
    if [ -n "$NEW_USER" ]; then
      check_username "$NEW_USER"
      WEBAPP_USER="$NEW_USER"
    fi
    if [ -n "$NEW_PASS" ]; then
      WEBAPP_PASSWORD="$NEW_PASS"
      SHOW_PASSWORD=0
      LOGIN_KNOWN=1
    fi
    if [ -n "$NEW_USER" ] || [ -n "$NEW_PASS" ]; then
      PASSWORD_CHANGED=1
      info "Saving the new dashboard login."
      hermes config set dashboard.basic_auth.username "$WEBAPP_USER" >/dev/null \
        || die "Could not save the dashboard username."
      if [ -n "$NEW_PASS" ]; then
        hermes config set dashboard.basic_auth.password "$WEBAPP_PASSWORD" >/dev/null \
          || die "Could not save the dashboard password."
      fi
    else
      info "The login stays the same."
    fi
  fi
else
  if [ -n "${HERMES_WEBAPP_PASSWORD:-}" ]; then
    WEBAPP_PASSWORD="$HERMES_WEBAPP_PASSWORD"
    SHOW_PASSWORD=0
    [ -n "$WEBAPP_USER" ] || WEBAPP_USER="hermes"
    info "Using the password from HERMES_WEBAPP_PASSWORD."
  fi
  if [ "$ASK" -eq 1 ]; then
    ASK_USER=""
    ASK_PASS=""
    echo
    echo "Set the dashboard login. Press Enter for username hermes and a random password."
    ask "  Username [hermes]: " ASK_USER 0
    ask "  Password [random]: " ASK_PASS 1
    [ -n "$ASK_USER" ] && WEBAPP_USER="$ASK_USER"
    if [ -z "$WEBAPP_PASSWORD" ] && [ -n "$ASK_PASS" ]; then
      WEBAPP_PASSWORD="$ASK_PASS"
      SHOW_PASSWORD=0
    fi
  fi
  if [ -z "$WEBAPP_USER" ]; then
    WEBAPP_USER="hermes"
  fi
  check_username "$WEBAPP_USER"
  if [ -z "$WEBAPP_PASSWORD" ]; then
    WEBAPP_PASSWORD="$(random_string 20)"
    SHOW_PASSWORD=1
    info "Generated a random password."
  fi
  info "Saving the dashboard login."
  hermes config set dashboard.basic_auth.username "$WEBAPP_USER" >/dev/null \
    || die "Could not save the dashboard username."
  hermes config set dashboard.basic_auth.password "$WEBAPP_PASSWORD" >/dev/null \
    || die "Could not save the dashboard password."
  HAS_SECRET=0
  if [ -f "$CONFIG_FILE" ] && awk '/basic_auth:/ { f = 1; next } f && /^[^[:space:]]/ { f = 0 } f && /secret[[:space:]]*:/ { found = 1 } END { exit !found }' "$CONFIG_FILE" 2>/dev/null; then
    HAS_SECRET=1
  fi
  if [ "$HAS_SECRET" -eq 0 ]; then
    WEBAPP_SECRET="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    hermes config set dashboard.basic_auth.secret "$WEBAPP_SECRET" >/dev/null \
      || die "Could not save the dashboard session key."
  fi
  LOGIN_KNOWN=1
  PASSWORD_CHANGED=1
fi

# This Hermes version sets the webapp address in config.yaml.
step "Configuring the dashboard"
hermes config set webapp.enabled true >/dev/null || die "Could not enable the webapp."
hermes config set webapp.host "$WEBAPP_HOST" >/dev/null || die "Could not set the dashboard address."
hermes config set webapp.port "$WEBAPP_PORT" >/dev/null || die "Could not set the dashboard port."

# Find the phone's Wi-Fi address so the login file shows a usable IP.
# The dashboard still binds to 0.0.0.0 (see config.yaml) so other devices
# on the Wi-Fi can open it. Keep the saved address when the lookup fails,
# so a re-run does not lose a usable address.
INSTALL_LAN_IP="$(detect_lan_ip || true)"
if [ -z "$INSTALL_LAN_IP" ] && [ -f "$LOGIN_FILE" ]; then
  SAVED_HOST="$(sed -n 's/^HOST=//p' "$LOGIN_FILE" 2>/dev/null | head -n 1)" || true
  case "$SAVED_HOST" in
    ""|0.0.0.0|127.0.0.1|localhost) : ;;
    *) INSTALL_LAN_IP="$SAVED_HOST" ;;
  esac
fi
[ -n "$INSTALL_LAN_IP" ] || INSTALL_LAN_IP="$WEBAPP_HOST"

# Save the login on the phone. The user can read it again later.
if [ -n "$WEBAPP_PASSWORD" ]; then
  mkdir -p "$HERMES_DIR"
  (
    umask 077
    {
      printf 'USERNAME=%s\n' "$WEBAPP_USER"
      printf 'PASSWORD=%s\n' "$WEBAPP_PASSWORD"
      printf 'SHOW_PASSWORD=%s\n' "$SHOW_PASSWORD"
      printf 'HOST=%s\n' "$INSTALL_LAN_IP"
      printf 'PORT=%s\n' "$WEBAPP_PORT"
    } > "$LOGIN_FILE"
  ) || warn "Could not save the login to $LOGIN_FILE."
fi

# ---------------------------------------------------------------------------
# 8. Start the dashboard automatically
# ---------------------------------------------------------------------------
# The user should not type commands again. This launcher starts the dashboard
# in the background and shows the login. It runs when Termux opens, and at
# phone boot if the Termux:Boot app is installed.

step "Setting up automatic start"

cat > "$LAUNCHER" <<'LAUNCHER_EOF'
#!/data/data/com.termux/files/usr/bin/bash
# Starts the Hermes dashboard. This file is written by install-hermes-android.sh.
LOGIN_FILE="${HERMES_HOME:-$HOME/.hermes}/webapp-login.txt"

get() { sed -n "s/^$1=//p" "$LOGIN_FILE" 2>/dev/null | head -n 1; }

PORT="$(get PORT)"; [ -n "$PORT" ] || PORT=9120
HOST="$(get HOST)"; [ -n "$HOST" ] || HOST=0.0.0.0

# The dashboard is ready when the port answers and the gateway reports that
# it is running. The port can open before that on the first start.
ready() {
  (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null || return 1
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 3 "http://127.0.0.1:$PORT/api/status" 2>/dev/null \
      | grep -q '"gateway_running":true' || return 1
  fi
  return 0
}

WAITED=0
WAIT_MAX=2400
if ready; then
  STATE="running"
else
  if command -v termux-wake-lock >/dev/null 2>&1; then
    termux-wake-lock >/dev/null 2>&1 || true
  fi
  nohup hermes webapp --no-open \
    >> "${LOGIN_FILE%/*}/webapp.log" 2>&1 &
  echo
  echo "Starting the Hermes dashboard."
  echo "On the first start, Hermes builds the web interface."
  echo "That takes 10 to 20 minutes. Other starts take a few seconds."
  echo "Keep Termux open and wait."
  STATE="not_ready"
  while [ "$WAITED" -lt "$WAIT_MAX" ]; do
    sleep 5
    WAITED=$((WAITED + 5))
    if ready; then
      STATE="running"
      break
    fi
    if [ $((WAITED % 60)) -eq 0 ]; then
      echo "  Still starting... $((WAITED / 60)) minute(s) passed. Please wait."
    fi
  done
fi

# The phone's Wi-Fi address, for other devices.
# `ip` needs a netlink socket, which Android denies to apps. `ifconfig` uses
# ioctl and still works on Android 15.
detect_lan_ip() {
  local out=""
  if command -v ip >/dev/null 2>&1; then
    out="$( { ip -4 route get 1.1.1.1 2>/dev/null || true; } \
      | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}' )" || true
  fi
  if [ -z "$out" ] && command -v ifconfig >/dev/null 2>&1; then
    out="$( ifconfig 2>/dev/null | awk '
      /^[^ \t]+: flags=/ { iface = $1; sub(/:$/, "", iface) }
      $1 == "inet" && $2 !~ /^127\./ {
        if (iface ~ /^(wlan|swlan|eth|ap)/) { print $2; found = 1; exit }
        if (first == "") first = $2
      }
      END { if (!found && first != "") print first }' )" || true
  fi
  if [ -z "$out" ] && command -v termux-wifi-connectioninfo >/dev/null 2>&1; then
    out="$( termux-wifi-connectioninfo 2>/dev/null | tr -d ' ' \
      | grep -o '"ip":"[^"]*"' | head -n 1 | cut -d'"' -f4 )" || true
  fi
  if [ -z "$out" ] && command -v getprop >/dev/null 2>&1; then
    out="$(getprop dhcp.wlan0.ipaddress 2>/dev/null)" || true
  fi
  case "$out" in
    ""|0.0.0.0|127.0.0.1|localhost) out="" ;;
  esac
  printf '%s' "$out"
}
LAN_IP="$(detect_lan_ip || true)"
if [ -z "$LAN_IP" ]; then
  LAN_IP="$HOST"
fi

echo
if [ "$STATE" = "running" ]; then
  echo "Hermes dashboard: ready"
else
  echo "Hermes dashboard: not ready after $((WAIT_MAX / 60)) minutes."
  echo "It may still be building. Open Termux again to check."
  echo "Read the log: ${LOGIN_FILE%/*}/webapp.log"
fi
echo "  Username: $(get USERNAME)"
PASS="$(get PASSWORD)"
SHOW_PASS="$(get SHOW_PASSWORD)"
if [ -n "$PASS" ] && [ "$SHOW_PASS" != 0 ]; then
  echo "  Password: $PASS"
elif [ -n "$PASS" ]; then
  echo "  Password: the one you chose"
fi
if [ "$STATE" = "running" ]; then
  if [ -n "$LAN_IP" ]; then
    echo "  Phone IP: $LAN_IP"
    echo "  Open on another device on the same Wi-Fi: http://$LAN_IP:$PORT"
  else
    echo "  Phone IP: not found. Connect the phone to Wi-Fi and open Termux again."
    echo "  Or find the phone IP in Android Settings > Wi-Fi > your network."
  fi
fi
echo "  Log: ${LOGIN_FILE%/*}/webapp.log"
echo
LAUNCHER_EOF
chmod +x "$LAUNCHER"

# Add the hook to ~/.bashrc one time.
touch "$BASHRC"
if ! grep -q 'Hermes dashboard auto-start' "$BASHRC" 2>/dev/null; then
  {
    printf '\n# >>> Hermes dashboard auto-start >>>\n'
    printf '# Start the Hermes dashboard each time Termux opens.\n'
    printf 'case $- in\n'
    printf '  *i*) [ -f "%s" ] && bash "%s" ;;\n' "$LAUNCHER" "$LAUNCHER"
    printf 'esac\n'
    printf '# <<< Hermes dashboard auto-start <<<\n'
  } >> "$BASHRC"
  info "Termux will start the dashboard each time you open it."
else
  info "Automatic start is already set up in $BASHRC."
fi

# Termux:Boot runs this file at phone start, if the app is installed.
mkdir -p "$(dirname "$BOOT_SCRIPT")"
{
  printf '#!/data/data/com.termux/files/usr/bin/bash\n'
  printf 'bash "%s" >/dev/null 2>&1 &\n' "$LAUNCHER"
} > "$BOOT_SCRIPT"
chmod +x "$BOOT_SCRIPT"

# ---------------------------------------------------------------------------
# 9. Start the dashboard
# ---------------------------------------------------------------------------

# A running dashboard keeps the old login in memory. Restart it so the new
# login works now, not only after the next start.
if [ "$PASSWORD_CHANGED" -eq 1 ] && curl -fsS --max-time 3 "http://127.0.0.1:$WEBAPP_PORT/api/status" >/dev/null 2>&1; then
  step "Applying the new login"
  info "Restarting the dashboard. This takes about one minute."
  hermes gateway restart --interrupt --detach >/dev/null 2>&1 || true
  WENT_DOWN=0
  T=0
  while [ "$T" -lt 60 ]; do
    sleep 3
    T=$((T + 3))
    if ! curl -fsS --max-time 2 "http://127.0.0.1:$WEBAPP_PORT/api/status" 2>/dev/null | grep -q '"gateway_running":true'; then
      WENT_DOWN=1
      break
    fi
  done
  READY_AGAIN=0
  if [ "$WENT_DOWN" -eq 1 ]; then
    T=0
    while [ "$T" -lt 300 ]; do
      sleep 3
      T=$((T + 3))
      if curl -fsS --max-time 2 "http://127.0.0.1:$WEBAPP_PORT/api/status" 2>/dev/null | grep -q '"gateway_running":true'; then
        READY_AGAIN=1
        break
      fi
    done
  fi
  if [ "$READY_AGAIN" -eq 1 ]; then
    info "The new login is active."
  else
    warn "The dashboard did not restart in time. Open Termux again, or stop and open Termux."
  fi
fi

step "Starting the dashboard"

# The launcher starts hermes webapp in the background and prints the login.
# No Ctrl+C is needed on a phone.
bash "$LAUNCHER"

info "Setup is done. The dashboard runs in the background."
info "You can switch to another app or turn off the screen."
info "Do not swipe Termux away from recent apps: that stops the dashboard."
info "If the dashboard stops, open Termux to start it again."
info "Set your provider, model and API key in the dashboard pages."
info "For access away from your Wi-Fi, see README.md (Tailscale)."
