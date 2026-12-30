#!/usr/bin/env bash
# Rehearses a server on published images, with the commands of the guides: installs the previous
# version, fills it, backs it up, upgrades it, then restores the backup on an empty server. Run only
# against a disposable Docker engine whose ports 80 and 443 are free: it takes them, on every address.
#
#   bash compose/check-published.sh [version] [previous version]
#
# Without arguments: the latest version tag of this repository, and the final version before it.
set -euo pipefail
repository=$(cd "$(dirname "$0")/.." && pwd)

# Pre-releases come before their final version, and are never the version people upgrade from.
tags=$(git -C "$repository" -c versionsort.suffix=- tag --list 'v[0-9]*' --sort=version:refname)
target=${1:-$(tail -n 1 <<< "$tags")}
grep -Fxq -- "$target" <<< "$tags" || { echo "$target is not a version tag of this repository" >&2; exit 1; }
previous=${2:-$(sed "/^${target//./\\.}\$/,\$d" <<< "$tags" | grep -v -- - | tail -n 1)}
grep -Fxq -- "$previous" <<< "$tags" || { echo "No version before $target" >&2; exit 1; }
echo "From $previous to $target"

unset COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PATH_SEPARATOR COMPOSE_DISABLE_ENV_FILE BASEVEO_VERSION
COMPOSE_PROJECT_NAME=published-$(cat /proc/sys/kernel/random/uuid)
export COMPOSE_PROJECT_NAME
export COMPOSE_FILE=compose/docker-compose.yml:compose/docker-compose.production.yml:compose/docker-compose.release.yml
fixture=$(mktemp -d)
cleanup() {
  local status=$?
  cd "$fixture/server"
  if (( status )); then
    docker compose ps --all || true
    docker compose logs --tail 40 || true
  fi
  docker compose down --volumes || status=1
  cd / && rm -rf "$fixture"
  exit "$status"
}
git clone --quiet --no-checkout "$repository" "$fixture/server"
cd "$fixture/server"

# The version is in compose/.env, never read from the commit: two versions can share one.
select_version() {
  git checkout --quiet --detach "refs/tags/$1"
  sed -i '/^BASEVEO_VERSION=/d' compose/.env
  echo "BASEVEO_VERSION=$1" >> compose/.env
}
value() { sed -n "s/^$1=//p" compose/.env; }
start() {
  docker compose config --quiet
  docker compose pull --quiet --ignore-buildable
  docker compose build --quiet postgres
  docker compose up -d --no-build --wait
}

git checkout --quiet --detach "refs/tags/$previous"
cp compose/.env.example compose/.env
chmod 600 compose/.env
select_version "$previous"
for name in POSTGRES_PASSWORD API_DB_PASSWORD AUTH_DB_PASSWORD REALTIME_DB_PASSWORD AUTHENTICATOR_DB_PASSWORD PLATFORM_DB_PASSWORD; do
  sed -i "s|^$name=$|$name=$(openssl rand -hex 24)|" compose/.env
done
for name in ANON_KEY SERVICE_ROLE_KEY AUTH_SERVICE_SECRET REST_SERVICE_SECRET \
  REALTIME_SERVICE_SECRET STORAGE_SERVICE_SECRET META_SERVICE_SECRET; do
  sed -i "s|^$name=$|$name=$(openssl rand -base64 48)|" compose/.env
done
sed -i "s|^MFA_ENCRYPTION_KEY=$|MFA_ENCRYPTION_KEY=$(openssl rand -base64 32)|; /^JWT_SIGNING_KEY=/d; /^JWT_PUBLIC_KEYS=/d" compose/.env
docker run --rm "ghcr.io/baseveo/baseveo-auth:$previous" generate-signing-key >> compose/.env
# Caddy signs the certificates of .localhost names itself. The port leaves a local Postgres alone.
sed -i 's|^BASEVEO_DOMAIN=.*|BASEVEO_DOMAIN=api.localhost|; s|^STUDIO_DOMAIN=.*|STUDIO_DOMAIN=studio.localhost|; s|^POSTGRES_LOCAL_PORT=.*|POSTGRES_LOCAL_PORT=54329|' compose/.env
password=$(openssl rand -hex 16)
# The delimiter cannot be in the hash.
hash=$(docker run --rm caddy:2 caddy hash-password --plaintext "$password")
sed -i "s|^DASHBOARD_PASSWORD_HASH=.*|DASHBOARD_PASSWORD_HASH='$hash'|" compose/.env
trap cleanup EXIT

