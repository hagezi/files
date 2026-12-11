#!/usr/bin/env bash
#
# pihole-dnsproxy - install AdGuard dnsproxy as a local encrypted upstream
#                   for Pi-hole and keep it up to date
#
# Downloads the official dnsproxy release binary from GitHub, checks it
# against the SHA-256 digest GitHub publishes for the release asset and runs
# it as a hardened systemd service, by default on 127.0.0.1#5053. Updates
# replace the binary atomically, restart the service, test a DNS query and
# roll back to the previous binary if anything goes wrong. Optional: a
# systemd timer for automatic weekly updates.
#
# Author:       HaGeZi
# License:      GNU General Public License v3.0 or later (GPL-3.0-or-later)
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program. If not, see <https://www.gnu.org/licenses/>.
#
# Requirements: Linux with systemd, bash 4+, curl, tar, sha256sum, flock,
#               root. Optional: dig (dnsutils) for the DNS test.
#
# Installation:
#   sudo install -m 755 pihole-dnsproxy.sh /usr/local/bin/pihole-dnsproxy
#
# Usage:
#   sudo pihole-dnsproxy install [options]  (run with -h for all commands)

VERSION="1.0.0"
set -o pipefail
umask 022   # config and unit files must be readable for the service user

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
REPO="AdguardTeam/dnsproxy"
BIN="/usr/local/bin/dnsproxy"
CONF_DIR="/etc/dnsproxy"
CONF="$CONF_DIR/config.yaml"
UNIT="dnsproxy.service"
UNIT_FILE="/etc/systemd/system/$UNIT"
TIMER="dnsproxy-update.timer"
TIMER_FILE="/etc/systemd/system/$TIMER"
TIMER_SVC_FILE="/etc/systemd/system/dnsproxy-update.service"
LOCK="/run/lock/pihole-dnsproxy.lock"
SELF=$(readlink -f "$0")

LISTEN="127.0.0.1"
PORT=5053
PIN=""
ARCH=""
QUIET=0
FORCE=0
NOVERIFY=0
SET_PIHOLE=0
AUTO=0
PURGE=0
TEST_DOMAIN="example.com"
CMD=""

