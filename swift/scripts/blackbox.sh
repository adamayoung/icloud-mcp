#!/usr/bin/env bash
# Runs the black-box suite (docs/parity.md) against the debug build of the server, which has to be
# built first (scripts/check.sh does). Only a debug build can be pointed at the suite's fake iCloud.
set -euo pipefail
cd "$(dirname "$0")/.."

# The tool areas App/Modules.swift doesn't have yet, as the start of their tools' names
# (BLACKBOX_PENDING=calendar,account). Every area is on now.

BLACKBOX_SERVER="$(ICLOUD_MCP_STRICT=1 swift build --show-bin-path)/icloud-mcp"
export BLACKBOX_SERVER
cd ..
npm run blackbox
