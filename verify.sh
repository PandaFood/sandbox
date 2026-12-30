#!/usr/bin/env bash
# verify.sh — host-side wrapper. Run as the dedicated sandbox user:
#   sudo -u sandbox ./verify.sh
# Runs verify-inner.sh inside a throwaway container attached to the
# internal network, then checks the dnsmasq query log on the host.
set -uo pipefail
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

echo "network=$NET image=$IMAGE gateway=$GW runtime=$RUNTIME"
echo

rc=0
podman run --rm \
  --runtime "$RUNTIME" \
  --network "$NET" \
  --dns "$GW" \
  -e GW="$GW" \
  -e HTTPS_PROXY="http://$GW:3128" \
  -e HTTP_PROXY="http://$GW:3128" \
  "$IMAGE" /home/analyst/verify-inner.sh || rc=1

echo
echo "== Test 4: DNS query logged on host =="
if grep -q "dnslog-test" /var/log/dnsmasq-sandbox.log 2>/dev/null; then
  echo "PASS (query found in /var/log/dnsmasq-sandbox.log)"
else
  echo "FAIL (no dnslog-test query in /var/log/dnsmasq-sandbox.log)"
  echo "  check: container --dns points at $GW; dnsmasq listens on $GW; log file is readable"
  rc=1
fi

echo
if [[ $rc -eq 0 ]]; then
  echo "ALL TESTS PASSED"
else
  echo "SOME TESTS FAILED — do not use the sandbox until fixed (see README Troubleshooting)"
fi
exit $rc