usage() {
  local me
  me=$(basename "$0")
  cat <<EOF
$me $VERSION - install AdGuard dnsproxy for Pi-hole and keep it up to date

Usage: $me COMMAND [options]

Commands:
  install           Download the latest dnsproxy, write a config (if there is
                    none yet) and a systemd service, start it and test it
  update            Update to the latest release if there is a newer one.
                    Restarts the service, tests it, rolls back on failure.
  check             Only check: exit 0 if up to date, 2 if an update is
                    available (handy for cron or monitoring)
  status            Installed and latest version, service, timer, DNS test
  auto-update on|off
                    Turn the weekly automatic update (systemd timer) on or off.
                    Runs on Monday between 05:00 and 05:30.
  pihole            Make dnsproxy the only Pi-hole upstream, if it is running
                    and answers. Prints the old upstreams first, so you can
                    go back.
  uninstall         Stop and remove dnsproxy, the service and the timer.
                    The config is kept, use --purge to remove it too.

Options:
  -l, --listen ADDR       Listen address for a new config. Default: $LISTEN
  -p, --port PORT         Listen port for a new config. Default: $PORT
  -r, --release TAG       Install or update to this release instead of the
                          latest, e.g. v0.86.0 (also for downgrades)
  -a, --arch ARCH         Release architecture: amd64, 386, arm64, arm7,
                          arm6, arm5. Default: detected from uname -m
      --auto              With install: also turn on the automatic update
      --pihole            With install: also run the pihole command
  -f, --force             install: reinstall the binary and rewrite the
                          service file. update: reinstall the same version.
                          uninstall: even if Pi-hole still uses dnsproxy.
      --no-verify         Do not abort if GitHub publishes no checksum
      --purge             With uninstall: also remove $CONF_DIR
  -t, --test-domain DOM   Domain for the DNS test. Default: $TEST_DOMAIN
  -q, --quiet             Only print changes, warnings and errors
  -h, --help              Show this help and exit
  -V, --version           Show the version and exit

Files:
  $BIN
                          The dnsproxy binary
  $BIN.old
                          The previous binary, kept for the rollback
  $CONF
                          The config. Updates never touch it.
  $UNIT_FILE
                          The service
  $TIMER_FILE
                          The timer, only with auto-update on

Examples:
  # Install, start, turn on weekly updates and make it the Pi-hole upstream
  sudo $me install --auto --pihole
  # Update by hand
  sudo $me update
  # Is there a new version? (exit 2 = yes)
  sudo $me check
  # Go back to an older release
  sudo $me update -r v0.85.0
  # See what's going on
  sudo $me status
  journalctl -u dnsproxy -u dnsproxy-update --since today

Notes:
  - The Debian/Ubuntu package "dnsproxy" is a different program. Don't
    install it with apt, this script uses the AdGuard release from GitHub.
  - The GitHub API allows 60 requests per hour without a token. If you hit
    the limit, pass a token: sudo GITHUB_TOKEN=... $me update
  - The default config uses Cloudflare and Google via DNS-over-HTTPS over
    HTTP/3 (h3://, UDP 443) in parallel mode, Quad9 unfiltered as fallback
    and a 16 MB cache. The rate limit is off, because all queries come
    from Pi-hole on one address.

Exit status:
  0  success, or already up to date
  1  error (nothing changed, or the previous version was restored)
  2  check: an update is available

Author: HaGeZi. License: GPL-3.0-or-later.
EOF
}

die()  { echo "$(basename "$0"): $*" >&2; exit 1; }
warn() { echo "$(basename "$0"): warning: $*" >&2; }
msg()  { [ "$QUIET" -eq 1 ] || echo "$*"; }
note() { echo "$*"; }   # always printed: changes

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------
AUTO_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    install|update|check|status|pihole|uninstall)
                      [ -z "$CMD" ] || die "only one command allowed (help: -h)"
                      CMD="$1"; shift ;;
    auto-update)      [ -z "$CMD" ] || die "only one command allowed (help: -h)"
                      CMD="$1"; shift
                      case "${1:-}" in on|off) AUTO_ARG="$1"; shift ;; esac ;;
    -l|--listen)      LISTEN="${2:?Address missing}"; shift 2 ;;
    -p|--port)        PORT="${2:?Port missing}"; shift 2 ;;
    -r|--release)     PIN="${2:?Release missing}"; shift 2 ;;
    -a|--arch)        ARCH="${2:?Architecture missing}"; shift 2 ;;
    --auto)           AUTO=1; shift ;;
    --pihole)         SET_PIHOLE=1; shift ;;
    -f|--force)       FORCE=1; shift ;;
    --no-verify)      NOVERIFY=1; shift ;;
    --purge)          PURGE=1; shift ;;
    -t|--test-domain) TEST_DOMAIN="${2:?Domain missing}"; shift 2 ;;
    -q|--quiet)       QUIET=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    -V|--version)     echo "$(basename "$0") $VERSION"
                      echo "Copyright (C) HaGeZi. License GPLv3+: GNU GPL version 3 or later"
                      echo "<https://www.gnu.org/licenses/gpl-3.0.html>"
                      exit 0 ;;
    *)                die "unknown option or command: $1 (help: -h)" ;;
  esac
done
[ -n "$CMD" ] || { usage; exit 1; }

# ---------------------------------------------------------------------------
# Validate input
# ---------------------------------------------------------------------------
[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] \
  || die "invalid port: $PORT"
[[ "$LISTEN" =~ ^[0-9A-Fa-f.:]+$ ]] || die "invalid listen address: $LISTEN"
if [ -n "$PIN" ]; then
  [[ "$PIN" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid release: $PIN (e.g. v0.86.0)"
  PIN="v${PIN#v}"
fi

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)   echo amd64 ;;
    i386|i686)      echo 386 ;;
    aarch64|arm64)  echo arm64 ;;
    armv7*)         echo arm7 ;;
    armv6*)         echo arm6 ;;
    armv5*)         echo arm5 ;;
    *)              return 1 ;;
  esac
}
if [ -z "$ARCH" ]; then
  ARCH=$(detect_arch) || die "unknown architecture $(uname -m), set it with -a"
