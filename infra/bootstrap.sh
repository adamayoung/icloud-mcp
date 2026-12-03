#!/usr/bin/env bash
# One-time Azure setup for deploying icloud-mcp from GitHub Actions.
# Run it signed in to the Azure CLI (`az login`), e.g. in Azure Cloud Shell.
#
#   ./infra/bootstrap.sh
#
# Creates:
#   - the resource group
#   - a user-assigned managed identity that GitHub Actions signs in as (OIDC,
#     no secrets), trusted only for workflows running on this repo's main branch
#   - Contributor for that identity, scoped to the resource group
#   - the container registry and web app (placeholder image), with the web
#     app's AcrPull role on the registry. Granting a role needs Owner, which is
#     why this runs as you and not in the workflow.
# Then prints the GitHub repository variables to set.
#
# Safe to re-run.
set -euo pipefail

RESOURCE_GROUP="${RESOURCE_GROUP:-rg-icloud-mcp}"
LOCATION="${LOCATION:-uksouth}"
IDENTITY_NAME="${IDENTITY_NAME:-id-icloud-mcp-github}"
REPO="${REPO:-adamayoung/icloud-mcp}"


SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"
echo "Subscription: $(az account show --query name -o tsv) ($SUBSCRIPTION_ID)"

echo "==> Registering resource providers"
for ns in Microsoft.Web Microsoft.ContainerRegistry Microsoft.ManagedIdentity; do
  az provider register --namespace "$ns" --wait >/dev/null
done

echo "==> Resource group $RESOURCE_GROUP ($LOCATION)"
az group create --name "$RESOURCE_GROUP" --location "$LOCATION" -o none
RG_ID="$(az group show --name "$RESOURCE_GROUP" --query id -o tsv)"

echo "==> Managed identity $IDENTITY_NAME"
az identity create --name "$IDENTITY_NAME" --resource-group "$RESOURCE_GROUP" -o none
CLIENT_ID="$(az identity show -n "$IDENTITY_NAME" -g "$RESOURCE_GROUP" --query clientId -o tsv)"
PRINCIPAL_ID="$(az identity show -n "$IDENTITY_NAME" -g "$RESOURCE_GROUP" --query principalId -o tsv)"

SUBJECT="repo:$REPO:ref:refs/heads/main"
echo "==> Federated credential for $SUBJECT"
if [[ -z "$(az identity federated-credential list --identity-name "$IDENTITY_NAME" -g "$RESOURCE_GROUP" \
     --query "[?subject=='$SUBJECT'].name" -o tsv)" ]]; then
  az identity federated-credential create \
    --name github-main \
    --identity-name "$IDENTITY_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --issuer https://token.actions.githubusercontent.com \
    --subject "$SUBJECT" \
    --audiences api://AzureADTokenExchange \
    -o none
fi

echo "==> Contributor on $RESOURCE_GROUP"
# A new identity can take a moment to become visible to Azure RBAC.
for i in 1 2 3 4 5 6; do
  if [[ -n "$(az role assignment list --assignee "$PRINCIPAL_ID" --scope "$RG_ID" --role Contributor --query '[0].id' -o tsv)" ]]; then
    break
  fi
  if az role assignment create --assignee-object-id "$PRINCIPAL_ID" --assignee-principal-type ServicePrincipal \
       --scope "$RG_ID" --role Contributor -o none; then
    break
  fi
  [[ $i -lt 6 ]] || exit 1
  sleep 10
done

echo "==> Registry and web app (placeholder image) with AcrPull for the web app"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY_NAME="$(az deployment group create -g "$RESOURCE_GROUP" --name bootstrap-registry \
  --template-file "$HERE/registry.bicep" --query properties.outputs.registryName.value -o tsv)"
# The workflow deploys the real image and app settings on its first run.
az deployment group create -g "$RESOURCE_GROUP" --name bootstrap-app \
  --template-file "$HERE/app.bicep" \
  --parameters registryName="$REGISTRY_NAME" imageTag=bootstrap grantAcrPull=true \
  ${APP_NAME:+appName="$APP_NAME"} \
  -o none

cat <<EOT

Done. Set these GitHub repository variables (Settings > Secrets and variables >
Actions > Variables), or run the gh commands below. None of them are secrets.

gh variable set AZURE_CLIENT_ID       --repo $REPO --body "$CLIENT_ID"
gh variable set AZURE_TENANT_ID       --repo $REPO --body "$TENANT_ID"
gh variable set AZURE_SUBSCRIPTION_ID --repo $REPO --body "$SUBSCRIPTION_ID"
gh variable set AZURE_RESOURCE_GROUP  --repo $REPO --body "$RESOURCE_GROUP"
gh variable set ALLOWED_APPLE_IDS     --repo $REPO --body "you@icloud.com"
# Optional:
${APP_NAME:+gh variable set AZURE_APP_NAME      --repo $REPO --body "$APP_NAME"}
# gh variable set CUSTOM_DOMAIN       --repo $REPO --body "icloud-mcp.example.com"
EOT
