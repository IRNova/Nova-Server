#!/usr/bin/env bash
# =============================================================================
#  Nova Node: one-line VPS installer for the full Nova panel
#
#  Installs xray-core + the Nova node agent and wires them together so ONE
#  public port (443) serves both the admin panel and the tunnel:
#    - xray terminates TLS on :443 and dispatches by path
#        <wsPath>     -> the VLESS/VMess/Trojan tunnel inbounds (loopback)
#        everything else -> the agent's HTTP panel + browser dashboard
#  The agent is managed from the Nova app, a browser (https://<your-vps>), or
#  the built-in Telegram bot. Runs entirely on YOUR server; nothing is sent out.
#
#  Run on your own VPS (Debian/Ubuntu):
#     bash <(curl -fsSL https://raw.githubusercontent.com/IRNova/Nova-Server/main/nova-node.sh)
#
#  Options (env vars):
#     NOVA_ADMIN_PASS=...   panel admin password (a random one is generated if unset)
#     NOVA_DOMAIN=...       a domain that points at this server (optional). Without
#                          one, the node uses the public IP with a self-signed cert
#                          and the app's "no domain" switch.
#     NOVA_PANEL_PATH=...   secret panel subpath (stealth). Unset = a random one is
#                          generated on a fresh install; "none" = panel at the root.
#     NOVA_PANEL_PORT=...   extra HTTPS port that serves only the panel (optional).
#     NOVA_NO_PROMPT=1      never ask questions (use env values / defaults).
#     NOVA_XRAY_VERSION=... Xray version for a NEW install, for example 26.12.22.
#                          Unset or "latest" = the newest stable release.
#
#  Managed-node (fleet) mode: install a box that is driven from a main panel,
#  with no panel of its own. The main panel's "Add node" button prints the exact
#  one-liner, which sets:
#     NOVA_JOIN_URL=...     the main panel's address
#     NOVA_JOIN_TOKEN=...   a one-time join token from that panel
#  The node installs, registers itself with the main panel, and then locks its
#  own panel (a stub page, no sign-in). Everything else installs the same way.
# =============================================================================
set -euo pipefail

# The public release channel. A preview or mirror copy of this script overrides
# the two URLs below; either way the node is pinned to whatever it installed
# from, and PUBLIC_TARBALL_URL is what "is this the public build" is measured
# against, so it must keep pointing at the real release.
PUBLIC_TARBALL_URL="https://raw.githubusercontent.com/IRNova/Nova-Server/main/nova-node-agent.tar.gz"
TARBALL_URL="${NOVA_TARBALL_URL:-$PUBLIC_TARBALL_URL}"
PUBLIC_VERSION_URL="https://raw.githubusercontent.com/IRNova/Nova-Server/main/nova-node-agent.version"
VERSION_URL="${NOVA_VERSION_URL:-$PUBLIC_VERSION_URL}"
# Set to 1 only in a published preview/mirror copy of this script. Env cannot
# turn it on, so a pasted NOVA_TARBALL_URL= cannot make itself permanent.
PERSIST_CHANNEL=0
AGENT_DIR=/opt/nova-node-agent
CERT_DIR=/etc/nova

# Verify a downloaded archive against a pinned SHA-256. Fails CLOSED: a host
# with no sha256 tool refuses rather than installing something unchecked, which
# is the rule the self-updater learned the hard way in 1.34.1.
sha_is() { # file expected
  _got=""
  if command -v sha256sum >/dev/null 2>&1; then _got="$(sha256sum "$1" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then _got="$(shasum -a 256 "$1" | awk '{print $1}')"
  else return 1; fi
  [ "$_got" = "$2" ]
}

DB_DIR=/var/lib/nova

c_grn=$'\033[0;32m'; c_red=$'\033[0;31m'; c_yel=$'\033[1;33m'; c_cyn=$'\033[0;36m'; c_bld=$'\033[1m'; c_rst=$'\033[0m'
say()  { printf '%s\n' "${c_cyn}==>${c_rst} $*"; }
ok()   { printf '%s\n' "${c_grn}OK${c_rst}  $*"; }
warn() { printf '%s\n' "${c_yel}!!${c_rst}  $*"; }
die()  { printf '%s\n' "${c_red}xx${c_rst}  $*" >&2; exit 1; }
mark_owned() {
  install -d -m 700 "$DB_DIR/.owned"
  : > "$DB_DIR/.owned/$1"
  chmod 600 "$DB_DIR/.owned/$1"
}

[ "$(id -u)" = 0 ] || die "Please run as root (sudo)."

# One run at a time. Two at once share the database, the units and, for a node, the
# API token: each would withdraw the one the other has just registered.
#
# A helper holds the lock and lets go within a second of this shell being gone. An
# inherited descriptor would not do: what a killed run leaves behind (apt, curl)
# would keep it, and the next run would wait for that.
INSTALL_LOCK=/run/nova-install.lock
INSTALL_LOCK_WAIT=600
if command -v flock >/dev/null 2>&1; then
  exec 8< <(
    exec </dev/null 2>/dev/null
    # Root only: whoever can read the file can hold the lock.
    umask 077
    rc=0
    flock -E 75 -w "$INSTALL_LOCK_WAIT" "$INSTALL_LOCK" \
      sh -c 'echo held; while kill -0 "$1" 2>/dev/null; do sleep 1; done' _ "$$" || rc=$?
    if [ "$rc" = 75 ]; then echo busy; else echo none; fi
  )
  LOCKED=""
  read -r -t 3 -u 8 LOCKED || true
  if [ -z "$LOCKED" ]; then
    say "Another Nova install is running on this server. Waiting for it to finish (up to $((INSTALL_LOCK_WAIT / 60)) minutes)..."
    read -r -u 8 LOCKED || true
  fi
  case "$LOCKED" in
    held) ;;
    busy) die "Another Nova install is still running, so this one stopped without changing anything. Run it again when the other one has finished." ;;
    *) warn "Could not take the install lock. Do not start a second install before this one has finished." ;;
  esac
else
  warn "The flock command is missing. Do not start a second install before this one has finished."
fi

# Is another package manager holding apt's locks?
#
# A freshly created cloud VPS runs its own apt on boot (cloud-init, and
# unattended-upgrades right behind it). An installer that starts during that
# window does not get a clean error: apt-get update fails to take the lock, the
# package list stays stale, and the next `apt-get install` quietly resolves
# against whatever the distro already knew about. That is not hypothetical, it
# is how a node ended up running Ubuntu's Node 18 when this script asked for 24.
#
# Ask whether the LOCK is held, not whether something is named like apt.
#
# The first version of this asked `pgrep -f unattended-upgrade`, and that is
# true on an idle Ubuntu box forever: unattended-upgrades.service runs
# `/usr/share/unattended-upgrades/unattended-upgrade-shutdown --wait-for-signal`
# for the whole uptime of the machine, waiting for a shutdown that has not been
# requested. It is not an upgrade. So every install waited the full five
# minutes, twice, printed "still busy", then ran apt perfectly well, and
# rebooting never helped because the service comes straight back. Reported from
# a fresh VPS and reproduced in a container.
_uu_upgrading() {
  # An unattended upgrade that is genuinely running, never the shutdown helper.
  for _pid in $(pgrep -f 'unattended-upgrade' 2>/dev/null); do
    case "$(tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null)" in
      *unattended-upgrade-shutdown*) ;;
      *) return 0 ;;
    esac
  done
  return 1
}

apt_busy() {
  # The authoritative answer when we can get it: dpkg and apt hold these files
  # open for exactly as long as they hold the lock, so this cannot be fooled by
  # a process that merely has a similar name.
  if command -v fuser >/dev/null 2>&1; then
    for _l in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock \
              /var/cache/apt/archives/lock /var/lib/apt/lists/lock; do
      [ -e "$_l" ] || continue
      if fuser "$_l" >/dev/null 2>&1; then return 0; fi
    done
    return 1
  fi
  # Before the prerequisites are installed there may be no fuser, so fall back
  # to process names, with the shutdown helper excluded.
  for _p in apt apt-get dpkg; do
    if pgrep -x "$_p" >/dev/null 2>&1; then return 0; fi
  done
  _uu_upgrading
}

# Every fetch from a third party is bounded, because an install that stops with
# no output is indistinguishable from one that crashed.
#
# `curl -fsSL` with no timeout waits essentially forever. A fresh VPS reported
# an install that stopped dead after sing-box and never reached AmneziaWG: the
# next thing to run was an unbounded download of grpcurl, and it hung. Every
# other optional component had the same shape, so it would have hung at the
# next one anyway.
#
# --connect-timeout is the one that matters most: a host whose IPv6 route is
# broken stalls on connect rather than failing, which is the common way this
# presents on a cloud VPS. --max-time bounds the transfer itself, and the
# retries cover a flaky link without turning a hang into a longer hang. Callers
# that move more bytes pass their own --max-time; curl takes the last one given.
dl() {
  curl -fsSL --connect-timeout 15 --max-time 180 \
    --retry 2 --retry-delay 3 --retry-connrefused "$@"
}

# Wait for it, rather than racing it and installing the wrong thing. Bounded, so
# a stuck package manager delays the install instead of hanging it forever, and
# announced, so five silent minutes do not look like a frozen script.
wait_for_apt() {
  if ! apt_busy; then return 0; fi
  say "Waiting for another package manager to finish (a freshly booted VPS updates itself on boot)"
  _waited=0
  while apt_busy; do
    if [ "$_waited" -ge 300 ]; then
      warn "Package manager still busy after 5 minutes; continuing anyway."
      return 0
    fi
    sleep 5
    _waited=$((_waited + 5))
  done
  ok "package manager free after ${_waited}s"
}


# ---- setup questions ---------------------------------------------------------
# Asked up front so the rest of the install runs unattended. Reads /dev/tty so
# both `bash <(curl ...)` and `curl ... | bash` forms work; with no terminal (or
# NOVA_NO_PROMPT=1) the env values / defaults are used silently.
ask() { # prompt  ->  REPLY
  REPLY=""
  [ "${NOVA_NO_PROMPT:-0}" = 1 ] && return 0
  # Whether /dev/tty can actually be OPENED, not whether the device node is
  # readable. A process with no controlling terminal (the installer bot's ssh,
  # or `ssh host 'bash <(curl ...)'`) still passes `[ -r /dev/tty ]`, because
  # that only checks permissions on the node, and then open() fails with ENXIO
  # and bash prints "/dev/tty: No such device or address" for every prompt. The
  # install was always fine; it just looked like it had errored three times.
  { : > /dev/tty; } 2>/dev/null || return 0
  printf '%s' "${c_cyn}?${c_rst} $1 " > /dev/tty 2>/dev/null || return 0
  IFS= read -r REPLY < /dev/tty || REPLY=""
}

# Managed-node mode when the main panel handed us a join URL + token. The node
# has no panel of its own, so the panel path/port questions do not apply; a
# domain is still honored (a node with a real cert is nicer for the parent).
NODE_MODE=0
if [ -n "${NOVA_JOIN_URL:-}" ] && [ -n "${NOVA_JOIN_TOKEN:-}" ]; then
  NODE_MODE=1
  NOVA_NO_PROMPT=1
  say "Managed-node install: this box will be controlled from ${NOVA_JOIN_URL}"
fi

if [ "$NODE_MODE" = 0 ] && [ -z "${NOVA_DOMAIN:-}" ]; then
  ask "Do you have a domain pointing at this server? It gets a trusted (Let's Encrypt) certificate automatically. [y/N]"
  case "$REPLY" in
    [yY]*)
      ask "Domain (e.g. node.example.com):"
      NOVA_DOMAIN="$(printf '%s' "$REPLY" | tr -d '[:space:]')"
      if [ -n "$NOVA_DOMAIN" ]; then
        ask "Email for certificate expiry notices (optional, Enter to skip):"
        NOVA_DOMAIN_EMAIL="$(printf '%s' "$REPLY" | tr -d '[:space:]')"
      fi
      ;;
  esac
fi

if [ "$NODE_MODE" = 0 ] && [ -z "${NOVA_PANEL_PATH:-}" ]; then
  ask "Secret panel path: hides the panel behind https://<server>/<path>/ so scanners see nothing. [Enter = auto-generate / type your own / \"none\" = panel at the root]"
  case "$(printf '%s' "$REPLY" | tr -d '[:space:]')" in
    "")     NOVA_PANEL_PATH="" ;;   # stays empty -> auto-generated below on a fresh install
    none|no) NOVA_PANEL_PATH="none" ;;
    *)      NOVA_PANEL_PATH="$(printf '%s' "$REPLY" | tr -d '[:space:]/')" ;;
  esac
fi
if [ -n "${NOVA_PANEL_PATH:-}" ] && [ "$NOVA_PANEL_PATH" != "none" ] \
   && ! printf '%s' "$NOVA_PANEL_PATH" | grep -qE '^[A-Za-z0-9_-]{3,64}$'; then
  warn "Panel path must be 3-64 letters/digits/-/_ ; a random one will be generated instead."
  NOVA_PANEL_PATH=""
fi

if [ "$NODE_MODE" = 0 ] && [ -z "${NOVA_PANEL_PORT:-}" ]; then
  ask "Extra panel port (the panel also gets its own HTTPS port, e.g. 2053). [Enter = none, panel stays on 443]"
  NOVA_PANEL_PORT="$(printf '%s' "$REPLY" | tr -d '[:space:]')"
fi
if [ -n "${NOVA_PANEL_PORT:-}" ] && ! printf '%s' "$NOVA_PANEL_PORT" | grep -qE '^[0-9]{1,5}$'; then
  warn "Panel port must be a number; skipping the extra port."
  NOVA_PANEL_PORT=""
fi

# Front port: Nova's panel + proxy front normally binds :443. If :443 is already
# taken by another service on this box, offer an alternate so the WHOLE front (and
# every generated panel/subscription link) uses that port instead. Only relevant
# for a full panel install; a managed node keeps :443.
FRONT_PORT="${NOVA_FRONT_PORT:-443}"
if [ "$NODE_MODE" = 0 ] && [ "$FRONT_PORT" = 443 ] && command -v ss >/dev/null 2>&1; then
  if ss -tlnH "sport = :443" 2>/dev/null | grep -q . && ! ss -tlnpH "sport = :443" 2>/dev/null | grep -qi xray; then
    ask ":443 is already used by another service on this server. Enter an alternate HTTPS port for the Nova panel + proxy (e.g. 4430) so the whole front and its links use it. [Enter = keep 443]"
    ALT="$(printf '%s' "$REPLY" | tr -d '[:space:]')"
    if printf '%s' "$ALT" | grep -qE '^[0-9]{1,5}$' && [ "$ALT" -ge 1 ] && [ "$ALT" -le 65535 ] && [ "$ALT" != 443 ]; then
      FRONT_PORT="$ALT"
      warn "Nova will serve its front on :$FRONT_PORT. Make sure that port is open to the internet."
    fi
  fi
fi

# ---- ports -------------------------------------------------------------------
# What this install will bind, said out loud before it binds anything.
#
# Reported because an operator running Nova alongside other services asked for
# it: they had moved a dockerised Nova to :4443 and had no way to know what else
# Nova was going to take. Nova asks about :443 and the extra panel port above;
# everything else was silent until something failed to start.
#
# The two loopback ports are the ones this can actually FIX without asking. They
# are internal (the agent's own HTTP port and xray's gRPC API), nothing outside
# the box reaches them, and their numbers are written to agent.env, so moving
# one off a collision costs nothing and needs no decision from anybody. A public
# port is the opposite: moving it changes every link this node hands out, so
# those are reported and left alone.
port_busy() {
  command -v ss >/dev/null 2>&1 || return 1
  ss -tlnH "sport = :$1" 2>/dev/null | grep -q .
}
# The first free port at or after $1, giving up after 40 tries.
free_port_from() {
  _p="$1"; _n=0
  while [ "$_n" -lt 40 ]; do
    port_busy "$_p" || { printf '%s' "$_p"; return 0; }
    _p=$((_p + 1)); _n=$((_n + 1))
  done
  printf '%s' "$1"
}

# An existing install KEEPS the port it already has, and that is the whole rule.
#
# Nova's own agent is listening on 8088 during a re-run, so probing for a free
# port finds its own process and walks to 8089. The agent would move; xray's
# front, which falls back to the agent by number, would not, and the panel and
# every /sub would answer on :443 with nothing behind them. The readiness poll
# below would still pass, because it reads the new port, so the installer would
# print a clean success over a node whose public surface just died. Every
# further re-run would walk it again.
#
# The :443 probe twenty lines up already excludes Nova's own process for exactly
# this reason. This does it by remembering rather than by sniffing, because the
# answer is written down: a port only gets chosen on a node that has none.
# Read only when the file is THERE, and never let its absence end the install.
#
# `set -o pipefail` is on. On a fresh machine agent.env does not exist, so sed
# exits non-zero, pipefail hands that status to the whole pipeline, the
# assignment inherits it, and `set -e` kills the script. Silently, because the
# 2>/dev/null that hides sed's complaint hides the only clue too: the installer
# asked its questions and returned to the prompt with no output at all.
#
# That is every FIRST install, which is the one case the re-run logic above was
# never exercised against. `|| true` on each read, and an existence check, so a
# missing or unreadable file simply means "no previous port", which is exactly
# what a fresh machine has.
prev_env_val() {
  [ -r "$CERT_DIR/agent.env" ] || return 0
  sed -n "$1" "$CERT_DIR/agent.env" 2>/dev/null | tail -n 1 || true
}
PREV_AGENT_PORT="$(prev_env_val 's/^NOVA_PORT=//p' || true)"
case "$PREV_AGENT_PORT" in ''|*[!0-9]*) PREV_AGENT_PORT="" ;; esac
PREV_API_PORT="$(prev_env_val 's/^NOVA_XRAY_API=127\.0\.0\.1://p' || true)"
case "$PREV_API_PORT" in ''|*[!0-9]*) PREV_API_PORT="" ;; esac

NOVA_AGENT_PORT="${PREV_AGENT_PORT:-$(free_port_from 8088)}"
NOVA_XRAY_API_PORT="${PREV_API_PORT:-$(free_port_from 10085)}"
[ "$NOVA_AGENT_PORT" != 8088 ] \
  && warn "127.0.0.1:8088 is in use, so the Nova agent will listen on 127.0.0.1:$NOVA_AGENT_PORT instead."
[ "$NOVA_XRAY_API_PORT" != 10085 ] \
  && warn "127.0.0.1:10085 is in use, so the xray API will listen on 127.0.0.1:$NOVA_XRAY_API_PORT instead."

