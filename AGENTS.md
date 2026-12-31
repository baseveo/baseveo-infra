# baseveo-infra

Baseveo deployment configuration. No application code here.

## Commands

- `python3 compose/check-functions.py`: edge functions with the real services of the sibling checkouts, on a host that can isolate them (local Docker only, about a minute once the images are built); `bash compose/check-functions-config.sh` starts nothing
- `python3 compose/check-ssr.py`: the applications of the four framework guides, two instances each behind a load balancer, with the real services: users kept apart, races, limits in time, outages (local Docker only, about 3 minutes with the published images of `BASEVEO_VERSION`). `.github/workflows/ssr.yml` runs it, then a trial of the load test of `baseveo-gateway`: the sources of `main` every Monday and when the script changes, the published images on each version tag
- `bash compose/check-ssr-keys.sh`: the application keys reach the gateway only (starts nothing)
- `docker compose -f compose/docker-compose.yml config --quiet`: validates the configuration (requires `compose/.env`, see `compose/.env.example`)
- `compose/backup.sh [folder]` and `compose/restore.sh <folder>`: back up and restore the database and storage files of the Compose stack
- `bash compose/check-roles.sh`: Postgres users, owners of the internal objects and the `baseveo_guard` event triggers, on a fresh volume and on an upgraded one (local Docker only)
- `bash compose/check-upgrade.sh <postgres image> <previous tag>`: upgrade of a previous release in place and restore of both backups, with the real services and CLIs of the sibling checkouts (local Docker only)
- `bash compose/check-published.sh [version] [previous version]`: install of the previous version, upgrade and restore of its backup, with the published images and the commands of the guides (local Docker only, ports 80 and 443 free, about a minute). `.github/workflows/published.yml` runs it on each version tag; a change to the production guide goes there too
- `docker build --tag caddy-to-check compose/caddy/image && bash compose/check-caddy-image.sh caddy-to-check`: our build of Caddy, and an upgrade from the pinned image that keeps the certificates (local Docker only, about two minutes, nearly all for the build)
- `python3 compose/check-profiles.py`: the four profiles with the real services of the sibling checkouts: start-up, outages, stop, change of profile, sessions of server-rendered applications (local Docker only, about 3 minutes once the images are built)
- `python3 compose/check-s3.py`: install, backup and restore with the files in an S3 bucket, with the real services of the sibling checkouts (local Docker only, less than a minute once the images are built)
- CI (`.github/workflows/check.yml`, on every push to `main` and every pull request): `docker compose config` with `compose/.env.example`, alone and with `compose/docker-compose.production.yml`, then the stack's Postgres started alone, where each extension of the image is enabled and used, then `compose/check-roles.sh`; `compose/check-profiles.py` and `compose/check-s3.py` with the `main` branch of each service
- `compose/functions/`: the seccomp and AppArmor profiles of edge functions, for a server that has no checkout of `baseveo-functions`. They are copies of its `docker/`: `functions.yml` compares them, then runs `compose/check-functions.py`. A change to both goes into `baseveo-functions` first
- `.github/workflows/release-caddy.yml`, by hand from `main`: publishes `compose/caddy/image` as `ghcr.io/baseveo/baseveo-caddy:v<Caddy version>-<number>`. Servers run it once its digest is in `compose/docker-compose.production.yml`. For a vulnerability in Go, move the `golang` image of its `Dockerfile`; for one in a dependency, `go get` the fixed version in that folder, then `go mod tidy`
- DCO (`.github/workflows/dco.yml`, on every pull request): fails if a commit is not signed off by its own author; rules in `CONTRIBUTING.md` of `Baseveo/.github`
- Security (`.github/workflows/security.yml`, on every push to `main`, every pull request and every Monday): gitleaks on the whole history and zizmor on the workflows, through the workflow shared in `Baseveo/.github` and pinned to one of its commits; false positives of gitleaks go in `.gitleaksignore`

## Conventions

- One folder per tool: `compose/`, then `helm/` and `terraform/` when they arrive.
- Only the gateway is exposed publicly (in production, only Caddy in front of it); the other services stay on the internal network.
- Fixed internal ports: gateway 8000, auth 8001, rest 8002, realtime 8003, storage 8004, meta 8005, functions 8006.
- `COMPOSE_PROFILES` (`auth`, `api`, `backend`, `full`) lists the services in the `profiles` of `compose/docker-compose.yml`; the gateway (`internal/config/profile.go`), the users script and `baseveo-cli` hold the same matrix. A value that only some profiles need is optional in Compose (`:-`), and refused when missing by the program that reads it.
- Edge functions belong to no profile: `compose/docker-compose.functions.yml` adds them to any of them, and `FUNCTIONS_SERVICE_SECRET` and `FUNCTIONS_DB_PASSWORD` turn them on in the gateway and in the users script.
- Each service has a `healthcheck` that runs its image's `healthcheck` command; nothing restarts an unhealthy service.
- `compose/volumes.sh` lists the Storage settings that the backup scripts understand and refuses any other: a new setting that moves the files goes there, with its case in `check-volumes.sh`.
- No versioned secrets: only `.env.example` files.
- `compose/postgres/initdb/10-baseveo-users.sh` is the only place that creates users, sets owners and installs the guard, and stays idempotent: it runs on a fresh volume, on upgrades and after every restore. `baseveo-cli/internal/stack/10-baseveo-users.sh` is an identical copy.
