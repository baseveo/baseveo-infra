# Shared by backup.sh and restore.sh. Keep the full model (including secrets)
# inside the pipe and return only validated identifiers. storage_mode says where the files are:
# disabled, disk or s3, and bucket names the bucket, without its credentials.
resolve_volumes() {
  local identifiers services
  compose=(docker compose)
  if [[ -z ${COMPOSE_FILE:-} ]]; then
    compose+=(--file "$here/docker-compose.yml")
  fi
  if ! identifiers=$("${compose[@]}" config --format json | jq -er '
    def data_volume($service; $path):
      . as $model |
      [.services[$service].volumes[]? |
        select(.target == $path or (.target | startswith($path + "/")))] |
      select(length == 1) | .[0] |
      select(.target == $path and .type == "volume" and .source and
             (.read_only | not) and (.volume.subpath | not)) |
      .source as $key | $model.volumes[$key] |
      select((.external | not) and (.driver // "local") == "local" and
             (.driver_opts | length) == 0 and (.name | test("^[a-zA-Z0-9][a-zA-Z0-9_.-]+\\z"))) |
      [$key, .name];
    data_volume("postgres"; "/var/lib/postgresql") as $database |
    (if .services.storage then
       # Refuse any storage or object store setting unknown here, so that another remote
       # store is never copied as an empty disk.
       select(.services.storage.environment | .STORAGE_PATH == "/data" and
         all(keys[]; test("^(STORAGE_(PATH|BACKEND)|S3_(ENDPOINT|REGION|BUCKET|PREFIX|ACCESS_KEY_ID|SECRET_ACCESS_KEY|MAX_ORPHANS))$") or
           (test("^(STORAGE|S3|AWS|R2)_") | not))) |
       data_volume("storage"; "/data")
     else ["-", "-"] end) as $files |
    select($database[1] != $files[1]) |
    (if .services.storage then .services.storage.environment |
       (.STORAGE_BACKEND // "" | if . == "" then "disk" else . end) as $mode |
       if $mode == "disk" then ["disk", "-", "-"]
       else select($mode == "s3" and (.S3_BUCKET // "") != "" and
                   ([.S3_ENDPOINT, .S3_REGION, .S3_BUCKET, .S3_PREFIX] | all(. // "" | test("^[^\\s@?#]*\\z")))) |
         ["s3", "s3://\(.S3_BUCKET)/\(.S3_PREFIX // "") at \(if (.S3_ENDPOINT // "") == "" then "AWS \(.S3_REGION // "")" else .S3_ENDPOINT end)",
          (.S3_MAX_ORPHANS // "" | if test("^0+%?\\z") then "0" else "-" end)]
       end
     else ["disabled", "-", "-"] end) as $store |
    ([.name] + $database + $files + $store) | @tsv
  '); then
    echo "Expected distinct local named volumes at /var/lib/postgresql and /data, and STORAGE_BACKEND empty, disk, or s3 with its S3_ settings" >&2
    exit 1
  fi
  IFS=$'\t' read -r project postgres_key postgres_volume storage_key storage_volume storage_mode bucket orphans <<< "$identifiers"
  volumes=("$postgres_volume")
  services_to_create=(postgres)
  if [[ $storage_volume == - ]]; then
    # Only a declared, inactive profile may omit Storage.
    services=$("${compose[@]}" --profile "*" config --services)
    if ! grep -Fxq storage <<< "$services"; then
      echo "Storage is missing from the Compose model" >&2
      exit 1
    fi
    storage_container=$("${compose[@]}" --profile "*" ps --all --quiet storage)
    if [[ -n $storage_container ]]; then
      echo "Storage is disabled but a container still exists; check the active profiles" >&2
      exit 1
    fi
  else
    volumes+=("$storage_volume")
    services_to_create+=(storage)
  fi
}

check_volumes() {
  local names volume
  # A failed inspect cannot distinguish an absent volume from a daemon error.
  if ! names=$(docker volume ls --format '{{.Name}}'); then
    echo "$1: cannot list Docker volumes" >&2
    exit 1
  fi
  for volume in "${volumes[@]}"; do
    if [[ $'\n'$names$'\n' == *$'\n'"$volume"$'\n'* ]]; then
      if [[ $1 == restore ]]; then
        echo "restore: volume $volume already exists; choose a fresh destination" >&2
        exit 1
      fi
    elif [[ $1 == backup ]]; then
      echo "backup: volume $volume is missing" >&2
      exit 1
    fi
  done
}

# A changed override can point at an existing volume unrelated to the container.
check_mount() {
  local container=$4
  if [[ -z $container || $container == *$'\n'* ]] ||
    ! docker inspect --type container --format '{{json .Mounts}}' "$container" |
      jq -e --arg path "$2" --arg name "$3" '
        map(select(.Destination == $path or (.Destination | startswith($path + "/")))) |
        length == 1 and (.[0] | .Destination == $path and .Type == "volume" and .Name == $name and .RW)
      ' >/dev/null; then
    echo "Expected one $1 container mounting $3 at $2" >&2
    exit 1
  fi
}

# compose/.env may have changed since the container was created: its files are elsewhere then.
check_store() {
  local actual expected
  actual=$(docker inspect --type container --format '{{json .Config.Env}}' "$storage_container" | jq -r '
    map(capture("^(?<key>[^=]*)=(?<value>.*)$"; "s")) | from_entries |
    if (.STORAGE_BACKEND // "") | . == "" or . == "disk" then "disk"
    else [.STORAGE_BACKEND, .S3_ENDPOINT, .S3_REGION, .S3_BUCKET, .S3_PREFIX] | map(. // "") | join(" ") end')
  expected=$("${compose[@]}" config --format json | jq -r '
    .services.storage.environment |
    if (.STORAGE_BACKEND // "") | . == "" or . == "disk" then "disk"
    else [.STORAGE_BACKEND, .S3_ENDPOINT, .S3_REGION, .S3_BUCKET, .S3_PREFIX] | map(. // "") | join(" ") end')
  if [[ -z $actual || $actual != "$expected" ]]; then
    echo "The storage container does not keep its files where the configuration says; apply it first with docker compose ... up -d" >&2
    exit 1
  fi
}

check_mounts() {
  local postgres_container
  postgres_container=$("${compose[@]}" ps --all --quiet postgres)
  check_mount postgres /var/lib/postgresql "$postgres_volume" "$postgres_container"
  if [[ $storage_volume != - ]]; then
    storage_container=$("${compose[@]}" ps --all --quiet storage)
    check_mount storage /data "$storage_volume" "$storage_container"
    check_store
  fi
  if ! docker volume inspect "${volumes[@]}" |
    jq -e --arg project "$project" --argjson count "${#volumes[@]}" '
      length == $count and all(.[]; .Driver == "local" and (.Options | length) == 0
        and .Labels["com.docker.compose.project"] == $project)
    ' >/dev/null; then
    echo "Expected local volumes to belong to project $project" >&2
    exit 1
  fi
}
