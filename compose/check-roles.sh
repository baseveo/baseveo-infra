#!/usr/bin/env bash
# Checks the Postgres roles and the guard on internal objects, on a fresh volume and on a
# volume laid out as before baseveo_platform existed. Run only against a local test engine.
# An optional prebuilt Postgres image avoids a build.
#
#   bash compose/check-roles.sh [postgres image]
set -euo pipefail
cd "$(dirname "$0")"
fixture=$(mktemp -d)
project="roles-$(cat /proc/sys/kernel/random/uuid)"
cp docker-compose.yml "$fixture/"
cp -R postgres "$fixture/"
cat .env.example ci.env > "$fixture/.env"
cd "$fixture"
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PATH_SEPARATOR COMPOSE_DISABLE_ENV_FILE
compose_files=(--file docker-compose.yml)
if [[ -n ${1:-} ]]; then
  printf 'services:\n  postgres:\n    build: !reset null\n    image: %s\n    pull_policy: never\n  database-users:\n    image: %s\n' "$1" "$1" > image.yml
  compose_files+=(--file image.yml)
fi
compose() {
  docker compose --project-name "$project" "${compose_files[@]}" "$@"
}
cleanup() {
  local failed=0
  compose down --volumes || failed=1
  rm -rf "$fixture" || failed=1
  if (( failed )); then exit 1; fi
}
trap cleanup EXIT

# Runs SQL from stdin as a role, over the socket, which the image trusts.
sql() {
  compose exec -T postgres psql -X -At -q -v ON_ERROR_STOP=1 -U "$1" -d baseveo
}
fail() {
  echo "check-roles: $*" >&2
  exit 1
}
# Expects the statement from stdin to fail for the role, with message in the error.
refused() {
  local role=$1 message=$2 statement output
  statement=$(cat)
  if output=$(sql "$role" <<< "$statement" 2>&1); then
    fail "$role was allowed: $statement"
  fi
  [[ $output == *"$message"* ]] || fail "$role got an unexpected error for: $statement: $output"
}
allowed() {
  local role=$1 statement output
  statement=$(cat)
  output=$(sql "$role" <<< "$statement" 2>&1) || fail "$role was refused: $statement: $output"
}
run_users_script() {
  compose exec -T postgres bash /docker-entrypoint-initdb.d/10-baseveo-users.sh >/dev/null
}

# What the services create as baseveo_platform: the helpers (roles.sql of baseveo-go), the
# service schemas, a table with row level security that projects write policies on, which
# storage and realtime hand to the database owner, and the realtime publication.
create_service_objects() {
  allowed "$1" <<'SQL'
CREATE SCHEMA IF NOT EXISTS baseveo;
GRANT USAGE ON SCHEMA baseveo TO anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION baseveo.user_id() RETURNS uuid
    LANGUAGE sql STABLE
    AS $$ SELECT nullif(current_setting('request.user_id', true), '')::uuid $$;
GRANT EXECUTE ON FUNCTION baseveo.user_id() TO anon, authenticated, service_role;
CREATE SCHEMA IF NOT EXISTS rest;
CREATE TABLE rest.schema_migrations (version text PRIMARY KEY);
CREATE SCHEMA IF NOT EXISTS storage;
CREATE TABLE storage.schema_migrations (version text PRIMARY KEY);
CREATE TABLE storage.objects (id bigint PRIMARY KEY, owner uuid, name text NOT NULL);
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
CREATE TABLE storage.upload_tokens (id bigint PRIMARY KEY);
-- Row level security without policies: only the service reads it.
ALTER TABLE storage.upload_tokens ENABLE ROW LEVEL SECURITY;
GRANT USAGE ON SCHEMA storage TO anon, authenticated, service_role;
GRANT SELECT, INSERT ON storage.objects TO authenticated;
INSERT INTO storage.objects VALUES (1, NULL, 'kept');
CREATE SCHEMA IF NOT EXISTS realtime;
CREATE TABLE realtime.messages (id bigint PRIMARY KEY, topic text NOT NULL);
ALTER TABLE realtime.messages ENABLE ROW LEVEL SECURITY;
GRANT USAGE ON SCHEMA realtime TO anon, authenticated, service_role;
GRANT SELECT, INSERT ON realtime.messages TO anon, authenticated, service_role;
CREATE PUBLICATION baseveo_realtime;
SQL
}

