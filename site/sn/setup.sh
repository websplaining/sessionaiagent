#!/bin/bash
#
# Session Node - one-command setup for a single VPS.
# Installs and configures a Session service node, downloads the pruned
# blockchain, waits for sync, then walks you through registration.
#
# Usage:  curl -sL https://sessionaiagent.com/sn/setup.sh | bash
# Dry run: SN_DRY_RUN=1 bash setup.sh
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
OXEN_CONF=/etc/oxen/oxen.conf

DRY_RUN=""
[[ "${SN_DRY_RUN:-0}" == "1" ]] && DRY_RUN=1

PUBLIC_IP=""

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
    say "add a reliable backup after setup:"
    say "  nano /etc/oxen/oxen.conf    # one l2-provider=https://... per line"
    say "  systemctl restart oxen-node"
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

detect_ip() {
  local u ip
  for u in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    ip=$(curl -4 -fsS --max-time 10 "$u" 2>/dev/null | tr -d '[:space:]')
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  return 1
}

banner() {
  echo ""
  echo "  Session Node"
  echo "  ------------"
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

FREE_GB=$(df -Pk /var 2>/dev/null | awk 'NR==2{print int($4/1024/1024)}')
if [[ -n "$FREE_GB" && "$FREE_GB" -lt 10 ]] && [[ -z "$DRY_RUN" ]]; then
  warn "Only ${FREE_GB} GB free on /var - the node needs a few GB (pruned chain is ~1.5 GB)."
fi

PUBLIC_IP=$(detect_ip) || true
if [[ -z "$PUBLIC_IP" ]]; then
  if [[ -n "$DRY_RUN" ]]; then
    PUBLIC_IP="<auto-detected>"
  else
    read -r -p "  Could not auto-detect your public IPv4. Enter it: " PUBLIC_IP </dev/tty
    [[ "$PUBLIC_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Invalid IPv4 address."
  fi
fi

if [[ -n "$DRY_RUN" ]]; then
  say "Dry run - detected environment:"
  say "  OS:          ${PRETTY_NAME:-$ID $VERSION_ID}"
  say "  Codename:    $CODENAME ($ARCH)"
  say "  Public IP:   $PUBLIC_IP"
  say "  Free disk:   ${FREE_GB:-?} GB on /var"
  echo ""
  say "Would run:"
  say "  1. apt update && apt upgrade -y"
  say "  2. ufw allow 22020 tcp+udp, 22021/22022/22025 tcp, 1090/1190 udp"
  say "  3. add Session apt repo ($KEYRING + $SOURCES)"
  say "  4. preseed ip=$PUBLIC_IP, l2-providers=$RPC_PRIMARY + ${RPC_BACKUPS[*]}"
  say "  5. apt install session-service-node"
  say "  6. verify $OXEN_CONF and restart oxen-node"
  say "  7. oxend-download-sqlite $DB_URL"
  say "  8. wait for sync + ping check"
  say "  9. optional backup RPC edit (nano)"
  say " 10. prompt operator ETH address, run: oxend register <address>"
  echo ""
  exit 0
fi

# ── packages, firewall, repo ──────────────────────────────────────

say "Updating packages..."
apt_wait
DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get update -qq || die "apt update failed."
DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get upgrade -y -qq || warn "apt upgrade had errors; continuing."
ok "Packages updated."

apt_wait
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl gnupg ca-certificates nano lsb-release >/dev/null 2>&1 \
  || die "Failed to install prerequisites."

if command -v ufw >/dev/null 2>&1; then
  for r in 22020/tcp 22020/udp 22021/tcp 22022/tcp 22025/tcp 1090/udp 1190/udp; do
    ufw allow "$r" >/dev/null 2>&1 || true
  done
  ok "Firewall rules added (ufw)."
else
  warn "ufw not installed - remember to open the node ports in your provider firewall."
fi
say "Ports: 22020/tcp+udp, 22021/tcp, 22022/tcp, 22025/tcp, 1090/udp, 1190/udp"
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

# ── install ───────────────────────────────────────────────────────

say "Installing the Session Node packages..."
say "  Public IP:   $PUBLIC_IP"
say "  L2 (primary): $RPC_PRIMARY"
for u in "${RPC_BACKUPS[@]}"; do say "  L2 (backup):  $u"; done
echo ""

debconf-set-selections <<EOF
session-service-node session-service-node/ip-address string $PUBLIC_IP
session-service-node session-service-node/l2-provider string $RPC_PRIMARY ${RPC_BACKUPS[*]}
EOF

apt_wait
DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y -q session-service-node \
  || die "Package installation failed. Check the output above."
command -v oxend >/dev/null 2>&1 || die "oxend is not installed."
ok "Session Node installed."
echo ""

# ── verify config ─────────────────────────────────────────────────

say "Verifying $OXEN_CONF ..."
[[ -f "$OXEN_CONF" ]] || die "$OXEN_CONF not found after install."
grep -q '^service-node=1' "$OXEN_CONF" || echo "service-node=1" >> "$OXEN_CONF"
grep -q '^service-node-public-ip=' "$OXEN_CONF" || echo "service-node-public-ip=$PUBLIC_IP" >> "$OXEN_CONF"
for u in "$RPC_PRIMARY" "${RPC_BACKUPS[@]}"; do
  grep -qF "l2-provider=$u" "$OXEN_CONF" || echo "l2-provider=$u" >> "$OXEN_CONF"
done
sed -n '/^service-node=/p;/^service-node-public-ip=/p;/^l2-provider=/p;/^l2-oxend=/p' "$OXEN_CONF" | sed 's/^/  /'
systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable oxen-node >/dev/null 2>&1 || true
systemctl restart oxen-node || die "Could not start oxen-node."
sleep 8
ok "oxen-node is running."
echo ""

say "Initial status:"
timeout 25 oxend status 2>&1 | sed 's/^/  /' || true
echo ""

# ── pruned chain ──────────────────────────────────────────────────

say "Downloading the pruned blockchain (about 1.5 GB)..."
say "  $DB_URL"
echo ""
printf '\n' | oxend-download-sqlite "$DB_URL" || die "Blockchain download failed. Re-run the script to retry."
echo ""
ok "Pruned blockchain installed."
echo ""

# ── sync ──────────────────────────────────────────────────────────

status_out() { timeout 25 oxend status 2>&1 || true; }

is_synced_out() {
  local out=$1
  grep -qiE 'up to date|[Ss]ynced' <<<"$out" && return 0
  grep -qE '\((100\.0+|[0-9]{2}\.9[0-9]?)%\)' <<<"$out" && return 0
  grep -qE 'Height: [0-9]+ ' <<<"$out" && ! grep -qi 'syncing' <<<"$out" && return 0
  return 1
}

wait_for_sync() {
  local start=$SECONDS out line ts
  while (( SECONDS - start < 5400 )); do
    out=$(status_out)
    if is_synced_out "$out"; then
      echo "$out"
      return 0
    fi
    ts=$(date -u +%H:%M:%S)
    line=$(grep -oE 'Height: [0-9]+(/[0-9]+)? \([^)]*\)' <<<"$out" | head -1)
    if [[ -n "$line" ]]; then
      printf "\r  [%s] syncing %s   " "$ts" "$line"
    elif [[ -z "$out" ]]; then
      printf "\r  [%s] waiting for the daemon (loading database)...   " "$ts"
    else
      printf "\r  [%s] daemon starting...   " "$ts"
    fi
    sleep 30
  done
  echo ""
  echo "$out"
  return 1
}

sync_out=""
say "Waiting for the node to sync (usually a few minutes)..."
if sync_out=$(wait_for_sync); then
  printf "\r  %-70s\n" "Synced."
  ok "Node is synced."
else
  warn "Still not synced after 90 minutes."
  warn "Last node log lines:"
  journalctl -u oxen-node -n 15 --no-pager 2>/dev/null | sed 's/^/    /'
  warn "Check progress with:  oxend status"
  warn "Once synced, continue with:  oxend register <your-operator-ETH-address>"
  exit 1
fi
echo ""

# ── component health ──────────────────────────────────────────────

say "Status:"
tail -n +1 <<<"$sync_out" | sed 's/^/  /'
echo ""

pings=$(grep -oE 'last pings:.*' <<<"$sync_out" | head -1)
if [[ -n "$pings" ]]; then
  check_ping() {
    local label=$1 pat=$2
    if grep -qiE "$pat" <<<"$pings"; then
      ok "  $label: pinging"
    else
      warn "  $label: no ping seen yet"
    fi
  }
  check_ping "storage server" '\(ss\)|\(storage\)'
  check_ping "session router" '\(sr\)|\(session router\)'
  check_ping "lokinet" '\(ln\)|\(lokinet\)'
else
  warn "Pings are not listed yet - the components may still be starting."
  warn "Check again in a few minutes with:  oxend status"
fi
echo ""

# ── optional extra RPC providers ──────────────────────────────────

say "Backup Arbitrum RPC providers"
say "Public RPCs often rate-limit Arbitrum log queries. For reliability, add a provider you trust."
say "  nano /etc/oxen/oxen.conf      # one l2-provider=https://... per line"
say "  systemctl restart oxen-node"
say "Example tested backup: https://arb1.arbitrum.io/rpc"
echo ""
read -r -p "  Edit $OXEN_CONF in nano now? [y/N]: " EDIT </dev/tty
if [[ "$EDIT" =~ ^[Yy] ]]; then
  nano "$OXEN_CONF" </dev/tty >/dev/tty || true
  say "Restarting the node to apply the new providers..."
  systemctl restart oxen-node
  sleep 8
fi
echo ""

# ── registration ──────────────────────────────────────────────────

echo "  Register your node"
echo "  ------------------"
say "You need: 25,000 SESH (single contributor) or 6,250 SESH (multicontributor)"
say "plus a small amount of ETH on Arbitrum One for gas."
echo ""

ADDR=""
while true; do
  read -r -p "  Operator ETH address (0x...): " ADDR </dev/tty
  [[ "$ADDR" =~ ^0x[0-9a-fA-F]{40}$ ]] && break
  warn "That does not look like an Ethereum address."
done
echo ""
say "Registering..."
oxend register "$ADDR" || die "Registration command failed. Make sure the node is synced, then re-run: oxend register $ADDR"
echo ""

# ── done ──────────────────────────────────────────────────────────

echo "  ┌─────────────────────────────────────────────────────────┐"
echo "  │  Finish on the staking portal                          │"
echo "  └─────────────────────────────────────────────────────────┘"
say "1. Open  https://stake.getsession.org/"
say "2. Go to  Your Prepared Registrations"
say "3. Stake 25,000 SESH (single) or 6,250 SESH (multicontributor) + ETH gas"
say "4. The node appears on the network in about 9-12 minutes"
echo ""
say "Back up your keys (keep them secret - anyone with these controls the node):"
say "  oxen-sn-keys show /var/lib/oxen/key_ed25519"
say "  oxen-sn-keys show /var/lib/oxen/key_bls"
echo ""
say "Useful commands:"
say "  oxend status"
say "  journalctl -u oxen-node -f"
say "  systemctl restart oxen-node"
echo ""
ok "Done."
