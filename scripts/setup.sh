#!/usr/bin/env bash
# One-time infrastructure setup for Listmonk newsletter deployment.
# Prerequisites: az CLI (logged in), aws CLI (configured), cloudflare API token
# Usage: ./scripts/setup.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../.env" 2>/dev/null || true

# --- Validation ---
: "${AZURE_RESOURCE_GROUP:?Set AZURE_RESOURCE_GROUP}"
: "${AZURE_CONTAINER_APP_NAME:?Set AZURE_CONTAINER_APP_NAME}"
: "${AZURE_CONTAINER_APP_ENV:?Set AZURE_CONTAINER_APP_ENV}"
: "${NEWSLETTER_DOMAIN:?Set NEWSLETTER_DOMAIN}"
: "${SENDING_DOMAIN:?Set SENDING_DOMAIN}"
: "${SES_FROM_ADDRESS:?Set SES_FROM_ADDRESS}"
: "${SNS_TOPIC_NAME:?Set SNS_TOPIC_NAME}"
: "${AWS_REGION:?Set AWS_REGION}"

echo "=== Listmonk Newsletter Infrastructure Setup ==="

# --- 1. PostgreSQL Database ---
echo ""
echo "--- Step 1: PostgreSQL Database ---"

if [ -z "${BAVIADMIN_PASSWORD:-}" ]; then
  echo "BAVIADMIN_PASSWORD not set. Enter the baviadmin password:"
  read -sp "Password: " BAVIADMIN_PASSWORD
  echo ""
fi

DB_HOST="${LISTMONK_db__host:-bavi-postgres.postgres.database.azure.com}"
DB_NAME="${LISTMONK_db__database:-listmonk}"
LISTMONK_DB_PASSWORD="${LISTMONK_db__password:?Set LISTMONK_db__password}"

# Enable pgcrypto extension in Azure's allowlist
echo "Enabling pgcrypto in azure.extensions..."
az postgres flexible-server parameter set \
  --resource-group "$AZURE_RESOURCE_GROUP" \
  --server-name bavi-postgres \
  --name azure.extensions \
  --value "VECTOR,PGCRYPTO" \
  --output none 2>/dev/null || echo "Warning: could not update azure.extensions (may already include PGCRYPTO)"

# Create database, user, and extension
echo "Creating database '$DB_NAME' and user 'listmonk'..."
PGPASSWORD="$BAVIADMIN_PASSWORD" psql \
  "host=$DB_HOST port=5432 dbname=postgres user=baviadmin sslmode=require" \
  -v ON_ERROR_STOP=1 <<SQL
SELECT 'CREATE DATABASE $DB_NAME' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '$DB_NAME')\gexec
SQL

PGPASSWORD="$BAVIADMIN_PASSWORD" psql \
  "host=$DB_HOST port=5432 dbname=$DB_NAME user=baviadmin sslmode=require" \
  -v ON_ERROR_STOP=1 <<SQL
CREATE EXTENSION IF NOT EXISTS pgcrypto;
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'listmonk') THEN
    CREATE ROLE listmonk WITH LOGIN PASSWORD '${LISTMONK_DB_PASSWORD}';
  END IF;
END
\$\$;
GRANT ALL PRIVILEGES ON DATABASE $DB_NAME TO listmonk;
GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO listmonk;
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO listmonk;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO listmonk;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO listmonk;
SQL
echo "Database setup complete."

# --- 2. AWS SES Identity ---
echo ""
echo "--- Step 2: SES Domain Identity ---"

echo "Creating SES identity for $SENDING_DOMAIN..."
aws sesv2 create-email-identity \
  --identity-name "$SENDING_DOMAIN" \
  --region "$AWS_REGION" 2>/dev/null || echo "Identity may already exist"

echo "Retrieving DKIM tokens..."
DKIM_TOKENS=$(aws sesv2 get-email-identity \
  --email-identity "$SENDING_DOMAIN" \
  --region "$AWS_REGION" \
  --query 'DkimAttributes.Tokens' --output text)

echo ""
echo "Add these DKIM CNAME records to $SENDING_DOMAIN DNS:"
for TOKEN in $DKIM_TOKENS; do
  echo "  CNAME: ${TOKEN}._domainkey.${SENDING_DOMAIN} -> ${TOKEN}.dkim.amazonses.com"
done
echo ""
echo "Also add:"
echo "  TXT: _dmarc.${SENDING_DOMAIN} -> v=DMARC1; p=quarantine; rua=mailto:dmarc@${SENDING_DOMAIN}"
echo "  TXT: ${SENDING_DOMAIN} -> v=spf1 include:amazonses.com ~all (merge with existing SPF)"

# --- 3. SES IAM User (scoped) ---
echo ""
echo "--- Step 3: SES SMTP IAM User ---"

IAM_USER="listmonk-newsletter-smtp"
echo "Creating IAM user '$IAM_USER' with scoped SES policy..."

aws iam create-user --user-name "$IAM_USER" 2>/dev/null || echo "User may already exist"

# Scoped policy: only SendRawEmail from the newsletter address
cat > /tmp/listmonk-ses-policy.json <<POLICY
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "ses:SendRawEmail",
      "Resource": "*",
      "Condition": {
        "StringEquals": {
          "ses:FromAddress": "$SES_FROM_ADDRESS"
        }
      }
    }
  ]
}
POLICY

aws iam put-user-policy \
  --user-name "$IAM_USER" \
  --policy-name "listmonk-ses-send" \
  --policy-document file:///tmp/listmonk-ses-policy.json

