# The Swift server's image. Deployed to staging only (.github/workflows/swift-staging.yml):
# production runs the TypeScript image built from the Dockerfile at the repo root.
#
# The binary is built outside the image (scripts/build-release.sh, with CI's build cache) so an
# image build is seconds, not a cold compile. Build context: the folder holding the binary.
#   swift/scripts/build-release.sh
#   docker build -f swift/Dockerfile -t icloud-mcp-swift swift/.build/image
FROM ubuntu:noble

# glibc base on purpose. libcurl4: FoundationNetworking, which the MCP SDK imports. tzdata: time
# zones for calendar. libxml2: FoundationXML, which DAVKit parses CalDAV and CardDAV answers with.
# poppler-utils: pdftotext, run as a subprocess for PDF attachments.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates libcurl4 libxml2 tzdata poppler-utils \
 && rm -rf /var/lib/apt/lists/*

COPY --chmod=0755 icloud-mcp /usr/local/bin/icloud-mcp

ENV HOST=0.0.0.0 \
    PORT=3000

# The commit this image was built from, shown by /healthz. Last, so it never spoils the layer cache.
ARG BUILD_COMMIT=""
ENV BUILD_COMMIT=${BUILD_COMMIT}

# Non-root, with no home, shell or writable files.
USER 65532:65532
EXPOSE 3000

# The server handles SIGTERM itself. App Service uses its own /healthz health check.
CMD ["icloud-mcp"]
