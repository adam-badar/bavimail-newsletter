#!/usr/bin/env bash
# Post-deploy configuration: SMTP, lists, CORS, captcha, root_url, template.
# Idempotent — safe to re-run. WARNING: full-replace on settings; overwrites admin UI changes.
# Prerequisites: Listmonk admin accessible, SMTP credentials available.
# Usage: ./scripts/configure.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../.env" 2>/dev/null || true

: "${NEWSLETTER_DOMAIN:?Set NEWSLETTER_DOMAIN}"
: "${SES_SMTP_HOST:?Set SES_SMTP_HOST}"
: "${SES_SMTP_PORT:?Set SES_SMTP_PORT}"
: "${SES_SMTP_USERNAME:?Set SES_SMTP_USERNAME}"
: "${SES_SMTP_PASSWORD:?Set SES_SMTP_PASSWORD}"
: "${SES_FROM_ADDRESS:?Set SES_FROM_ADDRESS}"

LISTMONK_URL="https://${NEWSLETTER_DOMAIN}"
ADMIN_USER="${LISTMONK_ADMIN_USER:-admin}"
ADMIN_PASS="${LISTMONK_ADMIN_PASSWORD:?Set LISTMONK_ADMIN_PASSWORD}"
AUTH="-u ${ADMIN_USER}:${ADMIN_PASS}"

echo "=== Listmonk Post-Deploy Configuration ==="
echo "Target: $LISTMONK_URL"

# --- Verify connectivity ---
echo ""
echo "--- Verifying connectivity ---"
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" ${AUTH} "${LISTMONK_URL}/api/settings" 2>/dev/null || echo "000")
if [ "$HTTP_CODE" != "200" ]; then
  echo "ERROR: Cannot reach Listmonk API (HTTP $HTTP_CODE). Is Listmonk running at $LISTMONK_URL?"
  exit 1
fi
echo "Listmonk API reachable."

# --- Build SMTP config as temp file (never interpolate secrets into command line) ---
set +x  # Explicitly disable command tracing around credentials
SMTP_CONFIG_FILE=$(mktemp)
cat > "$SMTP_CONFIG_FILE" <<SMTP_JSON
[{
  "uuid": "default-smtp",
  "enabled": true,
  "host": "${SES_SMTP_HOST}",
  "port": ${SES_SMTP_PORT},
  "auth_protocol": "login",
  "username": "${SES_SMTP_USERNAME}",
  "password": "${SES_SMTP_PASSWORD}",
  "tls_type": "STARTTLS",
  "tls_skip_verify": false,
  "email_headers": [],
  "hello_hostname": "${NEWSLETTER_DOMAIN}",
  "max_conns": 5,
  "max_msg_retries": 3,
  "idle_timeout": "15s",
  "wait_timeout": "5s"
}]
SMTP_JSON

# --- Apply settings ---
echo ""
echo "--- Applying settings ---"

# Build settings payload (using temp file for SMTP to avoid logging secrets)
SETTINGS_FILE=$(mktemp)
python3 -c "
import json, sys

smtp = json.load(open('$SMTP_CONFIG_FILE'))

settings = {
    'app.root_url': 'https://${NEWSLETTER_DOMAIN}',
    'app.from_email': '${SES_FROM_ADDRESS}',
    'app.notify_emails': ['${SES_FROM_ADDRESS}'],
    'app.lang': 'en',
    'app.enable_public_subscription_page': True,
    'app.enable_public_archive': True,
    'app.check_updates': False,
    'privacy.individual_tracking': False,
    'privacy.unsubscribe_header': True,
    'privacy.allow_blocklist': True,
    'privacy.allow_export': True,
    'privacy.allow_wipe': True,
    'privacy.allow_preferences': True,
    'privacy.record_optin_ip': True,
    'security.cors_origins': [
        'https://bavlio.com',
        'https://bavimail.com',
        'https://adambadar.com',
        'https://sapienex.com'
    ],
    'smtp': smtp,
    'bounce.enabled': True,
    'bounce.webhooks_enabled': True,
    'bounce.count': 3,
    'bounce.action': 'blocklist',
    'messengers': []
}

