#!/usr/bin/env bash
# Pull the latest code and redeploy. Run on the VM from the repo checkout.
#
# Usage: ./deploy/update.sh [git-ref]   (default: main)
set -euo pipefail

REF="${1:-main}"
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$APP_DIR/deploy/.env"
cd "$APP_DIR"

[[ -f "$ENV_FILE" ]] || { echo "missing $ENV_FILE; run deploy/setup-vm.sh first" >&2; exit 1; }
# shellcheck disable=SC1090
PORT="$(. "$ENV_FILE"; echo "${PORT:-3000}")"

echo "==> Fetching $REF"
git fetch --prune origin
git checkout --quiet "$REF"
git pull --ff-only origin "$REF"
echo "==> Now at $(git rev-parse --short HEAD)"

echo "==> Rebuilding"
docker compose --env-file "$ENV_FILE" up -d --build
docker image prune -f >/dev/null

echo "==> Waiting for health check"
for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null; then
    echo "Healthy."
    exit 0
  fi
  sleep 2
done
echo "Server did not become healthy. Logs:" >&2
docker compose logs --tail=50 icloud-mcp >&2
exit 1
