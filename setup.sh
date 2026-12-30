#!/usr/bin/env bash
# setup.sh — run ONCE as root on the disposable Debian VM:
#   sudo ./setup.sh
#
# Installs and configures: rootless podman (dedicated user), Squid
# allowlist proxy, dnsmasq (log-and-refuse DNS), nftables (defense in
# depth). Creates the internal podman network with an explicit
# subnet/gateway (deterministic — no detection needed on fresh setups),
# substitutes the values into the config templates, and builds the image.
#
# WARNING: nftables.conf starts with "flush ruleset" — it REPLACES any
# existing firewall configuration on this machine. Only run this on a
# disposable VM. You will be asked to confirm before it is installed.
set -euo pipefail
cd "$(dirname "$0")"

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
NET="${SANDBOX_NET:-sandbox-net}"
IMAGE="${SANDBOX_IMAGE:-vibe-sandbox}"
SUBNET="${SANDBOX_SUBNET:-10.89.0.0/24}"
GW="${SANDBOX_GW:-10.89.0.1}"

# --- rootless podman helper -------------------------------------------------
# Rootless podman requires XDG_RUNTIME_DIR, which `sudo -u` does NOT set up
# (sudo resets the environment). Ensure /run/user/<uid> exists with correct
# ownership and pass XDG_RUNTIME_DIR explicitly. Without this, every
# rootless podman command fails silently.
as_sandbox() {
  local uid
  uid=$(id -u "$SANDBOX_USER")
  if [[ ! -d "/run/user/$uid" ]]; then
    mkdir -p "/run/user/$uid"
    chown "$SANDBOX_USER:$SANDBOX_USER" "/run/user/$uid"
    chmod 700 "/run/user/$uid"
  fi
  sudo -u "$SANDBOX_USER" XDG_RUNTIME_DIR="/run/user/$uid" "$@"
}

echo "== 1/6: installing packages =="
apt-get update
apt-get install -y podman uidmap squid dnsmasq nftables curl ca-certificates python3
# NOTE: uv is installed inside the image via pip (it is not packaged in
# Debian trixie) — see Containerfile.

echo "== 2/6: creating dedicated user '$SANDBOX_USER' =="
id "$SANDBOX_USER" &>/dev/null || useradd --create-home --shell /bin/bash "$SANDBOX_USER"
grep -q "^$SANDBOX_USER:" /etc/subuid || echo "$SANDBOX_USER:100000:65536" >> /etc/subuid
grep -q "^$SANDBOX_USER:" /etc/subgid || echo "$SANDBOX_USER:100000:65536" >> /etc/subgid
# Linger gives the sandbox user a systemd session at boot: proper cgroup
# delegation (so --pids-limit/--memory/--cpus are actually enforced) and a
# stable XDG_RUNTIME_DIR for rootless podman.
loginctl enable-linger "$SANDBOX_USER" 2>/dev/null || true

echo "== 3/6: internal podman network '$NET' (subnet $SUBNET, gateway $GW) =="
if as_sandbox podman network inspect "$NET" >/dev/null 2>&1; then
  echo "network '$NET' already exists — detecting its actual subnet/gateway"
  # Detection is best-effort across podman versions: JSON parse via python3,
  # then a grep fallback. Do not rely on `inspect --format` templates — the
  # output shape varies between podman versions.
  DETECTED=""
  if command -v python3 >/dev/null 2>&1; then
    DETECTED=$(as_sandbox podman network inspect "$NET" 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
nets = d if isinstance(d, list) else [d]
subnets = nets[0].get("subnets") or []
if subnets:
    print(subnets[0]["subnet"], subnets[0]["gateway"])
' 2>/dev/null || true)
  fi
  if [[ -z "$DETECTED" ]]; then
    JSON=$(as_sandbox podman network inspect "$NET" 2>/dev/null || true)
    S=$(grep -oP '"subnet"\s*:\s*"\K[^"]+' <<<"$JSON" | head -1 || true)
    G=$(grep -oP '"gateway"\s*:\s*"\K[^"]+' <<<"$JSON" | head -1 || true)
    [[ -n "$S" && -n "$G" ]] && DETECTED="$S $G"
  fi
  if [[ -z "$DETECTED" ]]; then
    echo "ERROR: could not detect subnet/gateway of existing network '$NET'." >&2
    echo "The network may be in a broken state from a previous failed run." >&2
    echo "Remedy: remove it and re-run setup.sh:" >&2
    echo "  uid=\$(id -u $SANDBOX_USER); sudo -u $SANDBOX_USER XDG_RUNTIME_DIR=/run/user/\$uid podman network rm $NET" >&2
    echo "  sudo ./setup.sh" >&2
    echo "Or inspect manually: sudo -u $SANDBOX_USER XDG_RUNTIME_DIR=/run/user/\$(id -u $SANDBOX_USER) podman network inspect $NET" >&2
    exit 1
  fi
  read -r SUBNET GW <<<"$DETECTED"
  echo "detected: subnet=$SUBNET gateway=$GW"
else
  as_sandbox podman network create --internal --subnet "$SUBNET" --gateway "$GW" "$NET"
  echo "created: subnet=$SUBNET gateway=$GW"
fi

echo "== 4/6: installing configs (substituting subnet/gateway) =="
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
as_sandbox podman build -t "$IMAGE" -f Containerfile .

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

# Env file consumed by run.sh, verify.sh and auth-setup.sh.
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
  2. One-time sign-in (OIDC subscription or API key), optional:
       sudo -u $SANDBOX_USER $PWD/auth-setup.sh
  3. Work with a codebase (separate, capped API key, or OIDC from step 2):
       sudo -u $SANDBOX_USER MISTRAL_API_KEY=<key> $PWD/run.sh /path/to/code
  4. In another pane, watch for denied egress attempts:
       sudo tail -f /var/log/squid/access.log | grep --line-buffered DENIED

If rootless podman commands fail with XDG_RUNTIME_DIR errors, log in as the
sandbox user once (su - $SANDBOX_USER) or re-run setup.sh — it creates
/run/user/<uid> with correct ownership.

Snapshot the VM now if you want a clean starting point for future runs.
EOF
