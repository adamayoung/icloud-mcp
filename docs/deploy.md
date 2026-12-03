# Deploying to Azure App Service

The server runs as a Linux container on Azure App Service. App Service does the
public HTTPS (including a free managed certificate for a custom domain), restarts
the container if `/healthz` fails, and keeps it warm with Always On.

```
Claude / MCP client ──HTTPS──▶ App Service front end ──HTTP──▶ container :3000
                               https://icloud.adam-young.co.uk/mcp
```

Nothing secret is stored anywhere:

- **Apple credentials** stay with the caller, sent as HTTP Basic on every request.
- **GitHub → Azure** uses OpenID Connect. GitHub Actions gets a short-lived token
  for an identity that only trusts workflows on this repo's `main` branch, and
  only has Contributor on the one resource group.
- **App Service → registry** pulls the image with the web app's own managed identity
  (the registry has no admin user or password).

## What gets created

All in one resource group (`rg-icloud-mcp`, UK South by default):

| Resource                                                            | Created by                                                  | Notes                                                                       |
| ------------------------------------------------------------------- | ----------------------------------------------------------- | --------------------------------------------------------------------------- |
| Resource group, GitHub identity + federated credential, Contributor | `infra/bootstrap.sh` (once, by you)                         |                                                                             |
| Container registry (Basic)                                          | `infra/registry.bicep` (bootstrap, then each deploy)        | ~£4/month                                                                   |
| App Service plan (**Linux** B1) + web app                           | `infra/app.bicep` (bootstrap, then each deploy)             | ~£10/month. B1 is the cheapest tier with Always On and managed certificates |
| Web app's AcrPull role on the registry                              | `infra/app.bicep` with `grantAcrPull=true` (bootstrap only) | Needs Owner, so the workflow never does it                                  |
| Custom domain + managed certificate                                 | `infra/custom-domain.sh` (once, by you)                     | Free                                                                        |

Web app settings: HTTPS only, TLS 1.2+, HTTP/2, health check on `/healthz`,
FTP and SCM basic-auth publishing off, `ALLOWED_HOSTS` set to the app's hostnames,
`TRUST_PROXY=1` so rate limiting sees the real client IP.

## Deploys

`.github/workflows/deploy.yml` runs after **CI passes on `main`**, or by hand from
the Actions tab (**Deploy → Run workflow**). It:

1. Signs in to Azure with OIDC.
2. Deploys `infra/registry.bicep`.
3. Builds the Docker image and pushes `icloud-mcp:<commit sha>`.
4. Deploys `infra/app.bicep` pointing the web app at that tag.
5. Waits for `https://<app>/healthz` to answer.

Rolling back means re-running the workflow on an older commit, or setting the
image tag in the portal (**Deployment Center**).

## One-time setup (you)

### 1. Azure: identity, permissions and first resources

