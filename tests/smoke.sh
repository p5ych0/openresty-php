#!/bin/bash
# Smoke tests for the built image. Verifies everything downstream projects
# (pulse, strumok) rely on so a base-image bump can't silently break them.
#
# Usage:
#   tests/smoke.sh [IMAGE]                      # default: p5ych0/openresty:latest
#   PULSE_DIR=../pulse STRUMOK_DIR=../strumok tests/smoke.sh IMAGE
#
# Downstream checks are skipped when the project dir is not found.

set -euo pipefail

IMAGE=${1:-p5ych0/openresty:latest}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
PULSE_DIR=${PULSE_DIR:-$ROOT/../pulse}
STRUMOK_DIR=${STRUMOK_DIR:-$ROOT/../strumok}
TMP=$(mktemp -d)
PASS=0
FAIL=0
CONTAINERS=()

cleanup() {
    for c in "${CONTAINERS[@]:-}"; do
        [ -n "$c" ] && docker rm -f "$c" > /dev/null 2>&1 || true
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

ok()   { PASS=$((PASS + 1)); echo "  ✅ $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  ❌ $1"; if [ -n "${2:-}" ]; then echo "$2" | sed 's/^/     | /'; fi; }

# run_in IMAGE-shell one-liner as root, entrypoint bypassed
run_in() { docker run --rm --entrypoint sh "$@"; }

# start NAME [docker run args...] — background container, registered for cleanup
start() {
    local name=$1; shift
    CONTAINERS+=("$name")
    docker run -d --name "$name" "$@" > /dev/null
}

# wait_http NAME URL [curl args] — poll from inside the container until 2xx/3xx
wait_http() {
    local name=$1 url=$2; shift 2
    for _ in $(seq 1 30); do
        if docker exec "$name" curl -fsS -o /dev/null "$@" "$url" 2> /dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

echo "▶ image: $IMAGE"
docker image inspect "$IMAGE" > /dev/null

# ── 1. Base image sanity ────────────────────────────────────────────────────
echo "▶ base image"
VERSION=$(run_in "$IMAGE" -c 'openresty -V 2>&1 | head -1')
echo "  $VERSION"
run_in "$IMAGE" -c 'cat /etc/alpine-release; openresty -V 2>&1 | grep -o "built with OpenSSL [^ ]*"' | sed 's/^/  /'

if run_in "$IMAGE" -c 'test -f /etc/ssl/certs/ca-certificates.crt'; then
    ok "ca-certificates bundle present (lua_ssl_trusted_certificate)"
else
    fail "ca-certificates bundle missing"
fi

for bin in su-exec curl wget bash; do
    if run_in "$IMAGE" -c "command -v $bin > /dev/null"; then ok "$bin available"; else fail "$bin missing"; fi
done

if run_in "$IMAGE" -c 'test -s /etc/resty-auto-ssl/fallback.crt && test -s /etc/resty-auto-ssl/fallback.key'; then
    ok "fallback SSL certificate baked in"
else
    fail "fallback SSL certificate missing"
fi

if run_in "$IMAGE" -c 'test -x /usr/local/openresty/luajit/bin/resty-auto-ssl/start_sockproc && test -x /usr/local/openresty/luajit/bin/resty-auto-ssl/dehydrated'; then
    ok "resty-auto-ssl helpers (sockproc, dehydrated) present"
else
    fail "resty-auto-ssl helpers missing"
fi

if run_in "$IMAGE" -c 'test -x /usr/local/openresty/bin/opm'; then
    ok "opm available (pulse Dockerfile runs opm get)"
else
    fail "opm missing"
fi

# ── 2. Lua modules required by downstream configs ──────────────────────────
echo "▶ lua modules"
mkdir -p "$TMP/lua"
cat > "$TMP/lua/nginx.conf" <<'EOF'
worker_processes 1;
error_log /dev/stderr warn;
pid /tmp/nginx.pid;
events { worker_connections 64; }
http {
    lua_shared_dict auto_ssl 1m;
    lua_shared_dict auto_ssl_settings 64k;
    resolver 1.1.1.1 8.8.8.8 ipv6=off;
    lua_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    lua_ssl_verify_depth 3;
    client_body_temp_path /tmp;
    proxy_temp_path /tmp;
    fastcgi_temp_path /tmp;
    uwsgi_temp_path /tmp;
    scgi_temp_path /tmp;
    server {
        listen 127.0.0.1:8080;
        location = /modules {
            content_by_lua_block {
                local mods = {
                    "resty.auto-ssl", "resty.http", "cjson", "cjson.safe",
                    "ngx.balancer", "resty.dns.resolver", "resty.core",
                    "resty.lrucache", "resty.lock", "resty.string", "shell-games",
                }
                local failed = {}
                for _, m in ipairs(mods) do
                    local ok, err = pcall(require, m)
                    if not ok then failed[#failed + 1] = m .. ": " .. tostring(err) end
                end
                if #failed > 0 then
                    ngx.status = 500
                    ngx.say(table.concat(failed, "\n"))
                else
                    ngx.say("ok " .. #mods .. " modules")
                end
            }
        }
        # Same call shape as the Google Places proxies in pulse/strumok:
        # resty.http + ssl_verify against the system CA bundle.
        location = /https {
            content_by_lua_block {
                local httpc = require("resty.http").new()
                httpc:set_timeout(5000)
                local res, err = httpc:request_uri("https://places.googleapis.com/v1/places:autocomplete", {
                    method = "POST",
                    body = "{}",
                    headers = { ["Content-Type"] = "application/json" },
                    ssl_verify = true,
                })
                if not res then
                    ngx.status = 500
                    ngx.say("request failed: ", err)
                else
                    ngx.say("upstream answered HTTP ", res.status)
                end
            }
        }
    }
}
EOF
start smoke-lua --entrypoint /usr/local/openresty/bin/openresty \
    -v "$TMP/lua/nginx.conf:/tmp/nginx.conf:ro" "$IMAGE" -c /tmp/nginx.conf -g 'daemon off;'
if wait_http smoke-lua http://127.0.0.1:8080/modules; then
    ok "$(docker exec smoke-lua curl -fsS http://127.0.0.1:8080/modules)"
else
    fail "lua module check" "$(docker exec smoke-lua curl -sS http://127.0.0.1:8080/modules 2>&1; docker logs smoke-lua 2>&1 | tail -5)"
fi
HTTPS_OUT=$(docker exec smoke-lua curl -sS http://127.0.0.1:8080/https 2>&1 || true)
case "$HTTPS_OUT" in
    "upstream answered HTTP "*) ok "resty.http HTTPS request with ssl_verify ($HTTPS_OUT)" ;;
    *) fail "resty.http HTTPS request with ssl_verify" "$HTTPS_OUT" ;;
esac
docker rm -f smoke-lua > /dev/null

# ── 3. Entrypoint + example config (this repo's docker-compose setup) ───────
echo "▶ example config via entrypoint (PUID/PGID, su-exec, auto-ssl init)"
mkdir -p "$TMP/example/www/public" "$TMP/example/logs"
echo "hello" > "$TMP/example/www/public/index.html"
start smoke-example \
    -e PUID=1000 -e PGID=1000 \
    -v "$ROOT/example/conf:/usr/local/openresty/nginx/conf:ro" \
    -v "$ROOT/example/conf.d/server.conf:/etc/nginx/server.conf:ro" \
    -v "$TMP/example/logs:/usr/local/openresty/nginx/logs:rw" \
    -v "$TMP/example/www:/var/www/html:rw" \
    "$IMAGE"
if wait_http smoke-example http://localhost/ -o /dev/null; then
    ok "container up, HTTP answering"
else
    fail "container did not come up" "$(docker logs smoke-example 2>&1 | tail -20)"
fi
if docker logs smoke-example 2>&1 | grep -q "Starting OpenResty as www-data (UID: 1000, GID: 1000)"; then
    ok "entrypoint created www-data with requested PUID/PGID"
else
    fail "entrypoint banner missing" "$(docker logs smoke-example 2>&1 | head -5)"
fi
WORKER_USER=$(docker exec smoke-example ps -eo user,args | awk '/worker process/ {print $1; exit}')
if [ "$WORKER_USER" = "www-data" ]; then
    ok "nginx workers run as www-data (su-exec + user directive)"
else
    fail "nginx workers running as '$WORKER_USER'"
fi
CODE=$(docker exec smoke-example curl -s -o /dev/null -w '%{http_code}' http://localhost/)
if [ "$CODE" = "301" ]; then ok "HTTP → HTTPS redirect (301)"; else fail "HTTP returned $CODE, expected 301"; fi
BODY=$(docker exec smoke-example curl -sk https://localhost/ || true)
if [ "$BODY" = "hello" ]; then
    ok "HTTPS served with fallback cert (ssl_certificate_by_lua auto-ssl path)"
else
    fail "HTTPS body '$BODY'" "$(docker exec smoke-example curl -skv https://localhost/ 2>&1 | tail -15)"
fi
# auto-ssl tries to issue a real cert for "localhost" and falls back — expected
# without ACME reachability, so those lines are filtered out.
LOG_ERRORS=$(grep -ih 'emerg\|\[error\]' "$TMP/example/logs/"*.log 2>/dev/null | grep -v 'auto-ssl' || true)
if [ -z "$LOG_ERRORS" ]; then
    ok "no unexpected [error]/[emerg] in nginx logs"
else
    fail "errors in nginx logs" "$(echo "$LOG_ERRORS" | head -10)"
fi
docker rm -f smoke-example > /dev/null

# ── 4. Downstream: pulse ────────────────────────────────────────────────────
# Runs the base image the way pulse/docker-compose.yml does: entrypoint on,
# conf + conf.d mounted read-only, upstream names satisfied via --add-host.
if [ -d "$PULSE_DIR/docker/openresty/conf" ]; then
    echo "▶ pulse ($PULSE_DIR)"
    mkdir -p "$TMP/pulse/logs" "$TMP/pulse/frontend"
    start smoke-pulse \
        --add-host octane:127.0.0.1 --add-host reverb:127.0.0.1 --add-host frontend:127.0.0.1 \
        -e PUID="$(id -u)" -e PGID="$(id -g)" -e APP_ENV=testing -e GOOGLE_PLACES_API_KEY= \
        -v "$PULSE_DIR/docker/openresty/conf:/usr/local/openresty/nginx/conf:ro" \
        -v "$PULSE_DIR/docker/openresty/conf.d/default.conf:/etc/nginx/conf.d/default.conf:ro" \
        -v "$PULSE_DIR/docker/openresty/conf.d/.htpasswd_horizon:/etc/nginx/.htpasswd_horizon:ro" \
        -v "$TMP/pulse/logs:/usr/local/openresty/nginx/logs" \
        -v "$TMP/pulse/frontend:/var/www/frontend:ro" \
        "$IMAGE"
    if docker exec smoke-pulse /usr/local/openresty/bin/openresty -t > "$TMP/pulse/test.out" 2>&1; then
        ok "openresty -t (compose config)"
    else
        fail "openresty -t (compose config)" "$(cat "$TMP/pulse/test.out")"
    fi
    if wait_http smoke-pulse http://127.0.0.1/_health/openresty; then
        ok "/_health/openresty → $(docker exec smoke-pulse curl -fsS http://127.0.0.1/_health/openresty)"
    else
        fail "/_health/openresty" "$(docker logs smoke-pulse 2>&1 | tail -20)"
    fi
    if [ -z "$(grep -l 'emerg' "$TMP/pulse/logs/"*.log 2>/dev/null)" ]; then
        ok "no [emerg] in nginx logs"
    else
        fail "[emerg] in nginx logs" "$(grep -h 'emerg' "$TMP/pulse/logs/"*.log | head -10)"
    fi
    docker rm -f smoke-pulse > /dev/null

    # Production Dockerfile layers on top of the base image: opm get + conf COPY.
    if [ -f "$PULSE_DIR/docker/openresty/conf.d/production.conf" ]; then
        mkdir -p "$TMP/pulse/prod"
        cat > "$TMP/pulse/prod/Dockerfile" <<EOF
FROM $IMAGE
COPY conf/ /usr/local/openresty/nginx/conf/
COPY conf.d/production.conf /etc/nginx/conf.d/default.conf
COPY conf.d/.htpasswd_horizon /etc/nginx/.htpasswd_horizon
RUN mkdir -p /var/www/html/public
RUN /usr/local/openresty/bin/opm get ledgetech/lua-resty-http
RUN rm -f /usr/local/openresty/nginx/logs/error.log /usr/local/openresty/nginx/logs/access.log \\
    && touch /usr/local/openresty/nginx/logs/error.log /usr/local/openresty/nginx/logs/access.log
EOF
        if docker build -q -f "$TMP/pulse/prod/Dockerfile" -t smoke-pulse-prod "$PULSE_DIR/docker/openresty" > "$TMP/pulse/prod/build.out" 2>&1; then
            ok "production Dockerfile stage 2 builds (opm get lua-resty-http)"
            start smoke-pulse-prod \
                --add-host octane:127.0.0.1 --add-host reverb:127.0.0.1 --add-host frontend:127.0.0.1 \
                -e APP_ENV=production -e GOOGLE_PLACES_API_KEY= \
                smoke-pulse-prod
            if wait_http smoke-pulse-prod http://127.0.0.1/_health/openresty; then
                ok "production image: /_health/openresty OK"
            else
                fail "production image: /_health/openresty" "$(docker logs smoke-pulse-prod 2>&1 | tail -20)"
            fi
            docker rm -f smoke-pulse-prod > /dev/null
            docker rmi smoke-pulse-prod > /dev/null
        else
            fail "production Dockerfile stage 2 build" "$(tail -20 "$TMP/pulse/prod/build.out")"
        fi
    fi
else
    echo "▶ pulse: skipped ($PULSE_DIR not found)"
fi

# ── 5. Downstream: strumok ──────────────────────────────────────────────────
# Compose mode: entrypoint on, whole conf.d mounted. Demo mode: entrypoint
# bypassed, nginx started with -c as root and drops to www-data itself.
if [ -d "$STRUMOK_DIR/docker/openresty/conf" ]; then
    echo "▶ strumok ($STRUMOK_DIR)"
    mkdir -p "$TMP/strumok/logs" "$TMP/strumok/html" "$TMP/strumok/html_dev"
    STRUMOK_HOSTS=(--add-host octane:127.0.0.1 --add-host reverb:127.0.0.1 --add-host frontend:127.0.0.1 --add-host prerender:127.0.0.1)
    start smoke-strumok "${STRUMOK_HOSTS[@]}" \
        -e PUID="$(id -u)" -e PGID="$(id -g)" -e APP_ENV=testing -e GOOGLE_PLACES_API_KEY= \
        -v "$STRUMOK_DIR/docker/openresty/conf:/usr/local/openresty/nginx/conf:ro" \
        -v "$STRUMOK_DIR/docker/openresty/conf.d:/etc/nginx/conf.d:ro" \
        -v "$TMP/strumok/logs:/usr/local/openresty/nginx/logs" \
        -v "$TMP/strumok/html:/usr/share/nginx/html:ro" \
        -v "$TMP/strumok/html_dev:/usr/share/nginx/html_dev:ro" \
        "$IMAGE"
    if docker exec smoke-strumok /usr/local/openresty/bin/openresty -t > "$TMP/strumok/test.out" 2>&1; then
        ok "openresty -t (compose config)"
    else
        fail "openresty -t (compose config)" "$(cat "$TMP/strumok/test.out")"
    fi
    if wait_http smoke-strumok http://127.0.0.1/_health/openresty; then
        ok "/_health/openresty → $(docker exec smoke-strumok curl -fsS http://127.0.0.1/_health/openresty)"
    else
        fail "/_health/openresty" "$(docker logs smoke-strumok 2>&1 | tail -20)"
    fi
    if [ -z "$(grep -l 'emerg' "$TMP/strumok/logs/"*.log 2>/dev/null)" ]; then
        ok "no [emerg] in nginx logs"
    else
        fail "[emerg] in nginx logs" "$(grep -h 'emerg' "$TMP/strumok/logs/"*.log | head -10)"
    fi
    docker rm -f smoke-strumok > /dev/null

    # Dockerfile.demo path: creates www-data itself, bypasses entrypoint
    start smoke-strumok-demo "${STRUMOK_HOSTS[@]}" \
        --entrypoint sh \
        -e APP_ENV=testing -e GOOGLE_PLACES_API_KEY= \
        -v "$STRUMOK_DIR/docker/openresty/conf:/usr/local/openresty/nginx/conf:ro" \
        -v "$STRUMOK_DIR/docker/openresty/conf.d:/etc/nginx/conf.d:ro" \
        "$IMAGE" -c '
            addgroup -g 82 -S www-data 2>/dev/null || true
            adduser -u 82 -D -S -h /var/cache/nginx -s /sbin/nologin -G www-data www-data 2>/dev/null || true
            mkdir -p /usr/local/openresty/nginx/prerender_cache /usr/share/nginx/html /usr/share/nginx/html_dev
            chown -R www-data:www-data /var/cache/nginx /usr/local/openresty/nginx /usr/share/nginx/html
            exec /usr/local/openresty/bin/openresty -c /usr/local/openresty/nginx/conf/nginx.conf -g "daemon off;"'
    if wait_http smoke-strumok-demo http://127.0.0.1/_health/openresty; then
        ok "demo mode (entrypoint bypassed, root → user www-data): /_health/openresty OK"
    else
        fail "demo mode: /_health/openresty" "$(docker logs smoke-strumok-demo 2>&1 | tail -20)"
    fi
    WORKER_USER=$(docker exec smoke-strumok-demo ps -eo user,args | awk '/worker process/ {print $1; exit}')
    if [ "$WORKER_USER" = "www-data" ]; then ok "demo mode workers run as www-data"; else fail "demo mode workers run as '$WORKER_USER'"; fi
    docker rm -f smoke-strumok-demo > /dev/null
else
    echo "▶ strumok: skipped ($STRUMOK_DIR not found)"
fi

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
