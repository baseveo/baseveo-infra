#!/usr/bin/env bash
# Inject failures at Docker command boundaries without contacting a daemon.
set -euo pipefail
cd "$(dirname "$0")"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cp backup.sh restore.sh volumes.sh docker-compose.yml "$fixture/"
cat .env.example ci.env > "$fixture/.env"
cd "$fixture"
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_ENV_FILES DOCKER_CONTEXT
export DOCKER_HOST=unix://"$fixture/missing.sock"
export real_docker
real_docker=$(command -v docker)
cat > docker <<'MOCK'
#!/usr/bin/env bash
set -eu
if [[ $1 == compose ]]; then
  if [[ " $* " == *" config "* ]]; then exec "$real_docker" "$@"; fi
  shift 3
  case $1 in
    ps) if [[ ${!#} != --quiet ]]; then echo "${!#}"; fi; exit 0 ;;
    stop) touch stopped; exit ;;
    start) echo "restart fault" >&2; exit 42 ;;
    exec) echo dump; exit ;;
  esac
fi
case "$1 $2" in
  'volume ls') printf '%s\n' baseveo_postgres-data baseveo_storage-data ;;
  'volume inspect') echo '[{"Driver":"local","Labels":{"com.docker.compose.project":"baseveo"}},{"Driver":"local","Labels":{"com.docker.compose.project":"baseveo"}}]' ;;
  'inspect --format') echo "exited:${STOP_CODE:-0}" ;;
  'inspect --type')
    if [[ $* == *Config.Env* ]]; then
      echo "[\"STORAGE_BACKEND=${CONTAINER_BACKEND:-}\",\"S3_BUCKET=files\"]"
    elif [[ ${!#} == postgres ]]; then
      echo '[{"Destination":"/var/lib/postgresql","Type":"volume","Name":"baseveo_postgres-data","RW":true}]'
    else
      echo '[{"Destination":"/data","Type":"volume","Name":"baseveo_storage-data","RW":true}]'
    fi ;;
  'run --rm') echo files ;;
  *) echo "Unexpected command" >&2; exit 1 ;;
esac
MOCK
chmod +x docker
export PATH="$fixture:$PATH"
mkdir archive
(cd archive && echo dump > database.dump && echo tar > storage.tar && sha256sum database.dump > SHA256SUMS)
if ./restore.sh --check archive >log 2>&1 || ! grep -q 'invalid backup' log; then
  echo "An incomplete manifest reached Docker" >&2
  exit 1
fi
(cd archive && sha256sum database.dump storage.tar > SHA256SUMS)
for file in storage.tar database.dump SHA256SUMS; do
  mv "archive/$file" saved
  if ./restore.sh archive >log 2>&1 || ! grep -q 'invalid backup' log; then
    echo "Missing $file reached Docker" >&2
    exit 1
  fi
  echo damaged >"archive/$file"
  if ./restore.sh archive >log 2>&1 || ! grep -q 'invalid backup' log; then
    echo "Corrupted $file reached Docker" >&2
    exit 1
  fi
  mv saved "archive/$file"
done
if ./backup.sh failed >log 2>&1 || [[ ! -e stopped || -f failed/SHA256SUMS ]] ||
  ! grep -q 'restart fault' log || ! grep -q 'docker compose start storage' log || grep -q 'done in' log; then
  echo "A failed restart did not leave a clear failure" >&2
  exit 1
fi
if STOP_CODE=137 ./backup.sh killed >log 2>&1 || [[ -e killed/database.dump ]] ||
  ! grep -q 'clean shutdown' log || ! grep -q 'restart fault' log; then
  echo "An unclean stop reached the dump or skipped recovery" >&2
  exit 1
fi
# A container that still has its former store: the copy would hold other files, or none.
rm stopped
if CONTAINER_BACKEND=s3 ./backup.sh former >log 2>&1 || [[ -e stopped || -e former ]] ||
  ! grep -q 'does not keep its files where the configuration says' log; then
  echo "A backup trusted a configuration that is not applied" >&2
  exit 1
fi
