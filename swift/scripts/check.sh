#!/usr/bin/env bash
# The gate for the Swift package: format lint, build with warnings as errors, tests.
# Run it from anywhere before every commit that touches swift/. CI runs the same script.
set -euo pipefail
cd "$(dirname "$0")/.."

export ICLOUD_MCP_STRICT=1

swift format lint --strict --recursive --configuration .swift-format Package.swift Sources Tests
swift build --build-tests
swift test --skip-build --parallel
