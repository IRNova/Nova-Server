#!/usr/bin/env bash
# =============================================================================
#  Nova Node uninstaller - removes Nova-managed services, binaries and all data.
#
#  Run on the server:
#     nova-uninstall            (installed with Nova; asks to confirm)
#     nova-uninstall --yes      (no prompt)
#
#  Or as a one-liner:
#     bash <(curl -fsSL https://raw.githubusercontent.com/IRNova/Nova-Server/main/nova-uninstall.sh)
# =============================================================================
set -uo pipefail

c_grn=$'\033[0;32m'; c_red=$'\033[0;31m'; c_yel=$'\033[1;33m'; c_cyn=$'\033[0;36m'; c_bld=$'\033[1m'; c_rst=$'\033[0m'
say()  { printf '%s\n' "${c_cyn}==>${c_rst} $*"; }
ok()   { printf '%s\n' "${c_grn}OK${c_rst}  $*"; }
warn() { printf '%s\n' "${c_yel}!!${c_rst}  $*"; }
die()  { printf '%s\n' "${c_red}xx${c_rst}  $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "Please run as root (sudo)."

ASSUME_YES=0
for a in "$@"; do case "$a" in -y|--yes) ASSUME_YES=1;; esac; done

if [ "$ASSUME_YES" != 1 ]; then
  printf '%s\n' "${c_yel}This removes Nova-managed services and ALL Nova data (users, configs, certs).${c_rst}"
  printf '%s' "Type 'yes' to continue: "
  read -r ans || true
  [ "$ans" = "yes" ] || die "Cancelled."
fi

OWNED_DIR=/var/lib/nova/.owned
owned() { [ -f "$OWNED_DIR/$1" ]; }

# ---- stop + disable services ------------------------------------------------
say "Stopping services"
for unit_file in /etc/systemd/system/nova-geo-*.service /etc/systemd/system/nova-tunnel-*.service; do
  [ -e "$unit_file" ] || continue
  unit_name="$(basename "$unit_file")"
  systemctl disable --now "$unit_name" >/dev/null 2>&1 || true
  case "$unit_name" in
    nova-geo-psiphon-??.service)
      cc="${unit_name#nova-geo-psiphon-}"; cc="${cc%.service}"
      rm -rf "/etc/psiphon/geo/$cc"
      ;;
  esac
done
for svc in nova-agent masterdnsvpn cottendns nova-tunnel nova-mtproto nova-mieru nova-soar nova-tgweb-relay nova-tgweb-mtp nova-smartdns-vip nova-smartdns; do
  systemctl disable --now "$svc" >/dev/null 2>&1 || true
done
# mieru's daemon keeps its own store, so it is told to stop serving before the
# binary goes; otherwise a stale RUNNING state survives the removal.
if owned mita; then /usr/local/bin/mita stop >/dev/null 2>&1 || true; fi
if owned sing-box-service; then systemctl disable --now sing-box >/dev/null 2>&1 || true; fi
if owned psiphon; then systemctl disable --now psiphon >/dev/null 2>&1 || true; fi
if owned awg-config; then
  systemctl disable --now awg-quick@awg0 >/dev/null 2>&1 || true
  # The tunnel can also be up without its unit being active.
  if ip link show awg0 >/dev/null 2>&1; then
    awg-quick down awg0 >/dev/null 2>&1 || ip link del awg0 >/dev/null 2>&1 || true
  fi
fi
if owned tor; then
  systemctl disable --now tor >/dev/null 2>&1 || true
fi
ok "services stopped"

# ---- remove xray (official uninstaller if present, else manual) -------------
if owned xray; then
  say "Removing Nova-installed xray"
  # Same URL fix as the installer: the github.com/raw form began 404ing, and
  # `curl -L` without -f hands the error page to bash. Here the consequence was
  # milder (the uninstall falls through to its manual path) but the cause is
  # identical, so it must not be left as the one place still doing it.
  if command -v curl >/dev/null 2>&1 \
     && curl -fsSL --max-time 60 -o /tmp/nova-xray-rm.sh "https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh" 2>/dev/null \
     && head -c 2 /tmp/nova-xray-rm.sh | grep -q '#!' \
     && bash /tmp/nova-xray-rm.sh remove --purge >/dev/null 2>&1; then
    rm -f /tmp/nova-xray-rm.sh
    ok "xray removed"
  else
    systemctl disable --now xray >/dev/null 2>&1 || true
    rm -f /usr/local/bin/xray
    rm -rf /usr/local/etc/xray /usr/local/share/xray
    rm -f /etc/systemd/system/xray.service /etc/systemd/system/xray@.service
    rm -rf /etc/systemd/system/xray.service.d
    warn "xray removed manually"
  fi