fi
case "$ARCH" in
  amd64|386|arm64|arm7|arm6|arm5) ;;
  *) die "invalid architecture: $ARCH (amd64, 386, arm64, arm7, arm6, arm5)" ;;
esac

need_root() { [ "$(id -u)" -eq 0 ] || die "must run as root (try sudo)"; }
need_cmds() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null || die "$c not found, please install it"; done
}

# Temporary download directory, removed on exit
TMP_DIR=""
# shellcheck disable=SC2329  # called by the trap
cleanup() { [ -z "$TMP_DIR" ] || rm -rf "$TMP_DIR"; }
trap cleanup EXIT
make_tmp() { TMP_DIR=$(mktemp -d) || die "cannot create a temporary directory"; }

# Only one run at a time (e.g. the timer and a manual update)
take_lock() {
  exec 9>"$LOCK" || die "cannot open lock file $LOCK"
  flock -n 9 || die "another run is in progress"
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# Version of a dnsproxy binary, normalized to vX.Y.Z (empty if it does not run)
bin_version() {
  [ -x "$1" ] || return 1
  "$1" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 | sed 's/^/v/'
}

# True if version $1 is newer than $2
ver_newer() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]
}

# Listen address and port from the config (first entry of each list).
# Falls back to the defaults if the config uses another layout.
conf_listen() {
  local a p
  if [ -r "$CONF" ]; then
    a=$(awk '/^listen-addrs:/{f=1;next} f&&/^[[:space:]]*-/{gsub(/[[:space:]"'"'"'-]/,"");print;exit} f&&/^[^[:space:]#]/{exit}' "$CONF")
    p=$(awk '/^listen-ports:/{f=1;next} f&&/^[[:space:]]*-/{gsub(/[^0-9]/,"");print;exit} f&&/^[^[:space:]#]/{exit}' "$CONF")
  fi
  a="${a:-$LISTEN}"; p="${p:-$PORT}"
  # Test a wildcard listener via loopback
  case "$a" in
    0.0.0.0) a=127.0.0.1 ;;
    ::|"[::]") a=::1 ;;
  esac
  echo "$a $p"
}

