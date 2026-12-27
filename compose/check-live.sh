#!/usr/bin/env bash
# Builds the actual services of the sibling checkouts. Only the gateway publishes a random loopback port.
set -euo pipefail
cd "$(dirname "$0")"
here=$PWD
fixture=$(mktemp -d)
identifier=$(cat /proc/sys/kernel/random/uuid)
image=backup-test-$identifier
source_project=source-$identifier
control_project=control-$identifier
destination=destination-$identifier
rotated=rotated-$identifier
export COMPOSE_FILE=docker-compose.yml:live.yml
unset COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PATH_SEPARATOR COMPOSE_DISABLE_ENV_FILE
cleanup() {
  local failed=0
  if [[ -f $fixture/live.yml ]]; then
    for project in "$source_project" "$control_project" "$destination" "$rotated"; do
      (cd "$fixture" && docker compose -p "$project" down --volumes) || failed=1
    done
  fi
  if [[ -f $fixture/built ]]; then
    docker image rm "$image" >/dev/null || failed=1
  fi
  rm -rf "$fixture" || failed=1
  if (( failed )); then exit 1; fi
}
trap cleanup EXIT
cp backup.sh restore.sh volumes.sh docker-compose.yml docker-compose.mfa-keys-file.yml "$fixture/"
cp -R postgres "$fixture/"
cat .env.example ci.env > "$fixture/.env"
mkdir -p "$fixture/build/data"
for service in auth gateway storage; do
  (cd "../../baseveo-$service" && CGO_ENABLED=0 go build -trimpath \
    -o "$fixture/build/$service" "./cmd/$service")
done
cd "$fixture"
cat > build/Dockerfile <<'DOCKER'
FROM scratch
COPY auth gateway storage /
COPY --chown=65532:65532 data /data/
USER 65532:65532
DOCKER
docker build --network none -t "$image" build
touch built
build/auth generate-signing-key >> .env
mfa=$(build/auth generate-mfa-key)
echo "MFA_ENCRYPTION_KEY=$mfa" >> .env
for key in ANON_KEY SERVICE_ROLE_KEY AUTH_SERVICE_SECRET REST_SERVICE_SECRET STORAGE_SERVICE_SECRET REALTIME_SERVICE_SECRET META_SERVICE_SECRET; do
  value=$(openssl rand -hex 32)
  echo "$key=$value" >> .env
done
cat > live.yml <<YAML
services:
  postgres:
    build: !reset null
    image: ${1:?pass the name of a local Baseveo Postgres image}
    pull_policy: never
  database-users:
    image: $1
  gateway:
    build: !reset null
    image: $image
    entrypoint: /gateway
    depends_on: !reset []
    ports: !override ["127.0.0.1::8000"]
  auth:
    build: !reset null
    image: $image
    entrypoint: /auth
  storage:
    build: !reset null
    image: $image
    entrypoint: /storage
YAML
export COMPOSE_PROJECT_NAME=$source_project
python3 "$here/check-live.py" "$control_project" "$destination" "$rotated"