# Plain stdout, like say/ok/warn. This is a REPORT, not a prompt.
#
# It was written to /dev/tty, copied from `ask`, which needs a terminal because
# it reads an answer. Nothing here reads anything. Over ssh there is no
# controlling terminal, so every line printed
# `/dev/tty: No such device or address` instead of the report, and the
# `2>/dev/null || true` could not stop it: bash reports a failed redirection
# itself, before the command runs, so the command's own stderr redirect never
# sees it. That made the ports report unreadable on exactly the path most
# updates take, including the installer bot.
say "Ports this install will use"
printf '   %-22s %s\n' "${FRONT_PORT:-443}/tcp" "panel and proxy front (public)"
[ -n "${NOVA_PANEL_PORT:-}" ] \
  && printf '   %-22s %s\n' "$NOVA_PANEL_PORT/tcp" "extra panel port (public)"
printf '   %-22s %s\n' "127.0.0.1:$NOVA_AGENT_PORT" "agent, loopback only"
printf '   %-22s %s\n' "@nova-xray-api-$NOVA_XRAY_API_PORT" "xray API, local socket, no TCP port"
printf '   %s\n' "Protocol ports (mieru, MTProto, Hysteria2, AmneziaWG, Tor, Psiphon) are chosen in the panel later, and the panel refuses a port another Nova service already holds."

# A public port already in use is reported and NOT changed. Nova cannot pick a
# different one on the operator's behalf here: the front port is written into
# every subscription and share link this node produces, so moving it silently
# would hand customers links to a port the operator never agreed to.
for _pp in "${FRONT_PORT:-443}" ${NOVA_PANEL_PORT:-}; do
  # Nova's own xray holds this on every re-run; warning about it would train an
  # operator to ignore the one message that matters. Same exclusion the :443
  # prompt above uses.
  if port_busy "$_pp" && ! ss -tlnpH "sport = :$_pp" 2>/dev/null | grep -qi xray; then
    warn "Port $_pp is already in use by another service. Nova will try to bind it anyway and may fail to start; free it, or rerun with NOVA_FRONT_PORT set to a port that is free."
  fi
done

# ---- preflight ---------------------------------------------------------------
wait_for_apt
say "Installing prerequisites"
export DEBIAN_FRONTEND=noninteractive
if command -v apt-get >/dev/null 2>&1; then
  apt-get update -y >/dev/null 2>&1 || true
  # psmisc brings fuser, which is what lets apt_busy above ask whether the lock
  # is actually held rather than guessing from process names.
  apt-get install -y curl unzip ca-certificates openssl tar psmisc >/dev/null 2>&1 \
    || apt-get install -y curl unzip ca-certificates openssl tar >/dev/null 2>&1 \
    || die "Could not install prerequisites via apt-get."
  # The firewall rules that keep mieru and Smart DNS customers away from this
  # server's own and private addresses need it, and small images ship without.
  # Installing it adds no rule. Not fatal: the health page says what is missing.
  if ! command -v iptables >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends iptables >/dev/null 2>&1 \
      || warn "Could not install iptables. If you use mieru or Smart DNS, install it later with: apt-get install -y iptables"
  fi
else
  die "This installer targets Debian/Ubuntu (apt-get not found)."
fi

# ---- low-memory boxes: add swap rather than fail halfway ---------------------
# Reported from the field: "on 512 MB RAM the install is simply not possible,
# but with swap I ran it for an hour with no problem". That operator was right,
# and they had to work it out themselves because the installer said nothing.
#
# What actually runs out: `apt-get install nodejs` and the Node runtime itself
# are the peaks, so the failure lands in the middle of the install with an
# out-of-memory message from apt rather than anything mentioning memory. A
# little swap carries the box through, and it stays useful afterwards because
# the agent, xray and sing-box all sit resident.
#
# Deliberately conservative: swap is only ADDED when there is none at all, the
# file is sized once and never resized, and any failure is a warning rather
# than a stop, because plenty of 512 MB boxes have swap already or run a
# provider image that forbids swapfiles. Nova never removes an operator's own
# swap, and the ownership marker means the uninstaller only removes a file this
# script created.
mem_mb="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
swap_mb="$(awk '/^SwapTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
if [ "${mem_mb:-0}" -gt 0 ] && [ "$mem_mb" -lt 1024 ] && [ "${swap_mb:-0}" -lt 256 ]; then
  say "Only ${mem_mb} MB of RAM and no swap; adding a 1 GB swap file"
  if [ ! -e /swapfile ] \
     && { fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none 2>/dev/null; } \
     && chmod 600 /swapfile && mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile 2>/dev/null; then
    grep -q '^/swapfile ' /etc/fstab 2>/dev/null || printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
    mark_owned swapfile
    ok "swap enabled (1 GB), so the install and the panel have room"
  else
    # Clean up a half-made swap file. Some hosts allow the file but refuse
    # swapon (containers, and providers that block it), and leaving a stray 1 GB
    # behind takes disk from the very box that had none to spare. Only ever the
    # file this branch just created, never one that already existed.
    if [ ! -f "$DB_DIR/.owned/swapfile" ] && [ -e /swapfile ] && ! swapon --show 2>/dev/null | grep -q '^/swapfile '; then
      rm -f /swapfile
    fi
    warn "Could not add swap. On ${mem_mb} MB the install may fail; add swap yourself and re-run."
  fi
fi

# ---- Node 24 -----------------------------------------------------------------
need_node=1
if command -v node >/dev/null 2>&1; then
  maj="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  [ "${maj:-0}" -ge 24 ] && need_node=0
fi
if [ "$need_node" = 1 ]; then
  say "Installing Node.js 24"
  # The NodeSource script runs its own apt-get update, which we cannot pass
  # options to, so the lock has to be clear before it starts rather than during.
  wait_for_apt
  dl https://deb.nodesource.com/setup_24.x | bash - >/dev/null 2>&1 \
    || die "Could not add the NodeSource repository."
  apt-get install -y nodejs >/dev/null 2>&1 || die "Could not install Node.js."
fi

# Check what we ACTUALLY got, not that some node exists.
#
# Both commands above can succeed and still leave Node 18 installed: if the
# package list was not refreshed, `apt-get install nodejs` resolves against the
# distro's own nodejs and exits 0. This line used to be `ok "node $(node -v)"`,
# which printed a green OK for v18.19.1 and let the install continue. The agent
# then crash-looped forever on `No such built-in module: node:sqlite` (added in
# Node 22, and src/kv/sqlite.mjs is the KV store, so nothing works without it),
# restarting every two seconds with an error no operator can be expected to map
# back to a package resolution that happened ten minutes earlier.
#
# The version test above already knows what "good enough" means. Applying it
# only BEFORE the install and never after is what let the wrong version through.
node_maj="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
case "$node_maj" in ''|*[!0-9]*) node_maj=0 ;; esac
if [ "$node_maj" -lt 24 ]; then
  die "Node 24+ is required, but $(node -v 2>/dev/null || echo 'no node') is installed.
    The Nova agent uses node:sqlite, which does not exist before Node 22, so it
    cannot start on this version.
    This usually means another package manager held apt's lock while Node was
    installed, so the NodeSource package list was never picked up. Wait for it to
    finish, then re-run this installer:
      pgrep -a apt-get unattended-upgrade
      bash <(curl -fsSL https://raw.githubusercontent.com/IRNova/Nova-Server/main/nova-node.sh)"
fi
ok "node $(node -v)"

# Build JSON request bodies without shell interpolation. Arguments are sent to
# Node over a NUL-delimited stdin stream, so quotes, backslashes and newlines in
# operator input stay data and never alter the JSON structure.
json_body() { # key type value ... ; type = string|boolean|number|json
  printf '%s\0' "$@" | node -e '
    const fs = require("node:fs");
    const parts = fs.readFileSync(0).toString("utf8").split("\0");
    if (parts.at(-1) === "") parts.pop();
    if (parts.length % 3) process.exit(2);
    const out = {};
    for (let i = 0; i < parts.length; i += 3) {
      const [key, type, raw] = parts.slice(i, i + 3);
      if (type === "string") out[key] = raw;
      else if (type === "boolean") out[key] = raw === "true";
      else if (type === "number") {
        const n = Number(raw);
        if (!Number.isFinite(n)) process.exit(2);
        out[key] = n;
      } else if (type === "json") out[key] = JSON.parse(raw);
      else process.exit(2);
    }
    process.stdout.write(JSON.stringify(out));
  '
}

# ---- xray-core ---------------------------------------------------------------
# Fetch XTLS's installer to a file, CHECK it, then run it.
#
# It used to be `bash -c "$(curl -L https://github.com/.../raw/main/...)"`, and
# that URL began returning a 404 HTML page. curl -L without -f exits 0 on a 404,
# so the page was handed to bash, which died on "<!DOCTYPE html>", and the only
# thing anybody saw was "xray-core install failed" with the real error swallowed
# by >/dev/null. Every new install failed at that line.
#
# Three changes, each of which would have caught it on its own: the canonical
# raw.githubusercontent.com host (which serves it correctly), `-f` so an error
# response is a failure rather than a payload, and a look at what arrived before
# executing it. Piping an unverified download straight into a root shell is
# worth not doing regardless of who is serving it.
xray_installer() {
  local out="$1" u
  for u in \
    "https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" \
    "https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
  do
    if curl -fsSL --max-time 60 -o "$out" "$u" 2>/dev/null \
       && [ -s "$out" ] && head -c 2 "$out" | grep -q '#!' ; then
      return 0
    fi
  done
  return 1
}

# Which version to install, resolved HERE rather than by XTLS's script.
#
# Their script asks GitHub for the full release LIST, and that endpoint began
# answering `200 []` for Xray-core -- an empty array, not an error -- so it
# concluded there were no releases and stopped with "Failed to get the latest
# release version". Every fresh install died there. The `/releases/latest`
# endpoint answers correctly throughout, so Nova asks that one and hands the
# answer over with --version, which skips the list entirely.
#
# Empty is not fatal: without --version the script does what it always did, so
# if GitHub starts answering again nothing here has to change.
#
# NOVA_XRAY_VERSION picks one version instead of the newest. Unset is the right
# choice for almost everyone: older releases miss security fixes, among them the
# XHTTP crash fixed in 26.12.22 (XTLS/Xray-core#7578). This script never
# changes an xray that is already there. Only the agent can, after an update, and
# only in a release that has this switched on: src/xray/update.mjs decides. The
# version named here is recorded, and the agent always leaves a server with a
# recorded version alone.
xray_version_valid() {
  [[ "$1" = latest || "$1" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]
}
xray_wanted_tag() {
  case "${NOVA_XRAY_VERSION:-latest}" in
    latest) xray_latest_tag ;;
    *) printf 'v%s\n' "${NOVA_XRAY_VERSION#v}" ;;
  esac
}
# The mirror holds one version, so it may stand in for "newest" but never for a
# different version somebody asked for by name.
xray_mirror_allowed() {
  case "${NOVA_XRAY_VERSION:-latest}" in
    latest|"$XRAY_MIRROR_VERSION"|"v$XRAY_MIRROR_VERSION") return 0 ;;
    *) return 1 ;;
  esac
}
xray_chosen_failed() {
  die "could not install Xray $NOVA_XRAY_VERSION, the version set in NOVA_XRAY_VERSION. Nothing else was installed in its place. Check that this release exists and that the server can reach github.com, or unset NOVA_XRAY_VERSION to get the newest release."
}
xray_latest_tag() {
  curl -fsSL --max-time 30 -H "Accept: application/vnd.github.v3+json" \
    "https://api.github.com/repos/XTLS/Xray-core/releases/latest" 2>/dev/null \
    | sed 'y/,/\n/' | grep '"tag_name"' | awk -F '"' '{print $4}' | head -1
}

# Install xray from the Nova mirror, without XTLS's script.
#
# Why this exists (IRNova/Nova-Server#21): the upstream path needs
# raw.githubusercontent.com for the script and api.github.com for the version,
# and both are commonly unreachable from exactly the networks Nova is built for.
# An operator in Iran saw `curl: (28) SSL connection timeout` and the install
# stopped dead, with nothing wrong with their server. mtg, mieru and sing-box
# were already mirrored on IRNova/Tools for this reason; xray was the last piece
# still fetched straight from upstream.
#
# This is a fallback, not a replacement. Upstream stays primary, so a normal
# server keeps getting whatever XTLS publishes today; this only runs when that
# path could not be reached at all.
#
# The archive is checked against a pinned hash before anything is unpacked. The
# mirror is a copy we control, which makes it a supply-chain root, so it gets
# the same treatment as every other pinned download in this file.
XRAY_MIRROR_VERSION="26.12.22"
XRAY_MIRROR_BASE="${NOVA_XRAY_MIRROR_URL:-https://github.com/IRNova/Tools/releases/download/xray-26.12.22}"
xray_from_mirror() {
  _arch="$(uname -m)"
  case "$_arch" in
    x86_64|amd64)  _asset="Xray-linux-64.zip"
                   _sum="70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e" ;;
    aarch64|arm64) _asset="Xray-linux-arm64-v8a.zip"
                   _sum="8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6" ;;
    *) return 1 ;;
  esac
  _d="$(mktemp -d)"
  if ! curl -fsSL --max-time 300 --proto-redir '=https' "$XRAY_MIRROR_BASE/$_asset" -o "$_d/x.zip"; then
    rm -rf "$_d"; return 1
  fi
  if ! sha_is "$_d/x.zip" "$_sum"; then
    rm -rf "$_d"; return 1
  fi
  if ! unzip -o -q "$_d/x.zip" -d "$_d" 2>/dev/null || [ ! -f "$_d/xray" ]; then
    rm -rf "$_d"; return 1
  fi
  install -m 0755 "$_d/xray" /usr/local/bin/xray || { rm -rf "$_d"; return 1; }
  # The geo files xray refuses to start without when a rule names a code.
  for _g in geoip.dat geosite.dat; do
    if [ -f "$_d/$_g" ]; then
      install -m 0644 "$_d/$_g" "/usr/local/share/xray/$_g" 2>/dev/null || true
    fi
  done
  rm -rf "$_d"
  write_xray_unit || return 1
  return 0
}

# Write xray's systemd unit, the half that makes the mirror an install rather
# than a file on disk.
#
# Split out of xray_from_mirror so it has a second caller: a node whose binary
# landed and whose unit did not could not be repaired, because the whole xray
# block is guarded on `[ ! -x /usr/local/bin/xray ]` and is skipped forever once
# the binary exists. An interrupted install, a full disk or a read-only
# /etc/systemd/system left the node permanently in the state this exists to
# prevent, and re-running the installer did nothing.
#
# Every step is checked. Inside `if xray_from_mirror; then` the shell has set -e
# suspended for the whole function body, so an unguarded failure here is silent
# and the caller still prints OK.
write_xray_unit() {
  install -d -m 755 /usr/local/etc/xray || return 1
  [ -f /usr/local/etc/xray/config.json ] || printf '%s\n' '{}' > /usr/local/etc/xray/config.json || return 1
  # The log files, not just the directory. xray runs as nobody and cannot create
  # a file in a root-owned 0755 directory, and the panel's Log Settings card
  # offers these exact paths as its placeholders. Without this, an operator who
  # accepts the placeholder gets a config that passes `xray -test` as root and
  # then crash-loops as nobody: a working panel and no proxy, one save away.
  install -d -m 755 -o 0 -g 0 /var/log/xray || return 1
  for _l in access.log error.log; do
    [ -f "/var/log/xray/$_l" ] || install -m 600 -o nobody -g nogroup /dev/null "/var/log/xray/$_l" || return 1
  done
  cat > /etc/systemd/system/xray.service <<'XUNIT' || return 1
[Unit]
Description=Xray Service
Documentation=https://github.com/xtls
After=network.target nss-lookup.target

[Service]
User=nobody
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
XUNIT
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl enable xray >/dev/null 2>&1 || true
  return 0
}

if ! command -v xray >/dev/null 2>&1 && [ ! -x /usr/local/bin/xray ]; then
  say "Installing xray-core"
  xray_version_valid "${NOVA_XRAY_VERSION:-latest}" \
    || die "NOVA_XRAY_VERSION must be a full version such as 26.12.22, or latest."
  mkdir -p /usr/local/share/xray
  XRAY_SH="$(mktemp)"
  if ! xray_installer "$XRAY_SH"; then
    rm -f "$XRAY_SH"
    xray_mirror_allowed || xray_chosen_failed
    warn "Could not reach GitHub for the xray installer; trying the Nova mirror."
    if xray_from_mirror; then
      mark_owned xray
      ok "xray installed from the Nova mirror (v$XRAY_MIRROR_VERSION)"
    else
      die "could not install xray-core. Neither GitHub nor the Nova mirror could be reached from this server. Check outbound HTTPS and try again."
    fi
    XRAY_SH=""
  fi
  if [ -n "$XRAY_SH" ]; then
  XRAY_TAG="$(xray_wanted_tag || true)"
  # An array, not `set --`: this script has its own positional parameters and
  # overwriting them here would be a nasty thing to leave behind.
  XRAY_ARGS=(install)
  case "$XRAY_TAG" in
    v[0-9]*) XRAY_ARGS=(install --version "$XRAY_TAG") ;;
  esac
  # Kept out of the log on success, shown on failure: the message this replaces
  # said only "install failed" and hid the reason, which is how a broken URL
  # went unnoticed.
  XRAY_LOG="$(mktemp)"
  if bash "$XRAY_SH" "${XRAY_ARGS[@]}" >"$XRAY_LOG" 2>&1; then
    mark_owned xray
    rm -f "$XRAY_SH" "$XRAY_LOG"
  else
    echo "--- xray-core installer output ---" >&2
    tail -20 "$XRAY_LOG" >&2
    rm -f "$XRAY_SH" "$XRAY_LOG"
    # Reached when the script DOWNLOADED but its own run failed, which is the
    # more likely shape in a censored network: it needs api.github.com for the
    # version and release-assets.githubusercontent.com for the binary, and those
    # are blocked independently of raw.githubusercontent.com. Falling through to
    # `die` here meant the mirror never fired on the failure it was written for,
    # while the release notes told operators it did.
    xray_mirror_allowed || xray_chosen_failed
    warn "The xray installer ran but could not finish; trying the Nova mirror."
    if xray_from_mirror; then
      mark_owned xray
      ok "xray installed from the Nova mirror (v$XRAY_MIRROR_VERSION)"
    else
      die "xray-core install failed, and the Nova mirror could not be reached either."
    fi
  fi
  fi
fi
# Repair a node that has the binary and no unit.
#
# The block above only runs when xray is ABSENT, so once the binary exists it is
# skipped forever, unit included. An install interrupted between the two, or one
# where /etc/systemd/system could not be written, left a node that re-running the
# installer could not fix: `systemctl restart xray` kept failing with "Unit not
# found" while every install summary said OK.
#
# Only when nothing else provides one: an upstream-installed node has its unit in
# /lib or /etc already and must not be overwritten with ours.
if [ -x /usr/local/bin/xray ] \
   && [ ! -f /etc/systemd/system/xray.service ] \
   && [ ! -f /lib/systemd/system/xray.service ] \
   && [ ! -f /usr/lib/systemd/system/xray.service ]; then
  warn "xray is installed but has no service unit; writing one."
  write_xray_unit || warn "Could not write the xray service unit."