# Resolve TEST_DOMAIN via dnsproxy. Tries a few times, the service needs a
# moment after a (re)start. Returns 0 if dig is not installed.
dns_test() {
  local a p answer
  read -r a p < <(conf_listen)
  if ! command -v dig >/dev/null; then
    warn "dig not found, skipping the DNS test (apt install dnsutils)"
    return 0
  fi
  for _ in 1 2 3 4 5 6; do
    answer=$(dig +time=2 +tries=1 +short @"$a" -p "$p" "$TEST_DOMAIN" A 2>/dev/null)
    if grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' <<<"$answer"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# Query the GitHub API for the release (latest or PIN).
# Sets REL_TAG, REL_ASSET, REL_URL and REL_SHA (empty if GitHub has no digest).
fetch_release() {
  local api json flat auth=()
  if [ -n "$PIN" ]; then
    api="https://api.github.com/repos/$REPO/releases/tags/$PIN"
  else
    api="https://api.github.com/repos/$REPO/releases/latest"
  fi
  [ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  json=$(curl -fsSL --retry 3 --connect-timeout 10 \
              -H "Accept: application/vnd.github+json" "${auth[@]}" "$api") \
    || die "GitHub API request failed: $api (no network, unknown release or rate limit, see -h)"

  # One "key":value per line, without depending on how GitHub formats the JSON
  flat=$(printf '%s' "$json" | tr ',{}[]' '\n' | sed 's/^[[:space:]]*//; s/":[[:space:]]*/":/')
  REL_TAG=$(printf '%s\n' "$flat" | sed -n 's/^"tag_name":"\([^"]*\)".*/\1/p' | head -n1)
  [ -n "$REL_TAG" ] || die "no release tag in the GitHub API answer"
  REL_ASSET="dnsproxy-linux-$ARCH-$REL_TAG.tar.gz"
  REL_URL="https://github.com/$REPO/releases/download/$REL_TAG/$REL_ASSET"

  grep -qF "\"name\":\"$REL_ASSET\"" <<<"$flat" \
    || die "release $REL_TAG has no asset $REL_ASSET"
  # The digest follows the name inside the same asset object
  REL_SHA=$(printf '%s\n' "$flat" | awk -v n="\"name\":\"$REL_ASSET\"" '
    index($0, n) == 1 { f = 1; next }
    f && /^"name":/   { exit }
    f && /^"digest":/ {
      if (match($0, /sha256:[0-9a-f]+/)) {
        h = substr($0, RSTART + 7, RLENGTH - 7)
        if (length(h) == 64) print h
      }
      exit
    }')
}

# Download, verify and unpack the release found by fetch_release.
# Sets NEW_BIN and NEW_VER.
download_release() {
  local dir member
  if [ -z "$REL_SHA" ]; then
    [ "$NOVERIFY" -eq 1 ] \
      || die "GitHub publishes no SHA-256 for $REL_ASSET, use --no-verify to install it anyway"
    warn "no SHA-256 published for $REL_ASSET, installing without verification"
  fi
  make_tmp
  dir="$TMP_DIR"
  msg "Downloading $REL_ASSET ..."
  curl -fsSL --retry 3 --connect-timeout 10 -o "$dir/$REL_ASSET" "$REL_URL" \
    || die "download failed: $REL_URL"
  if [ -n "$REL_SHA" ]; then
    echo "$REL_SHA  $dir/$REL_ASSET" | sha256sum -c --status - \
      || die "SHA-256 mismatch for $REL_ASSET, aborting"
    msg "SHA-256 ok"
  fi
  member=$(tar -tzf "$dir/$REL_ASSET" | grep -E '(^|/)dnsproxy$' | head -n1)
  [ -n "$member" ] || die "no dnsproxy binary in $REL_ASSET"
  mkdir -p "$dir/x"
  tar -xzf "$dir/$REL_ASSET" -C "$dir/x" "$member" || die "cannot unpack $REL_ASSET"
  NEW_BIN="$dir/x/$member"
  chmod 755 "$NEW_BIN"
  NEW_VER=$(bin_version "$NEW_BIN")
  [ -n "$NEW_VER" ] || die "the new binary does not run here (wrong architecture? see -a)"
}

# Put NEW_BIN in place atomically, keep the current binary as $BIN.old
place_binary() {
  [ -x "$BIN" ] && cp -p "$BIN" "$BIN.old"
  install -m 755 "$NEW_BIN" "$BIN.new" || die "cannot write $BIN.new"
  mv -f "$BIN.new" "$BIN" || die "cannot replace $BIN"
}

# Put the previous binary back and restart the service
rollback() {
  [ -x "$BIN.old" ] || return 0
  warn "restoring the previous binary ($(bin_version "$BIN.old"))"
  mv -f "$BIN.old" "$BIN"
  if ! systemctl restart "$UNIT" 2>/dev/null || ! svc_active; then
    warn "the service is still down, see: journalctl -u dnsproxy -n 50"
  fi
}

# Restart the service and test it. Sets FAIL_REASON if it returns 1.
restart_and_test() {
  if ! systemctl restart "$UNIT" || ! { sleep 1; svc_active; }; then
    FAIL_REASON="did not start"
    return 1
  fi
  if ! dns_test; then
    FAIL_REASON="does not answer DNS queries"
    return 1
  fi
}

svc_active()  { systemctl is-active --quiet "$UNIT"; }
svc_enabled() { systemctl is-enabled --quiet "$UNIT" 2>/dev/null; }

port_in_use() {
  command -v ss >/dev/null || return 1
  [ -n "$(ss -Hlnu "sport = :$1" 2>/dev/null)" ] || [ -n "$(ss -Hlnt "sport = :$1" 2>/dev/null)" ]
}

# ---------------------------------------------------------------------------
# Files written by the script
# ---------------------------------------------------------------------------
write_config() {
  install -d -m 755 "$CONF_DIR"
  cat > "$CONF" <<EOF
# dnsproxy configuration, written by pihole-dnsproxy $VERSION.
# Updates never touch this file. After changes:
#   sudo systemctl restart dnsproxy
# All options: dnsproxy --help or https://github.com/AdguardTeam/dnsproxy

# Where dnsproxy listens. In Pi-hole the upstream is $LISTEN#$PORT
listen-addrs:
  - "$LISTEN"
listen-ports:
  - $PORT

# Encrypted upstreams: DNS-over-HTTPS over HTTP/3 (QUIC, UDP 443).
# h3:// means HTTP/3 only. If UDP 443 is blocked, use https:// instead.
# Other formats:
#   https://dns.google/dns-query   DoH over HTTP/2
#   tls://one.one.one.one          DNS-over-TLS
#   quic://dns.adguard-dns.com     DNS-over-QUIC
#   sdns://...                     DNS stamp (DNSCrypt, DoH, ...)
upstream:
  - "h3://cloudflare-dns.com/dns-query"
  - "h3://dns.google/dns-query"

# parallel:     ask all upstreams at once, use the first answer
# load_balance: spread the queries, faster upstreams get more of them
# fastest_addr: ask all, answer with the fastest IP address (slower)
upstream-mode: "parallel"

# Plain DNS, only used to look up the upstream host names above
bootstrap:
  - "8.8.8.8:53"
  - "1.1.1.1:53"

# Used only if all upstreams fail. Quad9 unfiltered, over normal DoH
# (HTTP/2), so it also works if HTTP/3 is blocked somewhere.
fallback:
  - "https://dns10.quad9.net/dns-query"

timeout: "10s"

# 16 MB cache. 0 for the TTLs means: keep the TTL the upstream sends.
cache: true
cache-size: 16777216
cache-min-ttl: 0
cache-max-ttl: 0
cache-optimistic: false

# All queries come from Pi-hole, a rate limit would only slow Pi-hole down
ratelimit: 0
ratelimit-subnet-len-ipv4: 24
ratelimit-subnet-len-ipv6: 56
EOF
  chmod 644 "$CONF"
}

write_unit() {
  cat > "$UNIT_FILE" <<EOF
# Written by pihole-dnsproxy $VERSION
[Unit]
Description=AdGuard dnsproxy (encrypted DNS forwarder)
Documentation=https://github.com/AdguardTeam/dnsproxy
Wants=network-online.target
After=network-online.target
Before=pihole-FTL.service

[Service]
ExecStart=$BIN --config-path=$CONF
Restart=on-failure
RestartSec=5
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
LockPersonality=yes
SystemCallArchitectures=native
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
}

write_timer() {
  case "$SELF" in
    /usr/local/bin/*|/usr/bin/*|/usr/local/sbin/*|/usr/sbin/*) ;;
    *) warn "the timer will run $SELF, better install the script to /usr/local/bin first (see -h)" ;;
  esac
  cat > "$TIMER_SVC_FILE" <<EOF
# Written by pihole-dnsproxy $VERSION
[Unit]
Description=Update AdGuard dnsproxy
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF update --quiet
EOF
  cat > "$TIMER_FILE" <<EOF
# Written by pihole-dnsproxy $VERSION
[Unit]
Description=Weekly update check for AdGuard dnsproxy

[Timer]
OnCalendar=Mon *-*-* 05:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
}

# ---------------------------------------------------------------------------
# Pi-hole
# ---------------------------------------------------------------------------
# Make dnsproxy the only Pi-hole upstream. Returns 1 if that did not work.
set_pihole_upstream() {
  local a p old
  if ! command -v pihole-FTL >/dev/null; then
    warn "pihole-FTL not found, Pi-hole upstream not changed"
    return 1
  fi
  read -r a p < <(conf_listen)
  old=$(pihole-FTL --config dns.upstreams 2>/dev/null)
  note "Pi-hole upstreams before: ${old:-unknown}"
  if pihole-FTL --config dns.upstreams "[\"$a#$p\"]" >/dev/null; then
    note "Pi-hole upstream is now $a#$p"
  else
    warn "could not set the Pi-hole upstream, set $a#$p in the web interface"
    return 1
  fi
}

pihole_uses_us() {
  local a p upstreams
  command -v pihole-FTL >/dev/null || return 1
  read -r a p < <(conf_listen)
  upstreams=$(pihole-FTL --config dns.upstreams 2>/dev/null)
  grep -qF "$a#$p" <<<"$upstreams"
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_install() {
  local cur a p
  need_root
  need_cmds curl tar sha256sum flock systemctl install
  take_lock

  cur=$(bin_version "$BIN")
  if [ -n "$cur" ] && [ -f "$UNIT_FILE" ] && [ "$FORCE" -eq 0 ]; then
    die "dnsproxy $cur is already installed, use update (or install -f)"
  fi
  if [ ! -f "$CONF" ] && ! svc_active && port_in_use "$PORT"; then
    die "port $PORT is already in use, pick another one with -p"
  fi

  fetch_release
  download_release
  place_binary
  note "Installed dnsproxy $NEW_VER to $BIN"

  if [ -f "$CONF" ]; then
    msg "Keeping the existing config $CONF"
  else
    write_config
    note "Wrote config $CONF (listen $LISTEN#$PORT)"
  fi

  write_unit
  systemctl daemon-reload
  systemctl enable "$UNIT" >/dev/null 2>&1
  if ! restart_and_test; then
    [ -n "$cur" ] && rollback
    die "dnsproxy $NEW_VER $FAIL_REASON, see: journalctl -u dnsproxy -n 50"
  fi
  note "dnsproxy is running, $TEST_DOMAIN resolves"

  if [ "$AUTO" -eq 1 ]; then
    write_timer
    systemctl daemon-reload
    systemctl enable --now "$TIMER" >/dev/null 2>&1 && note "Automatic weekly update is on"
  fi
  if [ "$SET_PIHOLE" -eq 1 ]; then
    set_pihole_upstream
  else
    read -r a p < <(conf_listen)
    msg ""
    msg "Next step: in Pi-hole, Settings > DNS, use $a#$p as the only custom"
    msg "upstream and untick all others. Or run: sudo $(basename "$0") pihole"
  fi
}

cmd_update() {
  local cur
  need_root
  need_cmds curl tar sha256sum flock systemctl install
  take_lock

  cur=$(bin_version "$BIN")
  [ -n "$cur" ] || die "dnsproxy is not installed at $BIN, run install first"
  fetch_release

  if [ "$cur" = "$REL_TAG" ] && [ "$FORCE" -eq 0 ]; then
    msg "dnsproxy $cur is up to date"
    return 0
  fi
  if [ -z "$PIN" ] && ver_newer "$cur" "$REL_TAG" && [ "$FORCE" -eq 0 ]; then
    msg "dnsproxy $cur is newer than the latest release $REL_TAG, nothing to do"
    return 0
  fi

  download_release
  place_binary

  if svc_enabled || svc_active; then
    if ! restart_and_test; then
      rollback
      die "dnsproxy $NEW_VER $FAIL_REASON, kept $cur (journalctl -u dnsproxy -n 50)"
    fi
  else
    warn "service $UNIT is not enabled, only the binary was updated"
  fi
  note "Updated dnsproxy $cur -> $NEW_VER"
}

cmd_check() {
  local cur
  need_cmds curl
  cur=$(bin_version "$BIN")
  fetch_release
  if [ -z "$cur" ]; then
    note "dnsproxy is not installed, latest release: $REL_TAG"
    return 2
  fi
  if [ "$cur" != "$REL_TAG" ] && ! ver_newer "$cur" "$REL_TAG"; then
    note "Update available: $cur -> $REL_TAG"
    return 2
  fi
  msg "dnsproxy $cur is up to date"
  return 0
}

cmd_status() {
  local cur old latest a p t
  cur=$(bin_version "$BIN")
  old=$(bin_version "$BIN.old")
  read -r a p < <(conf_listen)
  # In a subshell, so a failed GitHub request does not end the status
  latest=$( (fetch_release >/dev/null 2>&1 && echo "$REL_TAG") )
  echo "Installed:   ${cur:-not installed}"
  echo "Latest:      ${latest:-unknown (GitHub not reachable)}"
  [ -n "$old" ] && echo "Previous:    $old (in $BIN.old)"
  echo "Service:     $(systemctl is-active "$UNIT" 2>/dev/null) / $(systemctl is-enabled "$UNIT" 2>/dev/null)"
  if systemctl is-enabled --quiet "$TIMER" 2>/dev/null; then
    t=$(systemctl show "$TIMER" -p NextElapseUSecRealtime --value 2>/dev/null)
    echo "Auto update: on${t:+, next run $t}"
  else
    echo "Auto update: off"
  fi
  echo "Config:      $CONF$([ -f "$CONF" ] || echo ' (missing)')"
  echo "Listen:      $a#$p"
  if pihole_uses_us; then
    echo "Pi-hole:     uses dnsproxy as upstream"
  elif command -v pihole-FTL >/dev/null; then
    echo "Pi-hole:     does NOT use $a#$p as upstream"
  fi
  if [ -n "$cur" ] && svc_active; then
    if dns_test; then
      echo "DNS test:    ok ($TEST_DOMAIN)"
    else
      echo "DNS test:    FAILED ($TEST_DOMAIN)"
      return 1
    fi
  fi
}

cmd_pihole() {
  need_root
  # Never point Pi-hole at a dnsproxy that is not answering
  svc_active || die "dnsproxy is not running, run install first"
  dns_test   || die "dnsproxy does not answer DNS queries, Pi-hole upstream not changed"
  set_pihole_upstream || exit 1
}

cmd_auto() {
  need_root
  case "$AUTO_ARG" in
    on)
      [ -x "$BIN" ] || die "dnsproxy is not installed, run install first"
      write_timer
      systemctl daemon-reload
      systemctl enable --now "$TIMER" >/dev/null 2>&1 || die "cannot enable $TIMER"
      note "Automatic weekly update is on" ;;
    off)
      systemctl disable --now "$TIMER" >/dev/null 2>&1
      rm -f "$TIMER_FILE" "$TIMER_SVC_FILE"
      systemctl daemon-reload
      note "Automatic weekly update is off" ;;
    *) die "use: auto-update on|off" ;;
  esac
}

cmd_uninstall() {
  need_root
  take_lock
  if pihole_uses_us && [ "$FORCE" -eq 0 ]; then
    die "Pi-hole still uses dnsproxy as upstream, change that first (or uninstall -f)"
  fi
  systemctl disable --now "$TIMER" >/dev/null 2>&1
  systemctl disable --now "$UNIT" >/dev/null 2>&1
  rm -f "$TIMER_FILE" "$TIMER_SVC_FILE" "$UNIT_FILE" "$BIN" "$BIN.old" "$BIN.new"
  systemctl daemon-reload
  note "dnsproxy, its service and timer are removed"
  if [ "$PURGE" -eq 1 ]; then
    rm -rf "$CONF_DIR"
    note "Removed $CONF_DIR"
  elif [ -d "$CONF_DIR" ]; then
    msg "Kept $CONF_DIR (remove it with --purge)"
  fi
}

case "$CMD" in
  install)     cmd_install ;;
  update)      cmd_update ;;
  check)       cmd_check; exit $? ;;
  status)      cmd_status; exit $? ;;
  auto-update) cmd_auto ;;
  pihole)      cmd_pihole ;;
  uninstall)   cmd_uninstall ;;
esac
exit 0
