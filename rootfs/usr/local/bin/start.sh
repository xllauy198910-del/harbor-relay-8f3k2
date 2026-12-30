#!/bin/sh
# Harbor service startup.
# Renders runtime config from templates using environment variables, then
# starts the three components:
#   core    = userspace outbound engine (VLESS+WS listener)
#   edge    = HTTP router (path routing + subscription feed + cover page)
#   refresh = periodic pool refresher with hot-reload (disabled in the
#             per-candidate test variant; see bottom of this script)
set -eu

BASE="${APP_BASE:-}"
APP_DIR="$BASE/etc/app"
BIN_DIR="$BASE/usr/local/bin"
LIST_DIR="${LIST_DIR:-/tmp/lists}"

if [ -z "${APP_UUID:-}" ]; then
  echo "ERROR: APP_UUID environment variable is not set" >&2
  exit 1
fi
if [ -z "${FEED_TOKEN:-}" ]; then
  echo "ERROR: FEED_TOKEN environment variable is not set" >&2
  exit 1
fi
case "$APP_UUID" in
  *[!A-Za-z0-9._-]*) echo "ERROR: APP_UUID contains unsupported characters" >&2; exit 1 ;;
esac
case "$FEED_TOKEN" in
  *[!A-Za-z0-9._-]*) echo "ERROR: FEED_TOKEN contains unsupported characters" >&2; exit 1 ;;
esac

DOMAIN="${RENDER_EXTERNAL_HOSTNAME:-${APP_DOMAIN:-}}"
if [ -z "$DOMAIN" ]; then
  echo "WARNING: neither RENDER_EXTERNAL_HOSTNAME nor APP_DOMAIN is set; feed will use localhost" >&2
  DOMAIN="localhost"
fi

mkdir -p "$LIST_DIR" "$APP_DIR/feed"
for f in "$APP_DIR"/seeds/*.yaml; do
  b=$(basename "$f")
  # TEST VARIANT: always overwrite, so a stale list left in /tmp by a
  # previous deployment (possibly rewritten by refresh under different
  # names) can never shadow the fixed VN-T1..VN-T20 candidate set.
  cp "$f" "$LIST_DIR/$b"
done

# Render templates (placeholders: ${APP_UUID}, ${FEED_TOKEN}).
sed "s|\${APP_UUID}|$APP_UUID|g" "$APP_DIR/core.yaml.tmpl" > "$APP_DIR/core.yaml"
sed "s|\${FEED_TOKEN}|$FEED_TOKEN|g" "$APP_DIR/edge.conf.tmpl" > "$APP_DIR/edge.conf"

# Subscription feed: base64 of the node link list (same shape as make_feed.py).
LINK="vless://$APP_UUID@$DOMAIN:443?encryption=none&security=tls&sni=$DOMAIN&fp=chrome&type=ws&host=$DOMAIN&path=%2Fch%2Fvn#VN-Home"
printf '%s\n' "$LINK" | base64 | tr -d '\n' > "$APP_DIR/feed/list.txt"

if [ "${RENDER_ONLY:-}" = "1" ]; then
  echo "config rendered (RENDER_ONLY=1, not starting services)"
  exit 0
fi

# Startup TCP reachability probes for the seed gateways (diagnostic
# only): tells apart "gateway port unreachable from this host" from
# "OpenVPN handshake/auth failing". Runs in the background so startup
# is never blocked; probes run in parallel (5s timeout each) so the
# whole 20-gateway sweep finishes in ~5s. Final image has
# netcat-openbsd (see Dockerfile); the fallback covers BusyBox nc
# without -z.
(
  set +e
  awk '
    /- name:/   { name = $3 }
    /^    server:/ { server = $2 }
    /^    port:/   { print name, server, $2 }
  ' "$APP_DIR/seeds/vn.yaml" | while read -r pname phost pport; do
    (
      out=$(nc -vz -w 5 "$phost" "$pport" 2>&1)
      rc=$?
      case "$out" in
        *"invalid option"*|*"unrecognized"*|*Usage*|*usage*)
          out=$(nc -w 5 "$phost" "$pport" </dev/null 2>&1)
          rc=$?
          ;;
      esac
      if [ "$rc" -eq 0 ]; then
        echo "probe: $pname $phost:$pport tcp reachable"
      else
        echo "probe: $pname $phost:$pport tcp UNREACHABLE (rc=$rc) $out"
      fi
    ) &
  done
  wait
  echo "probe: sweep done"
) &

GOMEMLIMIT=280MiB "$BIN_DIR/core" -d /tmp -f "$APP_DIR/core.yaml" &
# TEST VARIANT: refresh is disabled on purpose. It would run its first
# refresh ~300s after start (FIRST_REFRESH_DELAY) and rewrite
# /tmp/lists/vn.yaml with at most MAX_PER_COUNTRY=3 entries under
# different names, destroying the fixed VN-T1..VN-T20 candidate set
# that the per-candidate listeners/groups reference. Re-enable by
# uncommenting the next line once a single winning gateway is chosen.
# GOMEMLIMIT=48MiB "$BIN_DIR/refresh" &
exec env GOMEMLIMIT=64MiB "$BIN_DIR/edge" run --config "$APP_DIR/edge.conf" --adapter caddyfile