fi
# ---- xray listeners are plain TCP, not MPTCP ---------------------------------
# Go opens MPTCP listeners by default since 1.24. Xray turned that off in
# 26.10.31 because of CVE-2026-98432, a remote hole in the Linux kernel's IPv4
# TCP code that is thought to be far easier to reach through MPTCP. Older cores
# need it done from outside, and on a newer one it does no harm. This narrows the
# exposure; only a kernel update closes the hole.
#
# systemd keeps only the LAST GODEBUG it reads, so values set elsewhere are
# carried over, and the zz- name sorts after an operator's override.conf. A
# value carried over stays until this file is deleted. This covers xray.service
# only: the Smart DNS relays set it in their own units, and sing-box is separate.
# src/xray/manager.mjs (ensureXrayMptcpOff) follows the same rules for servers
# that update from the panel, so the two never rewrite each other's file.
#
# What counts is the running process, not the file: a run that stopped between
# the write and the restart is finished here, and xray is not restarted when it
# already runs this way. An inbound that asks for MPTCP itself still gets it.
mptcp_is_off() {
  [ "$(printf '%s\n' "$1" | tr ',' '\n' | sed -n 's/^multipathtcp=//p' | tail -n 1)" = 0 ]
}
xray_unit_godebug() {
  # One line, assignments split by spaces, one with a space inside in quotes. A
  # GODEBUG= inside another variable's quoted value is not a setting.
  systemctl show xray -p Environment --value 2>/dev/null | awk '{ n = length($0); t = ""; q = 0
    for (i = 1; i <= n + 1; i++) { c = substr($0, i, 1)
      if (i > n || (c == " " && !q)) { if (t ~ /^GODEBUG=/) v = substr(t, 9); t = ""; continue }
      if (c == "\\") { i++; t = t substr($0, i, 1); continue }
      if (c == "\"") { q = !q; continue }
      t = t c } } END { print v }' || true
}
# A GODEBUG in an EnvironmentFile beats every Environment= line. Prints "=value",
# or nothing when no such file sets it.
xray_envfile_godebug() {
  systemctl show xray -p EnvironmentFiles --value 2>/dev/null | sed 's/ (ignore_errors=[a-z]*)$//' | while IFS= read -r _p; do
    for _f in $_p; do
      if [ -f "$_f" ]; then sed -n 's/^[[:space:]]*GODEBUG=/=/p' "$_f"; fi
    done
  done | tr -d "\"'" | tail -n 1 || true
}
xray_running_mptcp_off() {
  _pid="$(systemctl show xray -p MainPID --value 2>/dev/null || true)"
  _env="${NOVA_PROC_DIR:-/proc}/${_pid:-0}/environ"
  [ -r "$_env" ] || return 1
  mptcp_is_off "$(tr '\0' '\n' < "$_env" | sed -n 's/^GODEBUG=//p' | tail -n 1)"
}
xray_mptcp_off() {
  _dir="${NOVA_SYSTEMD_DIR:-/etc/systemd/system}/xray.service.d"
  _file="$_dir/zz-nova-mptcp.conf"
  # First, so an earlier run that wrote the file and stopped is seen as it is.
  systemctl daemon-reload >/dev/null 2>&1 || true
  _now="$(xray_unit_godebug)"
  if ! mptcp_is_off "$_now"; then
    _keep="$(printf '%s\n' "$_now" | tr ',' '\n' | sed '/^multipathtcp=/d; /^$/d' | tr '\n' ',')"
    # systemd ends an unquoted value at the first space and expands %.
    _set="GODEBUG=${_keep}multipathtcp=0"
    case "$_set" in *[!A-Za-z0-9=,._:/+-]*) _set="\"$(printf '%s' "$_set" | sed 's/[\\"]/\\&/g; s/%/%%/g')\"" ;; esac
    _text="$(printf '[Service]\nEnvironment=%s' "$_set")"
    if [ "$(cat "$_file" 2>/dev/null || true)" != "$_text" ]; then
      install -d -m 0755 "$_dir" || return 1
      printf '%s\n' "$_text" > "$_file.tmp" || return 1
      chmod 0644 "$_file.tmp" || return 1
      mv -f "$_file.tmp" "$_file" || return 1
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if ! mptcp_is_off "$(xray_unit_godebug)"; then
      warn "MPTCP is still on for xray: another systemd setting overrides GODEBUG. Look for it with: systemctl cat xray"
      return 0
    fi
  fi
  _over="$(xray_envfile_godebug)"
  if [ -n "$_over" ] && ! mptcp_is_off "${_over#=}"; then
    warn "MPTCP is still on for xray: an EnvironmentFile of its service sets GODEBUG. Add multipathtcp=0 there and restart xray."
    return 0
  fi
  systemctl is-active --quiet xray 2>/dev/null || return 0
  if xray_running_mptcp_off; then return 0; fi
  # A config this binary refuses would turn a restart into an outage, so a
  # running service is then left alone until its next good start.
  if ! "$(command -v xray || echo /usr/local/bin/xray)" run -test -config /usr/local/etc/xray/config.json >/dev/null 2>&1; then
    warn "MPTCP will be off for xray after its next restart. It was not restarted now because its config does not pass the check."
    return 0
  fi
  systemctl restart xray >/dev/null 2>&1 || true
  sleep 1
  xray_running_mptcp_off || warn "Could not confirm that MPTCP is off for the running xray. Check: systemctl status xray"
  return 0
}
if ! xray_mptcp_off; then
  die "could not turn off MPTCP for xray. Check that ${NOVA_SYSTEMD_DIR:-/etc/systemd/system} is writable and has free space, then run the installer again."
fi
# ---- xray runs as nobody, whatever wrote its unit ----------------------------
# Nova writes everything xray reads or writes for nobody:nogroup: the config
# (root:nogroup 0640), the certificate (root:nogroup 0640 under /etc/nova, which
# is 0750) and the access log (nobody:nogroup). The upstream XTLS installer ran
# xray as nobody too, until 2026-10-17, when its unit switched to a dedicated
# `xray` user and group. From that day every fresh install crash-looped on
# "open /usr/local/etc/xray/config.json: permission denied": the summary said
# "xray failed", :443 never came up and no certificate could be issued, because
# the challenge rides on xray's :443. A drop-in pins the user Nova's files are
# written for; it outranks the unit's own User= and survives upstream reruns.
# The agent writes the same drop-in whenever it finds the unit on another user.
xray_unit_user="$(systemctl show xray -p User --value 2>/dev/null || true)"
# Upstream also creates this directory as root:xray 0750, and since 2026-11-07
# its script resets a config.json that is already there to root:xray 0640. That
# second part took xray down on every Docker recreate, where the config survives
# in a volume and the upstream script runs again. Repair both, before the restart
# below, even when a previous run already pinned the unit.
if [ -d /usr/local/etc/xray ]; then
  chgrp nogroup /usr/local/etc/xray
  chmod 0750 /usr/local/etc/xray
  if [ -f /usr/local/etc/xray/config.json ]; then
    chgrp nogroup /usr/local/etc/xray/config.json
    chmod 0640 /usr/local/etc/xray/config.json
  fi
fi
# Same for the access log. A recreated container keeps its config but not
# /var/log, and the first config test, which runs as root, then left a log that
# only root can write. Xray could not start and :443 stayed closed.
# nobody owns that directory, so root creates the file only when the name is free
# (noclobber opens it exclusively) and never follows a link that waits there.
mkdir -p /var/log/nova
( set -C; : > /var/log/nova/access.log ) 2>/dev/null || true
chown -h nobody:nogroup /var/log/nova /var/log/nova/access.log 2>/dev/null || true
if [ -n "$xray_unit_user" ] && [ "$xray_unit_user" != "nobody" ]; then
  say "Pinning the xray service user to nobody (its unit runs it as $xray_unit_user)"
  install -d -m 0755 "${NOVA_SYSTEMD_DIR:-/etc/systemd/system}/xray.service.d"
  printf '[Service]\nUser=nobody\nGroup=nogroup\n' > "${NOVA_SYSTEMD_DIR:-/etc/systemd/system}/xray.service.d/10-nova-user.conf"
  systemctl daemon-reload >/dev/null 2>&1 || true
  if systemctl is-active --quiet xray 2>/dev/null || systemctl is-failed --quiet xray 2>/dev/null; then
    systemctl reset-failed xray >/dev/null 2>&1 || true
    systemctl restart xray >/dev/null 2>&1 || true
  fi
  ok "xray service user pinned to nobody"
fi
XRAY_BIN="$(command -v xray || echo /usr/local/bin/xray)"
ok "xray $("$XRAY_BIN" version 2>/dev/null | head -1 | awk '{print $2}')"

# Geo databases: the routing engine references geosite:category-ads-all / cn and
# geoip:ir/cn/ru. Refresh with the comprehensive Loyalsoldier set so those codes
# always resolve (a missing code makes xray refuse to start). Best-effort; the
# stock dat that ships with xray stays as the fallback.
GEO_DIR=/usr/local/share/xray
mkdir -p "$GEO_DIR"
for g in geoip geosite; do
  dl -o "$GEO_DIR/$g.dat.new" \
    "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/$g.dat" 2>/dev/null \
    && mv "$GEO_DIR/$g.dat.new" "$GEO_DIR/$g.dat" || rm -f "$GEO_DIR/$g.dat.new"
done

# ---- sing-box (Hysteria2 / QUIC gaming path) --------------------------------
# A custom sing-box build (compiled with the v2ray stats API) so the agent can
# meter Hysteria2 per-user, same as xray. Pulled as a single gzipped binary,
# no apt/.deb, so this step is reliable on a fresh box.
HAS_SINGBOX=0
SINGBOX_BIN=/usr/local/bin/sing-box-nova
# sing-box asset by architecture.
#
# One name per architecture, and the amd64 one keeps the name it has always
# had: every installer and agent published before 1.89.1 asks for exactly
# `sing-box-nova.gz` and must keep receiving amd64 bytes. Until 1.89.1 that
# single asset was the only one, and this script installed it on arm64 servers
# too, where the kernel answered every start with "Exec format error". The
# agent then misread that as sing-box rejecting its config, which under its
# strict certificate transaction rolled back every Let's Encrypt and Cloudflare
# certificate on every arm64 node and reported xray as unhealthy. src/singbox/
# update.mjs makes the same choice from process.arch; test/binary-pins.mjs
# holds the two in step.
case "$(uname -m)" in
  aarch64|arm64) SINGBOX_ASSET="sing-box-nova-linux-arm64.gz" ;;
  x86_64|amd64)  SINGBOX_ASSET="sing-box-nova.gz" ;;
  *)             SINGBOX_ASSET="" ;;
esac
SINGBOX_URL="${NOVA_SINGBOX_URL:-${SINGBOX_ASSET:+https://github.com/IRNova/Tools/releases/download/sing-box/$SINGBOX_ASSET}}"
# end sing-box asset by architecture
SINGBOX_SHA_URL="${NOVA_SINGBOX_SHA_URL:-${SINGBOX_URL:+${SINGBOX_URL}.sha256}}"
# What we installed last time, so a re-run can tell "already current" from
# "never updated". Lives beside the other node state in /etc/nova.
SINGBOX_STAMP="$CERT_DIR/singbox.sha256"

# Until now this was `if [ ! -x "$SINGBOX_BIN" ]`, so a node installed the
# binary once and then kept it forever. Publishing a rebuilt sing-box reached
# fresh installs only, and every existing node stayed on whatever it first got.
# That is the wrong shape for a component whose updates are mostly leak and
# hang fixes: those matter most on the nodes that have been up longest, which
# were exactly the ones that never received them.
#
# The published .sha256 sidecar is the version signal. It is a few dozen bytes,
# so asking for it on every run is free, and comparing it to the stamp says
# whether this node is current without downloading 13MB to find out.
# Normalised before it is validated, not after. sha256sum and shasum both print
# lowercase, and sha_is compares verbatim, so an uppercase sidecar would pass
# this check and then never match anything: on an existing node that is a
# skipped update, but on a fresh one sing-box is never installed at all and
# Hysteria2 goes missing fleet-wide for that release. A CRLF sidecar is worse
# still, because the stray \r fails the hex test and silently clears the
# checksum. runSelfUpdate in src/server.mjs already lowercases for exactly this
# reason; this path did not inherit it.
#
# --proto-redir keeps an https-to-http downgrade from being followed, and
# --max-filesize keeps a hostile body from being read unbounded into awk.
# Asked three times only when there is no sing-box yet: without a checksum
# nothing is installed, so one dropped request would cost a new server Hysteria2.
for sb_try in 1 2 3; do
  sb_want="$(curl -fsSL --max-time 20 --max-filesize 4096 --proto-redir '=https' "$SINGBOX_SHA_URL" 2>/dev/null \
    | tr -d '\r' | awk 'NR==1 {print $1}' | tr 'A-F' 'a-f' || true)"
  case "$sb_want" in
    *[!0-9a-f]* | "") sb_want="" ;;
    *) [ "${#sb_want}" -eq 64 ] || sb_want="" ;;
  esac
  if [ -n "$sb_want" ] || [ -x "$SINGBOX_BIN" ] || [ -z "$SINGBOX_URL" ] || [ "$sb_try" = 3 ]; then break; fi
  sleep 3
done
sb_have=""
if [ -r "$SINGBOX_STAMP" ]; then
  sb_have="$(head -n 1 "$SINGBOX_STAMP" 2>/dev/null | awk '{print $1}' || true)"
fi

sb_need=0
sb_replacing=0
if [ ! -x "$SINGBOX_BIN" ]; then
  sb_need=1
elif [ -n "$sb_want" ] && [ "$sb_want" != "$sb_have" ]; then
  # Only ever REPLACE a working binary against a checksum we actually fetched.
  # With no sidecar reachable we cannot tell "newer" from "the release moved or
  # the network lied", and swapping a binary that works for unverified bytes is
  # a worse outcome than staying a version behind.
  sb_need=1
  sb_replacing=1
fi
# sing-box must run here
# A binary the kernel will not execute is not sing-box, it is a file. Until
# 1.89.1 every arm64 node carried the amd64 build at this path, the unit below
# was enabled anyway, systemd restarted it into "Exec format error" every three
# seconds for the life of the node, and the agent read the same failure as a
# rejected config. The ELF header says which machine a build is for (byte 18,
# little-endian: 3e00 is x86-64, b700 is aarch64); a file that is not an ELF
# is not judged. Nothing is deleted here. The unit is stopped, and the verified
# replacement is requested through the ordinary update path, which refuses
# without a checksum.
sb_wrong_arch=0
if [ -x "$SINGBOX_BIN" ] && [ "$(head -c 4 "$SINGBOX_BIN" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
  sb_machine="$(od -An -tx1 -j18 -N2 "$SINGBOX_BIN" 2>/dev/null | tr -d ' \n')"
  case "$(uname -m):$sb_machine" in
    x86_64:3e00|amd64:3e00|aarch64:b700|arm64:b700|*:) ;;
    *) sb_wrong_arch=1 ;;
  esac
fi
if [ "$sb_wrong_arch" = 1 ]; then
  systemctl disable --now sing-box >/dev/null 2>&1 || true
  if [ -n "$sb_want" ] && [ -n "$SINGBOX_URL" ]; then
    warn "sing-box at $SINGBOX_BIN was built for another CPU architecture and cannot run on $(uname -m); replacing it with the build for this machine."
    sb_need=1
    sb_replacing=1
  else
    warn "sing-box at $SINGBOX_BIN was built for another CPU architecture and cannot run on $(uname -m). Its checksum could not be fetched, so it is left in place and Hysteria2 stays unavailable; re-run this installer when github.com is reachable."
    sb_need=0
  fi
fi
# end sing-box must run here
if [ "$sb_need" = 1 ] && [ -z "$SINGBOX_URL" ]; then
  # Nothing to fetch for this machine. Said once, here, rather than as three
  # download failures below that would read like a network problem.
  warn "No sing-box build is published for $(uname -m); Hysteria2 will be unavailable on this server."
  sb_need=0
fi
if [ "$sb_need" = 1 ] && [ -z "$sb_want" ]; then
  # This binary runs as root, so bytes nobody vouched for are not installed, on
  # a new server either. The rest of the node does not need sing-box.
  warn "The sing-box checksum could not be fetched, so sing-box was not installed and Hysteria2 is unavailable. Re-run this installer when github.com is reachable."
  sb_need=0
fi