else
  say "Preserving xray because Nova has no ownership record for it"
fi

# ---- remove Nova files, units and helper commands ---------------------------
say "Removing Nova files"
if command -v ufw >/dev/null 2>&1; then
  for marker in "$OWNED_DIR"/ufw-panel-*; do
    [ -f "$marker" ] || continue
    port="${marker##*-}"
    case "$port" in *[!0-9]*|"") continue;; esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || continue
    ufw --force delete allow "${port}/tcp" >/dev/null 2>&1 || true
  done
fi
rm -f /etc/systemd/system/nova-agent.service
if owned sing-box-service; then rm -f /etc/systemd/system/sing-box.service; fi
if owned sing-box-service; then
  rm -f /etc/systemd/system/sing-box.service.d/zz-nova-mptcp.conf
  # Only if empty: anything else in there belongs to the operator.
  rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null || true
fi
if owned psiphon; then rm -f /etc/systemd/system/psiphon.service; fi
rm -f /etc/systemd/system/masterdnsvpn.service
rm -f /etc/systemd/system/cottendns.service /etc/systemd/system/nova-tunnel.service
rm -f /etc/systemd/system/nova-geo-*.service /etc/systemd/system/nova-tunnel-*.service
rm -f /etc/systemd/system/nova-mtproto.service /etc/systemd/system/nova-mieru.service /etc/systemd/system/nova-soar.service /etc/systemd/system/nova-tgweb-relay.service /etc/systemd/system/nova-tgweb-mtp.service
# mieru's own configuration and state live outside /etc/nova, and only ours is
# removed: the ownership marker is what says Nova put mita there rather than the
# operator installing the distro package for something else.
if owned mita; then rm -rf /etc/mita /var/lib/mita /var/run/mita; fi
if owned soarNova; then rm -rf /etc/nova-soar /var/lib/nova-soar /run/nova-soar /usr/local/bin/soar-nova; fi
# /etc/nova-tgweb is Nova's own (it holds the web proxy secret and signing key), so it goes regardless.
rm -rf /etc/nova-tgweb
# Smart DNS (1.93.0): its unit, config, registration socket and the two
# firewall chains that redirect registered customers' DNS and HTTPS to it.
# Always Nova's own, so removed regardless. Each step tolerates absence.
rm -f /etc/systemd/system/nova-smartdns.service /etc/systemd/system/nova-smartdns-vip.service
rm -rf /etc/nova-smartdns /run/nova-sdns
if command -v iptables >/dev/null 2>&1; then
  while iptables -t nat -D PREROUTING -j NOVA_SDNS >/dev/null 2>&1; do :; done
  iptables -t nat -F NOVA_SDNS >/dev/null 2>&1 || true
  iptables -t nat -X NOVA_SDNS >/dev/null 2>&1 || true
  while iptables -D INPUT -j NOVA_SDNS_IN >/dev/null 2>&1; do :; done
  iptables -F NOVA_SDNS_IN >/dev/null 2>&1 || true
  iptables -X NOVA_SDNS_IN >/dev/null 2>&1 || true
fi
if command -v ip6tables >/dev/null 2>&1; then
  while ip6tables -D INPUT -j NOVA_SDNS_IN >/dev/null 2>&1; do :; done
  ip6tables -F NOVA_SDNS_IN >/dev/null 2>&1 || true
  ip6tables -X NOVA_SDNS_IN >/dev/null 2>&1 || true
