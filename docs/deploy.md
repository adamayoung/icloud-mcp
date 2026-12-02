# Deploying to the Azure VM

The server runs as a Docker container on the VM (host networking), listening
on `127.0.0.1:3000` only.
Tailscale on the host terminates HTTPS (with a real Let's Encrypt cert for the
machine's `*.ts.net` name) and proxies to it. Nothing listens on the VM's
public IP, and no credentials are stored on the VM: every MCP request carries
the caller's Apple ID and app-specific password.

```
MCP client ──HTTPS──▶ Tailscale (Serve or Funnel) ──HTTP──▶ 127.0.0.1:3000 ──▶ container
                       https://<vm>.<tailnet>.ts.net/mcp
```

## Serve or Funnel?

| | Tailscale **Serve** | Tailscale **Funnel** |
|---|---|---|
| Who can reach it | Devices on your tailnet only | Anyone on the internet |
| Claude Code / Claude Desktop on a tailnet device | ✅ | ✅ |
| Claude.ai web, iOS, Android custom connectors | ❌ (Anthropic's servers aren't on your tailnet) | ✅ |
| Attack surface | Tailnet only | Public endpoint, guarded by Apple app-specific password per request |

Claude.ai custom connectors call your server from Anthropic's cloud, so they
need **Funnel**. If you only use Claude Code or other local clients on devices
in your tailnet, **Serve** is the tighter option. You can switch at any time
with `sudo ./deploy/expose.sh serve|funnel|off`; the URL stays the same.

With Funnel the endpoint is public, so:

- Only port 443 is exposed and only to the MCP server; SSH etc. stay tailnet-only.
- Set `ALLOWED_APPLE_IDS` to your Apple ID so the server refuses anyone else's
  credentials before contacting Apple (see setup below).
- A request without valid Apple credentials gets rejected by Apple's IMAP/CalDAV
  login, and the server rate-limits failed auth per client IP (Apple can lock
  accounts after repeated bad logins).
- Revoke the app-specific password at <https://account.apple.com> if it ever leaks.

## One-time setup

### 1. Tailscale admin console (browser)

1. **DNS → MagicDNS**: on.
2. **DNS → HTTPS Certificates**: enable.
3. Only if using Funnel: **Access controls** → make sure the policy grants the
   `funnel` node attribute to the VM, e.g.

   ```json
   "nodeAttrs": [
     { "target": ["autogroup:member"], "attr": ["funnel"] }
   ]
   ```

   (If it's missing, `tailscale funnel` prints a link to enable it.)
4. Optional: rename the machine to something friendly like `icloud-mcp` under
   **Machines** so the URL is `https://icloud-mcp.<tailnet>.ts.net/mcp`.
5. Optional: disable key expiry for the VM so it doesn't drop off the tailnet.

### 2. Azure (portal)

- The VM's Network Security Group needs **no inbound rules** for this. Tailscale
  works over outbound connections. Once you can SSH over Tailscale
  (`ssh <user>@<vm>` from a tailnet device), you can remove the public SSH rule
  too.
- Size: anything with ~1 GB RAM is fine (B1s/B1ms). The build step is the
  heaviest part.

### 3. On the VM

```bash
# SSH in over Tailscale
ssh <user>@<vm-tailscale-name>

# Get the code (git ships with Azure's Ubuntu images)
sudo mkdir -p /opt/icloud-mcp && sudo chown "$USER" /opt/icloud-mcp
git clone https://github.com/adamayoung/icloud-mcp.git /opt/icloud-mcp
cd /opt/icloud-mcp

# Install Docker, build, start, and expose via Tailscale.
# Use 'funnel' for Claude.ai, 'serve' for tailnet-only.
# ALLOWED_APPLE_IDS is optional but strongly recommended with funnel.
sudo ALLOWED_APPLE_IDS=you@icloud.com ./deploy/setup-vm.sh funnel
```

The repo is private, so `git clone` needs auth. Easiest options: a read-only
[deploy key](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys)
on the VM (clone via `git@github.com:adamayoung/icloud-mcp.git`), or a
fine-grained personal access token scoped to this repo with Contents: read.

`setup-vm.sh` is idempotent. It:

1. Installs Docker Engine + Compose from Docker's apt repo, and adds you to the
   `docker` group.
2. Turns on unattended security upgrades.
3. Writes `deploy/.env` (port, the VM's `*.ts.net` hostname, and the optional
   Apple ID allowlist; no passwords). Re-runs keep the allowlist.
4. Builds the image and starts the container with `restart: unless-stopped`
   (comes back after reboots).
5. Waits for `GET /healthz` to pass.
6. Runs `deploy/expose.sh` to set up Tailscale Serve or Funnel in the
   background (persists across reboots).

It ends by printing the MCP URL.

## Connecting a client

URL: `https://<vm>.<tailnet>.ts.net/mcp`

Auth is HTTP Basic on every request: username = your Apple ID, password = an
[app-specific password](https://support.apple.com/en-us/102654) (create one at
account.apple.com → Sign-In and Security → App-Specific Passwords), i.e.
`Authorization: Basic base64(appleid:app-password)`. See the README for
per-client setup.

Quick smoke test from any tailnet device (or anywhere, with Funnel):

```bash
curl -fsS https://<vm>.<tailnet>.ts.net/healthz
```

## Updating

```bash
cd /opt/icloud-mcp
./deploy/update.sh          # pulls main, rebuilds, waits for health
./deploy/update.sh some-branch
```

## Day-to-day

```bash
docker compose logs -f icloud-mcp       # logs
docker compose ps                        # status / health
docker compose restart icloud-mcp        # restart
sudo tailscale serve status              # what Tailscale is exposing
sudo ./deploy/expose.sh off              # take it offline instantly
```

## Container hardening

`compose.yaml` runs the container as the non-root `node` user with a read-only
root filesystem, all Linux capabilities dropped, `no-new-privileges`, and
memory/PID limits. Logs are capped at 3 × 10 MB. The server should never log
credentials or the `Authorization` header.

## Troubleshooting

- **`tailscale funnel` says Funnel isn't enabled**: follow the link it prints,
  or add the `funnel` nodeAttr above.
- **Cert errors on first request**: Tailscale fetches the cert on first use;
  retry after a few seconds.
- **Health check fails**: `docker compose logs icloud-mcp`. The container
  expects the app to listen on `HOST`:`PORT` (127.0.0.1:3000) and answer
  `GET /healthz` with 200.
- **Port 3000 already in use**: set `PORT=3001` in `deploy/.env`, run
  `./deploy/update.sh`, then `sudo PORT=3001 ./deploy/expose.sh <mode>`.
- **421 / host not allowed**: the server checks the `Host` header against
  `ALLOWED_HOSTS` in `deploy/.env`. If you renamed the machine, re-run
  `sudo ./deploy/setup-vm.sh <mode>`.
