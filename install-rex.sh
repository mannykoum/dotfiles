#!/usr/bin/env bash
#
# Install Rex (Superlogical's terminal multiplexer) on a Linux VM and serve it
# over the tailnet through the machine's existing Tailscale login.
#
# What it sets up:
#   - the rex package, from Superlogical's repository (their install.sh), so
#     later updates arrive with normal system updates
#   - a personal server for the current account: rex.socket and rex.service
#     enabled, lingering on, so it starts at boot and keeps running after logout
#   - a systemd drop-in that adds `--extra-listen tailnet://:PORT`. Rex then asks
#     the host's tailscaled who each caller is and lets in only devices owned by
#     the machine's Tailscale owner. No new tailnet device, no new sign-in.
#
# Usage:
#   ./install-rex.sh [--port N] [--channel NAME] [--no-tailnet] [--restart]
#
#   --port N        tailnet port (default 7297; 443 is often taken by Tailscale Serve)
#   --channel NAME  Rex release channel: stable, preview or snapshot (default:
#                   stable, or the channel already installed)
#   --no-tailnet    personal server only, reached over SSH; removes the drop-in
#   --restart       restart the server even if sessions are open (ends them)
#
# Run it as the account that will use Rex, over SSH, not as root. It needs sudo
# for the package. Safe to run again: it upgrades Rex, rewrites the drop-in, and
# restarts the server only when the drop-in changed and no sessions are open.
#
# Connect from another device on the tailnet with:
#   rex -S http://<machine>.<tailnet>.ts.net:7297 whoami

set -euo pipefail

PORT=7297
CHANNEL=""
TAILNET=1
FORCE_RESTART=0
INSTALL_URL="https://pkgs.superlogical.com/rex/install.sh"
DROPIN_DIR="$HOME/.config/systemd/user/rex.service.d"
DROPIN="$DROPIN_DIR/tailnet.conf"

say() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '3,/^$/s/^# \{0,1\}//p' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --port) [ $# -ge 2 ] || die "--port needs a value"; PORT="$2"; shift ;;
    --channel) [ $# -ge 2 ] || die "--channel needs a value"; CHANNEL="$2"; shift ;;
    --no-tailnet) TAILNET=0 ;;
    --restart) FORCE_RESTART=1 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

# --- Preflight: check everything before changing anything ---

[ "$(id -u)" -ne 0 ] || die "run as the account that will use Rex, not root"
[ "$(uname -s)" = Linux ] || die "this script is for Linux"
[ -d /run/systemd/system ] || die "Rex's services need systemd, which is not running here"
command -v curl >/dev/null || die "needs curl"
case "$PORT" in '' | *[!0-9]*) die "--port must be a number" ;; esac

# systemctl --user needs the user manager's runtime dir, which an SSH login sets.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
[ -d "$XDG_RUNTIME_DIR" ] ||
  die "no user session ($XDG_RUNTIME_DIR missing); log in over SSH as $(id -un) and run this again"

