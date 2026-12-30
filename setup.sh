#!/usr/bin/env bash
# setup.sh — run ONCE as root on the disposable Debian VM:
#   sudo ./setup.sh
#
# Installs and configures: ROOTFUL podman, Squid (allowlist proxy),
# dnsmasq (log-and-refuse DNS), nftables (access restriction + defense in
# depth). Creates the internal podman network with an explicit
# subnet/gateway and DNS disabled (so the host dnsmasq can own
# gateway:53), substitutes values into the config templates, and builds
# the image.
#
# Why rootful: verified on Debian 13 / podman 5.4 — rootless podman
# containers cannot reach host services at all (no host-visible gateway),
# while rootful internal networks give exactly the required topology:
# container -> host gateway ONLY, outbound internet blocked.
#
# The container workload runs as the image's unprivileged user (analyst,
# UID 1000 -> host UID 1000). The podman CLI itself runs as root.
#
# nftables note: this setup uses an ADDITIVE table (inet sandbox) and does
# NOT flush the ruleset, so netavark's own rules are left intact.
set -euo pipefail
cd "$(dirname "$0")"

NET="${SANDBOX_NET:-sandbox-net}"
IMAGE="${SANDBOX_IMAGE:-vibe-sandbox}"
SUBNET="${SANDBOX_SUBNET:-10.89.0.0/24}"
GW="${SANDBOX_GW:-10.89.0.1}"
SANDBOX_UID="${SANDBOX_UID:-1000}"   # container user 'analyst' -> host UID
STATE_DIR="${SANDBOX_STATE_DIR:-/var/lib/sandbox}"
ENV_FILE="/etc/sandbox/sandbox-env.sh"

echo "== 1/7: installing packages =="
apt-get update
apt-get install -y podman squid dnsmasq nftables curl ca-certificates python3
# NOTE: uv is installed inside the image via pip (not packaged in Debian
# trixie) — see Containerfile.

echo "== 1b/7: installing gVisor (runsc) from Google's apt repo =="
# gVisor is part of the containment design (kernel boundary for executed
# untrusted-derived code). runsc is not in Debian's repos, so add Google's
# repo per https://gvisor.dev/docs/user_guide/install/ (requires Linux 5.9+,
# x86_64 or arm64). Opt out with SANDBOX_INSTALL_GVISOR=0.
if [[ "${SANDBOX_INSTALL_GVISOR:-1}" == "1" ]] && ! command -v runsc >/dev/null 2>&1; then
  apt-get install -y apt-transport-https gnupg
  curl -fsSL https://gvisor.dev/archive.key | gpg --batch --yes --dearmor -o /usr/share/keyrings/gvisor-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/gvisor-archive-keyring.gpg] https://storage.googleapis.com/gvisor/releases release main" > /etc/apt/sources.list.d/gvisor.list
  apt-get update
  apt-get install -y runsc
elif command -v runsc >/dev/null 2>&1; then
  echo "runsc already installed"
else
  echo "gVisor install skipped (SANDBOX_INSTALL_GVISOR=0) — kernel containment reduced"
fi

echo "== 2/7: creating state dirs (owned by UID $SANDBOX_UID = container user) =="
mkdir -p "$STATE_DIR/work" "$STATE_DIR/vibe-home" /etc/sandbox
chown -R "$SANDBOX_UID:$SANDBOX_UID" "$STATE_DIR"
chmod 700 "$STATE_DIR" "$STATE_DIR/work" "$STATE_DIR/vibe-home"

