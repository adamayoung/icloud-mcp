#!/usr/bin/env bash
# One-time setup for the Swift staging app. Run it from a clone, signed in to the Azure CLI as an
# Owner and the GitHub CLI as a repo admin:
#
#   swift/infra/staging-setup.sh
#
# Creates, all separate from production's:
#   - the resource group rg-icloud-mcp-staging
#   - a managed identity for GitHub Actions (OIDC, no stored passwords), trusted only for jobs in
#     this repo's GitHub environment "staging", with Contributor on that resource group and
#     Website Contributor on the shared plan (run an app on it, not change it)
#   - a Key Vault with a new random token key, and an identity that lets only the app read it
#   - the GitHub environment "staging", usable from main only, and its secret and variables
#
# It only reads the shared plan's id and adds a role on it. It never touches production's resource
# group or the repo-level secrets and variables. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")/../.."

RESOURCE_GROUP="${RESOURCE_GROUP:-rg-icloud-mcp-staging}"
LOCATION="${LOCATION:-uksouth}"
IDENTITY_NAME="${IDENTITY_NAME:-id-icloud-mcp-staging-github}"
APP_IDENTITY_NAME="${APP_IDENTITY_NAME:-id-icloud-mcp-staging-app}"
PLAN_RESOURCE_GROUP="${PLAN_RESOURCE_GROUP:-rg-mcp-shared}"
PLAN_NAME="${PLAN_NAME:-asp-mcp-$LOCATION}"
ENVIRONMENT=staging
REPO="${REPO:-$(git remote get-url origin | sed -E 's#\.git$##; s#^.*github\.com[:/]##')}"

if [[ "$RESOURCE_GROUP" != *staging* ]]; then
  echo "RESOURCE_GROUP must be a staging group, not $RESOURCE_GROUP" >&2
  exit 1
fi

PLAN_ID="$(az appservice plan show -n "$PLAN_NAME" -g "$PLAN_RESOURCE_GROUP" --query id -o tsv)"
[[ -n "$PLAN_ID" ]] || { echo "no plan $PLAN_NAME in $PLAN_RESOURCE_GROUP" >&2; exit 1; }

echo "==> Resource group $RESOURCE_GROUP ($LOCATION)"
az group create -n "$RESOURCE_GROUP" -l "$LOCATION" -o none
GROUP_ID="$(az group show -n "$RESOURCE_GROUP" --query id -o tsv)"

echo "==> Managed identity $IDENTITY_NAME"
az identity create -n "$IDENTITY_NAME" -g "$RESOURCE_GROUP" -l "$LOCATION" -o none
CLIENT_ID="$(az identity show -n "$IDENTITY_NAME" -g "$RESOURCE_GROUP" --query clientId -o tsv)"
PRINCIPAL_ID="$(az identity show -n "$IDENTITY_NAME" -g "$RESOURCE_GROUP" --query principalId -o tsv)"

# GitHub's immutable-ID subject, so a re-created repo with the same name can't inherit the trust. A
# job in an environment gets a subject naming the environment and not the branch, which is what
# keeps this identity and production's apart.
read -r OWNER_ID REPO_ID < <(gh api "repos/$REPO" --jq '"\(.owner.id) \(.id)"')
SUBJECT="repo:${REPO%%/*}@$OWNER_ID/${REPO#*/}@$REPO_ID:environment:$ENVIRONMENT"
echo "==> Federated credential for the $ENVIRONMENT environment"
if [[ -z "$(az identity federated-credential list --identity-name "$IDENTITY_NAME" -g "$RESOURCE_GROUP" \
     --query "[?subject=='$SUBJECT'].name" -o tsv)" ]]; then
  az identity federated-credential create --name github-staging --identity-name "$IDENTITY_NAME" \
    -g "$RESOURCE_GROUP" --issuer https://token.actions.githubusercontent.com \
    --subject "$SUBJECT" --audiences api://AzureADTokenExchange -o none
fi

assign() { # <role> <scope>
  # A new identity can take a moment to become visible to Azure RBAC.
  for i in 1 2 3 4 5 6; do
    if [[ -n "$(az role assignment list --assignee "$PRINCIPAL_ID" --scope "$2" --role "$1" --query '[0].id' -o tsv)" ]]; then
      return 0
    fi
    if az role assignment create --assignee-object-id "$PRINCIPAL_ID" --assignee-principal-type ServicePrincipal \
         --scope "$2" --role "$1" -o none; then
      return 0
    fi
    [[ $i -lt 6 ]] || return 1
    sleep 10
  done
}

echo "==> Contributor on $RESOURCE_GROUP"
assign Contributor "$GROUP_ID"
echo "==> Website Contributor on $PLAN_NAME"
assign "Website Contributor" "$PLAN_ID"

# The production script, pointed at staging: the vault name is derived from the resource group, so
# this makes a different vault with its own random key. Its closing advice is for production's
# repo-level variables, so it is dropped here.
SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
SUFFIX="$(printf '%s' "$SUBSCRIPTION_ID/$RESOURCE_GROUP" | openssl dgst -sha256 | awk '{print $NF}' | cut -c1-8)"
KEY_VAULT_NAME="kv-icloud-mcp-$SUFFIX"
RESOURCE_GROUP="$RESOURCE_GROUP" APP_IDENTITY_NAME="$APP_IDENTITY_NAME" KEY_VAULT_NAME="$KEY_VAULT_NAME" \
  REPO="$REPO" ROTATE="${ROTATE:-}" ./infra/oauth-setup.sh | sed '/^Done\./,$d'

echo "==> GitHub environment $ENVIRONMENT, main branch only"
gh api -X PUT "repos/$REPO/environments/$ENVIRONMENT" --silent --input - <<'JSON'
{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}
JSON
if [[ -z "$(gh api "repos/$REPO/environments/$ENVIRONMENT/deployment-branch-policies" \
     --jq '.branch_policies[] | select(.name == "main") | .id')" ]]; then
  gh api -X POST "repos/$REPO/environments/$ENVIRONMENT/deployment-branch-policies" -f name=main --silent
fi

# STAGING_ names, so a missing one is empty instead of falling back to production's repo-level value.
gh variable set STAGING_RESOURCE_GROUP --repo "$REPO" --env "$ENVIRONMENT" --body "$RESOURCE_GROUP"
gh variable set STAGING_KEY_VAULT_NAME --repo "$REPO" --env "$ENVIRONMENT" --body "$KEY_VAULT_NAME"
gh variable set STAGING_APP_IDENTITY_NAME --repo "$REPO" --env "$ENVIRONMENT" --body "$APP_IDENTITY_NAME"
gh secret set STAGING_AZURE_CLIENT_ID --repo "$REPO" --env "$ENVIRONMENT" --body "$CLIENT_ID"

echo
echo "Done. Run the staging deploy: gh workflow run swift-staging.yml --repo $REPO"
