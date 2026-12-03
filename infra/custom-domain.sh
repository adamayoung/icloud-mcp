#!/usr/bin/env bash
# Bind a custom domain to the web app with a free App Service managed
# certificate. Run once, after the first deploy and after the DNS records exist.
#
#   RESOURCE_GROUP=rg-icloud-mcp APP_NAME=<web app name> \
#     ./infra/custom-domain.sh icloud-mcp.example.com
#
# DNS records needed first (if your DNS provider can proxy traffic, e.g. Cloudflare,
# set them to "DNS only"):
#   CNAME  icloud-mcp        -> <app>.azurewebsites.net (the app's default hostname)
#   TXT    asuid.icloud-mcp  -> the app's customDomainVerificationId
# This script prints both values if they're missing.
#
# Safe to re-run. The managed certificate renews itself while the CNAME stays
# pointed straight at the app.
set -euo pipefail

DOMAIN="${1:?usage: $0 <custom-domain>}"
RESOURCE_GROUP="${RESOURCE_GROUP:-rg-icloud-mcp}"
REPO="${REPO:-$(git remote get-url origin | sed -E 's#\.git$##; s#^.*github\.com[:/]##')}"
APP_NAME="${APP_NAME:-$(az webapp list -g "$RESOURCE_GROUP" --query '[0].name' -o tsv)}"
[[ -n "$APP_NAME" ]] || { echo "no web app found in $RESOURCE_GROUP; deploy first" >&2; exit 1; }

DEFAULT_HOST="$(az webapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" --query defaultHostName -o tsv)"
VERIFICATION_ID="$(az webapp show -g "$RESOURCE_GROUP" -n "$APP_NAME" --query customDomainVerificationId -o tsv)"
SUB="${DOMAIN%%.*}"

cat <<EOT
App:   $APP_NAME
DNS records for $DOMAIN (not proxied, e.g. Cloudflare "DNS only"):
  CNAME  $SUB          $DEFAULT_HOST
  TXT    asuid.$SUB    $VERIFICATION_ID

EOT

if [[ -z "$(az webapp config hostname list -g "$RESOURCE_GROUP" --webapp-name "$APP_NAME" --query "[?name=='$DOMAIN'].name" -o tsv)" ]]; then
  echo "==> Adding hostname $DOMAIN (fails if the DNS records above aren't live yet)"
  az webapp config hostname add -g "$RESOURCE_GROUP" --webapp-name "$APP_NAME" --hostname "$DOMAIN" -o none
fi

THUMBPRINT="$(az webapp config ssl list -g "$RESOURCE_GROUP" --query "[?subjectName=='$DOMAIN'].thumbprint | [0]" -o tsv)"
if [[ -z "$THUMBPRINT" ]]; then
  echo "==> Creating managed certificate (can take a few minutes)"
  THUMBPRINT="$(az webapp config ssl create -g "$RESOURCE_GROUP" -n "$APP_NAME" --hostname "$DOMAIN" --query thumbprint -o tsv)"
fi

echo "==> Binding certificate (SNI)"
az webapp config ssl bind -g "$RESOURCE_GROUP" -n "$APP_NAME" --certificate-thumbprint "$THUMBPRINT" --ssl-type SNI -o none

cat <<EOT

Done. Now set the GitHub variable so the server accepts this Host header, and redeploy:
  gh variable set CUSTOM_DOMAIN --repo "$REPO" --body "$DOMAIN"
  gh workflow run deploy.yml --repo "$REPO"

MCP endpoint: https://$DOMAIN/mcp
EOT
