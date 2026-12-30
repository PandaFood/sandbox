#!/usr/bin/env bash
# verify-inner.sh — runs INSIDE a throwaway sandbox container (baked into
# the image at /home/analyst/verify-inner.sh). Executes egress tests 1-3
# and triggers the DNS query for test 4 (checked host-side by verify.sh).
#
# Required env: GW (host address running Squid/dnsmasq), HTTPS_PROXY and
# HTTP_PROXY pointing at http://$GW:3128 (set by verify.sh).
set -u

GW="${GW:?GW env var required}"
PROXY="http://$GW:3128"
fail=0

echo "== Test 1: proxied api.mistral.ai reachable =="
# Any HTTP response means the CONNECT tunnel worked. 000 = connection
# failure; 403 = the proxy itself denied it (allowlist broken).
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 -x "$PROXY" https://api.mistral.ai/ 2>/dev/null)
if [[ -n "$code" && "$code" != "000" && "$code" != "403" ]]; then
  echo "PASS (HTTP $code via proxy)"
else
  echo "FAIL (got ${code:-no response} — check proxy address and allowlist)"
  fail=1
fi

echo "== Test 2: direct internet blocked =="
# --noproxy '*' bypasses the proxy env vars: this must NOT work.
if curl -sS -o /dev/null --max-time 10 --noproxy '*' https://example.com/ 2>/dev/null; then
  echo "FAIL (direct egress works — the design is void; stop and fix before proceeding)"
  fail=1
else
  echo "PASS (direct connection failed as expected)"
fi

echo "== Test 3: proxied non-allowlisted domain denied =="
# When Squid refuses a CONNECT tunnel, curl exits non-zero (56) and reports
# http_code 000 — it never receives a response from the destination. A real
# response (200/301/...) would mean the allowlist is broken. Plain-HTTP
# proxying may surface 403 directly; accept both refusal shapes.
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -x "$PROXY" https://example.com/ 2>/dev/null)
rc=$?
if [[ "$code" == "000" || "$code" == "403" ]]; then
  echo "PASS (tunnel refused: curl rc=$rc http_code=$code — confirm TCP_DENIED in Squid's access log)"
else
  echo "FAIL (got HTTP $code from example.com through the proxy — allowlist broken?)"
  fail=1
fi

echo "== Test 4 trigger: unique DNS query (verified host-side) =="
# --noproxy '*' so the container itself resolves via its --dns server
# (host dnsmasq), which logs the query. The connection will fail; the
# query log entry is what matters.
name="dnslog-test-$$.invalid"
curl -sS -o /dev/null --max-time 5 --noproxy '*' "http://$name/" 2>/dev/null
echo "triggered lookup of $name"

echo "== Test 4b: DNS resolution refused (log-and-refuse) =="
# dnsmasq must have NO upstream: queries are logged then REFUSED. If a
# real domain resolves, there is a DNS exfiltration channel open.
if getent hosts example.com >/dev/null 2>&1; then
  echo "FAIL (example.com resolved — dnsmasq has an upstream; DNS exfil channel open)"
  fail=1
else
  echo "PASS (resolution refused as expected; query still logged host-side)"
fi

exit $fail