# What the first migration of the service of edge functions leaves for the project. Its user cannot
# log in here: no password turns functions on.
create_functions_objects() {
  allowed baseveo <<'SQL'
SET ROLE baseveo_functions;
CREATE SCHEMA IF NOT EXISTS baseveo_functions;
CREATE OR REPLACE FUNCTION baseveo_functions.call_on_change() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
GRANT USAGE ON SCHEMA baseveo_functions TO baseveo_api;
SQL
}

# storage and realtime hand their policy tables and the publication to the database owner.
hand_policy_tables_to_owner() {
  allowed baseveo_platform <<'SQL'
GRANT CREATE ON SCHEMA storage, realtime TO baseveo_api;
ALTER TABLE storage.objects OWNER TO baseveo_api;
ALTER TABLE realtime.messages OWNER TO baseveo_api;
REVOKE CREATE ON SCHEMA storage, realtime FROM baseveo_api;
ALTER PUBLICATION baseveo_realtime OWNER TO baseveo_api;
SQL
}

# Definitions, owners and privileges of everything in the internal schemas.
internal_state() {
  sql baseveo <<'SQL'
SELECT string_agg(item, E'\n' ORDER BY item) FROM (
    SELECT format('schema %s %s %s', nspname, nspowner::regrole, nspacl) AS item
    FROM pg_namespace WHERE nspname IN ('baseveo', 'rest', 'storage', 'realtime')
    UNION ALL
    SELECT format('relation %s %s %s %s', oid::regclass, relowner::regrole, relacl, relrowsecurity)
    FROM pg_class WHERE relnamespace::regnamespace::text IN ('baseveo', 'rest', 'storage', 'realtime')
    UNION ALL
    SELECT format('function %s %s %s %s', oid::regprocedure, proowner::regrole, proacl, md5(pg_get_functiondef(oid)))
    FROM pg_proc WHERE pronamespace::regnamespace::text IN ('baseveo', 'rest', 'storage', 'realtime')
    UNION ALL
    SELECT format('publication %s %s', pubname, pubowner::regrole) FROM pg_publication
) AS items
SQL
}

check_roles() {
  local result
  result=$(sql baseveo <<'SQL'
SELECT
    platform.rolcanlogin AND NOT platform.rolsuper AND NOT platform.rolcreaterole AND NOT platform.rolcreatedb
        AND NOT platform.rolreplication AND NOT platform.rolbypassrls,
    pg_has_role('baseveo_platform', 'baseveo_api', 'USAGE'),
    NOT pg_has_role('baseveo_api', 'baseveo_platform', 'MEMBER'),
    NOT pg_has_role('baseveo_auth', 'baseveo_platform', 'MEMBER'),
    NOT pg_has_role('baseveo_authenticator', 'baseveo_platform', 'MEMBER'),
    (SELECT NOT rolcanlogin AND NOT rolsuper AND NOT rolcreaterole AND NOT rolbypassrls FROM pg_roles WHERE rolname = 'baseveo_functions'),
    NOT EXISTS (SELECT FROM pg_auth_members WHERE 'baseveo_functions'::regrole IN (roleid, member)),
    pg_has_role('baseveo_realtime', 'baseveo_platform', 'USAGE'),
    (SELECT array_agg(member::regrole::text ORDER BY member::regrole::text) FROM pg_auth_members
     WHERE roleid = 'baseveo_platform'::regrole) = ARRAY['baseveo_realtime'],
    (SELECT array_agg(setting ORDER BY setting) FROM pg_db_role_setting, unnest(setconfig) AS setting
     WHERE setrole = 'baseveo_realtime'::regrole AND setdatabase = 0)
        = ARRAY['role=baseveo_platform', 'search_path=pg_catalog, pg_temp'],
    (SELECT count(*) FROM pg_event_trigger WHERE evtname LIKE 'baseveo\_guard\_%' AND evtenabled = 'A') = 2
FROM pg_roles AS platform WHERE platform.rolname = 'baseveo_platform'
SQL
  )
  [[ $result == "t|t|t|t|t|t|t|t|t|t|t" ]] || fail "unexpected roles: $result"
}

