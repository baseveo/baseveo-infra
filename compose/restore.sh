#!/usr/bin/env bash
# Restores a folder written by compose/backup.sh into a stopped Baseveo Compose stack whose
# volumes do not exist yet, for example on a new server.
#
#   compose/restore.sh [--check] <folder>
#
# compose/.env must be the one of the backed-up stack, or at least keep its JWT values and every
# MFA key in use when the backup was taken, including keys rotated out since (see the guide):
# without one, auth refuses to start and names it. Postgres creates its users from compose/.env, then
# the dump brings back every schema, row and privilege. The script never deletes a volume: it
# stops if one exists. When the files are in an S3 bucket, it leaves them there, and asks for
# S3_MAX_ORPHANS=0: files newer than the backup would otherwise pass for orphans. Guide:
# https://baseveo.com/docs/self-hosting/backup/
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
source "$here/volumes.sh"
check_only=false
if [[ ${1:-} == --check ]]; then
  check_only=true
  shift
fi
if [[ $# != 1 || -z $1 ]]; then
  echo "usage: compose/restore.sh [--check] <backup folder>" >&2
  exit 1
fi
source=$1

exec 9<"$here"
flock -n 9 || { echo "restore: another operation is in progress" >&2; exit 1; }
resolve_volumes
# Recompute the exact manifest. A truncated list can pass sha256sum --check.
declare -A payloads=([disk]=storage.tar [s3]=storage.s3 [disabled]=storage.disabled)
payload=${payloads[$storage_mode]}
unset "payloads[$storage_mode]"
if ! (cd -- "$source" &&
      for other in "${payloads[@]}"; do [[ ! -e $other ]] || exit 1; done &&
      [[ -s database.dump && -s $payload && -f SHA256SUMS &&
         -f database.dump && -f $payload && ! -L database.dump && ! -L $payload && ! -L SHA256SUMS ]] &&
      sha256sum database.dump "$payload" | cmp -s - SHA256SUMS); then
  echo "restore: invalid backup or mismatched Storage mode; check both payloads and SHA256SUMS" >&2
  exit 1
fi
if [[ $storage_mode == s3 && $orphans != 0 ]]; then
  echo "restore: set S3_MAX_ORPHANS=0 in compose/.env first, or Storage may delete the files sent to the bucket since this backup" >&2
  exit 1
fi
containers=$("${compose[@]}" ps --all --quiet)
if [[ -n $containers ]]; then
  echo "restore: remove the stack containers first: docker compose ... down" >&2
  exit 1
fi
printf 'Project: %s\nPostgres: %s\nStorage: %s\n' "$project" "$postgres_volume" "$storage_volume"
if [[ $storage_mode == s3 ]]; then
  echo "Bucket: $bucket"
  if [[ $(<"$source/storage.s3") != "$bucket" ]]; then
    echo "restore: this backup names another bucket, $(<"$source/storage.s3"): its files must already be copied, with the object baseveo-database" >&2
  fi
fi
check_volumes restore
if [[ $check_only == true ]]; then
  exit 0
fi
if [[ $storage_volume != - ]]; then
  image=$("${compose[@]}" config --images postgres)
fi

# Docker create succeeds even when the name was claimed after the list.
# Verify ownership before allowing any container to write to either volume.
reservation=$(cat /proc/sys/kernel/random/uuid)
reserve_volume() {
  local owner
  docker volume create --label "com.docker.compose.project=$project" \
    --label "com.docker.compose.volume=$1" --label "baseveo.restore=$reservation" "$2" >/dev/null
  owner=$(docker volume inspect --format '{{index .Labels "baseveo.restore"}}' "$2")
  if [[ $owner != "$reservation" ]]; then
    echo "restore: volume $2 was claimed by another operation" >&2
    exit 1
  fi
}
reserve_volume "$postgres_key" "$postgres_volume"
if [[ $storage_volume != - ]]; then
  reserve_volume "$storage_key" "$storage_volume"
fi
"${compose[@]}" create "${services_to_create[@]}"
check_mounts

echo "restore: database"
# A new volume: the image runs initdb/10-baseveo-users.sh, which creates the roles and users.
stop_postgres() {
  if ! "${compose[@]}" stop postgres; then
    echo "restore: failed to stop Postgres; check docker compose ps" >&2
    exit 1
  fi
}
trap stop_postgres EXIT
"${compose[@]}" up --detach --wait --no-recreate postgres
# --clean drops what the init script created (the empty auth schema) before the dump recreates
# it; one transaction, so a failure leaves an empty database rather than half of one.
"${compose[@]}" exec -T postgres pg_restore --username baseveo --dbname baseveo \
  --clean --if-exists --single-transaction --exit-on-error <"$source/database.dump"
# A backup taken before baseveo_platform existed restores its objects to baseveo_api and
# leaves them unprotected: the users script hands them over and keeps the guard, as on upgrade.
"${compose[@]}" exec -T postgres bash /docker-entrypoint-initdb.d/10-baseveo-users.sh

if [[ $storage_mode == disk ]]; then
  echo "restore: storage files"
  docker run --rm --interactive --volumes-from "$storage_container" "$image" \
    tar --extract --file - --directory /data --same-owner <"$source/storage.tar"
fi

trap - EXIT
stop_postgres
echo "restore: done; start the stack as usual (docker compose ... up -d)"
if [[ $storage_mode == s3 ]]; then
  echo "restore: Storage logs how many files of the bucket this backup does not know; keep S3_MAX_ORPHANS=0 until you have saved those you need"
fi