fi
# The OUTPUT guard (1.95.0) that keeps the relay off this machine's own and
# private addresses, plus a rebuild hold rule a crash could leave behind.
for ipt in iptables ip6tables; do
  if command -v "$ipt" >/dev/null 2>&1; then
    while "$ipt" -D OUTPUT -m owner --uid-owner nova-smartdns -j NOVA_SDNS_OUT >/dev/null 2>&1; do :; done
    while "$ipt" -D OUTPUT -m owner --uid-owner nova-smartdns -m conntrack --ctstate NEW -j REJECT >/dev/null 2>&1; do :; done
    "$ipt" -F NOVA_SDNS_OUT >/dev/null 2>&1 || true
    "$ipt" -X NOVA_SDNS_OUT >/dev/null 2>&1 || true
  fi
done
# The guards of mieru and the two DNS tunnel servers: the jump, the chain, the
# nft table and the script. Always Nova's own names, so an owner's rules are
# never matched. They have to go before the accounts they are written for do.
for guard in mieru:mita:NOVA_MIERU_OUT masterdns:nova-masterdns:NOVA_MASTERDNS_OUT cottendns:nova-cottendns:NOVA_COTTENDNS_OUT; do
  IFS=: read -r g_name g_user g_chain <<GUARD
$guard
GUARD
  for ipt in iptables ip6tables; do
    if command -v "$ipt" >/dev/null 2>&1; then
      while "$ipt" -D OUTPUT -m owner --uid-owner "$g_user" -j "$g_chain" >/dev/null 2>&1; do :; done
      "$ipt" -F "$g_chain" >/dev/null 2>&1 || true
      "$ipt" -X "$g_chain" >/dev/null 2>&1 || true
    fi
  done
  if command -v nft >/dev/null 2>&1; then
    nft delete table ip "nova_$g_name" >/dev/null 2>&1 || true
    nft delete table ip6 "nova_$g_name" >/dev/null 2>&1 || true
  fi
  rm -rf "/run/nova-$g_name-guard" "/run/nova-$g_name-guard.lock" "/usr/local/lib/nova/$g_name-guard.sh"
done
# The AmneziaWG guard: two chains for what comes in from awg0. They stay for as
# long as that tunnel does, because its customers can still connect.
if ip link show awg0 >/dev/null 2>&1; then
  warn "the awg0 tunnel is still up, so its firewall rules were kept. To remove them later: sh /usr/local/lib/nova/awg-guard.sh remove"
else
  if command -v iptables >/dev/null 2>&1; then
    while iptables -D INPUT -i awg0 -j NOVA_AWG_IN >/dev/null 2>&1; do :; done
    while iptables -D FORWARD -i awg0 -j NOVA_AWG_FWD >/dev/null 2>&1; do :; done
    for chain in NOVA_AWG_IN NOVA_AWG_FWD; do
      iptables -F "$chain" >/dev/null 2>&1 || true
      iptables -X "$chain" >/dev/null 2>&1 || true
    done
  fi
  rm -rf /run/nova-awg-guard /run/nova-awg-guard.lock /usr/local/lib/nova/awg-guard.sh
fi
if owned tproxyServer; then rm -f /usr/local/bin/tproxy-server /usr/local/lib/nova/tproxy-server.version; fi
if owned mtprotoproxy; then rm -f /usr/local/lib/nova/mtprotoproxy.py; fi
rm -rf /opt/nova-node-agent /opt/masterdnsvpn /opt/cottendns
# MasterDNS upgrade leftovers: a backup kept only if a rollback itself failed,
# and a staging dir an interrupted download could leave behind.
rm -rf /opt/masterdnsvpn.nova-backup /opt/masterdnsvpn.nova-backup.unit /opt/masterdnsvpn.nova-backup.nounit /opt/masterdnsvpn.stage.*
if owned sing-box-config; then rm -f /etc/sing-box/config.json; fi
# Only Nova writes the applied marker, so it goes whether or not the config was ours.
rm -f /etc/sing-box/config.json.applied
# Copies a config change that was cut short leaves behind. They hold credentials.
for f in /etc/sing-box/config.json /usr/local/etc/xray/config.json; do rm -f "$f.nova-old" "$f.nova-old.part" "$f.nova-old.for" "$f.nova-lock" "$f.nova-next" "$f.nova-xray" "$f.nova-xray.new"; done
rmdir /etc/sing-box 2>/dev/null || true
# The Xray that an update replaced.
rm -f /usr/local/bin/xray.nova-old /usr/local/bin/xray.nova-prev
if owned psiphon; then
  rm -f /etc/psiphon/psiphon-tunnel-core-x86_64
  rm -f /etc/psiphon/psiphon-tunnel-core-arm64 /etc/psiphon/psiphon.config
  rmdir /etc/psiphon/geo /etc/psiphon 2>/dev/null || true
