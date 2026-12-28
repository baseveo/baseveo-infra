#!/usr/bin/env bash
# Use real Compose interpolation, but never let a data operation reach Docker.
set -euo pipefail
cd "$(dirname "$0")"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cp docker-compose*.yml *.sh "$fixture/"
cat .env.example ci.env > "$fixture/.env"
cd "$fixture"
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE COMPOSE_PATH_SEPARATOR
export DOCKER_HOST=unix://"$fixture/missing.sock"
unset DOCKER_CONTEXT
export real_docker
real_docker=$(command -v docker)
cat > docker <<'MOCK'
#!/usr/bin/env bash
set -eu
if [[ $1 == compose ]]; then
  if [[ " $* " == *" config "* ]]; then exec "$real_docker" "$@"; fi
  shift
  if [[ $1 == --file ]]; then shift 2; fi
  case $1 in
    ps) if [[ ${!#} != --quiet ]]; then echo "${!#}"; fi; exit 0 ;;
    exec|stop|start|up|create) echo "$1" >> operations; exit ;;
  esac
fi
case "$1 $2" in
  'volume ls' ) [[ -z ${race:-} ]] || exit 0; echo "engine unavailable" >&2; exit 42 ;;
  'volume create') echo "${!#}" >> claims; exit ;;
  'volume inspect') echo other-owner; exit ;;
  'run --rm') echo "$*" >> operations; exit ;;
esac
echo "Unexpected Docker call" >&2
exit 1
MOCK
chmod +x docker
export PATH="$fixture:$PATH"
echo 'COMPOSE_PROJECT_NAME=projecttest' >> .env
if ./backup.sh copy >log 2>&1 || [[ -e operations ]] || ! grep -q "engine unavailable" log; then
  echo "Backup used an unchecked volume" >&2
  exit 1
fi
mkdir archive
(cd archive && echo dump > database.dump && echo tar > storage.tar && sha256sum database.dump storage.tar > SHA256SUMS)
if ./restore.sh archive >log 2>&1 || [[ -e operations ]] || ! grep -q 'engine unavailable' log; then
  echo "Restore did not fail safely on a volume lookup error" >&2
  exit 1
fi

if race=true ./restore.sh archive >log 2>&1 || [[ -e operations ]] ||
  ! grep -q 'claimed by another operation' log; then
  echo "Restore accepted a volume created concurrently" >&2
  exit 1
fi
[[ $(cat claims) == projecttest_postgres-data ]]

# Load the same resolver as both entry points.
here=$PWD
source ./volumes.sh
check_names() {
  resolve_volumes
  [[ $project == "$1" && $postgres_volume == "$2" && $storage_volume == "$3" ]]
}
check_names projecttest projecttest_postgres-data projecttest_storage-data
export COMPOSE_PROJECT_NAME=exported
check_names exported exported_postgres-data exported_storage-data
unset COMPOSE_PROJECT_NAME
sed -i '/^COMPOSE_PROJECT_NAME=/d' .env
check_names baseveo baseveo_postgres-data baseveo_storage-data

export COMPOSE_FILE=docker-compose.yml:docker-compose.production.yml
check_names baseveo baseveo_postgres-data baseveo_storage-data
export BASEVEO_VERSION=v1.0.0-beta.1 COMPOSE_FILE=$COMPOSE_FILE:docker-compose.release.yml
check_names baseveo baseveo_postgres-data baseveo_storage-data
export COMPOSE_FILE=docker-compose.yml:override.yml
cat > override.yml <<'YAML'
volumes:
  postgres-data: {name: custom.db}
  storage-data: {name: custom-files}
