#!/usr/bin/env bash
# Runs the black-box suite (docs/parity.md) against the debug build of the server, which has to be
# built first (scripts/check.sh does). Only a debug build can be pointed at the suite's fake iCloud.
set -euo pipefail
cd "$(dirname "$0")/.."

# The tool areas App/Modules.swift doesn't have yet. Take a name out when its area is switched on.
# A name is the start of a tool's name: the calendar area is on, and its four write tools are not.
export BLACKBOX_PENDING=calendar_create,calendar_update,calendar_delete,calendar_respond,account

BLACKBOX_SERVER="$(ICLOUD_MCP_STRICT=1 swift build --show-bin-path)/icloud-mcp"
export BLACKBOX_SERVER
cd ..
npm run blackbox
