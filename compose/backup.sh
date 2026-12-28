#!/usr/bin/env bash
# Backs up a running Baseveo Compose stack into one folder: the database (pg_dump, custom
# format) and the storage files, taken together so that they match. When the files are in an S3
# bucket, they stay there: the folder only names the bucket.
#
#   compose/backup.sh [folder]     default: backups/<UTC date and time>
#
# The storage service is stopped while the backup runs, so that no file is added or removed
# between the database dump and the copy of the files; the other services keep running. With a
# bucket it keeps running too: nothing is copied. The
# folder holds the users' data, including password hashes: keep it as private as compose/.env,
# which it does not contain. compose/restore.sh puts it back. Guide:
# https://baseveo.com/docs/self-hosting/backup/
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
source "$here/volumes.sh"
target=${1:-backups/$(date -u +%Y%m%dT%H%M%SZ)}

# Serialize operations in this checkout, including the interval while Storage is stopped.
exec 9<"$here"
flock -n 9 || { echo "backup: another operation is in progress" >&2; exit 1; }
resolve_volumes
check_volumes backup
if [[ -e $target ]]; then
  contents=$(ls -A -- "$target")
  if [[ -n $contents ]]; then
    echo "backup: $target is not empty" >&2
    exit 1
  fi
fi
check_mounts
postgres=$("${compose[@]}" ps --quiet --status running postgres)
if [[ -z $postgres ]]; then
  echo "backup: postgres is not running" >&2
  exit 1
fi
# The tar of the stack's Postgres image copies the files: no other image to download.
image=$("${compose[@]}" config --images postgres)

umask 077
mkdir -p -- "$target"

# A running container or /healthz alone cannot confirm a database-backed read.
# Pass the internal header over stdin, never in arguments or diagnostics.
storage_ready() {
  docker inspect --format '{{json .Config.Env}}' "$storage_container" |
    jq -er '.[] | select(startswith("GATEWAY_SECRET=")) | ltrimstr("GATEWAY_SECRET=")' |
    docker run --rm --interactive --pull never --network "container:$storage_container" \
      --entrypoint timeout "$image" 3 bash -ec '
      IFS= read -r secret
      exec 3<>/dev/tcp/127.0.0.1/8004
      printf "GET /bucket HTTP/1.1\r\nHost: storage\r\nX-Baseveo-Role: anon\r\nX-Baseveo-Gateway-Secret: %s\r\nConnection: close\r\n\r\n" "$secret" >&3
      IFS= read -r status <&3
      [[ $status == "HTTP/1.1 200 "* ]]
    '
}

resume_storage() {
  local deadline
  if "${compose[@]}" start storage; then
    deadline=$((SECONDS + 30))
    until (( SECONDS >= deadline )); do
      if storage_ready 2>/dev/null; then return 0; fi
      sleep 1 || break
    done
  fi
  echo "backup: Storage is not ready; check docker compose ps and logs, run docker compose start storage and verify a bucket read" >&2
  return 1
}

# Defer a signal during restart until the readiness check has finished.
finish_restart() {
  local pending=0 result=0
  trap 'pending=130' INT
  trap 'pending=143' TERM
  trap 'pending=129' HUP
  resume=false
  resume_storage || result=$?
  trap - INT TERM HUP
  if (( pending )); then
    echo "backup: interrupted during Storage recovery" >&2
    return "$pending"
  fi
  return "$result"
}

recover() {
  local status=$?
  trap - EXIT
  if [[ $resume == true ]]; then
    if ! finish_restart && (( status == 0 )); then status=1; fi
  fi
  exit "$status"
}
resume=false
trap recover EXIT
trap 'echo "backup: interrupted" >&2; exit 130' INT
trap 'echo "backup: terminated" >&2; exit 143' TERM
trap 'echo "backup: hangup" >&2; exit 129' HUP

if [[ $storage_volume == - ]]; then
  # A previous full install could leave file references behind after a profile change.
  empty=$("${compose[@]}" exec -T postgres psql -XAt -v ON_ERROR_STOP=1 -U baseveo -d baseveo \
    -c "SELECT to_regclass('storage.objects') IS NULL")
  if [[ $empty != t ]]; then
    echo "backup: Storage metadata exists; enable Storage before backing up" >&2
    exit 1
  fi
elif [[ $storage_mode == disk ]]; then
  storage=$("${compose[@]}" ps --quiet --status running storage)
  if [[ -n $storage ]]; then
    resume=true
    "${compose[@]}" stop storage
    state=$(docker inspect --format '{{.State.Status}}:{{.State.ExitCode}}' "$storage_container")
    if [[ $state != exited:0 ]]; then
      echo "backup: Storage did not report a clean shutdown ($state)" >&2
      exit 1
    fi
  fi
fi

echo "backup: database"
"${compose[@]}" exec -T postgres pg_dump --username baseveo --dbname baseveo --format custom >"$target/database.dump"

if [[ $storage_volume == - ]]; then
  echo 'Storage disabled' >"$target/storage.disabled"
  payload=storage.disabled
elif [[ $storage_mode == s3 ]]; then
  echo "$bucket" >"$target/storage.s3"
  payload=storage.s3
else
  # Reuse the verified container mount. A named -v could recreate a vanished volume.
  echo "backup: storage files"
  docker run --rm --volumes-from "$storage_container:ro" "$image" \
    tar --create --file - --directory /data --exclude './.upload-*' . >"$target/storage.tar"
  payload=storage.tar
fi

if [[ $resume == true ]]; then
  finish_restart
fi
if [[ ! -s $target/database.dump || ! -s $target/$payload ]]; then
  echo "backup: empty backup payload" >&2
  exit 1
fi
# Publish the completion marker atomically, only after both operations succeeded.
(cd -- "$target" && sha256sum database.dump "$payload" >.checksums && mv .checksums SHA256SUMS)
echo "backup: done in $target"
if [[ $storage_mode == s3 ]]; then
  echo "backup: the files are not in it, they stay in $bucket"
fi
