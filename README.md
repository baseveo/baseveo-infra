# baseveo-infra

Baseveo deployment: Docker Compose for simple self-hosting and for developing the services themselves. To develop an application, `baseveo start` (`baseveo-cli`) runs one stack per project without cloning the services. Helm charts and Terraform will live here too.

## Prerequisites

All the service repos cloned next to this one:

```
baseveo/
  baseveo-infra/
  baseveo-gateway/
  baseveo-auth/
  baseveo-rest/
  baseveo-realtime/
  baseveo-storage/
  baseveo-meta/
  baseveo-studio/
  baseveo-functions/ # only for edge functions
  baseveo-go/        # only to update the services' dependencies
```

## Container logs

Each Compose service, including Caddy, uses Docker's local driver with five files of up to 20 MB each. Budget roughly 100 MB per container before compression, separate from application volumes and backups. Read recent entries with `docker compose logs --since 1h auth` using the active stack's Compose files. Recreate existing containers during the next planned upgrade for new logging options to apply.

## Running the stack

```bash
cp compose/.env.example compose/.env
chmod 600 compose/.env
```

Choose the services with `COMPOSE_PROFILES` (`full` in the example file, see [Profiles](#profiles)), then fill in the empty values of `compose/.env`: the stack refuses to start while a required one is empty, and the gateway, Studio and the services refuse any key or secret containing `change-me`. Use `openssl rand -hex 24` for `POSTGRES_PASSWORD`, `API_DB_PASSWORD`, `AUTH_DB_PASSWORD`, `REALTIME_DB_PASSWORD`, `AUTHENTICATOR_DB_PASSWORD` and `PLATFORM_DB_PASSWORD` (they go into a URL), `openssl rand -base64 48` for `ANON_KEY`, `SERVICE_ROLE_KEY` and the five `*_SERVICE_SECRET`. These commands fill in each one that is still empty:

```bash
for name in POSTGRES_PASSWORD API_DB_PASSWORD AUTH_DB_PASSWORD REALTIME_DB_PASSWORD AUTHENTICATOR_DB_PASSWORD PLATFORM_DB_PASSWORD; do
  sed -i "s|^$name=$|$name=$(openssl rand -hex 24)|" compose/.env
done
for name in ANON_KEY SERVICE_ROLE_KEY AUTH_SERVICE_SECRET REST_SERVICE_SECRET \
  REALTIME_SERVICE_SECRET STORAGE_SERVICE_SECRET META_SERVICE_SECRET; do
  sed -i "s|^$name=$|$name=$(openssl rand -base64 48)|" compose/.env
done
```

`JWT_SIGNING_KEY` and `JWT_PUBLIC_KEYS` form the hybrid ML-DSA-65 and Ed25519 key pair that signs access tokens. OpenSSL cannot produce it: the auth service prints it, ready to paste into `compose/.env`. Only auth gets the private key; auth, the gateway and realtime get the public keys.

```bash
docker run --rm $(docker build -q ../baseveo-auth) generate-signing-key
```

`MFA_ENCRYPTION_KEY` encrypts the secrets of TOTP second factors: `openssl rand -base64 32`, or the auth service's `generate-mfa-key`. When empty, the second factor is disabled. Losing it makes every enrolled factor unusable. `ANONYMOUS_SIGN_IN_ENABLED=true` turns on anonymous sign-in.

`CAPTCHA_PROVIDER` (`turnstile` or `hcaptcha`) and `CAPTCHA_SECRET`, the provider's secret key, make sign-up, password sign-in, anonymous sign-in and the routes that send emails require a CAPTCHA. The application must show the provider's widget first, see "CAPTCHA" in the README of `baseveo-auth`; auth must be able to reach the provider over HTTPS, and refuses these requests when it cannot.

To change the MFA key without signing anyone out, follow the auth service's rotation steps: `MFA_ENCRYPTION_KEY` is the key `legacy`, `MFA_ENCRYPTION_KEYS` lists the other keys as `ID:key`, comma separated, and `MFA_ENCRYPTION_KEY_ID` names the one that encrypts. Add the new key with `MFA_ENCRYPTION_KEY_ID=legacy` and restart auth, then set `MFA_ENCRYPTION_KEY_ID` to the new ID and restart it again, then reseal the stored secrets and see what each key still protects:

```bash
docker compose -f compose/docker-compose.yml up -d auth
docker compose -f compose/docker-compose.yml run --rm auth mfa-keys rotate
docker compose -f compose/docker-compose.yml run --rm auth mfa-keys status
```

`rotate` can be stopped and run again: it resumes. Recovery codes cannot be resealed, so the old key stays needed until `status` shows nothing left for it. Remove it then, but keep a copy with the backups taken before the rotation: auth refuses to start when a factor or an unused recovery code needs a key it lacks, and names the key, so a restored backup needs its keys back.

To keep the keys out of `compose/.env`, for example in a file written by a secret manager, add `compose/docker-compose.mfa-keys-file.yml` to the Compose files and set `MFA_ENCRYPTION_KEYS_HOST_FILE` to the file's path, with `MFA_ENCRYPTION_KEYS` and `MFA_ENCRYPTION_KEY` empty. The file holds one `ID:key` per line, `legacy` included. Compose mounts it as it is, so it must belong to the auth user, 65532, with mode 0400:

```bash
sudo install -o 65532 -g 65532 -m 0400 /dev/stdin /etc/baseveo/mfa-encryption-keys
```

To change keys without signing anyone out: put the new key in `JWT_SIGNING_KEY`, and in `JWT_PUBLIC_KEYS` the new public key followed by the old one, separated by a comma; restart the stack; remove the old public key one access token lifetime later (15 minutes by default). Then:

```bash
docker compose -f compose/docker-compose.yml up --build -d
```

The gateway is published on http://127.0.0.1:8000 and Studio on http://127.0.0.1:3000, on the loopback only, since Docker's port rules bypass the host's firewall; to reach the stack from other machines, use the production overlay, which puts Caddy and TLS in front of the gateway. Studio's port matters most: Studio's server holds the `SERVICE_ROLE_KEY` and calls the gateway with it, without asking for a password. Studio's home screen shows the API's address, which is `BASEVEO_DOMAIN` with the production overlay, and the `ANON_KEY`, which is public; the connection string stays unconfigured there, since no Postgres port is published for applications. The other services can only be reached on the Compose network. On top of that, each one only accepts requests that carry its own secret, which only the gateway shares with it.

## Profiles

`COMPOSE_PROFILES` in `compose/.env` chooses the services. The profiles are the same in the gateway and in `baseveo start`; no other set of services is supported:

| Profile | Services, besides Postgres and the gateway | Needs, besides the values of the profiles above it |
| --- | --- | --- |
| `auth` | auth | `POSTGRES_PASSWORD`, `AUTH_DB_PASSWORD`, `JWT_SIGNING_KEY`, `JWT_PUBLIC_KEYS`, `ANON_KEY`, `SERVICE_ROLE_KEY`, `AUTH_SERVICE_SECRET` |
| `api` | auth, rest | `API_DB_PASSWORD`, `AUTHENTICATOR_DB_PASSWORD`, `PLATFORM_DB_PASSWORD`, `REST_SERVICE_SECRET` |
| `backend` | auth, rest, realtime, storage | `REALTIME_DB_PASSWORD`, `REALTIME_SERVICE_SECRET`, `STORAGE_SERVICE_SECRET` |
| `full` | auth, rest, realtime, storage, meta, Studio | `META_SERVICE_SECRET`; with the production overlay, `STUDIO_DOMAIN`, `DASHBOARD_USERNAME` and `DASHBOARD_PASSWORD_HASH` |

- **`auth`** is for an application with a backend of its own, which verifies the access tokens with `JWT_PUBLIC_KEYS`.
- **A service left out** answers 404 `service_disabled` through the gateway. Its database user exists but cannot log in, and its secrets can stay empty.
- **Something missing** stops the stack rather than running a smaller one: Compose names the values that every profile needs; the logs of `database-users`, `gateway` or `caddy` name the others. `COMPOSE_PROFILES` itself has no default.
- `docker compose --profile` does not work alone: the setting also reaches the gateway and Postgres.

To add services, set `COMPOSE_PROFILES` and the new secrets, then start the stack again on the same data. To remove some, stop everything first, or the containers left out would keep running:

```bash
docker compose -f compose/docker-compose.yml --profile "*" down
docker compose -f compose/docker-compose.yml up --build -d --wait
```

Both keep the volumes: accounts, tables and files are there again when their service comes back. `compose/backup.sh` refuses a profile without Storage once the stack has stored files: go back to `backend` or `full` to back up.

**Upgrading a stack set up before profiles existed:** add `COMPOSE_PROFILES=full` to `compose/.env`. Compose refuses to run until it is there.

## Readiness, start and stop

A container that runs is not always able to serve. Each service has two probes, neither of which shows any setting or secret:

- `GET /healthz`: the process is alive. It stays 200 during an outage.
- `GET /readyz`: the service can serve requests now, 200, or 503 with the state of what it needs: its database, the replication stream for realtime, the folder of the files for storage. The reason is only in the service's log. Through the gateway: `GET /rest/v1/readyz` with an API key.

Compose asks for the second one, with the `healthcheck` command of each image. `docker compose ps` shows the result, and `up --wait` returns once every service of the profile is ready.

| Event | What to expect |
| --- | --- |
| Start | Postgres, then `database-users`, which prepares the database users and ends, then the services, which run their migrations. A few seconds on an empty volume. Checked every second |
| Slow start | A service has 2 minutes to become ready, then 3 more checks 10 seconds apart; then it is `unhealthy` and `up --wait` fails, about two and a half minutes after its start. The service itself goes on, and is ready when its migrations end. Add `--wait-timeout 180` to bound the whole command |
| Outage | `unhealthy` after 3 failed checks, about 30 seconds; the gateway answers for the other services. Nothing is restarted: the service is ready again within seconds of what it needs, up to 30 seconds for realtime's stream |
| Stop | A service takes no new request and gives those under way 10 seconds; Docker kills it after 15 seconds, Postgres after a minute |

When a service stays `unhealthy`:

```bash
docker compose -f compose/docker-compose.yml ps
docker compose -f compose/docker-compose.yml logs --since 10m rest | grep "not ready"
docker compose -f compose/docker-compose.yml logs database-users
```

The second command gives the reason, the third one tells whether the database users could be prepared. If Postgres is down, start with it: `docker compose logs postgres`. Caddy has no check of its own: its log tells whether it got its certificates.

`python3 compose/check-profiles.py` checks all of this on a disposable stack, built from the sibling checkouts on a local Docker engine: each profile with its own secrets only, delayed migrations, Postgres and the replication stream cut, a stop during a request, changes of profile in both directions, and the sessions of server-rendered applications during a restart, an outage and a sign-out. It takes about 3 minutes once the images are built. CI runs it too.

## Run the released images on a server

From an Infra checkout at the exact release tag, with `compose/.env` set as in the production guide, use the same Compose files for install, upgrades, backup and restore. `BASEVEO_VERSION` in `compose/.env` selects the images: set it to the tag you checked out, and do not export it, since an exported value wins over the file. Do not read it from the commit: two versions share one when nothing changed here between them, as v0.16.0 and v0.17.0 do. Export `COMPOSE_FILE` again in each shell. Example for Linux with Git and Docker Compose 2.24.4 or newer:

```bash
version=v0.17.0 # the tag you checked out
sed -i '/^BASEVEO_VERSION=/d' compose/.env
echo "BASEVEO_VERSION=$version" >> compose/.env
export COMPOSE_FILE=compose/docker-compose.yml:compose/docker-compose.production.yml:compose/docker-compose.release.yml
docker compose config --quiet
docker compose pull --ignore-buildable
docker compose build postgres
docker compose up -d --no-build
```

The last file replaces the seven application builds with images of the selected version. Only the PostgreSQL build context comes from this checkout. No sibling repositories are needed. The images are public: no registry login is needed. Verify the image digests against the release manifest. Check the overlays offline with `bash compose/check-release.sh` (Python 3 and Docker Compose), and the Caddy routes of each profile with `bash compose/check-caddy.sh` (Docker and jq).

## Production from source

`compose/docker-compose.production.yml` goes on top of `docker-compose.yml` for a server: Caddy obtains TLS certificates for `BASEVEO_DOMAIN` and `STUDIO_DOMAIN`, two different host names, and is the only service published externally, on ports 80 and 443; on `BASEVEO_DOMAIN` it sends the public API's routes to the gateway (not `/meta/v1`, which runs any SQL with the `service_role` key: Studio reaches it inside the Docker network; to expose it, add `/meta/v1 /meta/v1/*` to the `@api` matcher of `compose/caddy/Caddyfile`) and answers 404 to anything else; on `STUDIO_DOMAIN` it serves Studio, after asking for `DASHBOARD_USERNAME` and its password, generated with `openssl rand -base64 24`, whose hash (`caddy hash-password`) goes in `DASHBOARD_PASSWORD_HASH`, between single quotes; Caddy refuses to start without them (without Studio, in the smaller [profiles](#profiles), they are not used and there is no `STUDIO_DOMAIN`); `DASHBOARD_ALLOWED_IPS`, optional, lists the addresses or ranges that may reach Studio, space separated: Caddy answers 403 to any other address before asking for the password, leaves the API's routes alone, and checks the address of the TCP peer, so behind another proxy or a CDN the list names that proxy; empty, Studio is reachable from anywhere; the gateway trusts its `X-Forwarded-For` (`TRUSTED_PROXIES`), so the rate limit still counts each client on its own; every service restarts with the server. After a change of your own in `compose/caddy/`, start Caddy again: `docker compose up -d --no-build --force-recreate caddy`.

```bash
docker compose -f compose/docker-compose.yml -f compose/docker-compose.production.yml up --build -d
```

Set `SMTP_HOST` and `SITE_URL` in production: without them no email goes out, and sign-up tells whether an address already has an account. The whole procedure, from the server to the checklist before going live, is in the [production guide](https://baseveo.com/docs/self-hosting/production/).

## Migrations over SSH

The production overlay publishes Postgres on the server's loopback at `127.0.0.1:5432`. Use [Docker Engine 28 or newer](https://docs.docker.com/engine/network/port-publishing/) to prevent machines on the same network segment from reaching loopback ports. If the port is taken, set `POSTGRES_LOCAL_PORT` in `compose/.env` before starting the stack. The container still listens on 5432.

On the server, check `docker compose port postgres 5432` with the production files. Expect `127.0.0.1:5432` by default. With Docker's userland proxy enabled, `sudo ss -tlnp` also shows `docker-proxy` listening on that address.

On your workstation, replace `user@server` with your SSH destination and keep the tunnel open during migrations. If you changed the server port, replace the last `5432` in the forwarding rule.

```bash
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:54329:127.0.0.1:5432 user@server
```

In another terminal, check the connection and enter `API_DB_PASSWORD` at the prompt. Close the tunnel with Ctrl+C when finished.

```bash
psql -h 127.0.0.1 -p 54329 -U baseveo_api -d baseveo -W -c 'SELECT 1'
```

## Files in an S3 bucket

By default, uploaded files are in the `storage-data` volume of the server. To keep them in a private bucket of AWS S3, Cloudflare R2 or another S3 service, from the `backend` profile up, set in `compose/.env`:

```bash
STORAGE_BACKEND=s3
# Empty for AWS. For R2: https://<account>.r2.cloudflarestorage.com, with the region auto.
S3_ENDPOINT=
S3_REGION=eu-west-3
S3_BUCKET=<bucket>
# Optional folder in the bucket, with a slash at the end.
S3_PREFIX=baseveo/
S3_ACCESS_KEY_ID=<key limited to this bucket>
S3_SECRET_ACCESS_KEY=<its secret>
```

Only Storage gets these values, and it refuses to start when one is missing. The [Storage README](https://github.com/Baseveo/baseveo-storage#remote-store) gives the rights that the key needs, and the services it was tested with.

- **Choose before the first file.** Changing the setting moves nothing: the files already sent stay where they are and answer 404, and `compose/backup.sh` only saves the current store.
- **One Baseveo per bucket and prefix.** Never start a copy of the server, for a test for example, with the bucket of the original.
- **The volume stays**, for the uploads on their way to the bucket: keep room for those in progress.
- **Backups do not hold the files**, see [With an S3 bucket](#with-an-s3-bucket).

## Google sign-in

Leave the Google settings empty to keep the provider off. To enable it in Compose, set `PUBLIC_URL` to the gateway origin, for example `https://api.example.com`, and `SITE_URL` to your application URL. Register `https://api.example.com/auth/v1/callback` with your own host at Google. Set `OAUTH_GOOGLE_CLIENT_ID` and `OAUTH_GOOGLE_CLIENT_SECRET` in the server's private `compose/.env`. Recreate auth and check the providers in `GET /auth/v1/settings` with the public project key.

## Server-rendered applications

An application that renders pages on its own server, such as Next.js, Nuxt, SvelteKit or TanStack Start, keeps its sessions in a protected cookie with [`@baseveo/ssr`](https://github.com/baseveo/baseveo-js/tree/main/packages/ssr). The gateway must know it by a key of its own:

```bash
key=$(openssl rand -hex 32)
sed -i "s|^SSR_APPLICATION_KEYS=.*|SSR_APPLICATION_KEYS=web:$key|" compose/.env
docker compose -f compose/docker-compose.yml up -d gateway
echo "$key"
```

Give the key to that application's server only, as `BASEVEO_APPLICATION_KEY`. It opens no session and reads no private row by itself, but a browser must never have it.

- **Several applications**: `web:<key>,admin:<key>`. A session opened by one is refused to the other.
- **Replacing a key**: list the name twice, `web:<old key>,web:<new key>`, restart the gateway, give the application the new key, then remove the old one and restart the gateway. Nobody is signed out.
- **Removing a name** and restarting the gateway stops its sessions.
- **On the same server**: serve the application over TLS, under a domain of its own. To call the gateway without going through Caddy, join the application to the stack's `default` network and use `internalUrl: 'http://gateway:8000'`. Never join it to `edge`: the gateway trusts what the containers there say about visitors' addresses.

`SSR_SESSION_INACTIVITY` (7 days) and `SSR_SESSION_LIFETIME` (30 days) say how long a session lasts. The sessions are in PostgreSQL, so `compose/backup.sh` saves them, and restarting the services or the application signs nobody out. When PostgreSQL does not answer, these applications get a 503 for signed-in users within 2 seconds.

## Edge functions

[Edge functions](https://github.com/baseveo/baseveo-functions/blob/main/functions.md) run the project's own TypeScript on the server, each in a gVisor sandbox. They are an overlay, on top of any profile:

```bash
sed -i "s|^FUNCTIONS_DB_PASSWORD=$|FUNCTIONS_DB_PASSWORD=$(openssl rand -hex 24)|; \
  s|^FUNCTIONS_SERVICE_SECRET=$|FUNCTIONS_SERVICE_SECRET=$(openssl rand -base64 48)|; \
  s|^FUNCTIONS_ENCRYPTION_KEYS=$|FUNCTIONS_ENCRYPTION_KEYS=k1:$(openssl rand -base64 32)|" compose/.env
sudo install -m 0644 compose/functions/apparmor.profile /etc/apparmor.d/baseveo-functions
sudo apparmor_parser --replace /etc/apparmor.d/baseveo-functions
docker compose -f compose/docker-compose.yml -f compose/docker-compose.functions.yml up --build -d --wait
```

A stack set up before this version has none of these names in `compose/.env`: copy them from `compose/.env.example` first.

- **The host** needs Linux with cgroups v2 and [Docker Engine 28.4](https://docs.docker.com/engine/release-notes/28/) or later. Ubuntu 24.04 and Debian 13 have cgroups v2. Without AppArmor, on Fedora for example, skip the two `sudo` lines and set `FUNCTIONS_APPARMOR_PROFILE=unconfined`. Load the profile again after an upgrade.
- **A host that cannot isolate a function runs none**: the service stops and `docker compose logs functions` says what is missing.
- **On a server**, add `:compose/docker-compose.functions.yml` at the end of `COMPOSE_FILE`, and keep it there for every command, `compose/backup.sh` and `compose/restore.sh` included. With released images, run `docker compose pull functions` before `up --no-build`.
- **To deploy from Git**, give the CI a key of `FUNCTIONS_DEPLOY_KEYS`, never the `service_role` key: `echo "ci:$(openssl rand -hex 32)"`. It lists, deploys and goes back, and opens nothing else. The log of the service says which key deployed. Whoever deploys a function can read that function's secrets with it. To replace a key, list the same name twice, start the stack again, change the CI, then remove the old one.
- **Memory**: all functions together get `FUNCTIONS_MEMORY` (3 GiB), for `FUNCTIONS_PROCESSES` (8) at once. On a small server, 2 processes and 1 GiB are enough to begin.
- **Cold starts**: `FUNCTIONS_SPARES` (1) of these processes start ahead, without code or secret, and take about 30 MiB each while they wait. They use only free places. It cannot be more than `FUNCTIONS_PROCESSES`, and `0` starts none.
- **Backups** hold the functions, their versions and their encrypted secrets, since they are in PostgreSQL. `FUNCTIONS_ENCRYPTION_KEYS` is not in them: keep it with `compose/.env`. After a restore without the right key, `functions` stays unhealthy and the functions that have secrets answer 503. The other ones run.
- **To replace the encryption key**, put the new one first, `k2:<new>,k1:<old>`, and start the stack again. Then run `docker compose exec functions /functions reencrypt`, remove `k1` and start again.
- **To turn functions off**, start the stack without the overlay and with `--remove-orphans`. `/functions/v1` then answers 404 `service_disabled`. The functions are kept. Triggers of the project keep adding calls, which run when functions are back: drop these triggers if they are off for long.
- **Stopping** takes up to 150 seconds, the longest call a client can wait for.

`python3 compose/check-functions.py` checks all of this with the real services.

## Postgres users

No service connects as a superuser. On an empty volume and on every start (`database-users`), `compose/postgres/initdb/10-baseveo-users.sh` creates the `anon`, `authenticated` and `service_role` roles, then six users:

- `baseveo_authenticator` (requests of rest, storage and realtime): `NOINHERIT`, a member of `anon`, `authenticated` and `service_role` only, owning nothing. Each request switches from it to the caller's role, so a `RESET ROLE` in a project's policy or function returns to it, and never to the owner of the project's tables. The three services check these attributes at start-up and refuse to serve otherwise.
- `baseveo_platform` (migrations of rest and storage, and storage's own queries): owner of the internal schemas `baseveo`, `rest`, `storage` and `realtime`, of the `baseveo.*` helpers that policies call, and of the services' own tables. It is a member of `baseveo_api`, and `baseveo_realtime` is its only member.
- `baseveo_api` (meta, the project's migrations with `baseveo db push --remote`): owner of the database, and therefore of the `public` schema and of what Studio creates there. Studio's SQL editor acts as this user: it reads neither the `auth` schema nor the server's files, and runs no programs. It also owns the two tables projects write policies on, `storage.objects` and `realtime.messages`, and the `baseveo_realtime` publication, since `CREATE POLICY` and `ALTER PUBLICATION ... ADD TABLE` need their owner. It is never a member of `baseveo_platform`.
- `baseveo_auth` (auth): owner of the `auth` schema only.
- `baseveo_functions` (edge functions): owner of the `baseveo_functions` schema only. `baseveo_api` can call the two SQL functions there that call an edge function, and read nothing.
- `baseveo_realtime` (migrations and change stream of realtime): acts as `baseveo_platform`, with the additional `REPLICATION` attribute that logical replication requires.

Every profile has the six users, with the same rights, but only those of its services can log in: `baseveo_auth` in all of them, `baseveo_functions` when `FUNCTIONS_DB_PASSWORD` is set, `baseveo_realtime` in `backend` and `full`, the three others from `api` up. So in the `auth` profile, `baseveo db push --remote` cannot connect.

The `baseveo` superuser (`POSTGRES_PASSWORD`) is only used by this script and for administration.

### Internal objects

The script also installs the `baseveo_guard` event triggers, owned by the superuser. For every other user than a superuser and `baseveo_platform`, they refuse any change to an object in an internal schema, including the tables that `baseveo_api` owns there, and any change to the `baseveo_realtime` publication other than adding or removing tables. Projects may still create, change and drop their policies on `storage.objects` and `realtime.messages`, grant and revoke privileges on them, and comment on them. Indexes, triggers and rules on these tables are refused, except a trigger that calls an edge function: `CREATE TRIGGER baseveo_call_<name> AFTER ... EXECUTE FUNCTION baseveo_functions.call_on_change('<function>')`, without a `WHEN`. They also refuse a cast to `json` or `jsonb` whose function belongs to the project: the service of edge functions converts rows to JSON, and would run it with its own rights. So neither `baseveo db push`, nor Studio, nor an older CLI that still runs its own copy of the helpers can replace or break the platform's objects: the whole push fails and nothing is applied.

`baseveo_api` owns the database, so it can change the database's settings, including its `search_path`, and the functions of the `public` schema. So that this never runs its code as another user, `baseveo_platform`, `baseveo_auth`, `baseveo_functions` and `baseveo_realtime` have their own `search_path`, set on the role (`pg_catalog, pg_temp`), which wins over the database's and which only a superuser can change. The request sessions keep the database's: they run the project's own code. Other database settings can still disturb the services, but not give `baseveo_api` their rights.

These protections do not apply to a superuser: never use `POSTGRES_PASSWORD` for migrations, Studio or applications. `baseveo db push --remote` refuses to run as a superuser, as a member of `baseveo_platform`, or on a server without the guard. `baseveo_api` owns the database, so it can still drop the database itself or the project's own objects.

### Upgrading an existing volume

The `database-users` service runs the script on every start, before the services connect. An upgrade that adds a user says so in its release notes: add the missing passwords to `compose/.env` (`PLATFORM_DB_PASSWORD` for a volume created before `baseveo_platform`, generated as above), then, with the new release's Compose files:

```bash
docker compose -f compose/docker-compose.yml down
docker compose -f compose/docker-compose.yml up --build -d --wait
```

The script creates the missing users, sets every password from `compose/.env`, transfers the superuser's objects to the service users and the internal schemas to `baseveo_platform`, keeping the privileges already granted and the project's policies, and installs the guard. Extension objects stay with their owner. It can safely be run again: to replace a password, edit it in `compose/.env` and run `docker compose up -d`, which runs the script and recreates the services that use it.

Replace `BASEVEO_DB_URL` in the CI or shell that runs `baseveo db push --remote` if it used the superuser: only `baseveo_api` is accepted. Uninstall older `baseveo` binaries from developer machines and CI images after the upgrade. They cannot change the internal objects of an upgraded server, but they cannot push to it either.

## Postgres extensions

The stack builds its Postgres from `compose/postgres/Dockerfile`: a named minor version of Postgres 18 with `pgvector` (`vector`) and `pg_cron`. `pgcrypto`, `uuid-ossp` and `pg_stat_statements` come with Postgres. None is enabled: a project enables the ones it needs, as the superuser.

```bash
docker compose -f compose/docker-compose.yml exec postgres psql -U baseveo -d baseveo -c 'CREATE EXTENSION vector'
```

`pg_stat_statements` and `pg_cron` are loaded at start (`shared_preload_libraries`), and `pg_cron` runs its jobs in the `baseveo` database. On a volume created with any version of Postgres 18, `up --build` is enough, also to get the fixes of a new minor version: the data does not change.

## Trying it out

Create a table protected by RLS (full example in `baseveo-rest/README.md`), as the `baseveo_api` user, as Studio does:

```bash
docker compose -f compose/docker-compose.yml exec -T postgres psql -U baseveo_api -d baseveo <<'SQL'
CREATE TABLE todos (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner uuid NOT NULL DEFAULT baseveo.user_id(),
    title text NOT NULL
);
ALTER TABLE todos ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE, DELETE ON todos TO authenticated;
CREATE POLICY own_todos ON todos USING (owner = baseveo.user_id()) WITH CHECK (owner = baseveo.user_id());
SQL
```

Sign up, sign in, then write and read with the token obtained:

```bash
set -a; . compose/.env; set +a
curl -s localhost:8000/auth/v1/signup -H "apikey: $ANON_KEY" -d '{"email":"alice@example.com","password":"correct horse battery"}'
TOKEN=$(curl -s 'localhost:8000/auth/v1/token?grant_type=password' -H "apikey: $ANON_KEY" -d '{"email":"alice@example.com","password":"correct horse battery"}' | jq -r .access_token)
curl -s localhost:8000/rest/v1/todos -H "apikey: $ANON_KEY" -H "Authorization: Bearer $TOKEN" -d '{"title":"milk"}'
curl -s 'localhost:8000/rest/v1/todos?select=title' -H "apikey: $ANON_KEY" -H "Authorization: Bearer $TOKEN"
```

Another user reads `[]`, a call with only the anon key gets 403, and a call with `SERVICE_ROLE_KEY` sees every row.

Files: buckets are created with the `service_role` key, and file permissions come from policies on `storage.objects` (examples in `baseveo-storage/README.md`).

```bash
curl -s localhost:8000/storage/v1/bucket -H "apikey: $SERVICE_ROLE_KEY" -d '{"id":"logos","public":true}'
curl -s localhost:8000/storage/v1/object/logos/logo.svg -H "apikey: $SERVICE_ROLE_KEY" -H 'Content-Type: image/svg+xml' --data-binary @logo.svg
curl -s localhost:8000/storage/v1/public/logos/logo.svg   # no key: public bucket
```

## Audit log

Auth keeps the sign-ins, the recoveries, the changes to accounts and the administration operations, for 180 days unless `AUDIT_RETENTION` says otherwise. Only a command in its container reads them:

```bash
docker compose -f compose/docker-compose.yml exec -T auth /auth audit export --format csv > audit.csv
```

The events, their fields and how to keep a copy out of the server's reach are in "Audit log" of the README of `baseveo-auth`.

## Stopping

```bash
docker compose -f compose/docker-compose.yml down
```

The data stays in the `postgres-data` and `storage-data` volumes; `down -v` deletes them.

## Backup and restore

`compose/backup.sh` writes the database (`pg_dump`) and the storage files into one folder, `backups/<date>` by default, stopping only the storage service meanwhile so that both match. `compose/restore.sh <folder>` puts them back into a stopped stack whose volumes do not exist yet, with the `compose/.env` of the backed-up stack and every MFA key in use when it was taken, then runs the users script again: a backup taken before an upgrade comes back with the current owners and guard. Schedule, off-site copies and the restore test are in the [backup guide](https://baseveo.com/docs/self-hosting/backup/).

Use Linux with Bash, jq, flock, cmp and sha256sum. Run both scripts from the same directory with the same Docker context, exported `COMPOSE_FILE` and active profiles as the stack. Without that export they use `compose/docker-compose.yml`. Compose resolves the project (including `COMPOSE_PROJECT_NAME` in `compose/.env` or the shell) and any volume name overrides. Keep the configuration fixed and run one operation at a time.

Postgres must be running. For local Storage, both services must have containers with distinct Compose-managed local volumes at `/var/lib/postgresql` and `/data`. Missing volumes, bind mounts, remote drivers and mismatched mounts stop the operation before Storage is stopped. A Storage container created before a change of `STORAGE_BACKEND` or of the bucket stops them too, as does any setting unknown to Storage that starts with `STORAGE_`, `S3_`, `AWS_` or `R2_`. If a Compose profile explicitly disables Storage, no Storage container or `storage.objects` table may remain. The database-only backup then contains a checksummed `storage.disabled` marker instead of `storage.tar`. Restore with the same Storage mode.

The scripts take an exclusive lock on the Compose directory. A stopped Storage stays stopped. For running Storage, backup requires a clean shutdown, attempts a restart even on failure and retries an anonymous bucket read for up to 30 seconds after starting. Only a successful backup publishes `SHA256SUMS`. After any failure, interruption or host crash, run `docker compose ps -a`, inspect `docker compose logs storage` privately and, if previously running, use `docker compose start storage` and verify a known file through the gateway. A forced kill or power loss can prevent automatic recovery. Keep the last good backup and retry in a fresh directory.

On a fresh target, run `compose/restore.sh --check <folder>` first. Compare the printed project and both volume names with the intended destination. This recomputes the complete manifest for the selected profile, requires no project containers or existing data volumes and creates nothing. Run the same command without `--check` to restore. If interrupted, preserve any partial volumes for inspection and retry on a fresh target. Never delete the source to make room for a drill.

### With an S3 bucket

The files stay in the bucket. `compose/backup.sh` saves the database, without stopping Storage, and writes the name of the bucket in `storage.s3` instead of `storage.tar`: never its credentials, which you keep with `compose/.env`.

Protect the bucket itself: a file deleted there is lost, and a file deleted since a backup is missing after its restore. On AWS, turn on versioning, with a lifecycle rule that deletes old versions once your oldest backup is gone. R2 has no versions: copy the bucket elsewhere on a schedule.

To restore:

1. Stop the former server for good: two servers must not share a bucket.
2. Set `S3_MAX_ORPHANS=0` in `compose/.env`. The files sent since the backup are unknown to its database, and Storage would take them for orphans. `compose/restore.sh` refuses to start without it.
3. Run `compose/restore.sh --check <folder>`, compare the bucket it prints, then run it without `--check` and start the stack.
4. When there are such files, Storage logs `orphan files kept`, with their number. Copy those you need, then empty `S3_MAX_ORPHANS` and run `docker compose up -d`: Storage deletes the others, or logs that they are over its limit.

If the bucket itself is lost, copy its files to a new one, with the object `baseveo-database`, before you start the stack. `compose/restore.sh` then warns that the backup names another bucket.

A backup of one store cannot be restored to the other.

### Isolated recovery tests

Run `bash compose/check-volumes.sh` and `bash compose/check-backup-errors.sh` offline. On a disposable local Docker engine, `bash compose/check-restore.sh` builds Postgres and checks extensions, project isolation, profile changes, refusal of a running container without a working Storage API and the guard after restoring a backup taken before `baseveo_platform`. `bash compose/check-roles.sh` checks the users, the owners of the internal objects and the guard on a fresh volume and on an upgraded one. These CI jobs need no private service sources.

`python3 compose/check-s3.py` installs, backs up and restores a stack that keeps its files in a disposable S3 server, built from the Auth, Gateway and Storage checkouts next to this one. It takes less than a minute once the images are built. CI runs it too.

For live qualification, use the matching Gateway, Auth and Storage checkouts alongside Infra. Use Linux with Go, Python 3, OpenSSL and an already built Baseveo Postgres image. With a local Docker daemon and a clean environment, run:

```bash
env -i HOME="$HOME" PATH="$PATH" bash compose/check-live.sh baseveo-postgres:latest
```

This compiles the services from their sources, downloading the Go modules that are not in the local cache, generates disposable keys, binds only the gateway to a random loopback port and uses separate source, control and restore projects. It exercises active uploads, interrupted dumps and copies, restart failures, policies, sign-in and TOTP. Record the source revisions, image digest and results for each release rehearsal. Repeat on the actual candidate and a fresh host before release.

For the upgrade from the previous release, the Rest, Realtime, Meta and CLI checkouts must also be present and hold its tag:

```bash
env -i HOME="$HOME" PATH="$PATH" bash compose/check-upgrade.sh baseveo-postgres:latest v0.14.0
```

This runs the previous release with its own services and CLI, applies a project migration with policies on `storage.objects` and `realtime.messages`, backs it up, then upgrades it in place as described above. It checks the owners and the guard, the files, rows, saved scripts, account and second factor, that the previous CLI changes no internal object (up to v0.10, it is refused), that the current CLI refuses a superuser and `baseveo_platform` and applies as `baseveo_api` without changing internal objects, and restores both backups on fresh installs.

To rehearse a server on the published images instead, with ports 80 and 443 free:

```bash
bash compose/check-published.sh
```

It installs the previous version, adds an account, a row and a file, backs them up, upgrades to the latest version, then restores the backup on an empty server. It checks the version of each service, Studio's password, the data and that rows stay private. `bash compose/check-published.sh v0.17.0 v0.15.0` chooses the versions. The `published` workflow runs it when a version is tagged here, and by hand from the Actions tab.

## Checking the configuration

```bash
docker compose -f compose/docker-compose.yml config --quiet
```

## License

Apache-2.0, see `LICENSE`. Contributions are signed off with `git commit -s` (DCO), see [CONTRIBUTING.md](https://github.com/Baseveo/.github/blob/main/CONTRIBUTING.md).