anon=$(value ANON_KEY)
service=$(value SERVICE_ROLE_KEY)
api=https://api.localhost
request() {
  curl --silent --show-error --fail-with-body --noproxy '*' --cacert "$fixture/ca.crt" \
    --resolve api.localhost:443:127.0.0.1 --resolve studio.localhost:443:127.0.0.1 "$@"
}
# Only the HTTP status: an error can be the right answer.
status() {
  request --output /dev/null --write-out '%{http_code}' "$@" 2> /dev/null || true
}
expect() {
  [[ $2 == "$3" ]] || { echo "$1: expected '$3', got '$2'" >&2; exit 1; }
}
account='{"email":"person@example.com","password":"a long passphrase for a test 42"}'
sign_in() {
  request "$api/auth/v1/token?grant_type=password" -H "apikey: $anon" -H 'Content-Type: application/json' \
    -d "$account" | jq -er .access_token
}
titles() {
  request "$api/rest/v1/todos?select=title&order=id" -H "apikey: $anon" -H "Authorization: Bearer $token" | jq -r '[.[].title] | join(",")'
}
add() {
  request --output /dev/null "$api/rest/v1/todos" -H "apikey: $anon" -H "Authorization: Bearer $token" \
    -H 'Content-Type: application/json' -d "{\"title\":\"$1\"}"
}

# Every service answers with version $1, and the public entry points are right.
check_server() {
  # A new server has a new certificate authority. Caddy writes it once it has started.
  for _ in $(seq 30); do
    docker compose cp caddy:/data/caddy/pki/authorities/local/root.crt "$fixture/ca.crt" 2> /dev/null \
      && request --output /dev/null "$api/auth/v1/healthz" -H "apikey: $anon" 2> /dev/null && break
    sleep 1
  done
  for name in auth rest realtime storage; do
    expect "Version of $name" "$(request "$api/$name/v1/healthz" -H "apikey: $anon" | jq -r .version)" "$1"
  done
  # Not public: ask it inside, through the gateway that Studio uses.
  for name in gateway meta studio; do
    expect "Image of $name" "$(docker inspect --format '{{.Config.Image}}' "$(docker compose ps --quiet "$name")")" \
      "ghcr.io/baseveo/baseveo-$name:$1"
  done
  expect "Studio without a password" "$(status https://studio.localhost/)" 401
  expect "Studio" "$(status --user "admin:$password" https://studio.localhost/)" 200
  expect "The SQL API from outside" "$(status "$api/meta/v1/schemas" -H "apikey: $service")" 404
}

# The account, its rows ($1) and its file are there, and rows stay private.
check_data() {
  token=$(sign_in)
  expect "Rows of the account" "$(titles)" "$1"
  expect "Rows without signing in" "$(status "$api/rest/v1/todos" -H "apikey: $anon")" 403
  expect "File" "$(request "$api/storage/v1/object/documents/note.txt" -H "apikey: $service")" "kept"
}

echo "== Install $previous"
start
check_server "$previous"
docker compose exec -T postgres psql --quiet -v ON_ERROR_STOP=1 -U baseveo_api -d baseveo <<'SQL'
CREATE TABLE todos (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  owner uuid NOT NULL DEFAULT baseveo.user_id(),
  title text NOT NULL
);
ALTER TABLE todos ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_todos ON todos USING (owner = baseveo.user_id()) WITH CHECK (owner = baseveo.user_id());
GRANT SELECT, INSERT, UPDATE, DELETE ON todos TO authenticated;
SQL
request --output /dev/null "$api/auth/v1/signup" -H "apikey: $anon" -H 'Content-Type: application/json' -d "$account"
token=$(sign_in)
# The rest service reads the schema again a moment after a change.
for attempt in $(seq 20); do
  add before 2> /dev/null && break
  [[ $attempt != 20 ]] || { echo "The API does not see the new table" >&2; exit 1; }
  sleep 1
done
request --output /dev/null "$api/storage/v1/bucket" -H "apikey: $service" -H 'Content-Type: application/json' \
  -d '{"id":"documents","public":false}'
request --output /dev/null "$api/storage/v1/object/documents/note.txt" -H "apikey: $service" \
  -H 'Content-Type: text/plain' --data-binary kept
check_data before
compose/backup.sh "$fixture/backup"

echo "== Upgrade to $target"
select_version "$target"
start
check_server "$target"
check_data before
add after
check_data before,after

echo "== Restore the backup of $previous on an empty server at $target"
docker compose down --volumes
compose/restore.sh "$fixture/backup"
docker compose up -d --no-build --wait
check_server "$target"
check_data before
add restored
check_data before,restored
echo "== $previous to $target: installed, upgraded and restored"
