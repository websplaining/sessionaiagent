#!/bin/bash
#
# Session Nodes - one-command setup for MULTIPLE service nodes on one VPS.
# Detects your hardware, caps the node count at what the box can safely run,
# then installs, configures, syncs and registers every node.
#
# Usage:  curl -sL https://sessionaiagent.com/multi-sn/setup.sh | bash
# Dry run: SN_DRY_RUN=1 bash setup.sh
#
# Warning: running several nodes on one machine is a single point of failure.
# If this VPS goes down, every node on it goes down with it.
#
set -u

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

DB_URL=https://public.session.foundation/oxen/pruned/oxen.db
RPC_PRIMARY=https://arbitrum.drpc.org
RPC_BACKUPS=(https://public.1rpc.io/arb https://arb-mainnet.g.alchemy.com/public)
KEYRING=/usr/share/keyrings/session-foundation.gpg
SOURCES=/etc/apt/sources.list.d/session.sources
DB_TMP=/var/lib/oxen/oxen.pruned.db

RAM_PER_NODE_MB=4096
DISK_PER_NODE_GB=20
OS_RESERVE_GB=10

DRY_RUN=""
[[ "${SN_DRY_RUN:-0}" == "1" ]] && DRY_RUN=1

COUNT=0
NODES=()

say()  { echo -e "  $*"; }
ok()   { echo -e "  ${GREEN}$*${NC}"; }
warn() { echo -e "  ${YELLOW}$*${NC}"; }
die()  { echo -e "\n  ${RED}$*${NC}\n" >&2; exit 1; }

run() {
  if [[ -n "$DRY_RUN" ]]; then
    echo "  [dry-run] $*"
    return 0
  fi
  "$@"
}

rpc_call() {
  local url=$1 method=$2 params=${3:-[]}
  curl -sS --max-time 12 -X POST "$url" -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" 2>/dev/null
}

rpc_chain_ok() {
  rpc_call "$1" eth_chainId | grep -q '"0xa4b1"'
}

rpc_logs_ok() {
  local url=$1 bn lo resp
  bn=$(rpc_call "$url" eth_blockNumber | grep -oE '0x[0-9a-fA-F]+' | head -1)
  [[ -n "$bn" ]] || return 1
  lo=$(printf '0x%x' $(( bn - 500 )))
  resp=$(rpc_call "$url" eth_getLogs \
    "[{\"fromBlock\":\"$lo\",\"toBlock\":\"$bn\",\"address\":\"0x0000000000000000000000000000000000000001\"}]")
  grep -q '"result"' <<<"$resp"
}

probe_rpcs() {
  local u issue=0
  say "Checking Arbitrum RPC providers..."
  for u in "$RPC_PRIMARY" "${RPC_BACKUPS[@]}"; do
    if rpc_chain_ok "$u"; then
      if rpc_logs_ok "$u"; then
        ok "  $u (Arbitrum One, log queries OK)"
      else
        warn "  $u (Arbitrum One, but rate-limited for log queries)"
        issue=1
      fi
    else
      warn "  $u (not responding on Arbitrum One)"
      issue=1
    fi
  done
  if (( issue )); then
    echo ""
    say "Public RPCs often rate-limit Arbitrum log queries. If you see L2 warnings,"
    say "add a reliable backup per node after setup:"
    say "  nano /etc/oxen/node-01.conf   # one l2-provider=https://... per line"
    say "  systemctl restart oxen-nodes.target"
    say "Example tested backup: https://arb1.arbitrum.io/rpc"
  fi
  echo ""
}

apt_wait() {
  local f
  for f in /var/lib/apt/lists/lock /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock; do
    while fuser "$f" >/dev/null 2>&1; do sleep 2; done
  done
}

nn_of() { printf "%02d" "$1"; }
node_conf() { echo "/etc/oxen/node-$(nn_of "$1").conf"; }

node_status() {
  timeout 25 oxend --config="$(node_conf "$1")" status 2>&1 || true
}

is_synced() {
  local out
  out=$(node_status "$1")
  grep -qiE 'up to date|[Ss]ynced' <<<"$out" && return 0
  grep -qE '\((99\.9[0-9]*|100(\.0*)?)%\)' <<<"$out" && return 0
  grep -qE 'Height: [0-9]+ ' <<<"$out" && ! grep -qi 'syncing' <<<"$out" && return 0
  return 1
}

banner() {
  echo ""
  echo "  Session Multi-Node"
  echo "  ------------------"
  echo ""
}

# ── preflight ─────────────────────────────────────────────────────

banner

[[ $EUID -eq 0 ]] || die "Run as root (sudo -i, then re-run)."
[[ -r /dev/tty ]] || die "No terminal available. Run it directly in an SSH session."

. /etc/os-release 2>/dev/null || die "Cannot read /etc/os-release."
CODENAME="${VERSION_CODENAME:-}"
[[ -n "$CODENAME" ]] || CODENAME=$(lsb_release -sc 2>/dev/null || true)
[[ -n "$CODENAME" ]] || die "Could not detect your distribution codename."
ARCH=$(dpkg --print-architecture 2>/dev/null || echo amd64)

case "${ID:-}" in
  ubuntu|debian) ;;
  *) warn "This script targets Ubuntu 22.04+ / Debian 11+ (detected: ${PRETTY_NAME:-unknown})." ;;