# x.y.z, from the first line only: the next one names the Go version. Empty for a
# build without a number.
sb_version() {
  { "$1" version 2>/dev/null || true; } | sed -n '1s/^sing-box version v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p'
}
if [ "$sb_need" = 1 ]; then
  if [ "$sb_replacing" = 1 ]; then
    say "Checking and updating sing-box (Hysteria2)"
  else
    say "Installing sing-box (Hysteria2)"
  fi
  for attempt in 1 2 3; do
    # Two different temp locations, for two different reasons.
    #
    # The download goes in a private 0700 directory. /tmp/sb.gz was fixed and
    # world-predictable, and the checksum was taken there and then the file
    # re-read from the same path, so any local unprivileged account (xray runs
    # as nobody) could pass verification and swap the bytes before gunzip read
    # them, ending with attacker code at /usr/local/bin/sing-box-nova which the
    # unit runs as root. This file's own comment 200 lines down already states
    # that rule; this path had not followed it.
    #
    # The final staging file goes next to the target, because /usr/local/bin is
    # often a different filesystem where mv degrades to a copy, and copying onto
    # a running executable fails with ETXTBSY. A rename within the directory
    # always works, and the running process keeps its old inode until restart.
    # That directory is root-owned 0755, so the predictable suffix is not a risk.
    sb_dir="$(mktemp -d)"
    sb_tmp="$SINGBOX_BIN.new.$$"
    if curl -fsSL --max-time 300 --proto-redir '=https' "$SINGBOX_URL" -o "$sb_dir/sb.gz" \
       && sha_is "$sb_dir/sb.gz" "$sb_want" \
       && gunzip -f "$sb_dir/sb.gz" \
       && install -m 0755 "$sb_dir/sb" "$sb_tmp"; then
      # Ask the new core to read this server's config before it replaces one that
      # works. Checked where it will be installed, because /tmp can be noexec. A
      # core for another CPU cannot run at all, so there is nothing to protect.
      sb_cfg="${NOVA_SINGBOX_CONFIG:-/etc/sing-box/config.json}"
      if [ "$sb_replacing" = 1 ] && [ "$sb_wrong_arch" = 0 ] && [ -s "$sb_cfg" ] \
         && ! "$sb_tmp" check -c "$sb_cfg" >/dev/null 2>&1; then
        warn "The new sing-box cannot read this server's config, so the working sing-box was kept."
        rm -rf "$sb_dir"
        rm -f "$sb_tmp"
        break
      fi
      # Another checksum is another build, not a newer one. A newer sing-box that
      # somebody installed here stays, unless the admin asks for the older one.
      # Ceiling: such a server downloads the published one again on every run.
      sb_from="" sb_to=""
      if [ "$sb_replacing" = 1 ] && [ "$sb_wrong_arch" = 0 ]; then
        sb_from="$(sb_version "$SINGBOX_BIN")"
        sb_to="$(sb_version "$sb_tmp")"
      fi
      if [ -n "$sb_from" ] && [ -n "$sb_to" ] && [ "$sb_from" != "$sb_to" ] \
         && [ "$(printf '%s\n%s\n' "$sb_from" "$sb_to" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)" = "$sb_from" ]; then
        if [ "${NOVA_SINGBOX_OLDER:-0}" = 1 ]; then
          warn "Replacing sing-box $sb_from with the OLDER $sb_to, because NOVA_SINGBOX_OLDER=1 is set. Fixes and features that only $sb_from has will be gone."
        else
          warn "sing-box $sb_from on this server is newer than the published $sb_to, so it stays. To install the older one anyway, run this installer again with NOVA_SINGBOX_OLDER=1."
          rm -rf "$sb_dir"
          rm -f "$sb_tmp"
          break
        fi
      fi
    fi
    if [ -x "$sb_tmp" ] && mv -f "$sb_tmp" "$SINGBOX_BIN"; then
      # A newer one that the agent once put aside must not come back over this choice.
      if [ "${NOVA_SINGBOX_OLDER:-0}" = 1 ]; then rm -f "$SINGBOX_BIN.nova-keep"; fi
      mark_owned sing-box-nova
      rm -rf "$sb_dir"
      # /etc/nova does not exist yet on a fresh install: it is created much
      # later, with the agent directories. Without this mkdir the redirection
      # below fails, and under `set -euo pipefail` that ends the script, so
      # every first install would die here having installed nothing else. That
      # is the same shape as the 1.73.0 regression this release exists to fix.
      mkdir -p "$CERT_DIR"
      printf '%s\n' "$sb_want" > "$SINGBOX_STAMP"
      chmod 0600 "$SINGBOX_STAMP"
      # A replaced binary is not in use until the service is bounced, and a node
      # that silently kept running the old one would make this whole change a
      # no-op wearing a success message.
      if [ "$sb_replacing" = 1 ] && systemctl is-active --quiet sing-box 2>/dev/null; then
        systemctl restart sing-box >/dev/null 2>&1 || warn "sing-box restart failed; the old binary is still running"
      fi
      break
    fi
    rm -rf "$sb_dir"
    rm -f "$sb_tmp"
    if [ "$attempt" = 3 ] && [ "$sb_replacing" = 1 ]; then
      # The existing binary is untouched, so this is a skipped update and not a
      # broken node. Say which, so the operator does not go hunting.
      warn "sing-box update failed after 3 tries; keeping the working binary already installed"
    else
      warn "sing-box download failed (try $attempt), retrying..."; sleep 3
    fi
  done
fi

if [ -x "$SINGBOX_BIN" ]; then
  mkdir -p /etc/sing-box
  # Our own unit: run as root so it can read the origin key, and use our config
  # path. The agent writes /etc/sing-box/config.json and bounces this service.
  cat > /etc/systemd/system/sing-box.service <<UNIT
[Unit]
Description=Nova sing-box (Hysteria2 UDP)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$SINGBOX_BIN run -c /etc/sing-box/config.json
Restart=always
RestartSec=3
User=root

[Install]
WantedBy=multi-user.target
UNIT
  mark_owned sing-box-service
  systemctl daemon-reload
  systemctl enable sing-box >/dev/null 2>&1 || true
  HAS_SINGBOX=1
  # ---- sing-box listeners are plain TCP, not MPTCP ----
  # Go opens MPTCP listeners by default since 1.24, and upstream sing-box leaves
  # that on. CVE-2026-98432 is a remote hole in the Linux kernel's IPv4 TCP code
  # that is thought to be far easier to reach through MPTCP. Every NaiveProxy
  # inbound listens on a public TCP port, so it is exposed. Hysteria2 and TUIC
  # are UDP, and the stats API is on loopback. This narrows the exposure; only a
  # kernel update closes the hole.
  #
  # systemd keeps only the LAST GODEBUG it reads, so values set elsewhere are
  # carried over, and the zz- name sorts after an operator's override.conf. A
  # value carried over stays until this file is deleted. An EnvironmentFile
  # would still win; nothing here writes one. Runs on every pass, so it also
  # covers a server installed before this existed.
  #
  # systemctl prints every assignment on one line and quotes one whose value has
  # a space, so splitting on spaces would take the text GODEBUG= from inside
  # somebody else's value. This reads the quoting and prints the last real one.
  singbox_godebug() {
    awk '{ n = length($0); t = ""; q = 0
      for (i = 1; i <= n + 1; i++) { c = substr($0, i, 1)
        if (i > n || (c == " " && !q)) { if (t ~ /^GODEBUG=/) v = substr(t, 9); t = ""; continue }
        if (c == "\\") { i++; t = t substr($0, i, 1); continue }
        if (c == "\"") { q = !q; continue }
        t = t c } } END { print v }'
  }
  singbox_mptcp_off() {
    _dir="${NOVA_SYSTEMD_DIR:-/etc/systemd/system}/sing-box.service.d"
    _now="$(systemctl show sing-box -p Environment --value 2>/dev/null | singbox_godebug || true)"
    _keep="$(printf '%s\n' "$_now" | tr ',' '\n' | sed '/^multipathtcp=/d; /^$/d' | tr '\n' ',')"
    _want="${_keep}multipathtcp=0"
    if [ "$_now" = "$_want" ] && [ -f "$_dir/zz-nova-mptcp.conf" ]; then return 0; fi
    install -d -m 0755 "$_dir" || return 1
    # systemd ends an unquoted value at the first space and expands %.
    _set="GODEBUG=$_want"
    case "$_set" in *[!A-Za-z0-9=,._:/+-]*) _set="\"$(printf '%s' "$_set" | sed 's/[\\"]/\\&/g; s/%/%%/g')\"" ;; esac
    printf '[Service]\nEnvironment=%s\n' "$_set" > "$_dir/zz-nova-mptcp.conf" || return 1
    systemctl daemon-reload >/dev/null 2>&1 || true
    # A config this binary refuses would turn a restart into an outage, so a
    # running service is then left alone until its next good start.
    if systemctl is-active --quiet sing-box 2>/dev/null \
      && "$SINGBOX_BIN" check -c /etc/sing-box/config.json >/dev/null 2>&1; then
      systemctl restart sing-box >/dev/null 2>&1 || true
    fi
    return 0
  }
  if ! singbox_mptcp_off; then
    warn "Could not turn MPTCP off for sing-box. NaiveProxy keeps working."
  fi
  # Report WHICH sing-box this is, and prove it can load what Nova writes.
  #
  # The box may carry an unrelated sing-box from a distro package, and
  # `command -v sing-box` finds that one, not this one. Reading a version or a
  # config check off the wrong binary is how an afternoon gets spent diagnosing
  # a bug that does not exist. So this names the path it actually installed.
  #
  # The check itself is the useful half: Nova generates a config that needs
  # specific build tags (the v2ray stats API for Hysteria2 accounting, quic for
  # Hysteria2 itself). A binary missing one of those refuses the whole config,
  # the service never starts, and nothing says so, because a stopped unit with
  # no journal entry looks exactly like a unit that was never needed. Running
  # the check here turns that into a line at install time.
  singbox_ver="$("$SINGBOX_BIN" version 2>/dev/null | head -1 || true)"
  ok "sing-box installed at $SINGBOX_BIN${singbox_ver:+ ($singbox_ver)}"
  if [ -s /etc/sing-box/config.json ]; then
    if "$SINGBOX_BIN" check -c /etc/sing-box/config.json >/dev/null 2>&1; then
      ok "sing-box accepts the current config"
    else
      # The command is deliberately truncated with `head -3`, and deliberately
      # carries the warning. sing-box decode errors quote the offending JSON,
      # and that file is mode 0600 because it holds every user's UUID, Trojan
      # and Hysteria2 passwords, and the salamander obfs password. Operators
      # routinely paste installer output straight into the support chat.
      warn "sing-box will NOT start: it rejects /etc/sing-box/config.json. Hysteria2 stays unavailable until this is fixed."
      warn "  To see why: $SINGBOX_BIN check -c /etc/sing-box/config.json 2>&1 | head -3"
      warn "  That output can quote user credentials. Do not paste it into a chat."
    fi
  fi
  # grpcurl: the agent uses it to read sing-box's per-user stats for quota.
  #
  # Pinned by version AND by SHA-256, like mtg-multi and mita below, and for the
  # same reason: the agent runs this binary as root on every metering tick, so
  # whoever controls these bytes controls the node. Until 1.86.0 it was the one
  # download in this file with no hash, no https-only rule and a fixed /tmp
  # path. The hashes are upstream's own, from grpcurl_1.9.4_checksums.txt, and
  # were re-derived from the downloaded bytes before being written here.
  if ! command -v grpcurl >/dev/null 2>&1; then
    garch="$(uname -m)"
    case "$garch" in
      aarch64|arm64) garch=arm64;  GRPCURL_SHA256="ad66227d90631da5428b4a5ccf28d63846f0f15649d8b2367df044a59edbb617" ;;
      x86_64|amd64)  garch=x86_64; GRPCURL_SHA256="97e13d58d2733a0e62cd2571d1d5f0c02823f0d25282f08bddedf1ad9c5d1736" ;;
      *)             garch="";     GRPCURL_SHA256="" ;;
    esac
    gtmp="$(mktemp -d)"
    if [ -n "$garch" ] \
      && dl --proto '=https' --proto-redir '=https' -o "$gtmp/grpcurl.tgz" "https://github.com/fullstorydev/grpcurl/releases/download/v1.9.4/grpcurl_1.9.4_linux_${garch}.tar.gz" 2>/dev/null \
      && sha_is "$gtmp/grpcurl.tgz" "$GRPCURL_SHA256" \
      && tar -xzf "$gtmp/grpcurl.tgz" -C "$gtmp" grpcurl 2>/dev/null \
      && install -m 0755 "$gtmp/grpcurl" /usr/local/bin/grpcurl 2>/dev/null; then
      mark_owned grpcurl
    else
      warn "grpcurl install failed (or its checksum did not match); Hysteria2 usage will not be metered."
    fi
    rm -rf "$gtmp"
  fi
else
  warn "Could not install sing-box; the node will run without Hysteria2."
fi

# ---- AmneziaWG (obfuscated WireGuard server) ---------------------------------
# Optional: lets the node host an AmneziaWG exit (junk packets + magic headers)
# that survives DPI where plain WireGuard/WARP is blocked. Best-effort: a failed
# install just leaves the "AmneziaWG server" panel card showing "not installed".
install_amneziawg() (
  # A subshell keeps os-release fields, umask and cleanup traps out of the rest
  # of the installer. Every failure is explicit: callers use this in an `if`,
  # which disables errexit inside functions even with set -euo pipefail.
  umask 077
  ID= VERSION_ID= VERSION_CODENAME=
  if [ ! -r /etc/os-release ]; then
    warn "Cannot identify this OS; skipping optional AmneziaWG installation."
    return 1
  fi
  . /etc/os-release || return 1
  case "${ID:-}:${VERSION_ID:-}" in
    # The vendor documents Focal for Debian. Its tools require libc6 >= 2.14;
    # Noble requires >= 2.38 and cannot run on stock Debian 12 (libc6 2.36).
    # This list is the tested ceiling: validate new releases before adding them.
    debian:11|debian:12|debian:13) awg_suite=focal ;;
    ubuntu:20.04) awg_suite=focal ;;
    ubuntu:22.04) awg_suite=jammy ;;
    ubuntu:24.04) awg_suite=noble ;;
    ubuntu:26.04) awg_suite=resolute ;;
    ubuntu:26.10) awg_suite=stonking ;;
    *) warn "This OS has no verified AmneziaWG package source; continuing without it."
       return 1 ;;
  esac
  if [ "${ID:-}" = ubuntu ] && [ "${VERSION_CODENAME:-}" != "$awg_suite" ]; then
    warn "Ubuntu's release codename does not match its verified AmneziaWG suite; continuing without it."
    return 1
  fi
  # The current vendor driver fails on Focal's original 5.4 headers (missing
  # chacha_init/chacha20_crypt). Refuse before dpkg can leave broken packages;
  # Focal with its supported HWE kernel uses the normal Focal repository.
  if [ "${ID:-}:${VERSION_ID:-}" = ubuntu:20.04 ]; then
    case "$(uname -r)" in
      5.4.*) warn "AmneziaWG cannot build on Ubuntu 20.04's original 5.4 kernel; continuing without it. Use a supported HWE kernel to enable it."
             return 1 ;;
    esac
    for awg_headers in /lib/modules/5.4.*/build; do
      if [ -d "$awg_headers" ]; then
        warn "Ubuntu 20.04 still has 5.4 kernel headers that would fail AmneziaWG's DKMS build; leaving packages unchanged. Review the old headers before enabling it."
        return 1
      fi
    done
  fi

  awg_key=/etc/apt/keyrings/nova-amneziawg.gpg
  awg_source=/etc/apt/sources.list.d/nova-amneziawg.sources
  awg_pin=/etc/apt/preferences.d/nova-amneziawg
  # Do not introduce a second suite or a conflicting Signed-By beside a
  # repository owned by the operator or another installer. Never rewrite it.
  for awg_file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    if [ "$awg_file" != "$awg_source" ] && [ -f "$awg_file" ] &&
       grep -Eq 'ppa\.launchpad(content)?\.net/amnezia/ppa' "$awg_file"; then
      warn "An existing Amnezia repository is configured in $awg_file; leaving it unchanged and skipping optional installation."
      return 1
    fi
  done
  for awg_file in "$awg_key" "$awg_source" "$awg_pin"; do
    if [ -L "$awg_file" ]; then
      warn "An AmneziaWG repository path is a symbolic link; leaving it unchanged."
      return 1
    fi
  done

  awg_work="$(mktemp -d)" || return 1
  awg_changed=0 awg_keep=0 awg_atomic=
  awg_cleanup() {
    trap '' HUP INT TERM
    awg_restore_failed=0
    if [ "$awg_changed" = 1 ] && [ "$awg_keep" != 1 ]; then
      # Retire the new source before removing its trust restriction.
      for awg_file in "$awg_source" "$awg_key" "$awg_pin"; do
        if [ -f "$awg_work/$(basename "$awg_file").before" ]; then
          if ! awg_replace "$awg_work/$(basename "$awg_file").before" "$awg_file" preserve; then awg_restore_failed=1; fi
        else
          if ! rm -f "$awg_file"; then awg_restore_failed=1; fi
        fi
      done
    fi
    if [ -n "$awg_atomic" ]; then rm -f "$awg_atomic"; fi
    if [ "$awg_restore_failed" = 1 ]; then
      warn "Could not restore every AmneziaWG repository file; recovery copies remain in $awg_work."
    elif [ "$awg_keep" != 1 ] && [ -s "$awg_work/install.log" ]; then
      warn "AmneziaWG installation details are saved in $awg_work/install.log."
    else
      rm -rf "$awg_work"
    fi
  }
  trap awg_cleanup EXIT
  trap 'exit 1' HUP INT TERM
  # Write beside each destination, then rename. An interrupted fetch or gpg
  # invocation must not truncate the keyring used by APT on the next retry.
  awg_replace() {
    awg_atomic="$(mktemp "$2.nova.XXXXXX")" || return 1
    if [ "${3:-}" = preserve ]; then
      if ! cp -p "$1" "$awg_atomic"; then rm -f "$awg_atomic"; awg_atomic=; return 1; fi
    else
      if ! install -m 0644 "$1" "$awg_atomic"; then rm -f "$awg_atomic"; awg_atomic=; return 1; fi
    fi
    if ! mv -f "$awg_atomic" "$2"; then rm -f "$awg_atomic"; awg_atomic=; return 1; fi
    awg_atomic=
  }
  apt-get install -y --no-install-recommends ca-certificates curl gnupg >"$awg_work/install.log" 2>&1 || return 1
  mkdir -m 0700 "$awg_work/gnupg" || return 1
  dl 'https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x75C9DD72C799870E310542E24166F2C257290828' \
    -o "$awg_work/key.asc" 2>>"$awg_work/install.log" || return 1
  awg_fingerprint="$(gpg --batch --homedir "$awg_work/gnupg" --with-colons --show-keys "$awg_work/key.asc" 2>>"$awg_work/install.log" |
    awk -F: '$1 == "pub" { primary=1; next } primary && $1 == "fpr" { print $10; primary=0 }')" || return 1
  if [ "$awg_fingerprint" != 75C9DD72C799870E310542E24166F2C257290828 ]; then
    warn "AmneziaWG repository signing key does not match its verified fingerprint."
    return 1
  fi
  gpg --batch --yes --homedir "$awg_work/gnupg" --dearmor \
    --output "$awg_work/key.gpg" "$awg_work/key.asc" >>"$awg_work/install.log" 2>&1 || return 1
  cat > "$awg_work/source" <<EOF || return 1
Types: deb
URIs: https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu
Suites: $awg_suite
Components: main
Signed-By: $awg_key
EOF
  # The third-party repository may supply AWG, never replacement OS libraries.
  cat > "$awg_work/pin" <<'EOF' || return 1
Package: amneziawg amneziawg-tools amneziawg-dkms
Pin: release o=LP-PPA-amnezia
Pin-Priority: 500

Package: *
Pin: release o=LP-PPA-amnezia
Pin-Priority: -1
EOF
  for awg_file in "$awg_key" "$awg_source" "$awg_pin"; do
    if [ -e "$awg_file" ]; then
      cp -p "$awg_file" "$awg_work/$(basename "$awg_file").before" || return 1
    fi
  done
  install -d -m 0755 /etc/apt/keyrings /etc/apt/sources.list.d /etc/apt/preferences.d || return 1
  awg_changed=1
  awg_replace "$awg_work/key.gpg" "$awg_key" || return 1
  awg_replace "$awg_work/pin" "$awg_pin" || return 1
  # Publish the source only after both its key and package restriction exist.
  awg_replace "$awg_work/source" "$awg_source" || return 1
  apt-get update >>"$awg_work/install.log" 2>&1 || return 1
  awg_wanted=(linux-headers-"$(uname -r)" amneziawg amneziawg-tools dkms)
  # A container gets the modules of its host read-only. It can use one the host has
  # and cannot build one, and the kernel headers stay half installed there: every
  # later apt run in that container fails, and the installer with it.
  if [ -d /lib/modules ] && [ ! -w /lib/modules ]; then awg_wanted=(amneziawg-tools); fi
  apt-get install -y --no-install-recommends "${awg_wanted[@]}" >>"$awg_work/install.log" 2>&1 || return 1
  awg_keep=1
)

