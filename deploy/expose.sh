#!/usr/bin/env bash
# Point Tailscale HTTPS at the local MCP server.
#
# Usage: sudo ./deploy/expose.sh serve|funnel|off
#
#   serve  - https://<machine>.<tailnet>.ts.net reachable from your tailnet only
#   funnel - same URL, also reachable from the public internet (Claude.ai needs this)
#   off    - stop exposing it
set -euo pipefail

MODE="${1:-}"
ENV_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.env"
if [[ -z "${PORT:-}" && -f "$ENV_FILE" ]]; then
  PORT="$(. "$ENV_FILE"; echo "${PORT:-}")"
fi
PORT="${PORT:-3000}"
TARGET="http://127.0.0.1:$PORT"

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }

# Clear any previous config so switching modes is clean.
tailscale funnel reset >/dev/null 2>&1 || true
tailscale serve reset  >/dev/null 2>&1 || true

case "$MODE" in
  serve)
    tailscale serve --bg --https=443 "$TARGET"
    ;;
  funnel)
    tailscale funnel --bg --https=443 "$TARGET"
    ;;
  off)
    echo "Tailscale Serve/Funnel disabled."
    exit 0
    ;;
  *)
    echo "usage: $0 serve|funnel|off" >&2
    exit 1
    ;;
esac

echo
tailscale serve status
