#!/usr/bin/env bash
# setup.sh — run ONCE as root on the disposable Debian VM:
#   sudo ./setup.sh
#
# Installs and configures: rootless podman (dedicated user), Squid
# allowlist proxy, dnsmasq (DNS query log), nftables (defense in depth).
# Detects the podman internal network's subnet/gateway and substitutes
# them into the config templates. Builds the container image.
#
# WARNING: nftables.conf starts with "flush ruleset" — it REPLACES any
# existing firewall configuration on this machine. Only run this on a
# disposable VM. You will be asked to confirm before it is installed.
set -euo pipefail
cd "$(dirname "$0")"

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
NET="${SANDBOX_NET:-sandbox-net}"
IMAGE="${SANDBOX_IMAGE:-vibe-sandbox}"

echo "== 1/6: installing packages =="
apt-get update
apt-get install -y podman uidmap squid dnsmasq nftables curl ca-certificates
# NOTE: the Containerfile also needs `uv` (apt package). If your Debian
# release does not package it, install it from https://docs.astral.sh/uv/
# before the image build step below.

echo "== 2/6: creating dedicated user '$SANDBOX_USER' =="
id "$SANDBOX_USER" &>/dev/null || useradd --create-home --shell /bin/bash "$SANDBOX_USER"
grep -q "^$SANDBOX_USER:" /etc/subuid || echo "$SANDBOX_USER:100000:65536" >> /etc/subuid
grep -q "^$SANDBOX_USER:" /etc/subgid || echo "$SANDBOX_USER:100000:65536" >> /etc/subgid

echo "== 3/6: creating rootless internal network '$NET' =="
sudo -u "$SANDBOX_USER" podman network create --internal "$NET" 2>/dev/null \
  || echo "network '$NET' already exists, reusing"

# Detect subnet + gateway. The inspect format varies between podman
# versions — if detection fails, set the values manually in the configs
# and in ~$SANDBOX_USER/sandbox-env.sh (see README Troubleshooting).
SUBNET=$(sudo -u "$SANDBOX_USER" podman network inspect "$NET" --format '{{range .subnets}}{{.subnet}}{{end}}' 2>/dev/null || true)
GW=$(sudo -u "$SANDBOX_USER" podman network inspect "$NET" --format '{{range .subnets}}{{.gateway}}{{end}}' 2>/dev/null || true)
if [[ -z "$SUBNET" || -z "$GW" ]]; then
  echo "ERROR: could not detect subnet/gateway for network '$NET'." >&2
  echo "Inspect it manually: sudo -u $SANDBOX_USER podman network inspect $NET" >&2
  echo "Then fill in __SANDBOX_SUBNET__ / __SANDBOX_GW__ in the installed" >&2
  echo "configs and create ~$SANDBOX_USER/sandbox-env.sh by hand." >&2
  exit 1
fi
echo "detected: subnet=$SUBNET gateway=$GW"

echo "== 4/6: installing configs (substituting detected values) =="
for f in squid.conf nftables.conf dnsmasq-sandbox.conf; do
  sed -e "s|__SANDBOX_SUBNET__|$SUBNET|g" -e "s|__SANDBOX_GW__|$GW|g" "$f" > "/tmp/$f"
done
install -m 644 /tmp/squid.conf /etc/squid/squid.conf
install -m 644 /tmp/dnsmasq-sandbox.conf /etc/dnsmasq.d/sandbox.conf

# Validate the Squid config before (re)starting the service.
if ! squid -k parse -f /etc/squid/squid.conf >/dev/null 2>&1; then
  echo "WARNING: squid config failed to parse — fix /etc/squid/squid.conf before starting squid" >&2
fi

echo
echo "WARNING: nftables.conf starts with 'flush ruleset' and REPLACES any"
echo "existing firewall on this machine. Only continue on a disposable VM."
read -r -p "Install nftables.conf? [y/N] " ans
ans="${ans:-n}"
if [[ "$ans" =~ ^[Yy]$ ]]; then
  install -m 644 /tmp/nftables.conf /etc/nftables.conf
else
  echo "skipped nftables.conf (the internal network + Squid remain the primary enforcement)"
fi

touch /var/log/dnsmasq-sandbox.log
chmod 644 /var/log/dnsmasq-sandbox.log

echo "== 5/6: enabling services =="
systemctl enable --now nftables 2>/dev/null || true
systemctl enable --now dnsmasq
systemctl enable --now squid

echo "== 6/6: building image '$IMAGE' as user '$SANDBOX_USER' =="
sudo -u "$SANDBOX_USER" podman build -t "$IMAGE" -f Containerfile .

# Runtime: prefer gVisor (runsc) now that code execution is in scope.
# runsc is NOT in Debian's repos — install it per the official guide
# (https://gvisor.dev/docs/user_guide/install/) and re-run setup.sh (or
# edit ~sandbox/sandbox-env.sh) to enable it. Without runsc the kernel
# attack surface is only contained by rootless + cap-drop.
RUNTIME="runc"
if command -v runsc >/dev/null 2>&1; then
  RUNTIME="runsc"
  echo "gVisor (runsc) found — containers will use the runsc runtime"
else
  echo "NOTE: runsc (gVisor) not found — containers will use runc."
  echo "Install gVisor per https://gvisor.dev/docs/user_guide/install/"
  echo "and re-run setup.sh to enable the runsc runtime."
fi

# Env file consumed by run.sh and verify.sh.
cat > "/home/$SANDBOX_USER/sandbox-env.sh" <<EOF
SANDBOX_NET=$NET
SANDBOX_IMAGE=$IMAGE
SANDBOX_GW=$GW
SANDBOX_SUBNET=$SUBNET
SANDBOX_RUNTIME=$RUNTIME
EOF
chown "$SANDBOX_USER:$SANDBOX_USER" "/home/$SANDBOX_USER/sandbox-env.sh"
chmod 600 "/home/$SANDBOX_USER/sandbox-env.sh"

cat <<EOF

Setup complete. Next steps:
  1. Run the verification tests (do not skip):
       sudo -u $SANDBOX_USER $PWD/verify.sh
  2. Analyze a codebase (use a SEPARATE, spending-capped API key):
       sudo -u $SANDBOX_USER MISTRAL_API_KEY=<key> $PWD/run.sh /path/to/code
  3. In another pane, watch for denied egress attempts:
       sudo tail -f /var/log/squid/access.log | grep --line-buffered DENIED

Snapshot the VM now if you want a clean starting point for future runs.
EOF
