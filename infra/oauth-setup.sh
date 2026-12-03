#!/usr/bin/env bash
# One-time setup for OAuth sign-in (Claude.ai, Desktop and mobile connectors).
# Run it signed in to the Azure CLI as an Owner of the resource group, after
# infra/bootstrap.sh, e.g. in Azure Cloud Shell or on your own machine:
#
#   ./infra/oauth-setup.sh            # create everything, keep an existing key
#   ROTATE=1 ./infra/oauth-setup.sh   # also replace the key (signs everyone out)
#
# Creates:
#   - a Key Vault (RBAC mode) holding the secret "oauth-token-key": 32 random
#     bytes that encrypt OAuth tokens. It's generated here and goes straight
#     into Key Vault: it never touches GitHub, the workflow or app settings.
#   - a user-assigned identity for the web app with "Key Vault Secrets User"
#     on that vault only, so App Service can resolve the Key Vault reference.
#   - "Key Vault Secrets Officer" on the vault for you, to write and rotate it.
# Then prints the GitHub variables that switch OAuth on at the next deploy.
#
# Safe to re-run.
set -euo pipefail

RESOURCE_GROUP="${RESOURCE_GROUP:-rg-icloud-mcp}"
APP_IDENTITY_NAME="${APP_IDENTITY_NAME:-id-icloud-mcp-app}"
SECRET_NAME="oauth-token-key"
REPO="${REPO:-$(git remote get-url origin 2>/dev/null | sed -E 's#\.git$##; s#^.*github\.com[:/]##' || true)}"
REPO="${REPO:-<owner>/icloud-mcp}"

SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
LOCATION="$(az group show --name "$RESOURCE_GROUP" --query location -o tsv)"
# Vault names are global, 3-24 chars: derive a stable one from the subscription and group.
SUFFIX="$(printf '%s' "$SUBSCRIPTION_ID/$RESOURCE_GROUP" | openssl dgst -sha256 | awk '{print $NF}' | cut -c1-8)"
KEY_VAULT_NAME="${KEY_VAULT_NAME:-kv-icloud-mcp-$SUFFIX}"

# Retry a command while a new role assignment propagates (can take a minute or two).
retry() {
  for i in $(seq 1 12); do
    if "$@" 2>/dev/null; then return 0; fi
    [[ $i -lt 12 ]] || { "$@"; return 1; }
    sleep 10
  done
}

echo "==> Registering Microsoft.KeyVault"
az provider register --namespace Microsoft.KeyVault --wait >/dev/null

echo "==> Key Vault $KEY_VAULT_NAME"
if ! az keyvault show --name "$KEY_VAULT_NAME" --resource-group "$RESOURCE_GROUP" -o none 2>/dev/null; then
  az keyvault create \
    --name "$KEY_VAULT_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --location "$LOCATION" \
    --enable-rbac-authorization true \
    --retention-days 7 \
    -o none
fi
VAULT_ID="$(az keyvault show --name "$KEY_VAULT_NAME" --resource-group "$RESOURCE_GROUP" --query id -o tsv)"

assign() { # <principal id> <principal type> <role>
  if [[ -z "$(az role assignment list --assignee "$1" --scope "$VAULT_ID" --role "$3" --query '[0].id' -o tsv)" ]]; then
    retry az role assignment create --assignee-object-id "$1" --assignee-principal-type "$2" \
      --scope "$VAULT_ID" --role "$3" -o none
  fi
}

echo "==> Key Vault Secrets Officer for you"
ME="$(az ad signed-in-user show --query id -o tsv)"
assign "$ME" User "Key Vault Secrets Officer"

# Wait until the new role lets us read the vault, then see whether the key exists.
retry az keyvault secret list --vault-name "$KEY_VAULT_NAME" -o none
if [[ "${ROTATE:-}" == "1" ]] || ! az keyvault secret show --vault-name "$KEY_VAULT_NAME" --name "$SECRET_NAME" --query id -o none 2>/dev/null; then
  echo "==> Writing a new $SECRET_NAME"
  # Through a private temp file, so the key isn't on a command line or in shell history.
  TMP="$(umask 077 && mktemp)"
  trap 'rm -f "$TMP"' EXIT
  printf '%s' "$(openssl rand -base64 32)" >"$TMP"
  retry az keyvault secret set --vault-name "$KEY_VAULT_NAME" --name "$SECRET_NAME" \
    --file "$TMP" --encoding utf-8 --content-type "base64 AES-256 key" -o none
  rm -f "$TMP"
else
  echo "==> $SECRET_NAME already exists (ROTATE=1 to replace it)"
fi

echo "==> App identity $APP_IDENTITY_NAME"
az identity create --name "$APP_IDENTITY_NAME" --resource-group "$RESOURCE_GROUP" --location "$LOCATION" -o none
APP_PRINCIPAL_ID="$(az identity show -n "$APP_IDENTITY_NAME" -g "$RESOURCE_GROUP" --query principalId -o tsv)"

echo "==> Key Vault Secrets User for $APP_IDENTITY_NAME"
assign "$APP_PRINCIPAL_ID" ServicePrincipal "Key Vault Secrets User"

cat <<EOT

Done. Switch OAuth on at the next deploy with these GitHub variables (they are
names, not secrets):

gh variable set KEY_VAULT_NAME     --repo $REPO --body "$KEY_VAULT_NAME"
gh variable set APP_IDENTITY_NAME  --repo $REPO --body "$APP_IDENTITY_NAME"

Then run the Deploy workflow. If you rotated the key on a running app, restart
it so it reads the new version now: az webapp restart -g $RESOURCE_GROUP -n <app>
EOT
