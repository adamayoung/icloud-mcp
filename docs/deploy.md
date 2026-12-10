# Deploying to Azure App Service

The server runs as a Linux container on Azure App Service. App Service does the
public HTTPS (including a free managed certificate for a custom domain), restarts
the container if `/healthz` fails, and keeps it warm with Always On.

```
Claude / MCP client ──HTTPS──▶ App Service front end ──HTTP──▶ container :3000
                               https://mcp.example.com/mcp
```

Nothing secret is stored in the repo, the workflow or app settings:

- **Apple credentials** stay with the caller: sent as HTTP Basic on every request, or (OAuth)
  sealed inside tokens that only the client holds.
- **The OAuth token key**, the server's one secret, lives in Key Vault. The app setting is a
  Key Vault reference that App Service resolves with the app's own managed identity.
- **GitHub → Azure** uses OpenID Connect. GitHub Actions gets a short-lived token
  for an identity that only trusts workflows on this repo's `main` branch, and
  only has Contributor on the app's resource group and Website Contributor on the
  App Service plan (enough to run the app on it, not to change it).
- **GitHub → ghcr.io** pushes with the workflow's built-in `GITHUB_TOKEN`.
- **App Service → ghcr.io** pulls a **public** image, so it needs no registry
  credentials. The image holds the compiled server only: no config, no secrets.
  Anyone can pull it.

## What gets created

Everything is in one resource group (`rg-icloud-mcp` by default; set `LOCATION` for the region),
except the App Service plan. The plan has its own resource group (`rg-mcp-shared` by default) so
other apps can share it:

| Resource                                                            | Created by                                    | Notes                                                                 |
| ------------------------------------------------------------------- | --------------------------------------------- | --------------------------------------------------------------------- |
| Resource group, GitHub identity + federated credential, Contributor | `infra/bootstrap.sh` (once, by you, as Owner) |                                                                       |
| Container image `ghcr.io/<owner>/icloud-mcp`                        | the Deploy workflow                           | Free for public images                                                |
| App Service plan (**Linux**) in its own resource group              | `infra/bootstrap.sh` (once, by you)           | Paid. B1 is the cheapest tier with Always On and managed certificates |
| Web app on that plan                                                | `infra/app.bicep` (each deploy)               | No extra cost on an existing plan                                     |
| Custom domain + managed certificate                                 | `infra/custom-domain.sh` (once, by you)       | Free                                                                  |
| Key Vault + `oauth-token-key`, app identity (optional, for OAuth)   | `infra/oauth-setup.sh` (once, by you)         | Pennies: a few secret reads a day                                     |
| Log Analytics workspace + diagnostic setting                        | `infra/app.bicep` (each deploy)               | First 5 GB/month free; 30-day retention; daily cap 0.15 GB            |
| Application Insights + standard availability test on `/healthz`     | `infra/app.bicep` (each deploy)               | Billed per check: 3 regions every 15 minutes                          |
| Action group + "server down" alert (when `ALERT_EMAIL` is set)      | `infra/app.bicep` (each deploy)               | Alert rule is a few pence a month; emails are free                    |

Web app settings: HTTPS only, TLS 1.2+, HTTP/2, health check on `/healthz`,
FTP and SCM basic-auth publishing off, `ALLOWED_HOSTS` set to the app's hostnames,
`TRUST_PROXY=1` so rate limiting sees the real client IP.

## Deploys

`.github/workflows/deploy.yml` runs after **CI passes on `main`**, or by hand from
the Actions tab (**Deploy → Run workflow**). It:

1. Builds the Docker image and pushes `ghcr.io/<owner>/icloud-mcp:<commit sha>`
   (and `:latest`).
