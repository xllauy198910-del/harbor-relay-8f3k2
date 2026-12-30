# Harbor service image.
# Binaries are fetched from official upstream releases at build time;
# no binaries or secrets are committed to this repository.
# Runtime configuration comes from environment variables:
#   APP_UUID   (required) client UUID
#   FEED_TOKEN (required) subscription feed token
#   APP_DOMAIN (optional) public hostname; on Render the platform-provided
#              RENDER_EXTERNAL_HOSTNAME is used automatically.

# ---- fetch upstream binaries (checksum-verified) ----
FROM alpine:3.20 AS fetch
RUN apk add --no-cache curl jq ca-certificates

# core: Mihomo Meta v1.19.33, linux-amd64 (gVisor build).
# Asset name/digest are resolved from the official GitHub release API and the
# downloaded archive is verified against GitHub's server-side SHA-256 digest.
RUN set -eu; \
    api="https://api.github.com/repos/MetaCubeX/mihomo/releases/tags/v1.19.33"; \
    curl -fsSL "$api" -o /tmp/release.json; \
    asset=$(jq -r '[.assets[] | select(.name | test("^mihomo-linux-amd64-(v1|compatible)-v1\\.19\\.33\\.gz$"))][0] // [.assets[] | select(.name == "mihomo-linux-amd64-v1.19.33.gz")][0] | .name' /tmp/release.json); \
    digest=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest' /tmp/release.json); \
    url=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' /tmp/release.json); \
    [ -n "$asset" ] && [ "$asset" != "null" ]; \
    echo "core asset: $asset"; \
    curl -fsSL "$url" -o /tmp/core.gz; \
    case "$digest" in sha256:*) echo "${digest#sha256:}  /tmp/core.gz" | sha256sum -c - ;; *) echo "no sha256 digest for $asset" >&2; exit 1 ;; esac; \
    gzip -dc /tmp/core.gz > /tmp/core; \
    chmod +x /tmp/core; \
    /tmp/core -v | grep -q with_gvisor

# edge: Caddy v2.11.9, linux-amd64 (official release tarball, pinned SHA-256).
RUN set -eu; \
    curl -fsSL "https://github.com/caddyserver/caddy/releases/download/v2.11.9/caddy_2.11.9_linux_amd64.tar.gz" -o /tmp/edge.tar.gz; \
    echo "5b8cb7faf8726a2028ad96a66e54e6e81e8f361bc6175e5d22bbd997cc5177fb  /tmp/edge.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/edge.tar.gz -C /tmp caddy; \
    mv /tmp/caddy /tmp/edge; \
    chmod +x /tmp/edge; \
    /tmp/edge version

# ---- build refresh helper from source ----
FROM golang:1.23-alpine AS build-refresh
WORKDIR /src
COPY refresh/ ./
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o /tmp/refresh .

# ---- final image ----
FROM alpine:3.20
# netcat-openbsd: reliable `nc -vz -w` for start.sh gateway probes
# (BusyBox nc in the base image may lack -z).
RUN apk add --no-cache ca-certificates netcat-openbsd
COPY rootfs/ /
COPY --from=fetch /tmp/core /usr/local/bin/core
COPY --from=fetch /tmp/edge /usr/local/bin/edge
COPY --from=build-refresh /tmp/refresh /usr/local/bin/refresh
RUN chmod +x /usr/local/bin/start.sh /usr/local/bin/core /usr/local/bin/edge /usr/local/bin/refresh
EXPOSE 8080
CMD ["/bin/sh", "/usr/local/bin/start.sh"]
