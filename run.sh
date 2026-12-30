#!/usr/bin/env bash
# run.sh — start the agent container. Run as root:
#   sudo ./run.sh /abs/path/to/untrusted-code [work-dir]
#   sudo MISTRAL_API_KEY=<separate-capped-key> ./run.sh /abs/path/to/code
#
# Auth (either/or):
#   - MISTRAL_API_KEY env var (separate, spending-capped key — the safer
#     credential for an environment that executes untrusted-derived code),
#     or a key stored in /etc/sandbox/api-key (root-only, 600), or
#   - OIDC subscription sign-in done once via ./auth-setup.sh; the token
#     persists in the Vibe home dir, which this script mounts when present.
#     See README "Using your subscription (OIDC)" for the tradeoff.
#
# Layout inside the container:
#   /code  — the untrusted repo, bind-mounted READ-ONLY, added via --add-dir
#            (never trusted: any .vibe/ config or hooks inside it are not
#            loaded).
#   /work  — the agent's output, bind-mounted read-write (default
#            /var/lib/sandbox/work). TREAT ITS CONTENTS AS UNTRUSTED.
#   analysis dir (cwd) — clean dir inside the image holding the hardened
#            vibe-config.toml; the only trusted folder.
#
# Containment (execution of untrusted-derived code is in scope):
#   - ROOTFUL podman internal network: container can reach ONLY the host
#     gateway (proxy/DNS); outbound internet is blocked (verified on
#     Debian 13 / podman 5.4). Rootless podman was evaluated and rejected:
#     its containers cannot reach host services at all on Debian.
#   - the workload runs as the image's unprivileged user (analyst, UID
#     1000 -> host UID 1000); cap-drop ALL, no-new-privileges (blocks
#     setuid escalation inside the container), resource limits
#   - runtime: gVisor/runsc when available (SANDBOX_RUNTIME; runc fallback
#     with a warning)
#   - sole egress: host Squid allowlist (api.mistral.ai:443); DNS is
#     log-and-refuse on the host
#   - ephemeral container filesystem (--rm)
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
PIDS="${SANDBOX_PIDS:-512}"
MEM="${SANDBOX_MEM:-4g}"
CPUS="${SANDBOX_CPUS:-2}"
WORK_DIR="${2:-${SANDBOX_WORK_DIR:-/var/lib/sandbox/work}}"
VIBE_HOME_DIR="${SANDBOX_VIBE_HOME_DIR:-/var/lib/sandbox/vibe-home}"

CODE_DIR="${1:?usage: $0 /absolute/path/to/untrusted-code [work-dir]}"
CODE_DIR="$(realpath "$CODE_DIR")"
[[ -d "$CODE_DIR" ]] || { echo "not a directory: $CODE_DIR" >&2; exit 1; }
# If the work dir doesn't exist yet, create it owned by the container user
# (this script runs as root; without the chown the agent couldn't write).
if [[ ! -d "$WORK_DIR" ]]; then
  mkdir -p "$WORK_DIR"
  chown "${SANDBOX_UID:-1000}:${SANDBOX_UID:-1000}" "$WORK_DIR"
fi

# Auth: pass the API key through only if provided (env or root-only file).
AUTH_ENV=()
if [[ -n "${MISTRAL_API_KEY:-}" ]]; then
  AUTH_ENV=(-e MISTRAL_API_KEY)
elif [[ -f /etc/sandbox/api-key ]]; then
  AUTH_ENV=(-e MISTRAL_API_KEY="$(cat /etc/sandbox/api-key)")
fi

# Persistent Vibe home (holds OIDC tokens or a stored API key). Mounted
# when present so sign-in survives container restarts. DELETE IT ON
# TEARDOWN — it holds credentials.
VIBE_HOME_ARGS=()
if [[ -d "$VIBE_HOME_DIR" ]]; then
  VIBE_HOME_ARGS=(-v "$VIBE_HOME_DIR:/home/analyst/.vibe:rw")
  echo "vibe home: $VIBE_HOME_DIR -> /home/analyst/.vibe (persistent, HOLDS CREDENTIALS)"
fi

if [[ "$RUNTIME" == "runsc" ]] && ! command -v runsc >/dev/null 2>&1; then
  echo "WARNING: runsc not found — falling back (kernel attack surface NOT gVisor-contained)" >&2
  for rt in crun runc; do command -v "$rt" >/dev/null 2>&1 && RUNTIME="$rt" && break; done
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