awg_packages_configured() {
  # An interrupted apt run can leave both commands present while DKMS or the
  # metapackage is unpacked/half-configured. Such a run must remain retryable.
  # Missing package records alone are not a failed transaction: preserve a
  # manually installed toolchain just as the original tools-only guard did.
  for awg_package in amneziawg amneziawg-dkms amneziawg-tools; do
    awg_status="$(dpkg-query -W -f='${db:Status-Status}' "$awg_package" 2>/dev/null || true)"
    case "$awg_status" in installed|not-installed|config-files|'') ;; *) return 1 ;; esac
  done
}

if ! command -v awg >/dev/null 2>&1 || ! command -v awg-quick >/dev/null 2>&1 ||
   ! awg_packages_configured; then
  say "Installing AmneziaWG (obfuscated WireGuard)"
  if install_amneziawg; then
    if modprobe amneziawg 2>/dev/null; then
      ok "AmneziaWG installed"
    else
      warn "AmneziaWG packages installed, but the running kernel cannot load the module. Check the health report before enabling it."
    fi
  else
    warn "Could not install AmneziaWG; the node will run without the AmneziaWG server."
  fi
fi

# ---- Tor + Psiphon exits (optional egress paths) -----------------------------
# Local SOCKS services the panel's routing rules can send an inbound out through
# (random / DPI-resistant IPs). Best-effort: if a download fails the matching
# "Tor exit" / "Psiphon exit" toggle simply has nothing behind it.
if ! command -v tor >/dev/null 2>&1; then
  say "Installing Tor (local SOCKS exit on 9050)"
  if DEBIAN_FRONTEND=noninteractive apt-get install -y tor >/dev/null 2>&1 \
     && systemctl enable --now tor >/dev/null 2>&1; then
    mark_owned tor
    ok "Tor installed"
  else
    warn "Could not install Tor; the Tor exit will be unavailable."
  fi
fi
arch="$(uname -m)"; pbin="psiphon-tunnel-core-x86_64"
[ "$arch" = "aarch64" ] && pbin="psiphon-tunnel-core-arm64"
if [ ! -x "/etc/psiphon/$pbin" ]; then
  say "Installing Psiphon (local SOCKS exit on 1080)"
  mkdir -p /etc/psiphon
  if dl -o /etc/psiphon/"$pbin" "https://raw.githubusercontent.com/Psiphon-Labs/psiphon-tunnel-core-binaries/master/linux/$pbin" \
     && dl -o /etc/psiphon/psiphon.config "https://raw.githubusercontent.com/IRNova/Nova-Server/main/psiphon.config"; then
    chmod +x /etc/psiphon/"$pbin"
    mark_owned psiphon
    cat > /etc/systemd/system/psiphon.service <<PSI
[Unit]
Description=Psiphon tunnel (local SOCKS exit for Nova)
After=network-online.target
Wants=network-online.target
[Service]
WorkingDirectory=/etc/psiphon
ExecStart=/etc/psiphon/$pbin -config /etc/psiphon/psiphon.config
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
PSI
    systemctl daemon-reload && systemctl enable --now psiphon >/dev/null 2>&1 && ok "Psiphon installed" \
      || warn "Psiphon installed but the service did not start."
  else
    warn "Could not install Psiphon; the Psiphon exit will be unavailable."
  fi
fi

# ---- standalone protocol backends (Telegram MTProto proxy, mieru) ------------
# Neither protocol can be served by a core Nova already runs: xray-core dropped
# its mtproto inbound, and the sing-box build here refuses a mieru outbound
# ("unknown outbound type"). Both are therefore separate daemons the agent
# manages, and both are OFF until an operator turns them on in the panel; this
# only puts the binary in place.
#
# Pinned by version AND by SHA-256, and served from IRNova/Tools rather than
# from upstream. A node runs these as a service, so whoever controls the bytes
# controls the node: pulling a publisher's "latest" would let an upstream
# account compromise reach every Nova node with no release of ours in between.
# The mirrored files are byte-identical copies of upstream's releases, so these
# hashes are also upstream's own published checksums.
#
# KEEP IN SYNC WITH src/binaries.mjs. The agent installs the same artifacts on
# demand, because a node that already exists never re-runs this script, and
# test/binary-pins.mjs fails if the two ever disagree.
MTGMULTI_VERSION="1.15.0"
MITA_VERSION="3.37.0"
SOARNOVA_VERSION="0.1.0"
TPROXYSERVER_VERSION="0.1.0"
# alexbers/mtprotoproxy, one Python file, the same on every architecture: the
# Telegram WEB proxy relay needs a plain-secret MTProto backend beside mtg-multi.
MTPP_VERSION="0614c35"
MTPP_SHA256="3ca3847b1632534dcd04540aa037cb538a89653ae76f25d53c243921581e5002"

# `set -e` is on, so the architecture choice is a case statement rather than a
# `[ ... ] && var=...` one-liner: on x86_64 that pattern ends the line with a
# non-zero status and takes the whole installer down.
case "$(uname -m)" in
  aarch64|arm64)
    barch="arm64"
    MTGMULTI_SHA256="9ed776b2052b95e8344896d43fbe01250014f36d7cfdd7f29f7903179bce4bed"
    MITA_SHA256="3cf85a6eb70a2ad512e2d10e5c1c0a38868c8ba5291f2a43326c466a10512fe0"
    SOARNOVA_SHA256="944f353a27d87c045772acba2f7dbb18c75a89f1757e363c55211b9e5f27d5dc"
    TPROXYSERVER_SHA256="c2b53f9a5bcfa29bafd743fcc68cd43d64309dba7d9a0f79973e2e04e5353c97"
    ;;
  *)
    barch="amd64"
    MTGMULTI_SHA256="f1f8763504753fb863a0ddff83eab19c856747289c376275c44b717f1747908e"
    MITA_SHA256="ebd7a4f13204ac69864a385a9841708ac17e6622c1d7ef1f4415b39502c08591"
    SOARNOVA_SHA256="1712aa78a50a1a1c2904eb7628bb8cedd3aa532af1bcccb94c51495000d43bb9"
    TPROXYSERVER_SHA256="45dbfb2debd300eb3276c66a99228c983149222e3d79090d9244c394f20f16a8"
    ;;
esac

# A private directory per download. A fixed /tmp/<name> is world-predictable,
# and the window between `tar` and `install` is long enough for an unprivileged
# local account to swap the file, which would put attacker bytes into
# /usr/local/bin as root and defeat the checksum that was just verified.
#
# Cleaned up explicitly rather than with `trap ... EXIT`: a second EXIT trap
# silently REPLACES the first, and 1.34.1 records that exact bug swallowing the
# self-updater's status file. `mktemp -d` is 0700, so a leak on an abort costs
# nothing.
btmp="$(mktemp -d)"

# mtg-multi, not 9seconds/mtg: the fork carries a [secrets] table, a loopback
# management API and per-secret counters, which is what makes a per-customer
# Telegram proxy with its own data limit possible. See docs/mtg-multi-adoption.md.
if [ ! -x /usr/local/bin/mtg-multi ]; then
  say "Installing mtg-multi (Telegram MTProto proxy)"
  if dl --proto '=https' --proto-redir '=https' -o "$btmp/mtg.tar.gz" \
       "https://github.com/IRNova/Tools/releases/download/mtgMulti/mtg-multi-${MTGMULTI_VERSION}-linux-${barch}.tar.gz" \
     && sha_is "$btmp/mtg.tar.gz" "$MTGMULTI_SHA256" \
     && tar -xzf "$btmp/mtg.tar.gz" -C "$btmp" --strip-components=1 "mtg-multi-${MTGMULTI_VERSION}-linux-${barch}/mtg-multi" \
     && install -m 0755 "$btmp/mtg-multi" /usr/local/bin/mtg-multi; then
    id -u nova-mtg >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin --user-group nova-mtg >/dev/null 2>&1 || true
    mark_owned mtgMulti
    ok "mtg-multi installed (checksum verified)"
  else
    warn "Could not install mtg-multi; the Telegram proxy will be unavailable."
  fi
fi

# Also on a re-run when the installed mita is older than the pin: an operator
# asked that updating Nova bring mieru along, not only a fresh install. Never a
# downgrade; a newer mita was put there on purpose. The agent applies the same
# rule whenever mieru is (re)enabled, so the two agree on what "current" means.
# `|| true` is load-bearing: with no mita yet the pipeline exits 127 and, under
# `set -e`, that ended a FRESH install right here (caught in review, not in the
# field). grep -Eo takes the first x.y.z the way the agent does, so the two
# parse the same output the same way whatever mita prints around it.
mita_have="$(/usr/local/bin/mita version 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
if [ ! -x /usr/local/bin/mita ] || { [ -n "$mita_have" ] && [ "$mita_have" != "$MITA_VERSION" ] \
     && [ "$(printf '%s\n%s\n' "$mita_have" "$MITA_VERSION" | sort -V | head -1)" = "$mita_have" ]; }; then
  if [ -x /usr/local/bin/mita ]; then say "Updating mita (mieru server) $mita_have -> $MITA_VERSION"; else say "Installing mita (mieru server)"; fi
  mita_was_running=0; systemctl is-active --quiet nova-mieru.service 2>/dev/null && mita_was_running=1
  if dl --proto '=https' --proto-redir '=https' -o "$btmp/mita.tar.gz" \
       "https://github.com/IRNova/Tools/releases/download/mita/mita_${MITA_VERSION}_linux_${barch}.tar.gz" \
     && sha_is "$btmp/mita.tar.gz" "$MITA_SHA256" \
     && tar -xzf "$btmp/mita.tar.gz" -C "$btmp" mita \
     && install -m 0755 "$btmp/mita" /usr/local/bin/mita; then
    id -u mita >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin --user-group mita >/dev/null 2>&1 || true
    install -d -m 750 -o mita -g mita /etc/mita /var/lib/mita /var/run/mita 2>/dev/null || true
    mark_owned mita
    ok "mita installed (checksum verified)"
    # The file changed under a running daemon; only a restart runs the new one.
    if [ "$mita_was_running" = 1 ]; then
      systemctl restart nova-mieru.service >/dev/null 2>&1 && ok "mieru restarted on the new mita" || warn "mieru did not restart and is still running the old mita; run: systemctl restart nova-mieru"
    fi
  else
    warn "Could not install mita; mieru will be unavailable."
  fi
fi

# soar-nova: Nova's per-account wrapper around Lantern's Soar DNS tunnel. Same
# rules as mita: pinned by version and SHA-256, served from IRNova/Tools,
# updated on a re-run when older (never down), and the running service is
# restarted onto the new file only if it was running.
soar_have="$(/usr/local/bin/soar-nova -version 2>/dev/null | grep -Eo '^[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
if [ ! -x /usr/local/bin/soar-nova ] || { [ -n "$soar_have" ] && [ "$soar_have" != "$SOARNOVA_VERSION" ] \
     && [ "$(printf '%s\n%s\n' "$soar_have" "$SOARNOVA_VERSION" | sort -V | head -1)" = "$soar_have" ]; }; then
  if [ -x /usr/local/bin/soar-nova ]; then say "Updating soar-nova (Soar DNS tunnel) $soar_have -> $SOARNOVA_VERSION"; else say "Installing soar-nova (Soar DNS tunnel)"; fi
  soar_was_running=0; systemctl is-active --quiet nova-soar.service 2>/dev/null && soar_was_running=1
  if dl --proto '=https' --proto-redir '=https' -o "$btmp/soar-nova.tar.gz" \
       "https://github.com/IRNova/Tools/releases/download/soar-nova/soar-nova-${SOARNOVA_VERSION}-linux-${barch}.tar.gz" \
     && sha_is "$btmp/soar-nova.tar.gz" "$SOARNOVA_SHA256" \
     && tar -xzf "$btmp/soar-nova.tar.gz" -C "$btmp" soar-nova \
     && install -m 0755 "$btmp/soar-nova" /usr/local/bin/soar-nova; then
    id -u nova-soar >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin --user-group nova-soar >/dev/null 2>&1 || true
    mark_owned soarNova
    ok "soar-nova installed (checksum verified)"
    if [ "$soar_was_running" = 1 ]; then
      systemctl restart nova-soar.service >/dev/null 2>&1 && ok "Soar restarted on the new soar-nova" || warn "Soar did not restart and is still running the old soar-nova; run: systemctl restart nova-soar"
    fi
  else
    warn "Could not install soar-nova; the Soar DNS tunnel will be unavailable."
  fi
fi

# tproxy-server: Telegram's own WEB proxy relay, built by Nova from a pinned
# commit and mirrored like the rest. Same never-down update rule as soar-nova.
# Its MTProto backend is alexbers/mtprotoproxy, one Python file pinned by hash;
# python3 and the cryptography module (speed) are installed best effort.
# The relay has no -version flag, so the version lives in a marker this install writes.
tproxy_have="$(cat /usr/local/lib/nova/tproxy-server.version 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
if [ ! -x /usr/local/bin/tproxy-server ] || { [ -n "$tproxy_have" ] && [ "$tproxy_have" != "$TPROXYSERVER_VERSION" ] \
     && [ "$(printf '%s\n%s\n' "$tproxy_have" "$TPROXYSERVER_VERSION" | sort -V | head -1)" = "$tproxy_have" ]; }; then
  if [ -x /usr/local/bin/tproxy-server ]; then say "Updating tproxy-server (Telegram web proxy) -> $TPROXYSERVER_VERSION"; else say "Installing tproxy-server $TPROXYSERVER_VERSION (Telegram web proxy)"; fi
  tproxy_was_running=0; systemctl is-active --quiet nova-tgweb-relay.service 2>/dev/null && tproxy_was_running=1
  if dl --proto '=https' --proto-redir '=https' -o "$btmp/tproxy-server.tar.gz" \
       "https://github.com/IRNova/Tools/releases/download/tproxy-server/tproxy-server-${TPROXYSERVER_VERSION}-linux-${barch}.tar.gz" \
     && sha_is "$btmp/tproxy-server.tar.gz" "$TPROXYSERVER_SHA256" \
     && tar -xzf "$btmp/tproxy-server.tar.gz" -C "$btmp" tproxy-server \
     && install -m 0755 "$btmp/tproxy-server" /usr/local/bin/tproxy-server; then
    install -d -m 0755 /usr/local/lib/nova
    printf '%s\n' "$TPROXYSERVER_VERSION" > /usr/local/lib/nova/tproxy-server.version
    id -u nova-tgweb >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin --user-group nova-tgweb >/dev/null 2>&1 || true
    mark_owned tproxyServer
    ok "tproxy-server installed (checksum verified)"
    if [ "$tproxy_was_running" = 1 ]; then
      systemctl restart nova-tgweb-relay.service >/dev/null 2>&1 && ok "Telegram web proxy restarted on the new relay" || warn "The Telegram web proxy relay did not restart and is still running the old file."
    fi
  else
    warn "Could not install tproxy-server; the Telegram web proxy will be unavailable."
  fi
fi
if [ ! -f /usr/local/lib/nova/mtprotoproxy.py ] || ! sha_is /usr/local/lib/nova/mtprotoproxy.py "$MTPP_SHA256" 2>/dev/null; then
  if dl --proto '=https' --proto-redir '=https' -o "$btmp/mtprotoproxy.py" \
       "https://github.com/IRNova/Tools/releases/download/mtprotoproxy/mtprotoproxy-${MTPP_VERSION}.py" \
     && sha_is "$btmp/mtprotoproxy.py" "$MTPP_SHA256" \
     && install -d -m 0755 /usr/local/lib/nova \
     && install -m 0644 "$btmp/mtprotoproxy.py" /usr/local/lib/nova/mtprotoproxy.py; then
    mark_owned mtprotoproxy
    ok "mtprotoproxy installed (checksum verified)"
    (DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 python3-cryptography >/dev/null 2>&1) || true
    if ! systemctl is-active --quiet nova-tgweb-mtp.service 2>/dev/null; then :; else systemctl restart nova-tgweb-mtp.service >/dev/null 2>&1 || true; fi
  else
    warn "Could not install mtprotoproxy; the Telegram web proxy will be unavailable."
  fi
fi
rm -rf "$btmp"

# ---- tunnel backends (Iran bridge <-> foreign exit) --------------------------
# Selectable reverse-tunnel tools so an Iran box can front a foreign Nova exit
# over a censorship-resistant transport. Best-effort: a missing binary just means
# that backend is greyed out in the panel's Tunnel section. All carry UDP so
# Hysteria2 survives the hop.
tarch="$(uname -m)"; garch="amd64"; [ "$tarch" = "aarch64" ] && garch="arm64"
install -d /usr/local/bin

# Resolve a release asset's download URL by matching a substring against the
# latest release (handles versioned/arch-specific asset names that a static
# /latest/download/ path cannot).
gh_asset() { # repo  match
  # The trailing "|| true" is load-bearing. This script runs under `set -euo
  # pipefail`, and every caller assigns this to a variable: rurl="$(gh_asset ...)".
  # A rate-limited or blocked GitHub API makes curl exit non-zero, pipefail makes
  # the pipeline non-zero, and the bare assignment then kills the whole install on
  # the spot, without printing a word, before any of the "could not install that
  # backend, carrying on" branches below can run. In a container that turns into a
  # first-boot unit that restarts forever. An empty result is what the callers
  # already expect and handle.
  dl --max-time 30 "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
    | grep browser_download_url | grep -i "$2" | head -1 | cut -d'"' -f4 || true
}

# Backhaul (default): widest transport set, connection pooling, self-signed OK.
if ! command -v backhaul >/dev/null 2>&1; then
  say "Installing Backhaul tunnel backend"
  if dl -o /tmp/backhaul.tgz "https://github.com/Musixal/Backhaul/releases/latest/download/backhaul_linux_${garch}.tar.gz" \
     && tar -xzf /tmp/backhaul.tgz -C /usr/local/bin backhaul 2>/dev/null; then
    chmod +x /usr/local/bin/backhaul && mark_owned backhaul && ok "Backhaul installed"
  else
    warn "Could not install Backhaul; that tunnel backend will be unavailable."
  fi
fi