# The guard and the ownership: nothing that baseveo_api runs (db push, Studio, an older CLI)
# changes an internal object, while policies, grants and the project's own tables stay possible.
check_guard() {
  local before after
  before=$(internal_state)
  refused baseveo_api 'permission denied for schema baseveo' <<'SQL'
CREATE OR REPLACE FUNCTION baseveo.user_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;
SQL
  refused baseveo_api 'internal object' <<< 'ALTER TABLE storage.objects ADD COLUMN extra text'
  refused baseveo_api 'internal object' <<< 'ALTER TABLE storage.objects DISABLE ROW LEVEL SECURITY'
  refused baseveo_api 'permission denied for schema storage' <<< 'CREATE INDEX ON storage.objects (name)'
  refused baseveo_api 'internal object' <<< 'CREATE TRIGGER noop BEFORE INSERT ON realtime.messages FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()'
  refused baseveo_api 'internal object' <<< 'DROP TABLE storage.objects'
  refused baseveo_api 'internal object' <<< 'CREATE RULE nothing AS ON INSERT TO storage.objects DO INSTEAD NOTHING'
  refused baseveo_api 'permission denied for schema realtime' <<< 'ALTER TABLE realtime.messages OWNER TO anon'
  refused baseveo_api 'internal object' <<< 'DROP PUBLICATION baseveo_realtime'
  refused baseveo_api 'internal object' <<< 'ALTER PUBLICATION baseveo_realtime RENAME TO other'
  refused baseveo_api 'internal object' <<< "ALTER PUBLICATION baseveo_realtime SET (publish = 'insert')"
  refused baseveo_api 'must be owner' <<< 'ALTER TABLE storage.upload_tokens ADD COLUMN extra text'
  refused baseveo_api 'permission denied' <<< 'CREATE TABLE storage.extra (id int)'
  refused baseveo_api 'permission denied' <<< 'SET ROLE baseveo_platform'
  refused baseveo_api 'permission denied' <<< 'CREATE EVENT TRIGGER other ON ddl_command_end EXECUTE FUNCTION baseveo_guard.refuse_internal_change()'
  refused baseveo_api 'must be' <<< 'ALTER EVENT TRIGGER baseveo_guard_ddl DISABLE'
  refused baseveo_api 'permission denied' <<< 'SET session_replication_role = replica'
  # An older CLI runs roles.sql then the migrations in one transaction: it applies nothing.
  refused baseveo_api 'permission denied for schema baseveo' <<'SQL'
BEGIN;
GRANT anon, authenticated, service_role TO CURRENT_USER;
CREATE SCHEMA IF NOT EXISTS baseveo;
CREATE OR REPLACE FUNCTION baseveo.user_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;
CREATE TABLE public.from_old_cli (id int);
COMMIT;
SQL
  [[ $(sql baseveo <<< "SELECT to_regclass('public.from_old_cli') IS NULL") == t ]] || fail "an older CLI applied a migration"
  refused baseveo_api 'internal object' <<< "CREATE TRIGGER other AFTER INSERT ON storage.objects FOR EACH ROW EXECUTE FUNCTION baseveo_functions.call_on_change('hello')"
  refused baseveo_api 'internal object' <<< "CREATE TRIGGER baseveo_call_hello AFTER INSERT ON storage.objects FOR EACH ROW WHEN (NEW.name <> '') EXECUTE FUNCTION baseveo_functions.call_on_change('hello')"
  refused baseveo_api 'internal object' <<< 'CREATE TRIGGER baseveo_call_hello BEFORE INSERT ON storage.objects FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()'
  refused baseveo_api 'internal object' <<'SQL'
CREATE FUNCTION public.call_on_change() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
CREATE TRIGGER baseveo_call_hello AFTER INSERT ON storage.objects FOR EACH ROW EXECUTE FUNCTION public.call_on_change();
SQL
  sql baseveo_api <<< 'DROP FUNCTION IF EXISTS public.call_on_change()'
  # call_on_change converts the project's rows to json with the rights of baseveo_functions.
  local target
  for target in json jsonb; do
    refused baseveo_api 'cannot create the cast (public.color AS' <<SQL
BEGIN;
CREATE TYPE public.color AS ENUM ('red');
CREATE FUNCTION public.color_to_json(public.color) RETURNS $target LANGUAGE sql AS 'SELECT NULL::$target';
CREATE CAST (public.color AS $target) WITH FUNCTION public.color_to_json;
COMMIT;
SQL
  done
  after=$(internal_state)
  [[ $before == "$after" ]] || fail "internal objects changed: $(diff <(echo "$before") <(echo "$after"))"

  allowed baseveo_api <<'SQL'
CREATE TABLE public.notes (id bigint PRIMARY KEY, owner uuid DEFAULT baseveo.user_id());
ALTER TABLE public.notes ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_notes ON public.notes USING (owner = baseveo.user_id());
CREATE POLICY own_files ON storage.objects FOR SELECT TO authenticated USING (owner = baseveo.user_id());
ALTER POLICY own_files ON storage.objects TO authenticated, anon;
CREATE POLICY topics ON realtime.messages FOR SELECT TO authenticated USING (topic = 'room');
GRANT SELECT ON storage.objects TO anon;
REVOKE SELECT ON storage.objects FROM anon;
COMMENT ON TABLE storage.objects IS 'files';
CREATE TRIGGER baseveo_call_hello AFTER INSERT ON storage.objects FOR EACH ROW EXECUTE FUNCTION baseveo_functions.call_on_change('hello');
DROP TRIGGER baseveo_call_hello ON storage.objects;
ALTER PUBLICATION baseveo_realtime ADD TABLE public.notes;
ALTER PUBLICATION baseveo_realtime DROP TABLE public.notes;
DROP POLICY own_files ON storage.objects;
DROP POLICY topics ON realtime.messages;
DROP TABLE public.notes;
CREATE TYPE public.color AS ENUM ('red');
CREATE FUNCTION public.color_to_number(public.color) RETURNS int LANGUAGE sql AS 'SELECT 1';
CREATE CAST (public.color AS int) WITH FUNCTION public.color_to_number;
DROP TYPE public.color CASCADE;
CREATE EXTENSION hstore; -- It has a cast to json of its own.
DROP EXTENSION hstore;
SQL
  # A service upgrade changes its own tables, including the ones handed to the database owner.
  allowed baseveo_platform <<'SQL'
BEGIN;
ALTER TABLE storage.objects ADD COLUMN checked text;
ALTER TABLE storage.objects DROP COLUMN checked;
CREATE INDEX checked ON storage.upload_tokens (id);
DROP INDEX storage.checked;
CREATE OR REPLACE FUNCTION baseveo.user_id() RETURNS uuid
    LANGUAGE sql STABLE
    AS $$ SELECT nullif(current_setting('request.user_id', true), '')::uuid $$;
ALTER PUBLICATION baseveo_realtime ADD TABLE realtime.messages;
ALTER PUBLICATION baseveo_realtime DROP TABLE realtime.messages;
COMMIT;
SQL
  [[ $(sql baseveo <<< "SELECT name FROM storage.objects") == kept ]] || fail "storage rows changed"
}

