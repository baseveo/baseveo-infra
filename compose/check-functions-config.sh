#!/usr/bin/env bash
# Checks, without starting anything, that edge functions are off without their overlay, that the
# overlay goes on top of the others, and that their service gets the rights of the contract and no
# secret of another service. Fixture values only.
set -euo pipefail
cd "$(dirname "$0")"
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PATH_SEPARATOR COMPOSE_DISABLE_ENV_FILE
fail() { echo "$1" >&2; exit 1; }
config() { docker compose --env-file .env.example --env-file ci.env -f docker-compose.yml "$@" config --format json; }

config -f docker-compose.production.yml | jq -e '
  (.services | has("functions") | not) and (.services.gateway.environment | has("FUNCTIONS_SERVICE_SECRET") | not)
  and (.services.postgres.environment | has("FUNCTIONS_DB_PASSWORD") | not)' >/dev/null || fail "edge functions are not off by default"

BASEVEO_VERSION=v1.0.0-beta.1 config -f docker-compose.production.yml -f docker-compose.release.yml -f docker-compose.functions.yml |
  jq -e '
    .services as $services | $services.functions as $functions
    | $functions.image == "ghcr.io/baseveo/baseveo-functions:v1.0.0-beta.1"
    and $functions.cap_drop == ["ALL"] and $functions.cap_add == ["CHOWN", "SETGID", "SETUID"]
    and $functions.read_only and (($functions.privileged // false) | not) and (($functions.volumes // []) == []) and (($functions.ports // []) == [])
    and ($functions.security_opt | index("no-new-privileges") != null and index("apparmor=baseveo-functions") != null and any(startswith("seccomp=") and endswith("seccomp.json")))
    and $services.gateway.environment.FUNCTIONS_SERVICE_SECRET == $functions.environment.GATEWAY_SECRET
    # The service and its database user, and nobody else, know what belongs to functions.
    and ([$services | to_entries[] | select(.value.environment // {} | .[] | tostring | contains("fixture-functions-password")) | .key] | unique) == ["database-users", "functions", "postgres"]
    and ([$services | to_entries[] | select(.value.environment // {} | has("FUNCTIONS_ENCRYPTION_KEYS")) | .key]) == ["functions"]
    and ([$services | to_entries[] | select(.value.environment // {} | .[] | tostring | contains("fixture-deploy-key")) | .key]) == ["gateway"]
    and ([$functions.environment[] | tostring | select(test("service-role|signing|api-password|platform-password|auth-|rest-|storage-|realtime-|meta-"))] == [])
  ' >/dev/null || fail "the service of edge functions does not get what the contract says"

# An operator's own choice, 0 included, reaches the service.
FUNCTIONS_PROCESSES=2 FUNCTIONS_SPARES=0 config -f docker-compose.functions.yml |
  jq -e '.services.functions.environment | .FUNCTIONS_PROCESSES == "2" and .FUNCTIONS_SPARES == "0"' >/dev/null || fail "the settings of edge functions do not reach their service"

for missing in FUNCTIONS_DB_PASSWORD FUNCTIONS_SERVICE_SECRET FUNCTIONS_ENCRYPTION_KEYS; do
  if env "$missing=" docker compose --env-file .env.example --env-file ci.env -f docker-compose.yml -f docker-compose.functions.yml config --quiet 2>/dev/null; then
    fail "the overlay resolves without $missing"
  fi
done
echo "Edge functions are off by default, and their service gets nothing of another one"