fi
if owned awg-config; then
  rm -f /etc/amnezia/amneziawg/awg0.conf
  rmdir /etc/amnezia/amneziawg /etc/amnezia 2>/dev/null || true
fi
# `mtg-multi` replaced `mtg` in 1.45.0, and `mtg` stays in this list so a node
# enrolled before then still has its old binary removed. The loop assumes the
# ownership marker is named after the binary, which stopped being true when the
# pin key became `mtgMulti`, so that one is handled explicitly below.
for artifact in sing-box-nova grpcurl backhaul backpack rathole wstunnel mtg mtg-multi mita; do
  if owned "$artifact"; then rm -f "/usr/local/bin/$artifact"; fi
done
# What an engine update that was killed half way leaves behind.
if owned sing-box-nova; then rm -f "/usr/local/bin/sing-box-nova.nova-prev" "/usr/local/bin/sing-box-nova.nova-prev.pid" "/usr/local/bin/sing-box-nova.nova-keep" "/usr/local/bin/sing-box-nova.nova-keep.new"; fi
# The two service accounts, but only the ones Nova created. `userdel` refuses
# while a process is still running, which is why the units are stopped above.
# Either marker: `mtg` on a node enrolled before 1.45.0, `mtgMulti` after it.
if owned mtg || owned mtgMulti; then
  rm -f /usr/local/bin/mtg-multi /usr/local/bin/mtg
  rm -f /var/lib/nova/.owned/mtgMulti
  # The quota-state directory systemd creates for the service.
  rm -rf /var/lib/nova-mtproto
  userdel nova-mtg >/dev/null 2>&1 || true
fi
if owned mita; then userdel mita >/dev/null 2>&1 || true; fi
if owned tproxyServer; then userdel nova-tgweb >/dev/null 2>&1 || true; fi
userdel nova-smartdns >/dev/null 2>&1 || true
userdel nova-masterdns >/dev/null 2>&1 || true
userdel nova-cottendns >/dev/null 2>&1 || true
rm -f /usr/local/bin/nova-passwd /usr/local/bin/nova-access /usr/local/bin/nova-unlock
rm -f /usr/local/bin/nova-tgbot /usr/local/bin/nova-uninstall
rm -f /etc/sysctl.d/99-nova-net.conf
# The swap file, but only one this installer created on a low-memory box. An
# operator's own swap is left exactly alone, which is what the ownership marker
# is for.
if owned swapfile; then
  swapoff /swapfile >/dev/null 2>&1 || true
  rm -f /swapfile
  sed -i '\#^/swapfile #d' /etc/fstab 2>/dev/null || true
fi
if owned awg-config; then rm -f /etc/sysctl.d/99-nova-awg.conf; fi
rm -rf /var/lib/nova /etc/nova /var/log/nova
# The Telegram proxy's config lives outside /etc/nova on purpose (that directory
# is too tightly held for an unprivileged service to traverse), so it has to be
# named here or the secret would survive an uninstall.
rm -rf /etc/nova-mtproto
sysctl --system >/dev/null 2>&1 || true
systemctl daemon-reload 2>/dev/null || true
systemctl reset-failed 2>/dev/null || true
ok "Nova files removed"

echo
printf '%s\n' "${c_grn}${c_bld}Nova has been uninstalled.${c_rst}"
printf '  %s\n' "Nova-owned services, binaries, firewall rules, panel, and data are gone."
printf '  %s\n' "Pre-existing Tor, xray, Psiphon, and command-line tools were preserved."
echo