# BackPack: Backhaul-class Go reverse tunnel; ships checksum-verified binaries.
if ! command -v backpack >/dev/null 2>&1; then
  say "Installing BackPack tunnel backend"
  bpurl="$(gh_asset AminMGMT/BackPack "backpack_linux_${garch}.tar.gz")"
  bpsum="$(gh_asset AminMGMT/BackPack "SHA256SUMS")"
  if [ -n "$bpurl" ] && dl -o /tmp/backpack.tgz "$bpurl" && dl -o /tmp/backpack.sums "${bpsum:-/dev/null}" 2>/dev/null; then
    # Verify against the published SHA256SUMS before trusting the binary.
    want="$(grep -i "backpack_linux_${garch}.tar.gz" /tmp/backpack.sums 2>/dev/null | awk '{print $1}' | head -1)"
    got="$(sha256sum /tmp/backpack.tgz 2>/dev/null | awk '{print $1}')"
    if [ -n "$want" ] && [ "$want" = "$got" ] && tar -xzf /tmp/backpack.tgz -C /usr/local/bin backpack 2>/dev/null; then
      chmod +x /usr/local/bin/backpack && mark_owned backpack && ok "BackPack installed (checksum verified)"
    else
      warn "BackPack checksum mismatch or extract failed; skipping that backend."
    fi
  else
    warn "Could not download BackPack; that tunnel backend will be unavailable."
  fi
fi

# rathole: lightweight Rust, TCP+UDP, Noise/TLS. (aarch64 ships musl only.)
if ! command -v rathole >/dev/null 2>&1; then
  say "Installing rathole tunnel backend"
  rmatch="x86_64-unknown-linux-gnu.zip"; [ "$tarch" = "aarch64" ] && rmatch="aarch64-unknown-linux-musl.zip"
  rurl="$(gh_asset rapiz1/rathole "$rmatch")"
  if [ -n "$rurl" ] && dl -o /tmp/rathole.zip "$rurl" \
     && unzip -o /tmp/rathole.zip -d /usr/local/bin rathole >/dev/null 2>&1; then
    chmod +x /usr/local/bin/rathole && mark_owned rathole && ok "rathole installed"
  else
    warn "Could not install rathole; that tunnel backend will be unavailable."
  fi
fi

# wstunnel: tunnels over WebSocket/HTTPS, fronts cleanly behind a CDN. Asset
# names carry the version, so resolve via the API.
if ! command -v wstunnel >/dev/null 2>&1; then
  say "Installing wstunnel tunnel backend"
  warch="amd64"; [ "$tarch" = "aarch64" ] && warch="arm64"
  wurl="$(gh_asset erebe/wstunnel "linux_${warch}.tar.gz")"
  if [ -n "$wurl" ] && dl "$wurl" -o /tmp/wstunnel.tgz \
     && tar -xzf /tmp/wstunnel.tgz -C /usr/local/bin wstunnel 2>/dev/null; then
    chmod +x /usr/local/bin/wstunnel && mark_owned wstunnel && ok "wstunnel installed"
  else
    warn "Could not install wstunnel; that tunnel backend will be unavailable."
  fi
fi
mkdir -p /etc/nova/tunnel && chmod 700 /etc/nova/tunnel

# A convenience shortcut so a locked-out admin can reset their password over SSH:
#   nova-passwd 'NewPassword' [--clear-2fa]
cat > /usr/local/bin/nova-passwd <<'NPW'
#!/bin/bash
if [ -r /etc/nova/agent.env ]; then
  nova_front_port="$(sed -n 's/^NOVA_FRONT_PORT=//p' /etc/nova/agent.env | tail -n 1)"
  case "$nova_front_port" in ''|*[!0-9]*) ;; *) export NOVA_FRONT_PORT="$nova_front_port" ;; esac
fi
exec node /opt/nova-node-agent/bin/reset-password.mjs "$@"
NPW
chmod +x /usr/local/bin/nova-passwd 2>/dev/null || true

# A convenience shortcut to recover or change panel + subscription access from the
# server when the panel is unreachable (bad domain / Cloudflare / SSL change):
#   nova-access            show the current panel URL
#   nova-access --reset    revert to a self-signed no-domain node (server IP)
cat > /usr/local/bin/nova-access <<'NAC'
#!/bin/bash
if [ -r /etc/nova/agent.env ]; then
  nova_front_port="$(sed -n 's/^NOVA_FRONT_PORT=//p' /etc/nova/agent.env | tail -n 1)"
  case "$nova_front_port" in ''|*[!0-9]*) ;; *) export NOVA_FRONT_PORT="$nova_front_port" ;; esac
fi
exec node /opt/nova-node-agent/bin/reset-access.mjs "$@"
NAC
chmod +x /usr/local/bin/nova-access 2>/dev/null || true

# Reclaim a managed node whose parent panel is gone (turns nodeMode off and sets a
# new admin password so you can sign in locally):  nova-unlock 'YourPassword'
cat > /usr/local/bin/nova-unlock <<'NUL'
#!/bin/bash
if [ -r /etc/nova/agent.env ]; then
  nova_front_port="$(sed -n 's/^NOVA_FRONT_PORT=//p' /etc/nova/agent.env | tail -n 1)"
  case "$nova_front_port" in ''|*[!0-9]*) ;; *) export NOVA_FRONT_PORT="$nova_front_port" ;; esac
fi
exec node /opt/nova-node-agent/bin/unlock-node.mjs "$@"
NUL
chmod +x /usr/local/bin/nova-unlock 2>/dev/null || true

# Shortcut to configure + enable the built-in Telegram control bot, e.g.
#   nova-tgbot '123456789:AA...' '<admin-chat-id>'
cat > /usr/local/bin/nova-tgbot <<'NTB'
#!/bin/bash
exec node /opt/nova-node-agent/bin/set-tgbot.mjs "$@"
NTB
chmod +x /usr/local/bin/nova-tgbot 2>/dev/null || true

# Shortcut to remove Nova and all its data:  nova-uninstall  (add --yes to skip
# the prompt). Bundled with the agent, so it works offline after install.
cat > /usr/local/bin/nova-uninstall <<'NUN'
#!/bin/bash
exec bash /opt/nova-node-agent/install/nova-uninstall.sh "$@"
NUN
chmod +x /usr/local/bin/nova-uninstall 2>/dev/null || true

# ---- agent code --------------------------------------------------------------
say "Fetching the Nova node agent"
mkdir -p "$AGENT_DIR" "$DB_DIR" "$CERT_DIR"
chmod 700 "$DB_DIR" # every customer and key is in there, and only root reads it
# xray writes its access log here and runs as 'nobody'; create it up front owned by
# that user so xray can write it (the agent also self-heals this, belt and braces).
mkdir -p /var/log/nova && chown nobody:nogroup /var/log/nova 2>/dev/null || true
tmp="$(mktemp -d)"
dl --max-time 600 "$TARBALL_URL" -o "$tmp/agent.tar.gz" || die "Could not download the agent."
# Verify a release checksum when the publisher provides one. Operators may also
# pin it explicitly with NOVA_TARBALL_SHA256 for an out-of-band trust anchor.
expected="${NOVA_TARBALL_SHA256:-}"
if [ -z "$expected" ] && dl --max-time 60 "${TARBALL_URL}.sha256" -o "$tmp/agent.sha256" 2>/dev/null; then
  expected="$(awk 'NR==1 {print $1}' "$tmp/agent.sha256")"
fi
if [ -n "$expected" ]; then
  case "$expected" in (*[!0-9A-Fa-f]*|"") die "Published agent checksum is invalid.";; esac
  got="$(sha256sum "$tmp/agent.tar.gz" | awk '{print $1}')"
  [ "$got" = "$expected" ] || die "Agent checksum verification failed."
fi
if tar -tzf "$tmp/agent.tar.gz" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
  die "Agent archive contains an unsafe path."
fi
# --warning=no-unknown-keyword: hide the harmless "Ignoring unknown extended
# header keyword" lines GNU tar prints when a release tarball was built on macOS
# (Apple provenance xattrs). Extraction succeeds either way; the flag keeps the
# output clean so a successful install never looks like it errored.
tar --warning=no-unknown-keyword -xzf "$tmp/agent.tar.gz" -C "$AGENT_DIR" || die "Could not extract the agent."
rm -rf "$tmp"
ok "agent installed at $AGENT_DIR"

# ---- host + TLS cert ---------------------------------------------------------
# Iran-reachable IP echoes only: ifconfig.me is sanction-blocked from Iran (403).
PUBIP="$(curl -fsSL --max-time 6 https://api.ipify.org 2>/dev/null || curl -fsSL --max-time 6 https://icanhazip.com 2>/dev/null || curl -fsSL --max-time 6 https://ipinfo.io/ip 2>/dev/null || hostname -I | awk '{print $1}')"
# The IP-echo endpoints are network-reachable, so treat their output as untrusted:
# it lands in the network-settings.json body below, and a crafted response could
# otherwise inject JSON. Keep only a bare IPv4/IPv6 literal; blank anything else.
PUBIP="$(printf '%s' "$PUBIP" | tr -d '[:space:]')"
case "$PUBIP" in *[!0-9.:a-fA-F]* | "") PUBIP="" ;; esac
# The node always comes up self-signed on its public IP. If NOVA_DOMAIN is set we
# switch it to a trusted Let's Encrypt cert further down, once the agent is live
# (same code path the app/panel "add a domain" button uses).
HOST="$PUBIP"; INSECURE=true

url_host() {
  case "$1" in *:*) printf '[%s]' "$1";; *) printf '%s' "$1";; esac
}

json_error() {
  node -e "let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{try{const v=JSON.parse(s);console.log(String(v.error||'').replace(/[\\r\\n]+/g,' ').slice(0,500))}catch{}})" 2>/dev/null || true
}

if [ ! -s "$CERT_DIR/origin.pem" ] || [ ! -s "$CERT_DIR/origin.key" ]; then
  say "Generating a TLS certificate for $HOST"
  # A SubjectAltName, always. Every current TLS stack rejects a certificate that
  # has only a CN, so a cert generated without one still gets SERVED and the
  # panel still answers with -k, while every client refuses the subscription
  # link. The old fallback here dropped the SAN silently, which is how a node
  # ended up in that state with nothing in the output to say so: if $PUBIP was
  # empty, `IP:` was invalid, the first command failed, and the second produced
  # exactly the certificate no client accepts.
  #
  # So the fallback keeps a SAN and only changes what goes in it: the detected
  # address, else whatever HOST is, as an IP or a name depending on its shape.
  case "$HOST" in
    *[!0-9.]*) SAN_HOST="DNS:$HOST" ;;
    *)         SAN_HOST="IP:$HOST" ;;
  esac
  [ -n "${PUBIP:-}" ] && SAN_TRY="IP:$PUBIP" || SAN_TRY="$SAN_HOST"
  openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$CERT_DIR/origin.key" -out "$CERT_DIR/origin.pem" \
    -subj "/CN=$HOST" -addext "subjectAltName=$SAN_TRY" >/dev/null 2>&1 \
    || openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
       -keyout "$CERT_DIR/origin.key" -out "$CERT_DIR/origin.pem" \
       -subj "/CN=$HOST" -addext "subjectAltName=$SAN_HOST" >/dev/null 2>&1
  # And say so if it still has no SAN, rather than leaving the operator to find
  # out from a customer whose client will not import the link.
  if ! openssl x509 -in "$CERT_DIR/origin.pem" -noout -ext subjectAltName >/dev/null 2>&1; then
    warn "the certificate has no SubjectAltName; clients will refuse it. Reissue it from Settings > Domain."
  fi
fi
# xray runs as user 'nobody' (group nogroup); let it read the key.
chgrp nogroup "$CERT_DIR/origin.pem" "$CERT_DIR/origin.key" 2>/dev/null || true
chmod 640 "$CERT_DIR/origin.pem" "$CERT_DIR/origin.key"
ok "certificate ready"

# ---- kernel network tuning ---------------------------------------------------
# TCP BBR + fq: better throughput on lossy, high-latency links (Iran's routes).
# Helps every TCP protocol; Hysteria2 has its own CC. Safe since kernel 4.9. The
# agent also re-applies this on boot per the panel toggle, so it self-heals.
modprobe tcp_bbr 2>/dev/null || true
cat > /etc/sysctl.d/99-nova-net.conf <<'SYSCTL'
# Nova: BBR congestion control for better throughput on lossy/high-latency links.
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
SYSCTL
sysctl -p /etc/sysctl.d/99-nova-net.conf >/dev/null 2>&1 || true

# ---- env + systemd -----------------------------------------------------------
say "Configuring services"
# This is a truncating write, and re-running the installer is the documented way
# to repair or update a node, so anything the operator added here by hand is
# about to be lost. STATS_OPTOUT is a promise ("nothing is ever sent"), and the
# panel tells them to set it here, so silently dropping it on the next repair
# would quietly reverse that promise. Carry it across.
#
# Both writes below are VALIDATED. agent.env is the EnvironmentFile of a root
# service, and the agent reads NOVA_TARBALL_URL and NOVA_VERSION_URL out of that
# environment to decide what the self-updater downloads. A newline inside a value
# appends attacker-chosen KEY=value lines to it, which is why NOVA_VERSION_URL
# and NOVA_TARBALL_URL are already newline-checked further down and why
# docker/entry.sh does the same. STATS_OPTOUT is a boolean, so it is checked as
# one, and the carried-over line must match the shape it was written in. A
# trailing backslash matters too: systemd treats it as a line continuation and it
# would swallow the next setting.
case "${STATS_OPTOUT:-}" in
  ""|0|1|true|false|yes|no|on|off|TRUE|FALSE|YES|NO|ON|OFF) ;;
  *) die "STATS_OPTOUT must be 1 or 0." ;;
esac
KEEP_OPTOUT="$(grep -hE '^STATS_OPTOUT=[A-Za-z0-9]+$' "$CERT_DIR/agent.env" 2>/dev/null | tail -n 1 || true)"
# The chosen Xray version is kept, so that the agent's Xray update leaves a server
# alone whose owner picked another one. Not set at all: an earlier choice stays.
# Empty or "latest": it is lifted. Docker always sets it, so its .env decides.
# Read as src/xray/update.mjs reads it, quotes included. A choice that is not a
# version is kept too, because the agent then leaves Xray alone and says why.
KEEP_XRAY="$(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?NOVA_XRAY_VERSION[[:space:]]*=(.*)$/\2/p' "$CERT_DIR/agent.env" 2>/dev/null | tail -n 1 | tr -cd 'A-Za-z0-9._-' || true)"
KEEP_XRAY="${KEEP_XRAY#v}"
case "$KEEP_XRAY" in
  ""|latest) KEEP_XRAY="" ;;
  *) KEEP_XRAY="NOVA_XRAY_VERSION=$KEEP_XRAY" ;;
esac
if [ -n "${NOVA_XRAY_VERSION+set}" ]; then
  if [ "${NOVA_XRAY_VERSION:-latest}" = latest ]; then
    KEEP_XRAY=""
  elif xray_version_valid "$NOVA_XRAY_VERSION"; then
    KEEP_XRAY="NOVA_XRAY_VERSION=${NOVA_XRAY_VERSION#v}"
  else
    warn "NOVA_XRAY_VERSION is not a full version such as 26.12.22, so it was not recorded."
  fi
fi
cat > "$CERT_DIR/agent.env" <<ENV
NOVA_DB=$DB_DIR/nova.db
NOVA_PORT=${NOVA_AGENT_PORT:-8088}
NOVA_HOST=127.0.0.1
NOVA_POLL_MS=30000
NOVA_XRAY_API=127.0.0.1:${NOVA_XRAY_API_PORT:-10085}
NOVA_XRAY_BIN=$XRAY_BIN
ENV
if [ -n "$KEEP_XRAY" ]; then printf '%s\n' "$KEEP_XRAY" >> "$CERT_DIR/agent.env"; fi
[ -n "${STATS_OPTOUT:-}" ] && printf 'STATS_OPTOUT=%s\n' "$STATS_OPTOUT" >> "$CERT_DIR/agent.env"
[ -z "${STATS_OPTOUT:-}" ] && [ -n "$KEEP_OPTOUT" ] && printf '%s\n' "$KEEP_OPTOUT" >> "$CERT_DIR/agent.env"
# Custom front port (443 was taken): the agent fronts xray here and every link uses it.
[ "${FRONT_PORT:-443}" != 443 ] && printf 'NOVA_FRONT_PORT=%s\n' "$FRONT_PORT" >> "$CERT_DIR/agent.env"

# Update channel. Persisting this is what keeps a preview or mirror node from
# replacing itself with the public build on its next check, but it is also the
# node's SUPPLY CHAIN: agent.env is the EnvironmentFile of a root service, the
# self-updater reads the URL from there, and the .sha256 it verifies against
# comes from the same origin, so the checksum proves nothing about a URL someone
# else chose. Three gates, because a one-liner with a variable prepended is a
# shape operators already see and paste.
if [ "$TARBALL_URL" != "$PUBLIC_TARBALL_URL" ] || [ "$VERSION_URL" != "$PUBLIC_VERSION_URL" ]; then
  # Every gate below guards what gets WRITTEN, so all of it lives inside the
  # PERSIST_CHANNEL branch. Validating earlier would reject installs that
  # persist nothing: the Docker image installs from a local file:// archive
  # (docker/firstboot.sh), so an https check out here refuses to build or
  # recreate any container, and the failure lands after agent.env is written but
  # before the systemd unit exists.
  if [ "$PERSIST_CHANNEL" = 1 ]; then
    # 1. No shell or systemd metacharacters. A newline would append arbitrary
    #    extra KEY=value lines to a root service's environment; a quote or
    #    backslash corrupts the file through systemd's own parsing.
    case "$TARBALL_URL$VERSION_URL" in
      *[!A-Za-z0-9:/._~%?=+-]*) die "Refusing to persist a malformed update URL." ;;
    esac
    # 2. Plain http would let anyone on the path replace the agent.
    case "$TARBALL_URL" in https://*) ;; *) die "A persisted update channel must be https." ;; esac
    case "$VERSION_URL" in https://*) ;; *) die "A persisted update channel must be https." ;; esac
    # Both halves must come from the same place. A custom tarball with the
    # public version marker pins the node to a build that never sees another
    # update while the panel reports "up to date"; the reverse restarts the
    # agent every 24h without ever converging.
    if [ "$TARBALL_URL" != "$PUBLIC_TARBALL_URL" ] && [ "$VERSION_URL" = "$PUBLIC_VERSION_URL" ]; then
      die "A persisted channel needs NOVA_VERSION_URL from the same origin as NOVA_TARBALL_URL."
    fi
    if [ "$VERSION_URL" != "$PUBLIC_VERSION_URL" ] && [ "$TARBALL_URL" = "$PUBLIC_TARBALL_URL" ]; then
      die "A persisted channel needs NOVA_TARBALL_URL from the same origin as NOVA_VERSION_URL."
    fi
    printf 'NOVA_TARBALL_URL=%s\n' "$TARBALL_URL" >> "$CERT_DIR/agent.env"
    printf 'NOVA_VERSION_URL=%s\n' "$VERSION_URL" >> "$CERT_DIR/agent.env"
    warn "This node tracks a custom update channel, not the public Nova release."
  else
    # PERSIST_CHANNEL is baked into a rebranded installer by whoever publishes
    # that channel, and cannot be set from the environment, so a pasted
    # NOVA_TARBALL_URL= is a ONE-TIME install and updates stay on the public
    # release. Silent for file:// (the Docker image's normal path).
    case "$TARBALL_URL$VERSION_URL" in
      *file://*) ;;
      *) warn "Installed once from a custom URL. Updates still come from the public release." ;;
    esac
  fi
