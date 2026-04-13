#!/usr/bin/env bash
# Post-deploy smoke test. Runs in CI and locally.
# Usage: ./scripts/smoke-test.sh [newsletter.adambadar.com]
set -euo pipefail

DOMAIN="${1:-${NEWSLETTER_DOMAIN:-newsletter.adambadar.com}}"
BASE_URL="https://${DOMAIN}"
PASS=0
FAIL=0
WARN=0

check() {
  local name="$1"
  local result="$2"
  if [ "$result" = "ok" ]; then
    echo "  PASS: $name"
    PASS=$((PASS + 1))
  elif [ "$result" = "warn" ]; then
    echo "  WARN: $name"
    WARN=$((WARN + 1))
  else
    echo "  FAIL: $name — $result"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== Smoke Test: $BASE_URL ==="
echo ""

# --- 1. HTTPS reachability (with retry for edge cert provisioning) ---
echo "--- HTTPS Reachability ---"
MAX_RETRIES=20
RETRY_DELAY=15
for i in $(seq 1 $MAX_RETRIES); do
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "${BASE_URL}/" 2>/dev/null || echo "000")
  if [ "$HTTP_CODE" = "200" ] || [ "$HTTP_CODE" = "302" ] || [ "$HTTP_CODE" = "403" ]; then
    break
  fi
  if [ "$i" -lt "$MAX_RETRIES" ]; then
    echo "  Attempt $i/$MAX_RETRIES: HTTP $HTTP_CODE — retrying in ${RETRY_DELAY}s..."
    sleep "$RETRY_DELAY"
  fi
done
if [ "$HTTP_CODE" = "200" ] || [ "$HTTP_CODE" = "302" ] || [ "$HTTP_CODE" = "403" ]; then
  check "HTTPS reachable (HTTP $HTTP_CODE)" "ok"
else
  check "HTTPS reachable" "Got HTTP $HTTP_CODE after $MAX_RETRIES attempts"
fi

# --- 2. TLS certificate valid ---
echo ""
echo "--- TLS Certificate ---"
TLS_ISSUER=$(curl -sv "https://${DOMAIN}/" 2>&1 | grep "issuer:" | head -1 || echo "unknown")
if echo "$TLS_ISSUER" | grep -qi "cloudflare\|lets.encrypt\|digicert"; then
  check "TLS certificate valid" "ok"
else
  check "TLS certificate" "Issuer: $TLS_ISSUER"
fi

# --- 3. DNS resolution ---
echo ""
echo "--- DNS ---"
DNS_RESULT=$(dig +short "$DOMAIN" 2>/dev/null | head -1 || echo "NXDOMAIN")
if [ -n "$DNS_RESULT" ] && [ "$DNS_RESULT" != "NXDOMAIN" ]; then
  check "DNS resolves ($DNS_RESULT)" "ok"
else
  check "DNS resolution" "NXDOMAIN"
fi

# --- 4. Public signup API (not gated by Cloudflare Access) ---
echo ""
echo "--- Public API ---"
PUBLIC_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "${BASE_URL}/api/public/lists" 2>/dev/null || echo "000")
if [ "$PUBLIC_CODE" = "200" ]; then
  check "Public API /api/public/lists accessible" "ok"
else
  check "Public API accessible" "HTTP $PUBLIC_CODE (should be 200)"
fi

# --- 5. Webhook endpoint (not gated by Cloudflare Access) ---
echo ""
echo "--- Webhook Endpoint ---"
# POST with empty body — Listmonk should reject with app-level error, NOT Cloudflare Access redirect
WEBHOOK_RESPONSE=$(curl -s -w "\n%{http_code}" -X POST \
  -H "Content-Type: application/json" \
  -d '{}' \
  --max-time 10 \
  "${BASE_URL}/webhooks/service/ses" 2>/dev/null || echo -e "\n000")
WEBHOOK_CODE=$(echo "$WEBHOOK_RESPONSE" | tail -1)
WEBHOOK_BODY=$(echo "$WEBHOOK_RESPONSE" | head -n -1)

# Should be 400/403/405 from Listmonk (app-level), NOT 302 from Cloudflare Access
if [ "$WEBHOOK_CODE" = "302" ] || echo "$WEBHOOK_BODY" | grep -qi "cloudflare\|access"; then
  check "Webhook not behind Access gate" "HTTP $WEBHOOK_CODE — appears to be Access-gated"
elif [ "$WEBHOOK_CODE" = "400" ] || [ "$WEBHOOK_CODE" = "403" ] || [ "$WEBHOOK_CODE" = "405" ] || [ "$WEBHOOK_CODE" = "500" ]; then
  check "Webhook endpoint (app-level $WEBHOOK_CODE)" "ok"
else
  check "Webhook endpoint" "Unexpected HTTP $WEBHOOK_CODE"
fi

# --- 6. Admin gated by Cloudflare Access ---
echo ""
echo "--- Admin Access Control ---"
ADMIN_CODE=$(curl -s -o /dev/null -w "%{http_code}" -L --max-time 10 "${BASE_URL}/admin/" 2>/dev/null || echo "000")
# Should redirect to Cloudflare Access (302/403) when not authenticated
if [ "$ADMIN_CODE" = "302" ] || [ "$ADMIN_CODE" = "403" ]; then
  check "Admin behind Cloudflare Access (HTTP $ADMIN_CODE)" "ok"
elif [ "$ADMIN_CODE" = "200" ]; then
  check "Admin access control" "warn"
  echo "    Admin UI accessible without Cloudflare Access — may be expected during initial setup"
else
  check "Admin access control" "HTTP $ADMIN_CODE"
fi

# --- Summary ---
echo ""
echo "=== Results ==="
echo "  PASS: $PASS | FAIL: $FAIL | WARN: $WARN"
echo ""

if [ "$FAIL" -gt 0 ]; then
  echo "SMOKE TEST FAILED"
  exit 1
else
  echo "SMOKE TEST PASSED"
  exit 0
fi
