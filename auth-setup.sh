#!/usr/bin/env bash
# auth-setup.sh — one-time interactive sign-in for the sandbox agent.
# Run as the dedicated sandbox user:
#   sudo -u sandbox ./auth-setup.sh
#
# Two auth options in the wizard:
#   1. OIDC subscription sign-in — choose the device-code option, open the
#      printed URL in any browser (your phone works), enter the code.
#      Requires console.mistral.ai to be allowlisted in squid.conf
#      (commented "acl oidc" example provided) and Squid reloaded.
#      VERIFY at build time: watch /var/log/squid/access.log during
#      sign-in for DENIED entries and allowlist any additional hosts.
#   2. API key — choose the API-key option and paste a SEPARATE,
#      spending-capped key (stored in the persistent Vibe home).
#
# The Vibe home persists at ~/vibe-home on the host (mounted as the
# container's ~/.vibe), so the sign-in survives container restarts and is
# picked up automatically by run.sh.
#
# SECURITY NOTE: the persistent Vibe home HOLDS CREDENTIALS (OIDC refresh
# token or API key). Anything inside the sandbox — an injected agent or
# executed code — can read them. A refresh token's blast radius is your
# subscription until expiry/revocation, and local logout may not revoke it
# server-side. Prefer a capped API key or a separate subscription account;
# delete ~/vibe-home on teardown. See README "Using your subscription
# (OIDC) instead of an API key".
set -euo pipefail
cd "$(dirname "$0")"

[[ -f "$HOME/sandbox-env.sh" ]] && source "$HOME/sandbox-env.sh"

# Rootless podman needs XDG_RUNTIME_DIR, which `sudo -u` does not set.
if [[ -z "${XDG_RUNTIME_DIR:-}" && -d "/run/user/$(id -u)" ]]; then
  export XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi

NET="${SANDBOX_NET:-sandbox-net}"
IMAGE="${SANDBOX_IMAGE:-vibe-sandbox}"
GW="${SANDBOX_GW:?sandbox-env.sh not found — run setup.sh first (or set SANDBOX_GW)}"
RUNTIME="${SANDBOX_RUNTIME:-runc}"
VIBE_HOME_HOST="${SANDBOX_VIBE_HOME_HOST:-$HOME/vibe-home}"
mkdir -p "$VIBE_HOME_HOST"
chmod 700 "$VIBE_HOME_HOST"

echo "Vibe home persists at: $VIBE_HOME_HOST (holds credentials — delete on teardown)"
exec podman run --rm -it \
  --runtime "$RUNTIME" \
  --network "$NET" \
  --dns "$GW" \
  --cap-drop ALL \
  --security-opt no-new-privileges \
  --pids-limit "${SANDBOX_PIDS:-512}" \
  --memory "${SANDBOX_MEM:-4g}" \
  --cpus "${SANDBOX_CPUS:-2}" \
  -e VIBE_TOKEN_STORE=file \
  -e VIBE_CLI_OIDC_FLOW=device \
  -e HTTPS_PROXY="http://$GW:3128" \
  -e HTTP_PROXY="http://$GW:3128" \
  -e NO_PROXY="" \
  -v "$VIBE_HOME_HOST:/home/analyst/.vibe:rw" \
  -w /home/analyst/analysis \
  "$IMAGE" \
  vibe --setup
