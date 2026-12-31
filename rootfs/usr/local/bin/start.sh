#!/bin/sh
# Harbor service startup.
# Renders runtime config from templates using environment variables, then
# starts the three components:
#   core    = userspace outbound engine (VLESS+WS listener)
#   edge    = HTTP router (path routing + subscription feed + cover page)
#   refresh = periodic pool refresher with hot-reload (intentionally
#             disabled to preserve the verified gateways; see bottom)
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
  # Always overwrite, so a stale list left in /tmp by a previous
  # deployment can never shadow the verified VN-H1..VN-H3 / JP-H1..JP-H3 seed sets.
  cp "$f" "$LIST_DIR/$b"
done

# Render templates (placeholders: ${APP_UUID}, ${FEED_TOKEN}).
sed "s|\${APP_UUID}|$APP_UUID|g" "$APP_DIR/core.yaml.tmpl" > "$APP_DIR/core.yaml"
sed "s|\${FEED_TOKEN}|$FEED_TOKEN|g" "$APP_DIR/edge.conf.tmpl" > "$APP_DIR/edge.conf"

# Subscription feed: base64 of the node link list (same shape as make_feed.py).
LINK_VN="vless://$APP_UUID@$DOMAIN:443?encryption=none&security=tls&sni=$DOMAIN&fp=chrome&type=ws&host=$DOMAIN&path=%2Fch%2Fvn#VN-Home"
LINK_JP="vless://$APP_UUID@$DOMAIN:443?encryption=none&security=tls&sni=$DOMAIN&fp=chrome&type=ws&host=$DOMAIN&path=%2Fch%2Fjp#JP-Home"
printf '%s\n%s\n' "$LINK_VN" "$LINK_JP" | base64 | tr -d '\n' > "$APP_DIR/feed/list.txt"

if [ "${RENDER_ONLY:-}" = "1" ]; then
  echo "config rendered (RENDER_ONLY=1, not starting services)"
  exit 0
fi

# Startup TCP reachability probes for the seed gateways (diagnostic
# only): tells apart "gateway port unreachable from this host" from
# "OpenVPN handshake/auth failing". Runs in the background so startup
# is never blocked; probes run in parallel (5s timeout each) so the
# whole sweep finishes in ~5s. Final image has
# netcat-openbsd (see Dockerfile); the fallback covers BusyBox nc
# without -z.
(
  set +e
  awk '
    /- name:/   { name = $3 }
    /^    server:/ { server = $2 }
    /^    port:/   { print name, server, $2 }
  ' "$APP_DIR/seeds/vn.yaml" "$APP_DIR/seeds/jp.yaml" | while read -r pname phost pport; do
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
# Refresh is intentionally disabled to preserve the verified gateways
# (VN-H1..VN-H3 in seeds/vn.yaml, JP-H1..JP-H3 in seeds/jp.yaml). If
# enabled, it would run its first
# refresh ~300s after start (FIRST_REFRESH_DELAY) and rewrite
# /tmp/lists/*.yaml with unverified gateways under different names,
# replacing the verified set. Do not re-enable without re-verifying
# exit country and residential status for the refreshed gateways.
# GOMEMLIMIT=48MiB "$BIN_DIR/refresh" &
exec env GOMEMLIMIT=64MiB "$BIN_DIR/edge" run --config "$APP_DIR/edge.conf" --adapter caddyfile