fi

NODE_BIN="$(command -v node)"
cat > /etc/systemd/system/nova-agent.service <<UNIT
[Unit]
Description=Nova VPS node agent (admin panel + xray bridge)
After=network-online.target xray.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$AGENT_DIR
# --max-old-space-size caps V8's heap. Without it V8 sizes the heap from total
# system RAM and never returns it, so a busy node's agent settles at a few
# hundred MB and the operator sees "the panel's RAM keeps climbing". 192 MB is
# well above what a large registry needs and small enough that the agent can
# never be what fills a 1 GB VPS. MemoryMax is a wall well above the measured
# working set, and Restart=always means a genuine leak restarts the agent
# instead of taking the node down (xray keeps serving). No MemoryHigh: it would
# throttle a node that never receives the heap flag, and the agent writes the
# same MemoryMax as a drop-in, which is parsed last and must not disagree.
ExecStart=$NODE_BIN --max-old-space-size=192 $AGENT_DIR/bin/nova-agent.mjs
EnvironmentFile=$CERT_DIR/agent.env
Restart=always
RestartSec=2
MemoryMax=768M
User=root
StateDirectory=nova
StateDirectoryMode=0700

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable nova-agent >/dev/null 2>&1 || true
# restart (not just enable --now): on a re-run the agent is already active and
# "enable --now" would NOT pick up freshly extracted code. restart starts it when
# stopped and reloads new code when running, so re-running the one-liner also
# updates an existing node.
#
# The stamp says that a release was just installed, as the agent's own updater
# does. It is how the agent sees that a re-run of the same version is an update
# too, and tries an older Xray again if this release moves Xray at all
# (maybeUpdateXray in src/server.mjs).
printf '{"ok":true,"at":%s000}\n' "$(date +%s)" > /opt/nova-update-status 2>/dev/null || true
systemctl restart nova-agent >/dev/null 2>&1 || die "Could not start nova-agent."

# A reinstall can start with an existing secret panel path in the persistent DB.
# Read it locally so installer API calls use the real path instead of receiving
# the deliberate root-path 404 decoy. This is also what lets a recreated Docker
# container restore its image-layer runtime without resetting panel state.
LOCAL_STATE="$(
  NOVA_DB="$DB_DIR/nova.db" node -e '
    import("/opt/nova-node-agent/src/kv/sqlite.mjs").then(async ({ openKv }) => {
      const kv = openKv(process.env.NOVA_DB);
      try {
        const s = JSON.parse(await kv.get("network-settings.json") || "{}");
        const p = String(s.panelPath || "").replace(/^\/+|\/+$/g, "");
        const safe = /^[A-Za-z0-9_-]{3,64}$/.test(p) ? p : "";
        /* The hostname the panel answers on. The agent serves the decoy page
         * to a request whose Host it does not recognise, so polling loopback
         * without this is how a perfectly healthy update came to report "The
         * agent did not respond in time" on every run.
         * NOTE: no apostrophes in here, the whole block is single-quoted. */
        const h = String(s.host || "").replace(/:\d+$/, "").trim();
        const host = /^[A-Za-z0-9.\-]{1,253}$/.test(h) ? h : "";
        /* Whether this node serves a real certificate. Needed because HOST and
         * INSECURE below still hold their first-run defaults on a re-install,
         * and only a certificate issued in THIS run corrects them. */
        const insec = s.insecure === false ? "0" : "1";
        process.stdout.write(safe + "|" + (s.nodeMode === true ? "1" : "0") + "|" + host + "|" + insec);
      } finally {
        kv.close();
      }
    }).catch(() => process.stdout.write("|0||"));
  ' 2>/dev/null || true
)"
# Split positionally. NOT with ${VAR##*|}, which takes whatever field happens to
# be LAST: that is how PERSISTED_NODE_MODE came to read the hostname when the
# host field was appended, and appending `insecure` here would have done the
# same to LOCAL_HOST. `read` cannot fail the `set -e` here because the here-doc
# always supplies the trailing newline it wants.
IFS='|' read -r LOCAL_PANEL_PATH PERSISTED_NODE_MODE LOCAL_HOST LOCAL_INSECURE <<LOCAL_STATE_EOF
$LOCAL_STATE
LOCAL_STATE_EOF
# Ask as the panel's own hostname; without it the agent serves the decoy and the
# loop below never sees "configured", however healthy the agent is.
HOSTARG=""
[ -n "$LOCAL_HOST" ] && HOSTARG="-H Host:$LOCAL_HOST"
# The port the agent was actually given, not the default. A reinstall on a box
# where 8088 was taken moves the agent, and a poll left on 8088 would time out
# against a perfectly healthy node and print "the agent did not respond in
# time", which is the exact failure test/installer-readiness.mjs exists to stop.
# Read back from agent.env so this cannot drift from what was written there.
AGENT_PORT="$(sed -n 's/^NOVA_PORT=//p' "$CERT_DIR/agent.env" 2>/dev/null | tail -n 1)"
case "$AGENT_PORT" in ''|*[!0-9]*) AGENT_PORT=8088 ;; esac
B=http://127.0.0.1:$AGENT_PORT
[ -n "$LOCAL_PANEL_PATH" ] && B="$B/$LOCAL_PANEL_PATH"

# Wait for the agent's local API to answer /install/status with a real JSON body,
# and read whether the panel is already configured. Reading the actual state (not
# just "did any HTTP code come back") is what lets us tell a genuine re-install
# from a momentary hiccup during first boot, so a single transient can never make
# the installer skip configuring a fresh node.
CONFIGURED=""
for i in $(seq 1 40); do
  RESP="$(curl -fsS $HOSTARG "$B/install/status" 2>/dev/null || true)"
  case "$RESP" in
    *'"configured"'*)
      case "$RESP" in *'"configured":true'*) CONFIGURED=true;; *) CONFIGURED=false;; esac
      break;;
  esac
  sleep 1
done
# Managed nodes intentionally have no local admin password, so their public
# install status reports configured=false. The persisted nodeMode setting is
# authoritative during an idempotent runtime restore and prevents the installer
# from reopening or replaying first-claim and enrollment.
STAYED_MANAGED=0
if [ "$PERSISTED_NODE_MODE" = 1 ]; then
  if [ "$NODE_MODE" = 1 ]; then STAYED_MANAGED=1; fi
  CONFIGURED=true
  NODE_MODE=0
  NOVA_INSTALL_RESUME=0
  NOVA_ADMIN_PASS=""
  NOVA_DOMAIN=""
  NOVA_DOMAIN_EMAIL=""
  NOVA_PANEL_PATH=""
  NOVA_PANEL_PORT=""
fi
[ -n "$CONFIGURED" ] || die "The agent did not respond in time. Check: journalctl -u nova-agent -n 50"
ok "agent running"

# ---- configure the panel -----------------------------------------------------
# A node install the main panel refused leaves a password that this script made up
# and never showed, so the same command could not sign in when it was run again.
# The file holds a digest of that stored password and of the panel the node was
# meant for. While both still match, nobody has set a password here, so it is
# replaced by another made-up one, the way nova-passwd does. As soon as somebody
# sets a password, or the command is for another panel, it does not match: the first
# panel can hold a token of this server already, so that needs NOVA_ADMIN_PASS.
UNSHOWN_PASS_FILE="$CERT_DIR/node-join-pending"
# Only for a password this script made up, never for one a person chose. Writes the
# digest of the stored password if it is still that one, and an empty file if not.
remember_unshown_pass() {
  (umask 077; printf '%s' "$1" | NOVA_DB="$DB_DIR/nova.db" JOIN_URL="${NOVA_JOIN_URL%/}" node -e '
    Promise.all([import("/opt/nova-node-agent/src/kv/sqlite.mjs"), import("/opt/nova-node-agent/src/auth.mjs")]).then(async ([{ openKv }, { passwordMark, verifyPasswordHash }]) => {
      const kv = openKv(process.env.NOVA_DB);
      try {
        const p = await kv.get("admin_pass");
        if (verifyPasswordHash(p, require("fs").readFileSync(0, "utf8"))) process.stdout.write(passwordMark(p, process.env.JOIN_URL));
      } finally { kv.close(); }
    }).catch(() => {});
  ' > "$UNSHOWN_PASS_FILE" 2>/dev/null) || true
}
RETRY_JOIN=0
if [ "$CONFIGURED" = true ] && [ "$NODE_MODE" = 1 ] && [ -z "${NOVA_ADMIN_PASS:-}" ] && [ -s "$UNSHOWN_PASS_FILE" ]; then
  NEW_PASS="$(openssl rand -hex 16)"
  # Compares and replaces in one step, so a password somebody sets right now stays.
  # On stdin, so that it is in no process list.
  if printf '%s' "$NEW_PASS" | NOVA_DB="$DB_DIR/nova.db" NOVA_EXPECT_MARK="$(cat "$UNSHOWN_PASS_FILE")" NOVA_EXPECT_FOR="${NOVA_JOIN_URL%/}" \
      node /opt/nova-node-agent/bin/reset-password.mjs >/dev/null 2>&1; then
    remember_unshown_pass "$NEW_PASS"
    NOVA_ADMIN_PASS="$NEW_PASS"
    RETRY_JOIN=1
  fi
fi
ADMIN_PASS="${NOVA_ADMIN_PASS:-$(openssl rand -base64 12 | tr -dc 'A-Za-z0-9' | head -c 14)}"
UA='User-Agent: Nova/1.0.0 (desktop; sing-box)'
CJ="$(mktemp)"
FRESH_SETUP=0
[ "$CONFIGURED" = false ] && FRESH_SETUP=1
if [ "$CONFIGURED" = true ] && [ "${NOVA_INSTALL_RESUME:-0}" = 1 ]; then
  [ -n "${NOVA_ADMIN_PASS:-}" ] || die "Interrupted install recovery requires NOVA_ADMIN_PASS."
  FRESH_SETUP=1
  warn "Resuming an interrupted first-time setup."
fi

say "Setting up the panel"
if [ "$RETRY_JOIN" = 1 ]; then
  ok "continuing the node install that was not registered"
elif [ "$CONFIGURED" = true ]; then
  # Genuinely already configured (a re-install): keep the existing password.
  warn "Panel already configured; keeping the existing password."
  ADMIN_PASS="(unchanged from a previous install)"
else
  # Fresh panel: set the admin password, retrying a few times in case the agent
  # is still settling right after its first start. A single failed attempt must
  # NOT be mistaken for "already configured" (that would skip host, protocols,
  # the panel path and the starter user, leaving the node half-set-up).
  SET_OK=0
  CLAIM_FILE="${NOVA_INSTALL_CLAIM_FILE:-$CERT_DIR/install-claim}"
  CLAIM_TOKEN="$(tr -d '[:space:]' < "$CLAIM_FILE" 2>/dev/null || true)"
  if [[ ! "$CLAIM_TOKEN" =~ ^[A-Fa-f0-9]{32}$ ]]; then
    die "The agent did not create a valid install claim token. Check: journalctl -u nova-agent -n 50"
  fi
  PASS_BODY="$(json_body password string "$ADMIN_PASS")"
  for i in $(seq 1 10); do
    if curl -fsS -c "$CJ" -X POST "$B/install/set" -H "$UA" -H 'Content-Type: application/json' \
      -H "X-Nova-Install-Claim: $CLAIM_TOKEN" \
      --data-binary @- <<< "$PASS_BODY" >/dev/null 2>&1; then SET_OK=1; break; fi
    # If a concurrent run set it in the meantime, stop and keep that password.
    if curl -fsS "$B/install/status" 2>/dev/null | grep -q '"configured":true'; then
      warn "Panel already configured; keeping the existing password."
      ADMIN_PASS="(unchanged from a previous install)"; SET_OK=1; break
    fi
    sleep 2
  done
  [ "$SET_OK" = 1 ] || die "Could not set the admin password (agent not responding). Check: journalctl -u nova-agent -n 50"
fi
# Log in (works whether we just set it or it already existed and the caller passed NOVA_ADMIN_PASS).
LOGIN_OK=0
if [ "${NOVA_ADMIN_PASS:-}" != "" ]; then
  LOGIN_BODY="$(json_body password string "$NOVA_ADMIN_PASS")"
  # As the panel's own hostname, for the reason given at HOSTARG: a panel with a
  # domain and no secret path answers a sign-in under any other name with a decoy
  # page. curl would keep a cookie received that way for that name only, and the
  # requests below go to the loopback address, so the session is written down for it.
  if curl -fsS $HOSTARG -D - -o /dev/null -X POST "$B/login" -H "$UA" -H 'Content-Type: application/json' \
      --data-binary @- <<< "$LOGIN_BODY" 2>/dev/null \
      | tr -d '\r' | sed -nE $'s|^[Ss]et-[Cc]ookie: auth=([^;]+);.*|127.0.0.1\tFALSE\t/\tFALSE\t0\tauth\t\\1|p' > "$CJ" \
      && [ -s "$CJ" ]; then
    LOGIN_OK=1
  fi
fi
if [ "$CONFIGURED" = true ] && [ "$FRESH_SETUP" = 1 ] && [ "$LOGIN_OK" != 1 ]; then
  die "Could not authenticate to resume the interrupted first-time setup."
fi

# Seed host and the standard protocol set only on a genuinely fresh install or
# an explicitly resumed Docker first boot. Normal upgrades never overwrite an
# operator's later protocol choices.
if [ "$FRESH_SETUP" = 1 ]; then
  HY2=false; [ "${HAS_SINGBOX:-0}" = 1 ] && HY2=true
  PROTOCOLS_BODY="$(json_body vless boolean true vmess boolean true trojan boolean true hysteria2 boolean "$HY2")"
  SETTINGS_BODY="$(json_body host string "$HOST" insecure boolean "$INSECURE" protocols json "$PROTOCOLS_BODY")"
  if ! curl -fsS -b "$CJ" -X POST "$B/admin/network-settings.json" -H "$UA" -H 'Content-Type: application/json' \
    --data-binary @- <<< "$SETTINGS_BODY" >/dev/null 2>&1; then
    warn "Could not seed the initial protocol settings; finish setup from the panel."
  fi
fi

# A fresh standalone panel gets one unrestricted starter user. No inboundIds
# allowlist means every current and future all-users inbound is included in its
# personal subscription. Managed nodes receive users from their parent panel,
# and upgrades must never recreate a user an operator intentionally deleted.
if [ "$FRESH_SETUP" = 1 ] && [ "$NODE_MODE" != 1 ]; then
  USER_COUNT="$(curl -fsS -b "$CJ" "$B/admin/network-settings.json" -H "$UA" 2>/dev/null \
    | node -e "let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{try{console.log((JSON.parse(s).users||[]).length)}catch{console.log(0)}})" 2>/dev/null || echo 0)"
  if [ "${USER_COUNT:-0}" = 0 ]; then
    UUID="$(cat /proc/sys/kernel/random/uuid)"
    USER_BODY="$(json_body id string me uuid string "$UUID" email string me enabled boolean true)"
    ADD_USER_BODY="$(json_body action string add user json "$USER_BODY")"
    if ! curl -fsS -b "$CJ" -X POST "$B/admin/users.json" -H "$UA" -H 'Content-Type: application/json' \
      --data-binary @- <<< "$ADD_USER_BODY" >/dev/null 2>&1; then
      warn "Could not create the starter user; add one from the Users page."
    fi
  fi
fi

# If a domain was requested, provision a trusted Let's Encrypt cert and switch
# the node over to it. Needs port 80 reachable and the domain's DNS pointing here.
if [ -n "${NOVA_DOMAIN:-}" ]; then
  say "Getting a certificate for $NOVA_DOMAIN (Let's Encrypt)"
  DOMAIN_ARGS=(domain string "$NOVA_DOMAIN" method string letsencrypt)
  [ -n "${NOVA_DOMAIN_EMAIL:-}" ] && DOMAIN_ARGS+=(email string "$NOVA_DOMAIN_EMAIL")
  DBODY="$(json_body "${DOMAIN_ARGS[@]}")"
  DOMAIN_START="$(curl -sS -b "$CJ" -X POST "$B/admin/domain" -H "$UA" -H 'Content-Type: application/json' \
    --data-binary @- <<< "$DBODY" 2>/dev/null || true)"
  DOMAIN_FINISHED=0
  case "$DOMAIN_START" in
    *'"error"'*)
      DOMAIN_FINISHED=1
      DOMAIN_ERROR="$(printf '%s' "$DOMAIN_START" | json_error)"
      warn "Certificate setup could not start; leaving the node on its IP + self-signed certificate."
      [ -n "$DOMAIN_ERROR" ] && warn "$DOMAIN_ERROR";;
  esac
  if [ "$DOMAIN_FINISHED" != 1 ]; then
    for i in $(seq 1 36); do
      sleep 5
      DST="$(curl -fsS -b "$CJ" "$B/admin/domain" -H "$UA" 2>/dev/null || true)"
      case "$DST" in
        *'"state":"active"'*) HOST="$NOVA_DOMAIN"; INSECURE=false; DOMAIN_FINISHED=1; ok "certificate issued for $NOVA_DOMAIN"; break;;
        *'"state":"error"'*)
          DOMAIN_FINISHED=1
          DOMAIN_ERROR="$(printf '%s' "$DST" | json_error)"
          warn "could not get a certificate; leaving the node on its IP + self-signed cert."
          [ -n "$DOMAIN_ERROR" ] && warn "$DOMAIN_ERROR"
          break;;
      esac
    done
  fi
  [ "$DOMAIN_FINISHED" = 1 ] || warn "Certificate setup did not finish within 3 minutes. The node remains available on its IP with a self-signed certificate; retry from the panel."
fi

SUBTOKEN="$(curl -fsS -b "$CJ" "$B/admin/network-settings.json" -H "$UA" 2>/dev/null | grep -oE '"subToken":"[a-f0-9]+"' | cut -d'"' -f4 || true)"