esac

# ── hardware check ────────────────────────────────────────────────

NCPU=$(nproc 2>/dev/null || echo 1)
MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
FREE_GB=$(df -Pk /var 2>/dev/null | awk 'NR==2{print int($4/1024/1024)}')
FREE_GB=${FREE_GB:-0}

cpu_limit=$NCPU
# 10% tolerance: a "4 GB" VPS typically reports ~3.8 GB of usable RAM.
ram_limit=$(( MEM_MB * 10 / (RAM_PER_NODE_MB * 9) ))
disk_limit=$(( (FREE_GB - OS_RESERVE_GB) / DISK_PER_NODE_GB ))
(( ram_limit < 0 )) && ram_limit=0
(( disk_limit < 0 )) && disk_limit=0

MAX=$cpu_limit
(( ram_limit < MAX )) && MAX=$ram_limit
(( disk_limit < MAX )) && MAX=$disk_limit

LINK_MBPS=""
for f in /sys/class/net/*/speed; do
  s=$(cat "$f" 2>/dev/null || true)
  [[ "$s" =~ ^[0-9]+$ ]] && (( s > 0 )) && LINK_MBPS=$s
done

echo "  Hardware detected"
echo "  -----------------"
printf "  %-12s %-10s %s\n" "vCPU"       "$NCPU"     "-> up to $cpu_limit node(s) (1 vCPU each)"
printf "  %-12s %-10s %s\n" "RAM"        "$((MEM_MB/1024)) GB" "-> up to $ram_limit node(s) (4 GB each)"
printf "  %-12s %-10s %s\n" "Disk free"  "$FREE_GB GB" "-> up to $disk_limit node(s) (20 GB each + ${OS_RESERVE_GB} GB OS)"
[[ -n "$LINK_MBPS" ]] && printf "  %-12s %-10s %s\n" "Link speed" "${LINK_MBPS} Mbps" "-> need 100 Mbps per node"
echo ""

if (( MAX < 1 )); then
  echo "  This VPS is too small for even one node."
  echo ""
  echo "  Minimum for 1 node:  1 vCPU, 4 GB RAM, 30 GB free disk (20 GB node + 10 GB OS)."
  echo "  Each extra node:     1 vCPU, 4 GB RAM, 20 GB free disk."
  echo ""
  echo "  Resize the VPS and re-run this script."
  exit 1
fi

ok "Safe maximum on this VPS: $MAX node(s)"
echo ""

if [[ -n "$DRY_RUN" ]]; then
  say "Dry run - would install $MAX node(s) at most and walk through setup."
  exit 0
fi

while true; do
  read -r -p "  How many nodes do you want to run? [1-$MAX, default $MAX]: " COUNT </dev/tty
  [[ -z "$COUNT" ]] && COUNT=$MAX
  [[ "$COUNT" =~ ^[0-9]+$ ]] || { warn "Enter a number."; continue; }
  (( COUNT < 1 )) && { warn "At least 1 node."; continue; }
  if (( COUNT > MAX )); then
    warn "Your hardware supports at most $MAX node(s) - capping to $MAX."
    COUNT=$MAX
  fi
  break
done

for i in $(seq 1 "$COUNT"); do NODES+=("$(nn_of "$i")"); done
echo ""
ok "Will configure nodes: ${NODES[*]}"
echo ""

# Refuse to mix with an existing multi-node setup.
shopt -s nullglob
existing=(/etc/oxen/node-[0-9][0-9].conf)
if (( ${#existing[@]} > 0 )); then
  warn "This server already has multi-node configs: ${existing[*]}"
  die "This installer is for fresh servers. Remove them first or add nodes manually with oxen-multi-sn-create."
fi

# ── packages, firewall, repo ──────────────────────────────────────

say "Updating packages..."
apt_wait
DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get update -qq || die "apt update failed."
DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get upgrade -y -qq || warn "apt upgrade had errors; continuing."
ok "Packages updated."

apt_wait
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl gnupg ca-certificates nano lsb-release perl >/dev/null 2>&1 \
  || die "Failed to install prerequisites."

if command -v ufw >/dev/null 2>&1; then
  ufw allow 20200:20299/tcp >/dev/null 2>&1 || true
  ufw allow 22100:22299/tcp >/dev/null 2>&1 || true
  ufw allow 22500:22599/tcp >/dev/null 2>&1 || true
  ufw allow 20200:20299/udp >/dev/null 2>&1 || true
  ufw allow 10900:10999/udp >/dev/null 2>&1 || true
  ufw allow 11900:11999/udp >/dev/null 2>&1 || true
  ok "Firewall ranges added (ufw)."
else
  warn "ufw not installed - open ports 20200-20299/tcp+udp, 22100-22299/tcp,"
  warn "22500-22599/tcp, 10900-10999/udp, 11900-11999/udp in your provider firewall."
fi
echo ""

say "Adding the Session apt repository..."
curl -fsSL --retry 3 --retry-delay 2 --max-time 60 -o "$KEYRING" https://deb.session.foundation/pub.gpg \
  || die "Could not download the Session repository key."
[[ -s "$KEYRING" ]] || die "Downloaded repository key is empty."
cat > "$SOURCES" <<EOF
Types: deb
URIs: https://deb.session.foundation
Suites: $CODENAME
Components: main
Architectures: $ARCH
Signed-By: $KEYRING
EOF
apt_wait
DEBIAN_FRONTEND=noninteractive apt-get update -qq || die "apt update failed after adding the Session repository."
ok "Repository added."
echo ""

probe_rpcs

# ── install multi-SN package ──────────────────────────────────────

say "Installing Session node packages (oxen-multi-sn)..."
apt_wait
DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y -q oxen-multi-sn \
  || die "Package installation failed. Check the output above."
command -v oxen-multi-sn-create >/dev/null 2>&1 || die "oxen-multi-sn-create not found after install."
command -v oxend >/dev/null 2>&1 || die "oxend is not installed."
ok "Packages installed."
echo ""

# The packages may auto-start the untemplated default services. We only want
# the templated per-node instances, so stop and disable the defaults.
say "Disabling the default single-node services (only instances will run)..."
for svc in oxen-node oxen-storage-server lokinet lokinet-router session-router session-router-relay; do
  systemctl disable --now "$svc.service" >/dev/null 2>&1 || true
done
rm -f /var/lib/oxen/oxen.db /var/lib/oxen/oxen.db-wal /var/lib/oxen/oxen.db-shm
ok "Default services disabled."
echo ""

# ── public IP / pruned chain ──────────────────────────────────────

ipify=$(curl -4 -fsS --max-time 10 http://api.ipify.org 2>/dev/null | tr -d '[:space:]')
if [[ ! "$ipify" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  die "Could not reach api.ipify.org to detect your public IPv4. Check outbound connectivity, then re-run."
fi
say "Public IPv4: $ipify"
echo ""

say "Downloading the pruned blockchain once (about 1.5 GB)..."
say "  $DB_URL"
TMPDL="$DB_TMP.download"
rm -f "$TMPDL"
curl -fL --retry 3 --retry-delay 3 --connect-timeout 20 -o "$TMPDL" "$DB_URL" \
  || die "Blockchain download failed. Re-run the script to retry."
[[ -s "$TMPDL" ]] || die "Downloaded blockchain file is empty."
if [[ "$(head -c 15 "$TMPDL" 2>/dev/null)" != "SQLite format 3" ]]; then
  rm -f "$TMPDL"
  die "Downloaded file does not look like a SQLite database. Re-run to retry."
fi
mv -f "$TMPDL" "$DB_TMP"
ok "Pruned blockchain downloaded ($(du -h "$DB_TMP" | awk '{print $1}'))."
echo ""

# ── create node instances ─────────────────────────────────────────

say "Creating node configurations..."
for i in $(seq 1 "$COUNT"); do
  nn=$(nn_of "$i")
  echo ""
  say "→ Node $nn"
  printf '\n' | oxen-multi-sn-create "$nn" nocheck "$RPC_PRIMARY" "${RPC_BACKUPS[@]}" \
    || die "Failed to configure node $nn."
done
echo ""
ok "All $COUNT node configuration(s) created and services started."
echo ""

# ── install the pruned chain into each node ───────────────────────

say "Installing the pruned blockchain into each node..."
for i in $(seq 1 "$COUNT"); do
  nn=$(nn_of "$i")
  systemctl stop "oxen-node@$nn" "oxen-storage-server@$nn" "lokinet-router@$nn" "session-router-relay@$nn" >/dev/null 2>&1 || true
done
for i in $(seq 1 "$COUNT"); do
  nn=$(nn_of "$i")
  d="/var/lib/oxen/node-$nn"
  [[ -d "$d" ]] || die "Missing data directory $d."
  rm -f "$d/oxen.db" "$d/oxen.db-wal" "$d/oxen.db-shm"
  install -o _loki -g _loki -m 0640 "$DB_TMP" "$d/oxen.db" || die "Could not install database for node $nn."
  say "  node $nn: database in place"
done
for i in $(seq 1 "$COUNT"); do
  nn=$(nn_of "$i")
  systemctl start "oxen-node@$nn" "oxen-storage-server@$nn" "lokinet-router@$nn" "session-router-relay@$nn" >/dev/null 2>&1 || true
done
rm -f "$DB_TMP"
ok "Database installed for all nodes."
echo ""

# ── wait for sync ─────────────────────────────────────────────────

say "Waiting for all nodes to sync (usually a few minutes)..."
start=$SECONDS
last=""
while (( SECONDS - start < 5400 )); do
  done_n=0
  for i in $(seq 1 "$COUNT"); do
    is_synced "$i" && done_n=$((done_n+1))
  done
  if (( done_n == COUNT )); then
    printf "\r  %-70s\n" "All $COUNT node(s) synced."
    break
  fi
  h=$(grep -oE 'Height: [0-9]+(/[0-9]+)?' <<<"$(node_status 1)" | head -1)
  last="synced $done_n/$COUNT  ${h:-}"
  printf "\r  %-70s" "$last"
  sleep 30
done

if (( done_n != COUNT )); then
  echo ""
  warn "Not all nodes synced after 90 minutes."
  for i in $(seq 1 "$COUNT"); do
    nn=$(nn_of "$i")
    echo "  node $nn:"
    node_status "$i" | sed -n '1,3p' | sed 's/^/    /'
    journalctl -u "oxen-node@$nn" -n 5 --no-pager 2>/dev/null | sed 's/^/    /'
  done
  die "Check progress with: session-node-status   (then re-run this script)"
fi
echo ""

# ── status and pings ──────────────────────────────────────────────

say "Node status:"
printf "  %-5s %-8s %-12s %-10s %-10s %s\n" "NODE" "SYNCED" "STORAGE" "LOKINET" "ROUTER" "PINGS"
for i in $(seq 1 "$COUNT"); do
  nn=$(nn_of "$i")
  out=$(node_status "$i")
  if is_synced "$i"; then synced=yes; else synced=no; fi
  pings=$(grep -oE 'last pings:.*' <<<"$out" | head -1)
  storage=no; lokinet=no; router=no
  if [[ -n "$pings" ]]; then
    grep -qiE '\(ss\)|\(storage\)' <<<"$pings" && storage=yes
    grep -qiE '\(ln\)|\(lokinet\)' <<<"$pings" && lokinet=yes
    grep -qiE '\(sr\)|\(session router\)' <<<"$pings" && router=yes
  fi
  printf "  %-5s %-8s %-12s %-10s %-10s %s\n" "$nn" "$synced" "$storage" "$lokinet" "$router" "${pings:-not registered yet}"
done
echo ""
say "Pings appear once the node's storage, router and lokinet are up (a few minutes)."
echo ""

# ── status helper ─────────────────────────────────────────────────

cat > /usr/local/bin/session-node-status <<'HELPER'
#!/bin/bash
shopt -s nullglob
confs=(/etc/oxen/node-[0-9][0-9].conf)
if (( ${#confs[@]} == 0 )); then
  echo "No Session nodes configured."
  exit 0
fi
printf "%-5s %-18s %-8s %s\n" "NODE" "HEIGHT" "SYNCED" "LAST PINGS"
for c in "${confs[@]}"; do
  nn=${c/*node-/}; nn=${nn%.conf}
  out=$(timeout 25 oxend --config="$c" status 2>&1)
  h=$(grep -oE 'Height: [0-9]+(/[0-9]+)?' <<<"$out" | head -1 | sed 's/Height: //')
  s=no
  if grep -qiE 'up to date|[Ss]ynced' <<<"$out"; then
    s=yes
  elif grep -qE '\((99\.9[0-9]*|100(\.0*)?)%\)' <<<"$out"; then
    s=yes
  elif grep -qE 'Height: [0-9]+ ' <<<"$out" && ! grep -qi 'syncing' <<<"$out"; then
    s=yes
  fi
  p=$(grep -oE 'last pings:.*' <<<"$out" | head -1 | sed 's/last pings: //')
  printf "%-5s %-18s %-8s %s\n" "$nn" "${h:-?}" "$s" "${p:-not registered yet}"
done
HELPER
chmod 755 /usr/local/bin/session-node-status
ok "Status helper installed: session-node-status"
echo ""

# ── optional extra RPC providers ──────────────────────────────────

echo "  Backup Arbitrum RPC providers"
echo "  -----------------------------"
say "Every node currently uses: $RPC_PRIMARY"
for u in "${RPC_BACKUPS[@]}"; do say "                     backup: $u"; done
say "Public RPCs often rate-limit Arbitrum log queries. You can add or change"
say "providers per node at any time:"
say "  nano /etc/oxen/node-01.conf   # one l2-provider=https://... per line"
say "  systemctl restart oxen-nodes.target"
say "Example tested backup: https://arb1.arbitrum.io/rpc"
echo ""
read -r -p "  Add more backup RPC URLs to all nodes now? [y/N]: " ADDRPC </dev/tty
if [[ "$ADDRPC" =~ ^[Yy] ]]; then
  read -r -p "  URL(s), space or comma separated: " URLS </dev/tty
  added=0
  for u in ${URLS//,/ }; do
    [[ "$u" =~ ^https?:// ]] || { warn "  Skipping invalid URL: $u"; continue; }
    if ! rpc_chain_ok "$u"; then
      warn "  $u did not report Arbitrum One (0xa4b1) - skipping."
      continue
    fi
    for i in $(seq 1 "$COUNT"); do
      c=$(node_conf "$i")
      grep -qF "l2-provider=$u" "$c" || echo "l2-provider=$u" >> "$c"
    done
    added=$((added+1))
  done
  if (( added > 0 )); then
    say "Restarting nodes to apply $added provider(s)..."
    for i in $(seq 1 "$COUNT"); do
      systemctl restart "oxen-node@$(nn_of "$i")" >/dev/null 2>&1 || true
    done
    sleep 10
    ok "Providers added."
  else
    warn "No valid providers were added."
  fi
fi
echo ""

# ── registration ──────────────────────────────────────────────────

echo "  Register your nodes"
echo "  -------------------"
say "Per node you need 25,000 SESH (single contributor) or 6,250 SESH"
say "(multicontributor), plus a small amount of ETH on Arbitrum One for gas."
echo ""

ADDR=""
while true; do
  read -r -p "  Operator ETH address (0x...): " ADDR </dev/tty
  [[ "$ADDR" =~ ^0x[0-9a-fA-F]{40}$ ]] && break
  warn "That does not look like an Ethereum address."
done
echo ""

for i in $(seq 1 "$COUNT"); do
  nn=$(nn_of "$i")
  say "→ Registering node $nn..."
  oxend --config="$(node_conf "$i")" register "$ADDR" || warn "Registration failed for node $nn - re-run: oxend --config=$(node_conf "$i") register $ADDR"
  echo ""
done

# ── done ──────────────────────────────────────────────────────────

single=$((COUNT * 25000))
multi=$((COUNT * 6250))
echo "  ┌─────────────────────────────────────────────────────────┐"
echo "  │  Finish on the staking portal                          │"
echo "  └─────────────────────────────────────────────────────────┘"
say "1. Open  https://stake.getsession.org/"
say "2. Go to  Your Prepared Registrations"
say "3. Stake each node:"
say "     $COUNT nodes as single contributor:        $single SESH"
say "     $COUNT nodes as multicontributor:          $multi SESH"
say "     plus ETH gas on Arbitrum One"
say "4. Nodes appear on the network in about 9-12 minutes"
echo ""
say "Back up every node's keys (keep them secret - they control the node):"
for i in $(seq 1 "$COUNT"); do
  nn=$(nn_of "$i")
  say "  oxen-sn-keys show /var/lib/oxen/node-$nn/key_ed25519"
  say "  oxen-sn-keys show /var/lib/oxen/node-$nn/key_bls"
done
echo ""
say "Useful commands:"
say "  session-node-status                       # all nodes, one table"
say "  journalctl -u oxen-node@$(nn_of 1) -f     # follow one node's log"
say "  systemctl restart oxen-nodes.target       # restart all oxend instances"
echo ""
warn "Remember: this is a single point of failure - if this VPS goes down,"
warn "all $COUNT nodes go down. Most operators prefer separate VPSes per node."
echo ""
ok "Done."
