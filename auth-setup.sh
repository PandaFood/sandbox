#!/usr/bin/env bash
# auth-setup.sh — one-time interactive sign-in for the sandbox agent.
# Run as root:
#   sudo ./auth-setup.sh
#
# Two auth options in the wizard:
#   1. OIDC subscription sign-in — choose the device-code option, open the
#      printed URL in any browser (your phone works), enter the code.
#      Requires console.mistral.ai to be allowlisted in squid.conf
#      (commented "acl oidc" example provided) and Squid restarted.
#      VERIFY at build time: watch /var/log/squid/access.log during
#      sign-in for DENIED entries and allowlist any additional hosts.
#   2. API key — choose the API-key option and paste a SEPARATE,
#      spending-capped key (stored in the persistent Vibe home).
#      Alternatively: echo <key> | sudo tee /etc/sandbox/api-key (600)
#      and run.sh picks it up automatically.
#
# The Vibe home persists at /var/lib/sandbox/vibe-home (mounted as the
# container's ~/.vibe), so the sign-in survives container restarts and is
# picked up automatically by run.sh.
#
# SECURITY NOTE: the persistent Vibe home HOLDS CREDENTIALS (OIDC refresh
# token or API key). Anything inside the sandbox — an injected agent or
# executed code — can read them. A refresh token's blast radius is your
# subscription until expiry/revocation, and local logout may not revoke it
# server-side. Prefer a capped API key or a separate subscription account;
# delete the Vibe home dir on teardown. See README "Using your
# subscription (OIDC) instead of an API key".
set -euo pipefail
cd "$(dirname "$0")"

ENV_FILE="${SANDBOX_ENV_FILE:-/etc/sandbox/sandbox-env.sh}"
[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"
NET="${SANDBOX_NET:-sandbox-net}"
IMAGE="${SANDBOX_IMAGE:-vibe-sandbox}"
GW="${SANDBOX_GW:?sandbox-env.sh not found — run setup.sh first (or set SANDBOX_GW)}"
if [[ -z "${SANDBOX_RUNTIME:-}" ]]; then
  for rt in runsc crun runc; do command -v "$rt" >/dev/null 2>&1 && SANDBOX_RUNTIME="$rt" && break; done
fi
RUNTIME="${SANDBOX_RUNTIME:-runc}"
VIBE_HOME_DIR="${SANDBOX_VIBE_HOME_DIR:-/var/lib/sandbox/vibe-home}"
mkdir -p "$VIBE_HOME_DIR"

echo "Vibe home persists at: $VIBE_HOME_DIR (holds credentials — delete on teardown)"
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
  -v "$VIBE_HOME_DIR:/home/analyst/.vibe:rw" \
  -w /home/analyst/analysis \
  "$IMAGE" \
  vibe --setup