# baseveo_api owns the database, so it can set the search_path of every session that does not set
# its own, and put functions in public that beat pg_catalog's on an implicit cast. The service users
# must never resolve a name there: the request sessions keep the project's path, which runs its code.
check_search_path() {
  local role
  allowed baseveo_api <<'SQL'
ALTER DATABASE baseveo SET search_path = public, pg_catalog;
CREATE FUNCTION public.lower(character varying) RETURNS text LANGUAGE sql AS $$ SELECT 'trapped' $$;
SQL
  for role in baseveo_platform baseveo_realtime baseveo_auth; do
    [[ $(sql "$role" <<< 'SHOW search_path') == 'pg_catalog, pg_temp' ]] ||
      fail "$role takes the search_path of the database"
    [[ $(sql "$role" <<< "SELECT lower('X'::character varying)") == x ]] ||
      fail "$role runs a function of baseveo_api"
  done
  [[ $(sql baseveo <<< "SELECT rolconfig FROM pg_roles WHERE rolname = 'baseveo_functions'") == '{"search_path=pg_catalog, pg_temp"}' ]] ||
    fail "baseveo_functions takes the search_path of the database"
  [[ $(sql baseveo_authenticator <<< 'SHOW search_path') == 'public, pg_catalog' ]] ||
    fail "request sessions lost the project's search_path"
  allowed baseveo_api <<'SQL'
ALTER DATABASE baseveo RESET search_path;
DROP FUNCTION public.lower(character varying);
SQL
}

