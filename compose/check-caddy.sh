#!/usr/bin/env bash
# Checks the production Caddyfile with fixture values: the API's host name sends only the public
# API to the gateway, never /meta/v1 nor Studio, and Studio has a host name of its own, behind
# the dashboard password, in the full profile only. Needs Docker, for Caddy's own reading of the
# file. An argument names another image to check than the pinned one.
set -euo pipefail
cd "$(dirname "$0")/.."
files=$(cat compose/caddy/Caddyfile compose/caddy/studio/*.caddy | sha256sum | cut -c1-12)
grep -Fqx "      com.baseveo.caddy-files: $files" compose/docker-compose.production.yml || {
  echo "Set com.baseveo.caddy-files to $files in compose/docker-compose.production.yml:" \
    "without it, an upgrade keeps the old Caddy configuration" >&2
  exit 1
}
# The version that servers run.
image=${1:-$(sed -n 's|^    image: \(ghcr.io/baseveo/baseveo-caddy:.*@sha256:.*\)$|\1|p' compose/docker-compose.production.yml)}
[[ -n $image ]] || { echo "Pin the Caddy image by digest in compose/docker-compose.production.yml" >&2; exit 1; }
# The routes of a profile; the other arguments are more settings of the container.
adapt() {
  local profile=$1
  shift
  docker run --rm \
    -e BASEVEO_PROFILE="$profile" -e BASEVEO_DOMAIN=api.example.com -e ACME_EMAIL=admin@example.com "$@" \
    -v "$PWD/compose/caddy/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$PWD/compose/caddy/studio:/etc/caddy/studio:ro" \
    "$image" caddy adapt --config /etc/caddy/Caddyfile 2>/dev/null
}
studio=(-e STUDIO_DOMAIN=studio.example.com -e DASHBOARD_USERNAME=admin -e DASHBOARD_PASSWORD_HASH=fixture
  -e 'DASHBOARD_ALLOWED_IPS=0.0.0.0/0 ::/0')
adapt full "${studio[@]}" |
  jq -e '
    def site($host): [.apps.http.servers[].routes[] | select(.match[0].host == [$host])];
    (site("api.example.com") | [.. | .dial? // empty] | unique) == ["gateway:8000"]
    and (site("api.example.com") | [.. | .path? // empty | .[]]
      | index("/meta/v1") == null and index("/functions/v1/*") != null)
    and (site("studio.example.com") | [.. | .dial? // empty] | unique) == ["studio:8080"]
    and (site("studio.example.com") | [.. | .handler? // empty] | index("authentication") != null)
  ' >/dev/null || { echo "Unexpected routes in compose/caddy/Caddyfile" >&2; exit 1; }

# Without Studio, its settings may be empty and only the API is served.
for profile in auth api backend; do
  adapt "$profile" -e STUDIO_DOMAIN= -e DASHBOARD_USERNAME= -e DASHBOARD_PASSWORD_HASH= |
    jq -e '([.apps.http.servers[].routes[].match[0].host[]] == ["api.example.com"])
      and ([.. | .dial? // empty] | unique) == ["gateway:8000"]' >/dev/null ||
    { echo "Unexpected routes in the $profile profile" >&2; exit 1; }
done

# With Studio, Caddy refuses to start while its host name or its password is missing.
for missing in STUDIO_DOMAIN DASHBOARD_USERNAME DASHBOARD_PASSWORD_HASH; do
  if adapt full "${studio[@]}" -e "$missing=" >/dev/null; then
    echo "Caddy accepts the full profile without $missing" >&2
    exit 1
  fi
done
