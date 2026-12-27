#!/usr/bin/env bash
# Builds the server binary for the container image: release, Swift runtime linked in, stripped.
# Leaves it at .build/image/icloud-mcp, which is the build context for swift/Dockerfile.
# Linux only (the image is Linux x86_64); CI runs it in the swift:6.4.4-noble container.
set -euo pipefail
cd "$(dirname "$0")/.."

flags=(--configuration release --product icloud-mcp --static-swift-stdlib)
swift build "${flags[@]}"

# Swift 6.4 builds with Swift Build and moved its products, so ask where they are.
bin="$(swift build "${flags[@]}" --show-bin-path)/icloud-mcp"
mkdir -p .build/image
cp "$bin" .build/image/icloud-mcp
strip .build/image/icloud-mcp
ls -l .build/image/icloud-mcp
