#!/usr/bin/env bash
# Checks an image built from compose/caddy/image: its version, its modules, the production routes, then
# an upgrade from the pinned image, which keeps the certificates and serves the API and Studio.
# Needs Docker and jq; takes a few seconds and no fixed port.
# Usage: bash compose/check-caddy-image.sh <image>
set -euo pipefail
cd "$(dirname "$0")/.."
image=${1:?name the image to check}
pinned=$(sed -n 's|^    image: \(ghcr.io/baseveo/baseveo-caddy:.*@sha256:.*\)$|\1|p' compose/docker-compose.production.yml)
[[ -n $pinned ]] || { echo "No Caddy image pinned in compose/docker-compose.production.yml" >&2; exit 1; }
name=baseveo-caddy-check-$$
files=$(mktemp -d)
cleanup() {
  docker rm --force "$name" "$name-gateway" "$name-studio" >/dev/null 2>&1 || true
  docker volume rm "$name" >/dev/null 2>&1 || true
  docker network rm "$name" >/dev/null 2>&1 || true
  rm -rf "$files"
}
trap cleanup EXIT
expect() { [[ $2 == "$3" ]] || { echo "$1: expected $3, got $2" >&2; exit 1; }; }

expect "Version" "$(docker run --rm "$image" caddy version | cut -d' ' -f1)" \
  "$(sed -n 's|^require github.com/caddyserver/caddy/v2 ||p' compose/caddy/image/go.mod)"
# A server may use any module of the pinned image in its own Caddyfile.
for each in "$pinned" "$image"; do
  docker run --rm "$each" caddy list-modules | sed -n 's/^\([a-z][^ ]*\).*/\1/p' | sort > "$files/modules"
  [[ -s $files/modules ]]
  mv "$files/modules" "$files/$([[ $each == "$pinned" ]] && echo before || echo after)"
done
expect "Modules missing from the image" "$(comm -23 "$files/before" "$files/after")" ""
bash compose/check-caddy.sh "$image"

docker network create "$name" >/dev/null
docker volume create "$name" >/dev/null
# In place of the gateway and of Studio.
docker run --detach --name "$name-gateway" --network "$name" --network-alias gateway \
  "$image" caddy respond --listen :8000 "from the gateway" >/dev/null
docker run --detach --name "$name-studio" --network "$name" --network-alias studio \
  "$image" caddy respond --listen :8080 "from Studio" >/dev/null
password=$(openssl rand -hex 16)
hash=$(docker run --rm "$image" caddy hash-password --plaintext "$password")

# Caddy signs the certificates of .localhost names itself.
start() {
  docker rm --force "$name" >/dev/null 2>&1 || true
  docker run --detach --name "$name" --network "$name" --publish 127.0.0.1::443 --publish 127.0.0.1::80 \
    -e BASEVEO_PROFILE=full -e BASEVEO_DOMAIN=api.localhost -e STUDIO_DOMAIN=studio.localhost \
    -e ACME_EMAIL=admin@example.com -e DASHBOARD_USERNAME=admin -e DASHBOARD_PASSWORD_HASH="$hash" \
    -e 'DASHBOARD_ALLOWED_IPS=0.0.0.0/0 ::/0' -v "$name:/data" \
    -v "$PWD/compose/caddy/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$PWD/compose/caddy/studio:/etc/caddy/studio:ro" \
    "$1" >/dev/null
  https=$(docker port "$name" 443/tcp | head -1)
  http=$(docker port "$name" 80/tcp | head -1)
  for _ in $(seq 30); do
    docker cp "$name:/data/caddy/pki/authorities/local/root.crt" "$files/ca.crt" >/dev/null 2>&1 &&
      request --output /dev/null https://api.localhost/healthz 2>/dev/null &&
      request --output /dev/null https://studio.localhost/ 2>/dev/null && return
    sleep 1
  done
  docker logs "$name" >&2
  echo "$1 does not answer" >&2
  exit 1
}
request() {
  curl --silent --show-error --noproxy '*' --max-time 10 --cacert "$files/ca.crt" \
    --connect-to "::$https" "$@"
}
certificate() { docker cp "$name:/data/caddy/certificates/local/api.localhost/api.localhost.crt" - | tar -xO | sha256sum; }

start "$pinned"
before=$(certificate)
start "$image"
expect "Certificate after the upgrade" "$(certificate)" "$before"
expect "API" "$(request https://api.localhost/rest/v1/todos)" "from the gateway"
expect "HTTP version" "$(request --output /dev/null --write-out '%{http_version}' https://api.localhost/healthz)" 2
expect "Route that is not public" "$(request --output /dev/null --write-out '%{http_code}' https://api.localhost/meta/v1/query)" 404
expect "Studio without a password" "$(request --output /dev/null --write-out '%{http_code}' https://studio.localhost/)" 401
expect "Studio" "$(request --user "admin:$password" https://studio.localhost/)" "from Studio"
expect "HTTP" "$(curl --silent --noproxy '*' --max-time 10 --output /dev/null --write-out '%{redirect_url}' \
  --connect-to "::$http" http://api.localhost/healthz)" https://api.localhost/healthz
echo "$image can replace $pinned"
