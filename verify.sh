#!/usr/bin/env bash
# verify.sh — host-side wrapper. Run as root:
#   sudo ./verify.sh
# Runs verify-inner.sh inside a throwaway container attached to the
# internal network (same runtime as run.sh), then checks the dnsmasq
# query log on the host.
set -uo pipefail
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
echo "== Test 3 (host-side confirmation): denial logged in Squid =="
if grep -q "TCP_DENIED" /var/log/squid/access.log 2>/dev/null; then
  echo "PASS (TCP_DENIED present in /var/log/squid/access.log)"
else
  echo "FAIL (no TCP_DENIED in /var/log/squid/access.log)"
  rc=1
fi

echo
echo "== Test 4: DNS query logged on host =="
if grep -q "dnslog-test" /var/log/dnsmasq-sandbox.log 2>/dev/null; then
  echo "PASS (query found in /var/log/dnsmasq-sandbox.log)"
else
  echo "FAIL (no dnslog-test query in /var/log/dnsmasq-sandbox.log)"
  echo "  check: container --dns points at $GW; dnsmasq running with the sandbox conf; conf-dir enabled"
  rc=1
fi

echo
if [[ $rc -eq 0 ]]; then
  echo "ALL TESTS PASSED"
else
  echo "SOME TESTS FAILED — do not use the sandbox until fixed (see README Troubleshooting)"
fi
exit $rc