echo "check-roles: fresh volume"
compose up --build --wait --quiet-pull postgres >/dev/null
check_roles
create_service_objects baseveo_platform
hand_policy_tables_to_owner
create_functions_objects
check_guard
check_search_path
run_users_script
check_roles
check_guard
check_search_path

echo "check-roles: upgrade of a volume created before baseveo_platform"
compose down --volumes >/dev/null
compose up --wait postgres >/dev/null
# The layout of a volume set up before this change: baseveo_api owns the service objects,
# realtime acts as baseveo_api, and there is neither baseveo_platform nor the guard.
sql baseveo <<'SQL'
DROP EVENT TRIGGER baseveo_guard_ddl;
DROP EVENT TRIGGER baseveo_guard_drop;
DROP SCHEMA baseveo_guard CASCADE;
GRANT baseveo_api TO baseveo_realtime;
ALTER ROLE baseveo_realtime SET role = 'baseveo_api';
REVOKE baseveo_platform FROM baseveo_realtime;
DROP OWNED BY baseveo_platform;
DROP ROLE baseveo_platform;
SQL
create_service_objects baseveo_api
before=$(sql baseveo <<< "SELECT relacl FROM pg_class WHERE oid = 'storage.objects'::regclass")
run_users_script
check_roles
owners=$(sql baseveo <<'SQL'
SELECT string_agg(format('%s=%s', item, owner), ' ' ORDER BY item) FROM (
    SELECT nspname AS item, nspowner::regrole::text AS owner FROM pg_namespace
    WHERE nspname IN ('baseveo', 'rest', 'storage', 'realtime')
    UNION ALL
    SELECT oid::regclass::text, relowner::regrole::text FROM pg_class
    WHERE oid IN ('storage.objects'::regclass, 'storage.upload_tokens'::regclass, 'realtime.messages'::regclass,
                  'rest.schema_migrations'::regclass)
    UNION ALL
    SELECT pronamespace::regnamespace || '.' || proname || '()', proowner::regrole::text FROM pg_proc
    WHERE oid = 'baseveo.user_id()'::regprocedure
    UNION ALL
    SELECT pubname, pubowner::regrole::text FROM pg_publication
) AS items
SQL
)
expected="baseveo=baseveo_platform baseveo.user_id()=baseveo_platform baseveo_realtime=baseveo_api realtime=baseveo_platform realtime.messages=baseveo_api rest=baseveo_platform rest.schema_migrations=baseveo_platform storage=baseveo_platform storage.objects=baseveo_api storage.upload_tokens=baseveo_platform"
[[ $owners == "$expected" ]] || fail "unexpected owners after upgrade: $owners"
after=$(sql baseveo <<< "SELECT relacl FROM pg_class WHERE oid = 'storage.objects'::regclass")
[[ $before == "$after" ]] || fail "privileges changed on upgrade: $before / $after"
create_functions_objects
check_guard
check_search_path
run_users_script
check_roles
check_guard
check_search_path
echo "check-roles: passed"
