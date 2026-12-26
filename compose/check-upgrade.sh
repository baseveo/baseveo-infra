#!/usr/bin/env bash
# Upgrades a disposable install of a previous release to this checkout, with the real Auth,
# Gateway, Rest, Realtime, Storage and Meta and the real CLI of both versions, then restores both
# backups on fresh installs. Run only against a local Docker engine, with the sibling
# baseveo-* checkouts holding the previous release's tag. Only the gateway and Postgres publish
# random loopback ports.
#
#   bash compose/check-upgrade.sh <postgres image> <previous release tag, such as v0.14.0>
set -euo pipefail
cd "$(dirname "$0")"
here=$PWD
postgres_image=${1:?pass the name of a local Baseveo Postgres image}
previous=${2:?pass the tag of the previous release}
fixture=$(mktemp -d)
identifier=$(cat /proc/sys/kernel/random/uuid)
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PATH_SEPARATOR COMPOSE_DISABLE_ENV_FILE
cleanup() {
  local failed=0 version project
  for version in previous current; do
    if [[ -f $fixture/$version/compose/live.yml ]]; then
      for project in existing-$identifier restored-$identifier old-backup-$identifier; do
        (cd "$fixture/$version/compose" &&
          docker compose -p "$project" -f docker-compose.yml -f live.yml down --volumes) || failed=1
      done
    fi
    if [[ -f $fixture/$version/built ]]; then
      docker image rm "upgrade-$version-$identifier" >/dev/null || failed=1
    fi
  done
  rm -rf "$fixture" || failed=1
  if (( failed )); then exit 1; fi
}
trap cleanup EXIT

# The previous release from its tags, this version from the working trees.
for version in previous current; do
  mkdir -p "$fixture/$version/build/data" "$fixture/$version/compose"
done
git -C .. archive "$previous" compose | tar -x -C "$fixture/previous"
cp backup.sh restore.sh volumes.sh docker-compose.yml "$fixture/current/compose/"
cp -R postgres "$fixture/current/compose/"
for service in auth gateway storage rest realtime meta cli; do
  checkout=$here/../../baseveo-$service
  binary=$service
  [[ $service == cli ]] && binary=baseveo
  (cd "$checkout" && CGO_ENABLED=0 GOPROXY=off go build -mod=vendor -trimpath \
    -o "$fixture/current/build/$binary" "./cmd/$binary")
  source=$fixture/previous/sources/$service
  mkdir -p "$source"
  git -C "$checkout" archive "$previous" | tar -x -C "$source"
  (cd "$source" && CGO_ENABLED=0 GOPROXY=off go build -mod=vendor -trimpath \
    -o "$fixture/previous/build/$binary" "./cmd/$binary")
done
for version in previous current; do
  cat > "$fixture/$version/build/Dockerfile" <<'DOCKER'
FROM scratch
COPY auth gateway storage rest realtime meta /
COPY --chown=65532:65532 data /data/
USER 65532:65532
DOCKER
  docker build --quiet --network none -t "upgrade-$version-$identifier" "$fixture/$version/build" >/dev/null
  touch "$fixture/$version/built"
done

# One .env for both versions: the previous release ignores PLATFORM_DB_PASSWORD.
environment=$fixture/environment
cat .env.example ci.env > "$environment"
"$fixture/current/build/auth" generate-signing-key >> "$environment"
mfa=$("$fixture/current/build/auth" generate-mfa-key)
echo "MFA_ENCRYPTION_KEY=$mfa" >> "$environment"
for key in POSTGRES_PASSWORD API_DB_PASSWORD AUTH_DB_PASSWORD REALTIME_DB_PASSWORD AUTHENTICATOR_DB_PASSWORD \
  PLATFORM_DB_PASSWORD ANON_KEY SERVICE_ROLE_KEY AUTH_SERVICE_SECRET REST_SERVICE_SECRET STORAGE_SERVICE_SECRET \
  REALTIME_SERVICE_SECRET META_SERVICE_SECRET; do
  value=$(openssl rand -hex 32)
  echo "$key=$value" >> "$environment"
done
for version in previous current; do
  cp "$environment" "$fixture/$version/compose/.env"
  # The previous release may not have this service: only change the image where it does.
  users=
  if grep -q '^  database-users:' "$fixture/$version/compose/docker-compose.yml"; then
    users=$(printf '  database-users:\n    image: %s' "$postgres_image")
  fi
  cat > "$fixture/$version/compose/live.yml" <<YAML
services:
  postgres:
    build: !reset null
    image: $postgres_image
    pull_policy: never
    ports: !override ["127.0.0.1::5432"]
$users
  gateway:
    build: !reset null
    image: upgrade-$version-$identifier
    entrypoint: /gateway
    depends_on: !reset []
    ports: !override ["127.0.0.1::8000"]
  auth:
    build: !reset null
    image: upgrade-$version-$identifier
    entrypoint: /auth
  rest:
    build: !reset null
    image: upgrade-$version-$identifier
    entrypoint: /rest
  realtime:
    build: !reset null
    image: upgrade-$version-$identifier
    entrypoint: /realtime
  storage:
    build: !reset null
    image: upgrade-$version-$identifier
    entrypoint: /storage
  meta:
    build: !reset null
    image: upgrade-$version-$identifier
    entrypoint: /meta
YAML
done
python3 "$here/check-upgrade.py" "$fixture" "$identifier" "$previous"