In [Azure Cloud Shell](https://shell.azure.com) (Bash), or locally after `az login`
as an Owner of the subscription:

```bash
git clone https://github.com/adamayoung/icloud-mcp.git && cd icloud-mcp
./infra/bootstrap.sh
# Defaults: RESOURCE_GROUP=rg-icloud-mcp LOCATION=uksouth IDENTITY_NAME=id-icloud-mcp-github
# Optional: APP_NAME=<globally unique name>, default icloud-mcp-<hash>
```

It:

1. Creates the resource group and a user-assigned managed identity with a
   federated credential for `repo:adamayoung/icloud-mcp:ref:refs/heads/main`.
2. Gives that identity **Contributor** on the resource group only.
3. Deploys the registry and a Linux web app with a placeholder image, and grants
   the web app **AcrPull** on the registry (`app.bicep` with `grantAcrPull=true`).
   Granting a role needs Owner, which the GitHub identity deliberately doesn't
   have; later deploys leave the assignment in place.

It ends by printing `gh variable set ...` commands.

Already have a GitHub identity with Contributor on the resource group (for
example an app registration with the same federated subject)? Skip the script
and run just the Owner step:

```bash
REGISTRY=$(az deployment group create -g rg-icloud-mcp -n bootstrap-registry \
  -f infra/registry.bicep --query properties.outputs.registryName.value -o tsv)
az deployment group create -g rg-icloud-mcp -n bootstrap-app -f infra/app.bicep \
  -p registryName=$REGISTRY imageTag=bootstrap grantAcrPull=true
```

The web app shows as unhealthy until the first real deploy pushes an image.

### 2. GitHub: variables

Run the printed commands, or add them under **Settings → Secrets and variables →
Actions → Variables**. None are secrets.

| Variable                | Value                                                                     |
| ----------------------- | ------------------------------------------------------------------------- |
| `AZURE_CLIENT_ID`       | the managed identity's client ID (printed)                                |
| `AZURE_TENANT_ID`       | printed                                                                   |
| `AZURE_SUBSCRIPTION_ID` | printed                                                                   |
| `AZURE_RESOURCE_GROUP`  | `rg-icloud-mcp`                                                           |
| `ALLOWED_APPLE_IDS`     | your Apple ID. Strongly recommended: the server refuses any other account |
| `AZURE_APP_NAME`        | optional; default `icloud-mcp-<hash>`                                     |
| `AZURE_REGISTRY_NAME`   | optional; default `icloudmcp<hash>`                                       |
| `CUSTOM_DOMAIN`         | set in step 4                                                             |

### 3. First deploy

Merge to `main` (or run **Deploy** by hand). When it finishes, the job summary
shows the endpoint, `https://<app>.azurewebsites.net/mcp`. Check it:

```bash
curl https://<app>.azurewebsites.net/healthz
```

### 4. Custom domain: `icloud.adam-young.co.uk`

Get the two DNS values (the script prints them, then stops at the hostname step
if DNS isn't live yet):

```bash
RESOURCE_GROUP=rg-icloud-mcp ./infra/custom-domain.sh icloud.adam-young.co.uk
```

In **Cloudflare → adam-young.co.uk → DNS**, add:

| Type  | Name               | Content                                | Proxy status              |
| ----- | ------------------ | -------------------------------------- | ------------------------- |
| CNAME | `icloud`       | `<app>.azurewebsites.net`              | **DNS only** (grey cloud) |
| TXT   | `asuid.icloud` | the app's `customDomainVerificationId` | n/a                       |

Keep the CNAME **DNS only**. App Service's managed certificate is issued and
renewed by validating that CNAME, which fails if Cloudflare proxies it.

Once the records resolve (usually a minute on Cloudflare), run the script again.
It adds the hostname, creates the free managed certificate and binds it. Then:

```bash
gh variable set CUSTOM_DOMAIN --repo adamayoung/icloud-mcp --body icloud.adam-young.co.uk
gh workflow run deploy.yml --repo adamayoung/icloud-mcp
```

That redeploy adds the domain to `ALLOWED_HOSTS`; until then the server rejects
`/mcp` requests sent to the custom domain with 403.

The binding and certificate are deliberately not in Bicep: declaring them there
makes every deploy briefly drop the certificate. Deploys leave them alone.

## Connecting Claude

- URL: `https://icloud.adam-young.co.uk/mcp`
- Auth: HTTP Basic on every request, username = Apple ID, password = an
  [app-specific password](https://support.apple.com/en-us/102654). See the README
  for client setup.

## Day-to-day

- **Logs**: portal → web app → **Log stream**, or
  `az webapp log tail -g rg-icloud-mcp -n <app>`. Logs are JSON lines and never
  contain credentials or Apple IDs.
- **Restart**: `az webapp restart -g rg-icloud-mcp -n <app>`.
- **Take it offline**: `az webapp stop -g rg-icloud-mcp -n <app>`.
- **Revoke access**: delete the app-specific password at
  [account.apple.com](https://account.apple.com).
- **Changing `AZURE_APP_NAME` later** creates a new web app with a new identity, which needs
  the Owner step again.
- **Remove everything**: `az group delete -n rg-icloud-mcp`.

## Running the container locally

```bash
docker build -t icloud-mcp .
docker run --rm --init -p 3000:3000 -e ALLOWED_APPLE_IDS=you@icloud.com icloud-mcp
curl localhost:3000/healthz
```

## Troubleshooting

- **Deploy fails at `azure/login`**: the federated credential subject must be
  exactly `repo:adamayoung/icloud-mcp:ref:refs/heads/main` (manual runs must be
  from `main` too), and the three `AZURE_*_ID` variables must match the identity.
- **App never becomes healthy, Log stream shows an image pull 401/403**: the web
  app has no AcrPull on the registry. Run the Owner step in setup step 1 again.
  If you set `AZURE_APP_NAME`, pass the same `appName` there too.
- **403 on `/mcp`**: the Host isn't in `ALLOWED_HOSTS` (set `CUSTOM_DOMAIN` and
  redeploy), or the Apple ID isn't in `ALLOWED_APPLE_IDS`.
- **429**: too many failed logins from your IP; wait 15 minutes.
- **Long requests cut off at about 4 minutes**: App Service's front end has a
  230-second request timeout. The tools are normally far quicker than that.