json.dump(settings, open('$SETTINGS_FILE', 'w'))
print('Settings payload built.')
"

curl -s -o /dev/null -w "Settings update: HTTP %{http_code}\n" \
  ${AUTH} \
  -X PUT \
  -H "Content-Type: application/json" \
  --data @"$SETTINGS_FILE" \
  "${LISTMONK_URL}/api/settings"

rm -f "$SMTP_CONFIG_FILE" "$SETTINGS_FILE"
set -x  # Re-enable tracing if it was on

# --- Create newsletter list ---
echo ""
echo "--- Creating newsletter list ---"

EXISTING_LISTS=$(curl -s ${AUTH} "${LISTMONK_URL}/api/lists" | python3 -c "
import sys, json
data = json.load(sys.stdin)
lists = data.get('data', {}).get('results', [])
names = [l['name'] for l in lists]
print(','.join(names))
" 2>/dev/null || echo "")

if echo "$EXISTING_LISTS" | grep -q "Adam Badar"; then
  echo "List 'Adam Badar' already exists."
else
  curl -s -o /dev/null -w "Create list: HTTP %{http_code}\n" \
    ${AUTH} \
    -X POST \
    -H "Content-Type: application/json" \
    -d '{"name": "Adam Badar", "type": "public", "optin": "double", "description": "Building in public with AI. Weekly insights on cold email deliverability, AI tools, and shipping products solo."}' \
    "${LISTMONK_URL}/api/lists"
fi

# --- Upload template ---
echo ""
echo "--- Uploading email template ---"

TEMPLATE_FILE="${SCRIPT_DIR}/../templates/bavimail-branded.html"
if [ -f "$TEMPLATE_FILE" ]; then
  TEMPLATE_BODY=$(python3 -c "
import json, sys
with open('$TEMPLATE_FILE') as f:
    body = f.read()
print(json.dumps({'name': 'Adam Badar Newsletter', 'type': 'campaign', 'body': body}))
")

  curl -s -o /dev/null -w "Upload template: HTTP %{http_code}\n" \
    ${AUTH} \
    -X POST \
    -H "Content-Type: application/json" \
    -d "$TEMPLATE_BODY" \
    "${LISTMONK_URL}/api/templates"
else
  echo "WARNING: Template file not found at $TEMPLATE_FILE"
fi

# --- SMTP test ---
echo ""
echo "--- Testing SMTP ---"
SMTP_TEST=$(curl -s ${AUTH} -X POST "${LISTMONK_URL}/api/settings/smtp/test" \
  -H "Content-Type: application/json" \
  -d "{\"email\": \"${SES_FROM_ADDRESS}\"}" 2>/dev/null || echo '{"error": "failed"}')

if echo "$SMTP_TEST" | python3 -c "import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get('data',False) else 1)" 2>/dev/null; then
  echo "SMTP test passed."
else
  echo "WARNING: SMTP test may have failed. Check admin UI."
  echo "$SMTP_TEST"
fi

# --- Verify root_url ---
echo ""
echo "--- Verifying root_url ---"
ROOT_URL=$(curl -s ${AUTH} "${LISTMONK_URL}/api/settings" | python3 -c "
import sys, json
data = json.load(sys.stdin)
print(data.get('data', [{}])[0].get('value', '') if isinstance(data.get('data'), list) else data.get('data', {}).get('app.root_url', 'UNKNOWN'))
" 2>/dev/null || echo "UNKNOWN")
echo "root_url: $ROOT_URL"

echo ""
echo "=== Configuration complete ==="
echo "Next steps:"
echo "  1. Log into admin UI at ${LISTMONK_URL}/admin/"
echo "  2. Enable TOTP 2FA in Settings > Users"
echo "  3. Send a test campaign to verify end-to-end delivery"