# ---- managed-node enrollment -------------------------------------------------
# Create a local API token, register with the main panel, then lock this node
# (nodeMode = stub page + no sign-in). The parent drives it over that API token.
ENROLLED=0
LOCKED_NODE=""
if [ "$NODE_MODE" = 1 ]; then
  # Before the attempt, so that an interrupted one can be repeated too. A password
  # the operator chose is theirs to pass again.
  if [ "$FRESH_SETUP" = 1 ] && [ -z "${NOVA_ADMIN_PASS:-}" ]; then
    remember_unshown_pass "$ADMIN_PASS"
  fi
  say "Registering this node with ${NOVA_JOIN_URL}"
  NODE_PORT_SFX=""; [ "${FRONT_PORT:-443}" != 443 ] && NODE_PORT_SFX=":$FRONT_PORT"
  NODE_URL="https://$(url_host "$HOST")$NODE_PORT_SFX"
  NODE_CERT_DER=""
  if [ "$INSECURE" = true ]; then
    NODE_CERT_DER="$(openssl x509 -in "$CERT_DIR/origin.pem" -outform DER 2>/dev/null | base64 -w0 2>/dev/null || true)"
  fi
  # Mint an owner-scoped API token on this node for the parent to use.
  NODE_TOKEN_RESP="$(curl -fsS -b "$CJ" -X POST "$B/admin/api-tokens" -H "$UA" -H 'Content-Type: application/json' \
    -d '{"name":"fleet-parent","role":"owner"}' 2>/dev/null || true)"
  NODE_TOKEN="$(printf '%s' "$NODE_TOKEN_RESP" | grep -oE '"token":"[^"]+"' | cut -d'"' -f4 || true)"
  NODE_TOKEN_ID="$(printf '%s' "$NODE_TOKEN_RESP" | grep -oE '"id":"[^"]+"' | cut -d'"' -f4 || true)"
  if [ -z "$NODE_TOKEN" ]; then
    warn "Could not sign in to the panel on this server to create an API token; this node was NOT registered. It still runs as a standalone panel."
  elif [ "$INSECURE" = true ] && [ -z "$NODE_CERT_DER" ]; then
    warn "Could not read this node's TLS certificate; enrollment was stopped before sending its owner token."
  elif [ -n "${NOVA_JOIN_PIN:-}" ] && [[ ! "$NOVA_JOIN_PIN" =~ ^sha256//[A-Za-z0-9+/]{43}=$ ]]; then
    warn "The main panel supplied an invalid certificate pin; enrollment was stopped."
  else
    NNAME="$(hostname -s 2>/dev/null || echo node)"
    EBODY="$(json_body token string "$NOVA_JOIN_TOKEN" url string "$NODE_URL" apiToken string "$NODE_TOKEN" name string "$NNAME" insecure boolean "$INSECURE" certDer string "$NODE_CERT_DER")"
    # A domain parent is verified by the normal CA chain. A self-signed parent
    # supplies its SPKI pin in the generated one-liner. curl enforces that pin
    # even with -k, so a different certificate never receives the owner token.
    # There is intentionally no unpinned -k fallback.
    ENROLL_TLS=()
    if [ -n "${NOVA_JOIN_PIN:-}" ]; then
      ENROLL_TLS=(-k --pinnedpubkey "$NOVA_JOIN_PIN")
    fi
    # No -f here: a refusal comes with its reason, and the operator needs to read it.
    ERESP="$(curl -sS ${ENROLL_TLS[@]+"${ENROLL_TLS[@]}"} -X POST "${NOVA_JOIN_URL%/}/nodes/enroll" -H 'Content-Type: application/json' --data-binary @- <<< "$EBODY" 2>/dev/null || true)"
    case "$ERESP" in
      *'"ok":true'*) ENROLLED=1; ok "node registered with the main panel" ;;
      *)
        # Only the reason, without control characters: the answer can also be a whole page of a proxy.
        EWHY="$(printf '%s' "$ERESP" | tr -d '\000-\037\177' | sed -nE 's/.*"error":"(([^"\\]|\\.)*)".*/\1/p' | cut -c1-300 || true)"
        warn "The main panel did not accept the enrollment. Reason: ${EWHY:-no usable answer from the panel (token expired or address unreachable)}" ;;
    esac
  fi
  # Only lock the node (nodeMode = no sign-in) and drop the temp password AFTER a
  # CONFIRMED enrollment. A failed enroll must leave a recoverable box: keep the
  # password and nodeMode off so the operator can still sign in locally or add the
  # node by hand, instead of orphaning it (no parent control AND no local login).
  if [ "$ENROLLED" = 1 ]; then
    # Earlier attempts each left an owner token, some of them already sent to a
    # panel that refused. Only the one the main panel has just accepted stays.
    if [ -n "$NODE_TOKEN_ID" ]; then
      OLD_TOKENS="$(curl -fsS -b "$CJ" "$B/admin/api-tokens" -H "$UA" 2>/dev/null | KEEP="$NODE_TOKEN_ID" node -e '
        let s = ""; process.stdin.on("data", (d) => { s += d; }).on("end", () => {
          try { for (const t of JSON.parse(s).tokens) if (t.name === "fleet-parent" && t.id !== process.env.KEEP && /^[\w-]+$/.test(t.id)) console.log(t.id); } catch {}
        })' 2>/dev/null || true)"
      for id in $OLD_TOKENS; do
        curl -fsS -b "$CJ" -X POST "$B/admin/api-tokens" -H "$UA" -H 'Content-Type: application/json' \
          -d "{\"action\":\"revoke\",\"id\":\"$id\"}" >/dev/null 2>&1 \
          || warn "Could not withdraw an API token from an earlier attempt."
      done
    fi
    # The local password goes only when the stored settings say that this is a managed
    # node. Without either, nobody could sign in here and nothing would say why.
    for i in 1 2 3 4 5; do
      curl -fsS -b "$CJ" -X POST "$B/admin/network-settings.json" -H "$UA" -H 'Content-Type: application/json' \
        -d '{"nodeMode":true}' >/dev/null 2>&1 || true
      LOCKED_NODE="$(NOVA_DB="$DB_DIR/nova.db" node -e '
        import("/opt/nova-node-agent/src/kv/sqlite.mjs").then(async ({ openKv }) => {
          const kv = openKv(process.env.NOVA_DB);
          try {
            if (JSON.parse(await kv.get("network-settings.json") || "{}").nodeMode !== true) return;
            await kv.delete("admin_pass");
            process.stdout.write("yes");
          } finally { kv.close(); }
        }).catch(() => {});
      ' 2>/dev/null || true)"
      if [ "$LOCKED_NODE" = yes ]; then break; fi
      sleep 1
    done
    if [ "$LOCKED_NODE" = yes ]; then rm -f "$UNSHOWN_PASS_FILE"; fi
  fi
  rm -f "$CJ"
  sleep 2
  echo
  if [ "$ENROLLED" = 1 ] && [ "$LOCKED_NODE" != yes ]; then
    printf '%s\n' "${c_yel}${c_bld}This node is registered, but its own panel is still open for sign-in.${c_rst}"
    echo
    printf '  %-16s %s\n' "Node address:" "$NODE_URL"
    printf '  %-16s %s\n' "Registered to:" "$NOVA_JOIN_URL"
    printf '  %s\n' "The main panel can manage it, but managed mode could not be switched on here, so the"
    printf '  %s\n' "local password was kept. Take a new install command from the Nodes page of the main"
    printf '  %s\n' "panel and run it on this server. If you chose a password for this server, put"
    printf '  %s\n' "NOVA_ADMIN_PASS='YourPassword' in front of it."
    printf '  %s\n' "If nobody knows the password, set a new one first:  nova-passwd 'YourPassword'"
  elif [ "$ENROLLED" = 1 ]; then
    printf '%s\n' "${c_grn}${c_bld}Nova managed node is ready.${c_rst}"
    echo
    printf '  %-16s %s\n' "Node address:" "$NODE_URL"
    printf '  %-16s %s\n' "Registered to:" "$NOVA_JOIN_URL"
    printf '  %s\n' "Manage this node from that panel's Nodes page. It has no panel of its own."
  elif [ -z "$NODE_TOKEN" ]; then
    printf '%s\n' "${c_yel}${c_bld}This server was NOT registered as a node.${c_rst}"
    echo
    printf '  %s\n' "It has a panel of its own, and that panel stays as it is."
    printf '  %s\n' "To make it a node, put the password of that panel in front of the install command:"
    printf '  %s\n' "  NOVA_ADMIN_PASS='YourPassword' <the whole install command>"
    printf '  %s\n' "If nobody knows the password, set a new one first:  nova-passwd 'YourPassword'"
    printf '  %s\n' "As a node it has no panel of its own any more."
  else
    printf '%s\n' "${c_yel}${c_bld}Node installed, but NOT registered.${c_rst}"
    echo
    printf '  %s\n' "Kept as a normal panel so it is not stranded. To add it by hand in the main"
    printf '  %s\n' "panel (Nodes > add manually), use this address and API token:"
    printf '  %-16s %s\n' "Node address:" "$NODE_URL"
    printf '  %-16s %s\n' "API token:" "${NODE_TOKEN:-<none minted; re-run Add node for a fresh one-liner>}"
    printf '  %s\n' "If that panel already lists this address, do not add it a second time. Run this"
    printf '  %s\n' "install command again instead, so the node keeps its inbounds."
    printf '  %s\n' "For local sign-in on this box, set a password:  nova-passwd 'YourPassword'"
    printf '  %s\n' "After that, put NOVA_ADMIN_PASS='YourPassword' in front of the install command."
  fi
  echo
  exit 0
fi

# ---- panel access (stealth path + extra port) --------------------------------
# Applied LAST: after this save the /admin surface only answers under the path,
# so every root-scoped call above must already be done. Fresh installs default
# to a random secret path (NOVA_PANEL_PATH=none opts out); re-runs never touch
# an existing path. The agent opens the extra port in ufw by itself on save.
PANEL_PATH=""
if [ "$FRESH_SETUP" = 1 ] || [ "$ADMIN_PASS" != "(unchanged from a previous install)" ] || [ -n "${NOVA_ADMIN_PASS:-}" ]; then
  if [ "${NOVA_PANEL_PATH:-}" = "none" ]; then
    PANEL_PATH=""
  elif [ -n "${NOVA_PANEL_PATH:-}" ]; then
    PANEL_PATH="$NOVA_PANEL_PATH"
  elif [ "$FRESH_SETUP" = 1 ] && [ -z "$LOCAL_PANEL_PATH" ]; then
    # fresh install, nothing chosen: generate a random path with real entropy
    # (128-bit; the old 3-byte/24-bit path was guessable). It only needs to be
    # copy-pasted, never typed.
    PANEL_PATH="p-$(openssl rand -hex 16)"
  else
    PANEL_PATH="$LOCAL_PANEL_PATH"
  fi
  PANEL_ARGS=()
  [ -n "$PANEL_PATH" ] && PANEL_ARGS+=(panelPath string "$PANEL_PATH")
  if [ -n "${NOVA_PANEL_PORT:-}" ]; then
    PANEL_ARGS+=(panelPort number "$NOVA_PANEL_PORT")
  fi
  if [ "${#PANEL_ARGS[@]}" -gt 0 ]; then
    PBODY="$(json_body "${PANEL_ARGS[@]}")"
    say "Securing the panel (path/port)"
    if curl -fsS -b "$CJ" -X POST "$B/admin/network-settings.json" -H "$UA" -H 'Content-Type: application/json' \
      --data-binary @- <<< "$PBODY" >/dev/null 2>&1; then
      ok "panel access configured"
    else
      warn "Could not set the panel path/port; the panel stays at the root."
      PANEL_PATH=""; NOVA_PANEL_PORT=""
    fi
  fi
fi
rm -f "$CJ"

# SECURITY: we DELIBERATELY keep the admin password set (and print it below) rather
# than clearing it for a "set your password on first visit" screen. Clearing it
# left an unauthenticated window where anyone who reached the panel (only the
# stealth path stood in the way, and nothing at all with NOVA_PANEL_PATH=none)
# could POST /install/set and claim owner. With the password kept, /install/set is
# closed (409) from the start; the operator signs in with the printed password and
# can change it in Settings. Host, users and settings are untouched either way.
FIRST_RUN=0
sleep 2
ok "panel configured; xray $(systemctl is-active xray 2>/dev/null)"

# ---- summary -----------------------------------------------------------------
# The effective panel path/port straight from the node's DB: authoritative on
# both fresh installs and re-runs (where the local API is path-gated).
# path and port are joined with a literal '|' (never a space) so an empty path
# does not shift the port into the path field when we split them.
EFF="$(NOVA_DB="$DB_DIR/nova.db" node -e 'import("/opt/nova-node-agent/src/kv/sqlite.mjs").then(async m=>{const kv=m.openKv(process.env.NOVA_DB);try{const s=JSON.parse(await kv.get("network-settings.json")||"{}");const p=String(s.panelPath||"").replace(/^\/+|\/+$/g,"");const ok=/^[A-Za-z0-9_-]{3,64}$/.test(p)?p:"";const n=Math.floor(Number(s.panelPort||0));console.log(ok+"|"+((n>=1&&n<=65535)?n:0));}catch{console.log("|0")}kv.close&&kv.close();}).catch(()=>console.log("|0"))' 2>/dev/null || echo "|0")"
EFF_PATH="${EFF%%|*}"
EFF_PORT="${EFF##*|}"
# Carry the custom front port into every printed link so they point where the
# node actually serves (not the default 443 the box could not use).
PORT_SFX=""; [ "${FRONT_PORT:-443}" != 443 ] && PORT_SFX=":$FRONT_PORT"
# Report the node as it actually is, not as this run left its own variables.
# HOST and INSECURE are seeded with the first-run defaults (the public IP, a
# self-signed certificate) and are only corrected when a certificate is issued
# in THIS run. Re-running the installer on an already configured node with a
# domain therefore printed its IP and told the operator "No domain: this uses a
# self-signed certificate", followed by instructions to switch the app to
# no-domain mode and to accept a certificate warning that does not exist. The
# install was correct every time; only the summary was wrong. Same failure as
# the 1.69.1 readiness poll: believing this run's local state over the node's.
if [ "${DOMAIN_FINISHED:-0}" != 1 ] && [ -n "$LOCAL_HOST" ]; then
  HOST="$LOCAL_HOST"
  [ "$LOCAL_INSECURE" = 0 ] && INSECURE=false
fi
URL_HOST="$(url_host "$HOST")"
PANEL_URL="https://$URL_HOST$PORT_SFX/"
[ -n "$EFF_PATH" ] && PANEL_URL="https://$URL_HOST$PORT_SFX/$EFF_PATH/"
echo
printf '%s\n' "${c_grn}${c_bld}Nova node is ready.${c_rst}"
echo
if [ "$STAYED_MANAGED" = 1 ]; then
  printf '  %s\n' "${c_yel}${c_bld}This server is already a node of a main panel, and it stayed with that panel.${c_rst}"
  printf '  %s\n' "The join command was not used: nothing was registered with ${NOVA_JOIN_URL}."
  printf '  %s\n' "To move it, remove it on the Nodes page of its current panel first. If Nova is"
  printf '  %s\n' "still on this server after that, run nova-uninstall. Then run the join command again."
  echo
  exit 0
fi
printf '  %-16s %s\n' "Server address:" "$HOST"
if [ "${FIRST_RUN:-0}" = 1 ]; then
  printf '  %-16s %s\n' "Admin password:" "you set it on first visit (see below)"
else
  printf '  %-16s %s\n' "Admin password:" "$ADMIN_PASS"
fi
printf '  %-16s %s\n' "Web panel:" "$PANEL_URL"
[ -n "${EFF_PORT:-}" ] && [ "$EFF_PORT" != 0 ] && printf '  %-16s %s\n' "Panel port:" "https://$URL_HOST:$EFF_PORT/${EFF_PATH:+$EFF_PATH/}"
[ -n "${SUBTOKEN:-}" ] && printf '  %-16s %s\n' "Subscription:" "https://$URL_HOST$PORT_SFX/sub?token=$SUBTOKEN"
echo
if [ -n "$EFF_PATH" ]; then
  printf '  %s\n' "${c_yel}${c_bld}Save the panel URL: the secret path is what hides your panel.${c_rst}"
  printf '  %s\n' "  Anyone opening the bare address just sees \"404 Not Found\"."
  # nova-access, NOT nova-passwd. This used to say `nova-passwd 'NewPassword'`,
  # which resets the admin password as a side effect of asking where the panel
  # is: the URL is only printed AFTER the reset, and with no argument that
  # command exits with a usage error instead. Operators losing the URL and being
  # told to change their password to find it is how "the panel 404s" became a
  # recurring report.
  printf '  %s\n' "  Forgot it? Run ${c_bld}nova-access${c_rst} over SSH: it prints the URL and changes nothing."
  echo
fi
if [ "${FIRST_RUN:-0}" = 1 ]; then
  printf '  %s\n' "${c_cyn}${c_bld}Open the web panel above and create your admin password to begin.${c_rst}"
  echo
fi
if [ "$INSECURE" = true ]; then
  printf '  %s\n' "${c_yel}No domain: this uses a self-signed certificate.${c_rst}"
  printf '  %s\n' "  - In the Nova app: Connect your VPS, turn ON \"My server has no domain\"."
  printf '  %s\n' "  - In a browser: accept the certificate warning once."
else
  printf '  %s\n' "For a trusted certificate behind Cloudflare (Full strict), replace"
  printf '  %s\n' "$CERT_DIR/origin.pem + origin.key with your Cloudflare Origin Certificate."
fi
echo
printf '  %s\n' "Manage it: open the Nova app -> Connect your VPS -> enter the WEB PANEL"
printf '  %s\n' "URL above (including the secret path, if set) and the admin password,"
printf '  %s\n' "or just open the web panel URL in a browser."
echo
printf '  %s\n' "Uninstall anytime with:  ${c_bld}nova-uninstall${c_rst}"
echo
# Named here rather than run here. After this point the node already serves the
# starter user printed above, so a throwaway trial server would be a second
# answer to a question already answered. Where it earns its keep is on the NEXT
# server, before anything is installed on it: an operator who learns the tool
# exists at this moment is exactly the operator about to buy another VPS.
printf '  %s\n' "Buying another server? Test the IP from inside Iran BEFORE installing:"
printf '  %s\n' "  ${c_bld}bash <(curl -fsSL https://raw.githubusercontent.com/IRNova/Nova-Server/main/nova-trial.sh)${c_rst}"
printf '  %s\n' "  It puts up a throwaway server, prints configs to try, and deletes itself"
printf '  %s\n' "  after an hour. SSH and ping cannot tell you whether an IP is filtered."
echo