2. Checks the image can be pulled anonymously (fails with a link if the package
   isn't public yet).
3. Signs in to Azure with OIDC and deploys `infra/app.bicep`, which creates or
   updates the web app and points it at that tag. The plan must already exist; a
   deploy never creates or changes it.
4. Waits for `https://<app>/healthz` to answer.

Rolling back means re-running the workflow on an older commit, or setting the
image tag in the portal (**Deployment Center**). Every commit's image stays on ghcr.io.

## One-time setup (you)

### 1. Azure: identity and permissions

Skip this if the GitHub identity already exists (federated credentials for the
`main` branch, Contributor on `rg-icloud-mcp`, Website Contributor on the plan).

Otherwise, in [Azure Cloud Shell](https://shell.azure.com) (Bash) or locally after
`az login` as an Owner of the subscription:

```bash
git clone https://github.com/<owner>/icloud-mcp.git && cd icloud-mcp
./infra/bootstrap.sh
# Defaults: RESOURCE_GROUP=rg-icloud-mcp LOCATION=uksouth IDENTITY_NAME=id-icloud-mcp-github
#           PLAN_RESOURCE_GROUP=rg-mcp-shared PLAN_NAME=asp-mcp-<location> PLAN_SKU=B1
# To use a plan you already have, set PLAN_RESOURCE_GROUP and PLAN_NAME to it.
# REPO (owner/name) is read from the origin remote; set it to override.
```

It creates the resource group, the plan (unless it exists) and a user-assigned
managed identity with federated credentials for the `main` branch (see the note
below). It gives that identity **Contributor** on the resource group and **Website
Contributor** on the plan, then prints `gh secret set` / `gh variable set` commands.

**OIDC subject format.** GitHub sends Azure a subject naming the repo and branch.
Depending on the repo, it's either `repo:<owner>/icloud-mcp:ref:refs/heads/main` or
the immutable-ID form `repo:<owner>@<owner id>/icloud-mcp@<repo id>:ref:refs/heads/main`.
The bootstrap trusts both. If `azure/login` fails with `AADSTS700213`, the error
shows the exact subject GitHub sent; add a federated credential with that subject.

### 2. GitHub: secrets and variables

Run the printed commands, or add them under **Settings → Secrets and variables →
Actions**. The Azure IDs and your Apple ID are **secrets**, so GitHub masks them in
workflow logs (which anyone can read if the repo is public). The rest are plain
variables.

| Name                              | Kind     | Value                                                                     |
| --------------------------------- | -------- | ------------------------------------------------------------------------- |
| `AZURE_CLIENT_ID`                 | secret   | the GitHub identity's client ID (printed)                                 |
| `AZURE_TENANT_ID`                 | secret   | printed                                                                   |
| `AZURE_SUBSCRIPTION_ID`           | secret   | printed                                                                   |
| `ALLOWED_APPLE_IDS`               | secret   | your Apple ID. Strongly recommended: the server refuses any other account |
| `ALERT_EMAIL`                     | secret   | where "server down" alerts go. Empty skips the alert                      |
| `AZURE_RESOURCE_GROUP`            | variable | `rg-icloud-mcp`                                                           |
| `APP_SERVICE_PLAN`                | variable | the plan's name (printed)                                                 |
| `APP_SERVICE_PLAN_RESOURCE_GROUP` | variable | the plan's resource group (printed)                                       |
| `AZURE_APP_NAME`                  | variable | optional; default `icloud-mcp-<hash>`                                     |
| `CUSTOM_DOMAIN`                   | variable | set in step 4                                                             |

None of these are credentials (the GitHub identity signs in with OIDC, not a
password), but keeping them out of public logs is tidier.

Moving from variables to secrets: add each secret with the same value, then
delete the old variable (`gh variable delete AZURE_CLIENT_ID`).

### 3. First deploy and making the image public

Merge to `main` (or run **Deploy** by hand). The first run pushes the image and
then stops at **Check the image is public**, because new ghcr.io packages from a
private repo start private. One time only:

1. Open `https://github.com/users/<owner>/packages/container/icloud-mcp/settings`
   (the failed step's error links straight to it).
2. **Danger Zone → Change visibility → Public**.
3. Re-run the failed workflow.

When it finishes, the job summary shows the endpoint,
`https://<app>.azurewebsites.net/mcp`. Check it:

```bash
curl https://<app>.azurewebsites.net/healthz
```

### 4. Custom domain (optional)

The examples use `mcp.example.com`; substitute your own domain.

Get the two DNS values (the script prints them, then stops at the hostname step
if DNS isn't live yet):

```bash
RESOURCE_GROUP=rg-icloud-mcp ./infra/custom-domain.sh mcp.example.com
```

At your DNS provider, for `example.com`, add:

| Type  | Name        | Content                                | Proxy status               |
| ----- | ----------- | -------------------------------------- | -------------------------- |
| CNAME | `mcp`       | `<app>.azurewebsites.net`              | **DNS only** (not proxied) |
| TXT   | `asuid.mcp` | the app's `customDomainVerificationId` | n/a                        |

If your DNS provider can proxy traffic (Cloudflare's orange cloud), keep the CNAME
**DNS only**. App Service's managed certificate is issued and renewed by validating
that CNAME, which fails if it's proxied.

Once the records resolve, run the script again.
It adds the hostname, creates the free managed certificate and binds it. Then:

```bash
gh variable set CUSTOM_DOMAIN --body mcp.example.com
gh workflow run deploy.yml
```

That redeploy adds the domain to `ALLOWED_HOSTS`; until then the server rejects
`/mcp` requests sent to the custom domain with 403.

The binding and certificate are deliberately not in Bicep: declaring them there
makes every deploy briefly drop the certificate. Deploys leave them alone.

## Connecting Claude

- URL: `https://mcp.example.com/mcp` (or `https://<app>.azurewebsites.net/mcp`)
- Auth: HTTP Basic on every request, username = Apple ID, password = an
  [app-specific password](https://support.apple.com/en-us/102654). See the README
  for client setup.

## Day-to-day

- **Logs**: portal → web app → **Log stream**, or
  `az webapp log tail -g rg-icloud-mcp -n <app>`. Logs are JSON lines and never
  contain credentials or Apple IDs.
- **Audit log and history**: console output goes to the `<app>-logs` Log Analytics
  workspace (30 days). Portal → the workspace → **Logs**, then for example:

  ```kusto
  AppServiceConsoleLogs
  | where ResultDescription has '"msg":"audit"'
  | extend e = parse_json(ResultDescription)
  | project TimeGenerated, tool = e.tool, outcome = e.outcome, client = e.client.name, target = e.target
  | order by TimeGenerated desc
  ```

  Rate-limited calls log `"msg":"tool call rate limited"`.

- **Uptime**: Application Insights `<app>-insights` → **Availability** runs a GET on
  `https://<domain>/healthz` from UK South, West Europe and East US every 15 minutes
  (`availabilityTestFrequency` in `app.bicep`). When 2 or more regions fail, the
  `<app>-down` alert emails `ALERT_EMAIL`, and again when it recovers.
- **Restart**: `az webapp restart -g rg-icloud-mcp -n <app>`.
- **Take it offline**: `az webapp stop -g rg-icloud-mcp -n <app>`.
- **Revoke access**: delete the app-specific password at
  [account.apple.com](https://account.apple.com).
- **Changing `AZURE_APP_NAME` later** creates a new web app; redo the custom domain step for it.
- **Changing plan**: a web app can only move between plans created in the same resource group and
  region (the same "webspace"). Moving to any other plan means deleting the web app and its
  certificate, changing the two `APP_SERVICE_PLAN*` variables, running **Deploy**, then running
  `infra/custom-domain.sh` again. The app name stays the same, so DNS doesn't change.
- **Remove everything**: `az group delete -n rg-icloud-mcp`, then delete the plan if nothing else
  uses it.

## Running the container locally

```bash
docker build -t icloud-mcp .
docker run --rm --init -p 3000:3000 -e ALLOWED_APPLE_IDS=you@icloud.com icloud-mcp
curl localhost:3000/healthz
```

## Troubleshooting

- **Deploy fails at `azure/login`** with `AADSTS700213`: no federated credential
  matches the subject GitHub sent. The error quotes it; add a credential with
  exactly that subject (see the OIDC note in setup step 1). Manual runs must be
  from `main`, and the three `AZURE_*_ID` secrets must match the identity.
- **"is not public yet"**: make the ghcr.io package public (setup step 3).
- **App never becomes healthy**: check **Log stream**. An image pull error means
  the package isn't public or the tag doesn't exist.
- **403 on `/mcp`**: the Host isn't in `ALLOWED_HOSTS` (set `CUSTOM_DOMAIN` and
  redeploy), or the Apple ID isn't in `ALLOWED_APPLE_IDS`.
- **429**: too many failed logins from your IP; wait 15 minutes.
- **Long requests cut off at about 4 minutes**: App Service's front end has a
  230-second request timeout. The tools are normally far quicker than that.

### 5. OAuth for Claude.ai, Desktop and mobile (optional)

Claude's apps only support OAuth for custom connectors, so the server can act as its own OAuth
server (see the README's auth design). It needs one secret, the key that encrypts tokens. Create it
in Key Vault once, as an Owner of the resource group (Cloud Shell or your own `az login`):

```bash
./infra/oauth-setup.sh
```

It creates a Key Vault in RBAC mode, writes a random 32-byte `oauth-token-key` straight into it
(never printed, never in GitHub), creates a user-assigned identity `id-icloud-mcp-app` with
**Key Vault Secrets User** on that vault only, and gives you **Key Vault Secrets Officer** so you
can rotate it. Then set the two variables it prints and run **Deploy**:

```bash
gh variable set KEY_VAULT_NAME    --body kv-icloud-mcp-xxxxxxxx
gh variable set APP_IDENTITY_NAME --body id-icloud-mcp-app
```

The deploy attaches the identity to the web app and adds two settings: `PUBLIC_URL`
(`https://<custom domain or default host>`) and `OAUTH_TOKEN_KEY` as a Key Vault reference,
`@Microsoft.KeyVault(VaultName=…;SecretName=oauth-token-key)`. Set `CUSTOM_DOMAIN` first if you
use one: Claude requires the OAuth `resource` to match the URL you add exactly.

Check it, then add the connector in Claude (**Settings → Connectors → Add custom connector**,
URL `https://mcp.example.com/mcp`, no client ID or secret):

```bash
curl https://mcp.example.com/.well-known/oauth-protected-resource/mcp
curl -si -X POST https://mcp.example.com/mcp | grep -i www-authenticate   # Bearer resource_metadata=…
```

If the app won't start and its log says `OAUTH_TOKEN_KEY is an unresolved Key Vault reference`,
the identity can't read the vault yet (role assignments take a few minutes): restart the app.

**Rotating the key** signs everyone out (they sign in again in Claude):

```bash
ROTATE=1 ./infra/oauth-setup.sh
az webapp restart -g rg-icloud-mcp -n <app>
```

**Other OAuth clients** (ChatGPT, other assistants) need their callback URL allowlisted. Set
`OAUTH_REDIRECT_URIS` to a comma-separated list of exact https URLs and redeploy:

```bash
gh variable set OAUTH_REDIRECT_URIS --body "https://chatgpt.com/connector_platform_oauth_redirect"
```

ChatGPT uses that stable URL for servers that send RFC 9207 `iss` (this one does). If its
connector page shows a `https://chatgpt.com/connector/oauth/<id>` URL instead, add that too.
Clients register by DCR; CIMD isn't advertised.

To turn OAuth off, delete the two variables and redeploy. Basic auth works either way.