if [ "$TAILNET" = 1 ]; then
  command -v tailscale >/dev/null ||
    die "tailscale is not installed; install it and log in, or pass --no-tailnet"
  command -v python3 >/dev/null || die "needs python3 to read tailscale's status"
  ts_json=$(tailscale status --json) || die "tailscale status failed; is tailscaled running?"
  read -r ts_state ts_dns ts_tags ts_login < <(python3 -I -c '
import json, sys
d = json.load(sys.stdin)
s = d.get("Self") or {}
u = (d.get("User") or {}).get(str(s.get("UserID")), {})
print(d.get("BackendState") or "-", (s.get("DNSName") or "-").rstrip("."),
      ",".join(s.get("Tags") or []) or "-", u.get("LoginName") or "-")
' <<<"$ts_json") || die "could not read tailscale's status"
  [ "$ts_state" = Running ] ||
    die "Tailscale is $ts_state, not Running; run 'sudo tailscale up' first, or pass --no-tailnet"
  if [ "$ts_tags" != - ]; then
    # A tagged node has no owner, and Rex lets in only the owner by default.
    warn "this machine is tagged ($ts_tags), so it has no owner and Rex will refuse every"
    warn "tailnet caller. Add --tailnet-allow-identified to the drop-in by hand if you want that."
  fi
  if tailscale serve status --json 2>/dev/null | python3 -I -c '
import json, sys
port = sys.argv[1]
d = json.load(sys.stdin) or {}
sys.exit(0 if port in (d.get("TCP") or {}) else 1)
' "$PORT" 2>/dev/null; then
    die "Tailscale Serve already uses port $PORT here; pick another with --port"
  fi
  # ss shows the process only for our own sockets, so a listener that isn't our
  # rex belongs to something else.
  listeners=$(ss -ltnpH "( sport = :$PORT )" 2>/dev/null || true)
  if [ -n "$listeners" ] && ! grep -q '"rex"' <<<"$listeners"; then
    die "something already listens on port $PORT; pick another with --port"
  fi
fi

say "Checking sudo"
sudo -v || die "needs sudo to install the rex package"

# --- Install the package ---

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
say "Downloading $INSTALL_URL"
curl -fsSL -o "$tmp/install.sh" "$INSTALL_URL"
say "Running Superlogical's installer (sha256 $(sha256sum "$tmp/install.sh" | cut -c1-16)…)"
sh "$tmp/install.sh" ${CHANNEL:+--channel "$CHANNEL"}

REX=$(command -v rex) || die "rex is not on PATH after installing"
# Debian and Ubuntu have an unrelated Perl package also named rex; it prints (R)?ex.
"$REX" version 2>/dev/null | head -1 | grep -q '^rex ' ||
  die "$REX is not Superlogical's Rex; see 'apt-cache policy rex'"
say "Installed $("$REX" version | head -1)"

# --- Personal server ---

say "Setting up the personal server"
"$REX" server install
if [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != yes ]; then
  say "Turning on lingering so the server keeps running after logout"
  sudo loginctl enable-linger "$(id -un)"
fi

# --- Tailnet listener ---

changed=0
if [ "$TAILNET" = 1 ]; then
  want=$(cat <<EOF
# Written by install-rex.sh. Serve Rex over the tailnet through this machine's
# tailscaled, reusing its existing login. Only devices owned by the machine's
# Tailscale owner are let in.
[Service]
ExecStart=
ExecStart=$REX server run --log-format text --extra-listen tailnet://:$PORT
EOF
)
  if [ ! -f "$DROPIN" ] || [ "$(cat "$DROPIN")" != "$want" ]; then
    say "Writing $DROPIN"
    mkdir -p "$DROPIN_DIR"
    printf '%s\n' "$want" >"$DROPIN"
    changed=1
  fi
  # Start at boot, not only on the first local rex command, so the tailnet
  # listener is up without anyone logging in.
  systemctl --user enable rex.service
elif [ -f "$DROPIN" ]; then
  say "Removing $DROPIN"
  rm -f "$DROPIN"
  systemctl --user disable rex.service 2>/dev/null || true
  changed=1
fi
systemctl --user daemon-reload

if ! systemctl --user is-active --quiet rex.service; then
  say "Starting the server"
  systemctl --user start rex.service
elif [ "$changed" = 1 ]; then
  sessions=$("$REX" server status 2>/dev/null | sed -n 's/^sessions: *//p')
  if [ "${sessions:-0}" = 0 ] || [ "$FORCE_RESTART" = 1 ]; then
    say "Restarting the server to apply the new options"
    systemctl --user restart rex.service
  else
    say "Not restarting the server: $sessions Rex session(s) are open"
  fi
fi

# --- Check ---

status=$("$REX" server status)
if [ "$TAILNET" = 1 ]; then
  if grep -q "tailnet://:$PORT" <<<"$status"; then
    say "Rex is serving the tailnet on port $PORT for $ts_login's devices"
    echo
    echo "From another device on the tailnet:"
    echo "  rex -S http://$ts_dns:$PORT whoami"
    echo "  rex hosts add ${ts_dns%%.*} http://$ts_dns:$PORT"
    echo "In Rex for Mac: Add Remote Host… with http://$ts_dns:$PORT"
  elif [ "$(sed -n 's/^sessions: *//p' <<<"$status")" != 0 ]; then
    # The drop-in is in place, but the running server predates it.
    warn "Rex sessions are open, so the server still runs with its old options and"
    warn "tailnet://:$PORT starts at its next restart. Restart it with"
    warn "'systemctl --user restart rex.service' (ends every session), or run this"
    warn "script again with --restart."
  else
    die "the server is running but not listening on tailnet://:$PORT; see 'journalctl --user -u rex'"
  fi
else
  say "Rex is running; connect over SSH: rex -S ssh://$(id -un)@$(hostname -f) ls"
fi