YAML
check_names baseveo custom.db custom-files
reject_model() {
  echo "$1" > override.yml
  if (resolve_volumes) >log 2>&1; then
    echo "Expected unsafe volume configuration to fail" >&2
    exit 1
  fi
}
reject_model 'services: {storage: {volumes: ["./files:/data"]}}'
reject_model 'services: {postgres: {volumes: ["./db:/var/lib/postgresql"]}}'
reject_model 'volumes: {storage-data: {name: baseveo_postgres-data}}'
reject_model 'services: {storage: {environment: {STORAGE_PATH: /other}}}'
reject_model 'services: {storage: {volumes: ["other:/data/subdir"]}}
volumes: {other: {}}'
reject_model 'volumes: {storage-data: {external: true}}'
reject_model 'volumes: {storage-data: {driver_opts: {type: nfs}}}'
# Any object store setting that Storage does not read must fail closed.
reject_model 'services: {storage: {environment: {STORAGE_BACKEND: s3}}}'
reject_model 'services: {storage: {environment: {STORAGE_BACKEND: gcs, S3_BUCKET: files}}}'
reject_model 'services: {storage: {environment: {STORAGE_BACKEND: s3, S3_BUCKET: files, S3_ENDPOINT: "https://key:secret@example.com"}}}'
reject_model 'services: {storage: {environment: {S3_SESSION_TOKEN: test}}}'
reject_model 'services: {storage: {environment: {STORAGE_S3_BUCKET: files}}}'
reject_model 'services: {storage: {environment: {AWS_ACCESS_KEY_ID: test}}}'
reject_model 'services: {storage: {environment: {R2_ACCOUNT_ID: test}}}'

# The same settings from compose/.env, as on a server.
check_store_settings() {
  resolve_volumes
  if [[ "$storage_mode|$bucket|$orphans" != "$1" ]]; then
    echo "Expected $1, resolved $storage_mode|$bucket|$orphans" >&2
    exit 1
  fi
}
export COMPOSE_FILE=docker-compose.yml:docker-compose.production.yml
check_store_settings 'disk|-|-'
echo 'STORAGE_BACKEND=disk' >> .env
check_store_settings 'disk|-|-'
printf '%s\n' STORAGE_BACKEND=s3 S3_REGION=eu-west-3 S3_BUCKET=files S3_ACCESS_KEY_ID=fixture-key-id S3_SECRET_ACCESS_KEY=fixture-key >> .env
check_store_settings 's3|s3://files/ at AWS eu-west-3|-'
printf '%s\n' S3_REGION=auto S3_PREFIX=baseveo/ S3_ENDPOINT=https://account.r2.cloudflarestorage.com S3_MAX_ORPHANS=0 >> .env
check_store_settings 's3|s3://files/baseveo/ at https://account.r2.cloudflarestorage.com|0'
echo 'S3_MAX_ORPHANS=10' >> .env
check_store_settings 's3|s3://files/baseveo/ at https://account.r2.cloudflarestorage.com|-'
docker compose config --format json | jq -e '
  [.services | to_entries[] | select(.value.environment // {} | any(.[]; tostring | contains("fixture-key"))) | .key] == ["storage"]' >/dev/null ||
  { echo "The bucket credentials do not reach storage alone" >&2; exit 1; }

# A backup of the other kind stops before Docker, and so does one that could delete newer files.
unset race
refuse() {
  if ./restore.sh --check "$1" >log 2>&1 || ! grep -Fq "$2" log; then
    echo "Expected a refusal with: $2" >&2
    exit 1
  fi
}
refuse archive 'mismatched Storage mode'
mkdir remote
(cd remote && echo dump > database.dump && echo 's3://files/baseveo/ at https://account.r2.cloudflarestorage.com' > storage.s3 && sha256sum database.dump storage.s3 > SHA256SUMS)
refuse remote 'set S3_MAX_ORPHANS=0'
echo 'S3_MAX_ORPHANS=0' >> .env
refuse remote 'engine unavailable'
touch remote/storage.tar
refuse remote 'mismatched Storage mode'
rm remote/storage.tar
echo 'STORAGE_BACKEND=' >> .env
refuse remote 'mismatched Storage mode'