echo "== 3/7: internal podman network '$NET' (subnet $SUBNET, gateway $GW, DNS disabled) =="
if podman network inspect "$NET" >/dev/null 2>&1; then
  echo "network '$NET' already exists — detecting its actual subnet/gateway"
  DETECTED=$(podman network inspect "$NET" 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
nets = d if isinstance(d, list) else [d]
subnets = nets[0].get("subnets") or []
if subnets:
    print(subnets[0]["subnet"], subnets[0]["gateway"])
' 2>/dev/null || true)
  if [[ -z "$DETECTED" ]]; then
    JSON=$(podman network inspect "$NET" 2>/dev/null || true)
    S=$(grep -oP '"subnet"\s*:\s*"\K[^"]+' <<<"$JSON" | head -1 || true)
    G=$(grep -oP '"gateway"\s*:\s*"\K[^"]+' <<<"$JSON" | head -1 || true)
    [[ -n "$S" && -n "$G" ]] && DETECTED="$S $G"
  fi
  if [[ -z "$DETECTED" ]]; then
    echo "ERROR: could not detect subnet/gateway of existing network '$NET'." >&2
    echo "Remedy: podman network rm $NET && sudo ./setup.sh" >&2
    exit 1
  fi
  read -r SUBNET GW <<<"$DETECTED"
  echo "detected: subnet=$SUBNET gateway=$GW"
else
  # --disable-dns: no aardvark-dns on the gateway, so the HOST dnsmasq can
  # own gateway:53 (log-and-refuse). --internal: no outbound internet.
  podman network create --internal --disable-dns --subnet "$SUBNET" --gateway "$GW" "$NET"
  echo "created: subnet=$SUBNET gateway=$GW"
fi

echo "== 4/7: installing configs =="
for f in squid.conf nftables.conf dnsmasq-sandbox.conf; do
  sed -e "s|__SANDBOX_SUBNET__|$SUBNET|g" -e "s|__SANDBOX_GW__|$GW|g" "$f" > "/tmp/$f"
done
install -m 644 /tmp/squid.conf /etc/squid/squid.conf
install -m 644 /tmp/nftables.conf /etc/nftables.conf
install -m 644 /tmp/dnsmasq-sandbox.conf /etc/dnsmasq.d/sandbox.conf
# Debian does not enable conf-dir by default — without this line the
# dnsmasq drop-in above is never read (verified on trixie).
grep -qE '^[[:space:]]*conf-dir=/etc/dnsmasq\.d' /etc/dnsmasq.conf \
  || echo 'conf-dir=/etc/dnsmasq.d/,*.conf' >> /etc/dnsmasq.conf

if ! squid -k parse -f /etc/squid/squid.conf >/dev/null 2>&1; then
  echo "WARNING: squid config failed to parse — fix /etc/squid/squid.conf" >&2
fi
touch /var/log/dnsmasq-sandbox.log
chmod 644 /var/log/dnsmasq-sandbox.log

echo "== 5/7: enabling + restarting services (restart picks up new configs) =="
if ! nft -c -f /etc/nftables.conf >/dev/null 2>&1; then
  echo "WARNING: nftables config failed syntax check — fix /etc/nftables.conf" >&2
fi
systemctl enable nftables dnsmasq squid
systemctl restart nftables
systemctl restart dnsmasq
systemctl restart squid

echo "== 6/7: building image '$IMAGE' (rootful storage) =="
podman build -t "$IMAGE" -f Containerfile .

echo "== 7/7: runtime detection + env file =="
RUNTIME=""
for rt in runsc crun runc; do
  command -v "$rt" >/dev/null 2>&1 && RUNTIME="$rt" && break
done
RUNTIME="${RUNTIME:-runc}"
if [[ "$RUNTIME" == "runsc" ]]; then
  echo "gVisor (runsc) found — containers will use the runsc runtime"
else
  echo "NOTE: using OCI runtime '$RUNTIME' (gVisor/runsc not found)."
  echo "Install gVisor per https://gvisor.dev/docs/user_guide/install/"
  echo "and re-run setup.sh to enable the runsc runtime."
fi

cat > "$ENV_FILE" <<EOF
SANDBOX_NET=$NET
SANDBOX_IMAGE=$IMAGE
SANDBOX_GW=$GW
SANDBOX_SUBNET=$SUBNET
SANDBOX_RUNTIME=$RUNTIME
SANDBOX_UID=$SANDBOX_UID
SANDBOX_STATE_DIR=$STATE_DIR
SANDBOX_WORK_DIR=$STATE_DIR/work
SANDBOX_VIBE_HOME_DIR=$STATE_DIR/vibe-home
EOF
chmod 644 "$ENV_FILE"

cat <<EOF

Setup complete. Next steps:
  1. Run the verification tests (do not skip):
       sudo $PWD/verify.sh
  2. One-time sign-in (OIDC subscription or API key), optional:
       sudo $PWD/auth-setup.sh
  3. Work with a codebase:
       sudo MISTRAL_API_KEY=<separate-capped-key> $PWD/run.sh /path/to/code
     (or without the key if you signed in via OIDC in step 2)
  4. In another pane, watch for denied egress attempts:
       sudo tail -f /var/log/squid/access.log | grep --line-buffered DENIED
       sudo tail -f /var/log/dnsmasq-sandbox.log

Agent output lands in $STATE_DIR/work (owned by UID $SANDBOX_UID).
Snapshot the VM now if you want a clean starting point for future runs.
EOF