echo "Creating SMTP credentials..."
SMTP_CREDS=$(aws iam create-access-key --user-name "$IAM_USER" --output json 2>/dev/null || echo "")
if [ -n "$SMTP_CREDS" ]; then
  echo ""
  echo "SMTP credentials created. Save these securely:"
  echo "  Access Key: $(echo "$SMTP_CREDS" | python3 -c "import sys,json; print(json.load(sys.stdin)['AccessKey']['AccessKeyId'])")"
  echo "  Secret Key: $(echo "$SMTP_CREDS" | python3 -c "import sys,json; print(json.load(sys.stdin)['AccessKey']['SecretAccessKey'])")"
  echo ""
  echo "NOTE: You must convert the secret key to an SMTP password."
  echo "Use: https://docs.aws.amazon.com/ses/latest/dg/smtp-credentials.html"
else
  echo "Could not create access key (max 2 per user). Manage existing keys in AWS console."
fi
rm -f /tmp/listmonk-ses-policy.json

# --- 4. Azure Container App ---
echo ""
echo "--- Step 4: Azure Container App ---"

echo "Creating Container App '$AZURE_CONTAINER_APP_NAME'..."
az containerapp create \
  --name "$AZURE_CONTAINER_APP_NAME" \
  --resource-group "$AZURE_RESOURCE_GROUP" \
  --environment "$AZURE_CONTAINER_APP_ENV" \
  --image "listmonk/listmonk:v6.1.0" \
  --target-port 9000 \
  --ingress external \
  --min-replicas 1 \
  --max-replicas 1 \
  --cpu 0.25 \
  --memory 0.5Gi \
  --command "sh" "-c" "./listmonk --install --idempotent --yes --config '' && ./listmonk --upgrade --yes --config '' && ./listmonk --config ''" \
  --env-vars \
    "LISTMONK_app__address=0.0.0.0:9000" \
    "LISTMONK_db__host=$DB_HOST" \
    "LISTMONK_db__port=5432" \
    "LISTMONK_db__user=listmonk" \
    "LISTMONK_db__password=$LISTMONK_DB_PASSWORD" \
    "LISTMONK_db__database=$DB_NAME" \
    "LISTMONK_db__ssl_mode=require" \
    "LISTMONK_db__max_open=10" \
    "LISTMONK_db__max_idle=10" \
    "LISTMONK_db__max_lifetime=300s" \
    "LISTMONK_ADMIN_USER=${LISTMONK_ADMIN_USER:-admin}" \
    "LISTMONK_ADMIN_PASSWORD=${LISTMONK_ADMIN_PASSWORD:?Set LISTMONK_ADMIN_PASSWORD}" \
    "TZ=America/New_York" \
  --output none

# Get the Container App FQDN for DNS setup
APP_FQDN=$(az containerapp show \
  --name "$AZURE_CONTAINER_APP_NAME" \
  --resource-group "$AZURE_RESOURCE_GROUP" \
  --query "properties.configuration.ingress.fqdn" -o tsv)

DOMAIN_VERIFICATION_ID=$(az containerapp show \
  --name "$AZURE_CONTAINER_APP_NAME" \
  --resource-group "$AZURE_RESOURCE_GROUP" \
  --query "properties.customDomainVerificationId" -o tsv)

echo ""
echo "Container App FQDN: $APP_FQDN"
echo ""
echo "--- Step 5: DNS Setup (manual) ---"
echo ""
echo "Add these DNS records for $NEWSLETTER_DOMAIN:"
echo "  1. TXT: asuid.${NEWSLETTER_DOMAIN%%.*}.${NEWSLETTER_DOMAIN#*.} -> $DOMAIN_VERIFICATION_ID"
echo "  2. CNAME: ${NEWSLETTER_DOMAIN} -> $APP_FQDN (DNS-only / grey cloud initially)"
echo ""
echo "After DNS propagates, bind the custom domain:"
echo "  az containerapp hostname add --name $AZURE_CONTAINER_APP_NAME --resource-group $AZURE_RESOURCE_GROUP --hostname $NEWSLETTER_DOMAIN"
echo ""
echo "Then upload Origin CA cert and bind:"
echo "  az containerapp ssl upload --name $AZURE_CONTAINER_APP_NAME --resource-group $AZURE_RESOURCE_GROUP --hostname $NEWSLETTER_DOMAIN --certificate-file <cert.pem> --certificate-password <password>"
echo ""
echo "Finally, switch the CNAME to proxied (orange cloud) in Cloudflare."

# --- 6. SNS Topic ---
echo ""
echo "--- Step 6: SNS Bounce Topic ---"
echo ""
echo "NOTE: Run this AFTER the Container App is reachable over HTTPS."
echo "The SNS subscription confirmation requires Listmonk to be running."
echo ""
echo "Commands to run after deployment:"
echo "  # Create SNS topic"
echo "  aws sns create-topic --name $SNS_TOPIC_NAME --region $AWS_REGION"
echo ""
echo "  # Subscribe Listmonk webhook"
echo "  aws sns subscribe --topic-arn <topic-arn> --protocol https --endpoint https://$NEWSLETTER_DOMAIN/webhooks/service/ses --region $AWS_REGION"
echo ""
echo "  # Configure SES to publish bounce/complaint to the topic"
echo "  aws sesv2 put-email-identity-feedback-attributes --email-identity $SENDING_DOMAIN --region $AWS_REGION"
echo ""
echo "  # Verify subscription confirmed"
echo "  aws sns list-subscriptions-by-topic --topic-arn <topic-arn> --region $AWS_REGION"

echo ""
echo "=== Setup complete ==="
echo "Next: Run scripts/configure.sh after Listmonk is accessible."
