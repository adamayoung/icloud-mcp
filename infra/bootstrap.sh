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
#   - Contributor for that identity, scoped to the resource group, which is
#     all the workflow needs to create and update the App Service plan and app
# Then prints the GitHub repository secrets and variables to set.
#
# Safe to re-run.
set -euo pipefail

RESOURCE_GROUP="${RESOURCE_GROUP:-rg-icloud-mcp}"
LOCATION="${LOCATION:-uksouth}"
IDENTITY_NAME="${IDENTITY_NAME:-id-icloud-mcp-github}"
# owner/name of the GitHub repo, read from the origin remote unless set.
REPO="${REPO:-$(git remote get-url origin | sed -E 's#\.git$##; s#^.*github\.com[:/]##')}"


SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"
echo "Subscription: $(az account show --query name -o tsv) ($SUBSCRIPTION_ID)"

echo "==> Registering resource providers"
for ns in Microsoft.Web Microsoft.ManagedIdentity; do
  az provider register --namespace "$ns" --wait >/dev/null
done

echo "==> Resource group $RESOURCE_GROUP ($LOCATION)"
az group create --name "$RESOURCE_GROUP" --location "$LOCATION" -o none
RG_ID="$(az group show --name "$RESOURCE_GROUP" --query id -o tsv)"

echo "==> Managed identity $IDENTITY_NAME"
az identity create --name "$IDENTITY_NAME" --resource-group "$RESOURCE_GROUP" -o none
CLIENT_ID="$(az identity show -n "$IDENTITY_NAME" -g "$RESOURCE_GROUP" --query clientId -o tsv)"
PRINCIPAL_ID="$(az identity show -n "$IDENTITY_NAME" -g "$RESOURCE_GROUP" --query principalId -o tsv)"

# GitHub may send the OIDC subject with names (repo:owner/name:...) or with
# immutable numeric IDs (repo:owner@123/name@456:...), depending on when the
# repo was created. Trust both forms for the main branch.
SUBJECTS=("repo:$REPO:ref:refs/heads/main")
IDS="$(curl -fsS "https://api.github.com/repos/$REPO" 2>/dev/null \
  | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r["owner"]["id"], r["id"])' 2>/dev/null || true)"
if [[ -n "$IDS" ]]; then
  read -r OWNER_ID REPO_ID <<<"$IDS"
  SUBJECTS+=("repo:${REPO%%/*}@$OWNER_ID/${REPO#*/}@$REPO_ID:ref:refs/heads/main")
else
  echo "warning: couldn't read the repo's IDs from the GitHub API (private repo?); only trusting $REPO by name" >&2
fi

n=0
for SUBJECT in "${SUBJECTS[@]}"; do
  n=$((n + 1))
  echo "==> Federated credential for $SUBJECT"
  if [[ -z "$(az identity federated-credential list --identity-name "$IDENTITY_NAME" -g "$RESOURCE_GROUP" \
       --query "[?subject=='$SUBJECT'].name" -o tsv)" ]]; then
    az identity federated-credential create \
      --name "github-main-$n" \
      --identity-name "$IDENTITY_NAME" \
      --resource-group "$RESOURCE_GROUP" \
      --issuer https://token.actions.githubusercontent.com \
      --subject "$SUBJECT" \
      --audiences api://AzureADTokenExchange \
      -o none
  fi
done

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

cat <<EOT

Done. Set these in GitHub (Settings > Secrets and variables > Actions), or run
the gh commands below. The IDs and your Apple ID are secrets so they stay masked
in workflow logs if the repo is public.

gh secret set AZURE_CLIENT_ID         --repo $REPO --body "$CLIENT_ID"
gh secret set AZURE_TENANT_ID         --repo $REPO --body "$TENANT_ID"
gh secret set AZURE_SUBSCRIPTION_ID   --repo $REPO --body "$SUBSCRIPTION_ID"
gh secret set ALLOWED_APPLE_IDS       --repo $REPO --body "you@icloud.com"
gh variable set AZURE_RESOURCE_GROUP  --repo $REPO --body "$RESOURCE_GROUP"
# Optional:
# gh variable set AZURE_APP_NAME      --repo $REPO --body "icloud-mcp-<something-unique>"
# gh variable set CUSTOM_DOMAIN       --repo $REPO --body "icloud-mcp.example.com"
EOT
