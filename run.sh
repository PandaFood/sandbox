#!/usr/bin/env bash
# run.sh — start the analysis container. Run as the dedicated sandbox user:
#   sudo -u sandbox ./run.sh /abs/path/to/untrusted-code [work-dir]
#   sudo -u sandbox MISTRAL_API_KEY=<separate-capped-key> ./run.sh /abs/path/to/code
#
# Auth (either/or):
#   - MISTRAL_API_KEY env var (separate, spending-capped key — the safer
#     credential for an environment that executes untrusted-derived code), or
#   - OIDC subscription sign-in done once via ./auth-setup.sh; the token
#     persists in ~/vibe-home, which this script mounts automatically when
#     present. See README "Using your subscription (OIDC)" for the credential
#     tradeoff (a refresh token is stealable from inside the sandbox).
#
# Layout inside the container:
#   /code  — the untrusted repo, bind-mounted READ-ONLY, added via --add-dir
#            (never trusted: any .vibe/ config or hooks inside it are not
#            loaded). The agent reads it but must not execute from it.
#   /work  — the agent's output, bind-mounted read-write from a
#            host dir (default: ~/work), added via --add-dir. TREAT ITS
#            CONTENTS AS UNTRUSTED: prompt injection can launder malicious
#            logic through the agent's output.
#   analysis dir (cwd) — clean dir inside the image holding the hardened
#            vibe-config.toml; the only trusted folder.
#
# Containment (execution of untrusted-derived code is in scope):
#   - runtime: gVisor/runsc when available (SANDBOX_RUNTIME, set by
#     setup.sh; falls back to runc with a warning)
#   - rootless podman as the dedicated user, cap-drop ALL,
#     no-new-privileges, resource limits (pids/memory/cpus)
#   - network: internal podman network only; sole egress is the host
#     Squid allowlist (api.mistral.ai:443); DNS is log-and-refuse
#   - ephemeral container filesystem (--rm)
set -euo pipefail
cd "$(dirname "$0")"

[[ -f "$HOME/sandbox-env.sh" ]] && source "$HOME/sandbox-env.sh"

# Rootless podman needs XDG_RUNTIME_DIR, which `sudo -u` does not set.
# setup.sh creates /run/user/<uid> with correct ownership — export it here
# when present so `sudo -u sandbox ./run.sh` works.
if [[ -z "${XDG_RUNTIME_DIR:-}" && -d "/run/user/$(id -u)" ]]; then
  export XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi

NET="${SANDBOX_NET:-sandbox-net}"
IMAGE="${SANDBOX_IMAGE:-vibe-sandbox}"
GW="${SANDBOX_GW:?sandbox-env.sh not found — run setup.sh first (or set SANDBOX_GW)}"
RUNTIME="${SANDBOX_RUNTIME:-runc}"
PIDS="${SANDBOX_PIDS:-512}"
MEM="${SANDBOX_MEM:-4g}"
CPUS="${SANDBOX_CPUS:-2}"

CODE_DIR="${1:?usage: $0 /absolute/path/to/untrusted-code [work-dir]}"
CODE_DIR="$(realpath "$CODE_DIR")"
[[ -d "$CODE_DIR" ]] || { echo "not a directory: $CODE_DIR" >&2; exit 1; }
WORK_DIR="$(realpath "${2:-$HOME/work}")"
mkdir -p "$WORK_DIR"

# Auth: pass the API key through only if set; otherwise rely on the OIDC
# sign-in persisted in the Vibe home mounted below.
AUTH_ENV=()
if [[ -n "${MISTRAL_API_KEY:-}" ]]; then
  AUTH_ENV=(-e MISTRAL_API_KEY)
fi

# Persistent Vibe home (holds OIDC tokens or a stored API key). Created by
# auth-setup.sh; mounted automatically when present so sign-in survives
# container restarts. DELETE IT ON TEARDOWN — it holds credentials.
# Note: files inside may appear owned by subuids on the host (rootless
# user-namespace mapping); manage them via the container or sudo.
VIBE_HOME_HOST="${SANDBOX_VIBE_HOME_HOST:-$HOME/vibe-home}"
VIBE_HOME_ARGS=()
if [[ -d "$VIBE_HOME_HOST" ]]; then
  VIBE_HOME_ARGS=(-v "$VIBE_HOME_HOST:/home/analyst/.vibe:rw")
  echo "vibe home: $VIBE_HOME_HOST -> /home/analyst/.vibe (persistent, HOLDS CREDENTIALS)"
fi

if [[ "$RUNTIME" == "runsc" ]] && ! command -v runsc >/dev/null 2>&1; then
  echo "WARNING: runsc not found — falling back to runc (kernel attack surface NOT gVisor-contained)" >&2
  RUNTIME="runc"
fi

echo "code:  $CODE_DIR -> /code (read-only, untrusted, never trusted)"
echo "work:  $WORK_DIR -> /work (read-write, agent output — treat as untrusted)"
echo "runtime: $RUNTIME | limits: pids=$PIDS mem=$MEM cpus=$CPUS"
exec podman run --rm -it \
  --runtime "$RUNTIME" \
  --network "$NET" \
  --dns "$GW" \
  --cap-drop ALL \
  --security-opt no-new-privileges \
  --pids-limit "$PIDS" \
  --memory "$MEM" \
  --cpus "$CPUS" \
  "${AUTH_ENV[@]}" \
  -e HTTPS_PROXY="http://$GW:3128" \
  -e HTTP_PROXY="http://$GW:3128" \
  -e NO_PROXY="" \
  -v "$CODE_DIR:/code:ro" \
  -v "$WORK_DIR:/work:rw" \
  "${VIBE_HOME_ARGS[@]}" \
  -w /home/analyst/analysis \
  "$IMAGE" \
  vibe --trust --add-dir /code --add-dir /work
