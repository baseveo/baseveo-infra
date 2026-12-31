#!/usr/bin/env bash
# Creates the database users the services connect as, none of them a superuser, and hands
# them the objects they own. The superuser named by POSTGRES_USER is then only used here.
#
#   baseveo_platform  migrations and own queries of rest and storage. Owns the internal schemas
#                     (baseveo, rest, storage, realtime) and the baseveo.* helpers, and is a
#                     member of baseveo_api; baseveo_api is never a member of it.
#   baseveo_api       meta (Studio) and the project's migrations (db push). Owns the database,
#                     so the schema rest exposes and everything Studio creates in it, plus the
#                     tables projects write policies on (storage.objects, realtime.messages)
#                     and the realtime publication. Member of the three request roles.
#   baseveo_auth      auth. Owns the auth schema and nothing else. No other service reads it:
#                     realtime may only run auth.open_credentials, which auth grants it.
#   baseveo_functions edge functions. Owns the baseveo_functions schema and nothing else.
#   baseveo_realtime  realtime. Acts as baseveo_platform, plus the REPLICATION attribute that
#                     logical replication needs; baseveo_platform does not get it.
#   baseveo_authenticator
#                     the requests of rest, storage and realtime. NOINHERIT and a member of
#                     the three request roles only: a RESET ROLE in a project's policy or
#                     function returns to it, never to baseveo_api. rest, storage and realtime
#                     check this at start-up. baseveo_api and baseveo_realtime only run their
#                     migrations and the services' own queries.
#
# baseveo_platform, baseveo_auth, baseveo_functions and baseveo_realtime resolve names only in pg_catalog, whatever
# search_path baseveo_api, the owner of the database, sets on it.
#
# CREATE POLICY needs the table's owner, so the policy tables stay with baseveo_api. The
# baseveo_guard event triggers refuse any other change to an object in an internal schema, and
# to the realtime publication, unless it comes from a superuser or from baseveo_platform: db
# push, Studio and an older CLI that still runs roles.sql cannot change the platform's objects.
#
# BASEVEO_PROFILE says which services run: auth, api, backend or full (the default). Every user
# exists in every profile, with the same rights and objects, so that a service can be added later.
# Only the users of the running services can log in: the others lose their password, and theirs
# is not required.
#
# The postgres image runs this on an empty volume, and the stack on every start. Every step is
# idempotent, so the same script upgrades a volume created before these users existed, sets their
# passwords again and changes the profile (see the README).
set -euo pipefail

# Which profiles each user logs in for: baseveo_auth for all, baseveo_api, baseveo_platform and
# baseveo_authenticator once there is a data API, baseveo_realtime with realtime.
api_login=LOGIN
realtime_login=LOGIN
case "${BASEVEO_PROFILE:-full}" in
  auth) api_login=NOLOGIN realtime_login=NOLOGIN ;;
  api) realtime_login=NOLOGIN ;;
  backend | full) ;;
  *)
    echo "BASEVEO_PROFILE: \"$BASEVEO_PROFILE\" is not a profile, use one of auth, api, backend, full" >&2
    exit 1
    ;;
esac
# Edge functions belong to no profile: their password turns them on.
functions_login=NOLOGIN
if [[ -n ${FUNCTIONS_DB_PASSWORD:-} ]]; then functions_login=LOGIN; fi
export FUNCTIONS_DB_PASSWORD=${FUNCTIONS_DB_PASSWORD:-}
export api_login realtime_login functions_login

: "${AUTH_DB_PASSWORD:?AUTH_DB_PASSWORD is required}"
if [[ $api_login == LOGIN ]]; then
  : "${API_DB_PASSWORD:?API_DB_PASSWORD is required}"
  : "${AUTHENTICATOR_DB_PASSWORD:?AUTHENTICATOR_DB_PASSWORD is required}"
  : "${PLATFORM_DB_PASSWORD:?PLATFORM_DB_PASSWORD is required}"
else
  # Postgres takes an empty password for no password.
  export API_DB_PASSWORD='' AUTHENTICATOR_DB_PASSWORD='' PLATFORM_DB_PASSWORD=''
fi
if [[ $realtime_login == LOGIN ]]; then
  : "${REALTIME_DB_PASSWORD:?REALTIME_DB_PASSWORD is required}"
else
  export REALTIME_DB_PASSWORD=''
fi

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<'SQL'
\getenv api_password API_DB_PASSWORD
\getenv auth_password AUTH_DB_PASSWORD
\getenv realtime_password REALTIME_DB_PASSWORD
\getenv authenticator_password AUTHENTICATOR_DB_PASSWORD
\getenv platform_password PLATFORM_DB_PASSWORD
\getenv functions_password FUNCTIONS_DB_PASSWORD
\getenv database POSTGRES_DB
\getenv api_login api_login
\getenv realtime_login realtime_login
\getenv functions_login functions_login

BEGIN;

-- The roles each request runs as. Created here, so that no service needs CREATEROLE; the
-- services' own migrations find them and skip their CREATE ROLE.
SELECT format('CREATE ROLE %I NOLOGIN', name)
FROM unnest(ARRAY['anon', 'authenticated']) AS name
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = name)
\gexec
SELECT 'CREATE ROLE service_role NOLOGIN BYPASSRLS'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'service_role')
\gexec

SELECT format('CREATE ROLE %I', name)
FROM unnest(ARRAY['baseveo_platform', 'baseveo_api', 'baseveo_auth', 'baseveo_functions', 'baseveo_realtime', 'baseveo_authenticator']) AS name
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = name)
\gexec
-- Attributes are set on every run, so an upgraded or hand-edited user ends up the same.
ALTER ROLE baseveo_platform :api_login NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'platform_password';
ALTER ROLE baseveo_api :api_login NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'api_password';
ALTER ROLE baseveo_auth LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'auth_password';
ALTER ROLE baseveo_functions :functions_login NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'functions_password';
ALTER ROLE baseveo_realtime :realtime_login NOSUPERUSER NOCREATEDB NOCREATEROLE REPLICATION NOBYPASSRLS PASSWORD :'realtime_password';
ALTER ROLE baseveo_authenticator :api_login NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'authenticator_password';
-- baseveo_api owns the database, so ALTER DATABASE SET search_path is its to change, and so are
-- the functions of the public schema, which win over pg_catalog's on an implicit cast. The
-- services name all their objects with their schema: their own sessions look only in pg_catalog,
-- and a setting on the role wins over the database's. Only a superuser or CREATEROLE changes it.
-- The request sessions keep the database's search_path: they run the project's own code.
ALTER ROLE baseveo_platform SET search_path = pg_catalog, pg_temp;
ALTER ROLE baseveo_auth SET search_path = pg_catalog, pg_temp;
ALTER ROLE baseveo_functions SET search_path = pg_catalog, pg_temp;
ALTER ROLE baseveo_realtime SET search_path = pg_catalog, pg_temp;

-- The requests of rest, storage and realtime switch from baseveo_authenticator to one of these,
-- and can reach nothing else.
GRANT anon, authenticated, service_role TO baseveo_authenticator;

-- The migrations of rest, storage and realtime run GRANT anon, authenticated, service_role TO
-- CURRENT_USER, which needs the admin option. baseveo_api keeps it for projects that ran them.
GRANT anon, authenticated, service_role TO baseveo_platform WITH ADMIN OPTION;
GRANT anon, authenticated, service_role TO baseveo_api WITH ADMIN OPTION;

-- The services change the tables they hand to baseveo_api and manage the publication.
GRANT baseveo_api TO baseveo_platform;

-- realtime runs the same role migration as rest and storage: as baseveo_platform.
GRANT baseveo_platform TO baseveo_realtime;
ALTER ROLE baseveo_realtime SET role = 'baseveo_platform';

-- Membership is the only way to act as baseveo_platform: keep realtime as its single member,
-- and nobody a member of realtime or of the user of edge functions, which is a member of nothing, also on a volume upgraded or edited by hand.
SELECT format('REVOKE %I FROM %I CASCADE', membership.roleid::regrole::text, membership.member::regrole::text)
FROM pg_auth_members AS membership
WHERE (membership.roleid = 'baseveo_platform'::regrole AND membership.member <> 'baseveo_realtime'::regrole)
   OR membership.roleid IN ('baseveo_realtime'::regrole, 'baseveo_functions'::regrole)
   OR membership.member = 'baseveo_functions'::regrole
   OR (membership.roleid = 'baseveo_api'::regrole AND membership.member = 'baseveo_realtime'::regrole)
\gexec

-- The database owner owns the public schema (pg_database_owner) and may create schemas.
SELECT format('ALTER DATABASE %I OWNER TO baseveo_api', :'database')
\gexec
-- auth creates its schema with CREATE SCHEMA IF NOT EXISTS, which needs CREATE on the database
-- even when the schema exists.
SELECT format('GRANT CREATE ON DATABASE %I TO baseveo_auth', :'database')
\gexec
SELECT format('GRANT CREATE ON DATABASE %I TO baseveo_functions', :'database')
\gexec
-- The services run CREATE SCHEMA IF NOT EXISTS for their schemas too.
SELECT format('GRANT CREATE ON DATABASE %I TO baseveo_platform', :'database')
\gexec

CREATE SCHEMA IF NOT EXISTS auth AUTHORIZATION baseveo_auth;

-- On a volume created before these users, the superuser owns the services' objects: hand
-- them over. Objects of extensions stay with the extension, and sequences owned by a column
-- follow their table. On an empty volume nothing matches.
DO $$
DECLARE
    item record;
BEGIN
    FOR item IN
        SELECT namespace.nspname AS name,
               CASE namespace.nspname WHEN 'auth' THEN 'baseveo_auth' ELSE 'baseveo_api' END AS owner
        FROM pg_namespace AS namespace
        WHERE namespace.nspowner = current_user::regrole
          AND namespace.nspname NOT IN ('pg_catalog', 'information_schema', 'baseveo', 'rest', 'storage', 'realtime', 'baseveo_guard')
          AND namespace.nspname NOT LIKE 'pg\_%'
    LOOP
        EXECUTE format('ALTER SCHEMA %I OWNER TO %I', item.name, item.owner);
    END LOOP;

    FOR item IN
        SELECT relation.oid::regclass AS name,
               CASE relation.relkind
                   WHEN 'v' THEN 'VIEW'
                   WHEN 'm' THEN 'MATERIALIZED VIEW'
                   WHEN 'f' THEN 'FOREIGN TABLE'
                   WHEN 'S' THEN 'SEQUENCE'
                   ELSE 'TABLE'
               END AS kind,
               CASE namespace.nspname WHEN 'auth' THEN 'baseveo_auth' ELSE 'baseveo_api' END AS owner
        FROM pg_class AS relation
        JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
        WHERE relation.relowner = current_user::regrole
          AND relation.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
          AND namespace.nspname NOT IN ('pg_catalog', 'information_schema', 'baseveo', 'rest', 'storage', 'realtime', 'baseveo_guard')
          AND namespace.nspname NOT LIKE 'pg\_%'
          AND NOT EXISTS (
              SELECT FROM pg_depend AS dependency
              WHERE dependency.classid = 'pg_class'::regclass AND dependency.objid = relation.oid
                AND dependency.deptype IN ('e', 'a', 'i')
          )
    LOOP
        EXECUTE format('ALTER %s %s OWNER TO %I', item.kind, item.name, item.owner);
    END LOOP;

    FOR item IN
        SELECT function.oid::regprocedure AS name,
               CASE namespace.nspname WHEN 'auth' THEN 'baseveo_auth' ELSE 'baseveo_api' END AS owner
        FROM pg_proc AS function
        JOIN pg_namespace AS namespace ON namespace.oid = function.pronamespace
        WHERE function.proowner = current_user::regrole
          AND namespace.nspname NOT IN ('pg_catalog', 'information_schema', 'baseveo', 'rest', 'storage', 'realtime', 'baseveo_guard')
          AND namespace.nspname NOT LIKE 'pg\_%'
          AND NOT EXISTS (
              SELECT FROM pg_depend AS dependency
              WHERE dependency.classid = 'pg_proc'::regclass AND dependency.objid = function.oid
                AND dependency.deptype = 'e'
          )
    LOOP
        EXECUTE format('ALTER ROUTINE %s OWNER TO %I', item.name, item.owner);
    END LOOP;

    -- Enums, domains, ranges and standalone composite types; a table's row type follows it.
    FOR item IN
        SELECT type.oid::regtype AS name,
               CASE type.typtype WHEN 'd' THEN 'DOMAIN' ELSE 'TYPE' END AS kind,
               CASE namespace.nspname WHEN 'auth' THEN 'baseveo_auth' ELSE 'baseveo_api' END AS owner
        FROM pg_type AS type
        JOIN pg_namespace AS namespace ON namespace.oid = type.typnamespace
        LEFT JOIN pg_class AS relation ON relation.oid = type.typrelid
        WHERE type.typowner = current_user::regrole
          AND type.typtype IN ('c', 'd', 'e', 'r')
          AND (type.typrelid = 0 OR relation.relkind = 'c')
          AND namespace.nspname NOT IN ('pg_catalog', 'information_schema', 'baseveo', 'rest', 'storage', 'realtime', 'baseveo_guard')
          AND namespace.nspname NOT LIKE 'pg\_%'
          AND NOT EXISTS (
              SELECT FROM pg_depend AS dependency
              WHERE dependency.classid = 'pg_type'::regclass AND dependency.objid = type.oid
                AND dependency.deptype = 'e'
          )
    LOOP
        EXECUTE format('ALTER %s %s OWNER TO %I', item.kind, item.name, item.owner);
    END LOOP;

    FOR item IN
        SELECT publication.pubname AS name
        FROM pg_publication AS publication
        WHERE publication.pubowner = current_user::regrole
    LOOP
        EXECUTE format('ALTER PUBLICATION %I OWNER TO baseveo_api', item.name);
    END LOOP;
END
$$;

-- The internal schemas and everything in them belong to baseveo_platform, whoever created them
-- (the superuser, or baseveo_api before baseveo_platform existed), except the tables projects
-- write policies on: CREATE POLICY needs their owner, baseveo_api. ALTER ... OWNER keeps the
-- privileges already granted. Objects of extensions stay with the extension.
DO $$
DECLARE
    item record;
    policy_tables constant regclass[] := ARRAY(
        SELECT to_regclass(name) FROM unnest(ARRAY['storage.objects', 'realtime.messages']) AS name
        WHERE to_regclass(name) IS NOT NULL);
BEGIN
    FOR item IN
        SELECT namespace.nspname AS name
        FROM pg_namespace AS namespace
        WHERE namespace.nspname IN ('baseveo', 'rest', 'storage', 'realtime')
          AND namespace.nspowner <> 'baseveo_platform'::regrole
    LOOP
        EXECUTE format('ALTER SCHEMA %I OWNER TO baseveo_platform', item.name);
    END LOOP;

    FOR item IN
        SELECT relation.oid::regclass AS name,
               CASE relation.relkind
                   WHEN 'v' THEN 'VIEW'
                   WHEN 'm' THEN 'MATERIALIZED VIEW'
                   WHEN 'f' THEN 'FOREIGN TABLE'
                   WHEN 'S' THEN 'SEQUENCE'
                   ELSE 'TABLE'
               END AS kind,
               CASE WHEN relation.oid = ANY (policy_tables) THEN 'baseveo_api' ELSE 'baseveo_platform' END AS owner
        FROM pg_class AS relation
        JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
        WHERE namespace.nspname IN ('baseveo', 'rest', 'storage', 'realtime')
          AND relation.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
          AND relation.relowner <> (CASE WHEN relation.oid = ANY (policy_tables)
                                         THEN 'baseveo_api' ELSE 'baseveo_platform' END)::regrole
          AND NOT EXISTS (
              SELECT FROM pg_depend AS dependency
              WHERE dependency.classid = 'pg_class'::regclass AND dependency.objid = relation.oid
                AND dependency.deptype IN ('e', 'a', 'i')
          )
    LOOP
        EXECUTE format('ALTER %s %s OWNER TO %I', item.kind, item.name, item.owner);
    END LOOP;

    FOR item IN
        SELECT function.oid::regprocedure AS name
        FROM pg_proc AS function
        JOIN pg_namespace AS namespace ON namespace.oid = function.pronamespace
        WHERE namespace.nspname IN ('baseveo', 'rest', 'storage', 'realtime')
          AND function.proowner <> 'baseveo_platform'::regrole
          AND NOT EXISTS (
              SELECT FROM pg_depend AS dependency
              WHERE dependency.classid = 'pg_proc'::regclass AND dependency.objid = function.oid
                AND dependency.deptype = 'e'
          )
    LOOP
        EXECUTE format('ALTER ROUTINE %s OWNER TO baseveo_platform', item.name);
    END LOOP;

    FOR item IN
        SELECT type.oid::regtype AS name,
               CASE type.typtype WHEN 'd' THEN 'DOMAIN' ELSE 'TYPE' END AS kind
        FROM pg_type AS type
        JOIN pg_namespace AS namespace ON namespace.oid = type.typnamespace
        LEFT JOIN pg_class AS relation ON relation.oid = type.typrelid
        WHERE namespace.nspname IN ('baseveo', 'rest', 'storage', 'realtime')
          AND type.typowner <> 'baseveo_platform'::regrole
          AND type.typtype IN ('c', 'd', 'e', 'r')
          AND (type.typrelid = 0 OR relation.relkind = 'c')
          AND NOT EXISTS (
              SELECT FROM pg_depend AS dependency
              WHERE dependency.classid = 'pg_type'::regclass AND dependency.objid = type.oid
                AND dependency.deptype = 'e'
          )
    LOOP
        EXECUTE format('ALTER %s %s OWNER TO baseveo_platform', item.kind, item.name);
    END LOOP;

    -- Studio adds tables to the publication as baseveo_api, which needs its owner.
    IF EXISTS (SELECT FROM pg_publication WHERE pubname = 'baseveo_realtime'
               AND pubowner <> 'baseveo_api'::regrole) THEN
        ALTER PUBLICATION baseveo_realtime OWNER TO baseveo_api;
    END IF;
END
$$;

-- The guard runs for every role, as the role that runs the command. Its schema and function
-- belong to the superuser, so that neither baseveo_api nor baseveo_platform can change them.
CREATE SCHEMA IF NOT EXISTS baseveo_guard;
ALTER SCHEMA baseveo_guard OWNER TO CURRENT_USER;
REVOKE ALL ON SCHEMA baseveo_guard FROM PUBLIC;

CREATE OR REPLACE FUNCTION baseveo_guard.refuse_internal_change() RETURNS event_trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog
AS $guard$
DECLARE
    item record;
    internal constant name[] := ARRAY(
        SELECT nspname FROM pg_namespace WHERE nspowner = 'baseveo_platform'::regrole);
BEGIN
    -- Superusers (administration, restores) and the services' own user may change them.
    IF (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)
       OR pg_has_role(current_user, 'baseveo_platform', 'MEMBER') THEN
        RETURN;
    END IF;
    IF TG_EVENT = 'sql_drop' THEN
        -- Triggers and rules have no schema of their own: address_names starts with their table's.
        FOR item IN SELECT *, coalesce(schema_name, CASE WHEN object_type IN ('trigger', 'rule')
                                                         THEN address_names[1] END) AS table_schema
                    FROM pg_event_trigger_dropped_objects() LOOP
            IF item.object_type <> 'policy'
               AND NOT (item.object_type = 'trigger' AND item.address_names[3] LIKE 'baseveo\_call\_%')
               AND (item.table_schema = ANY (internal)
                    OR (item.object_type = 'publication' AND item.object_name = 'baseveo_realtime')) THEN
                RAISE EXCEPTION 'cannot drop internal object %', item.object_identity
                    USING ERRCODE = 'insufficient_privilege',
                          HINT = 'Baseveo services own this object; projects may only add policies, grants, comments and baseveo_call_ triggers.';
            END IF;
        END LOOP;
        RETURN;
    END IF;
    FOR item IN SELECT *, coalesce(schema_name, CASE WHEN object_type IN ('trigger', 'rule')
                          THEN (pg_identify_object_as_address(classid, objid, objsubid)).object_names[1] END)
                          AS table_schema
                FROM pg_event_trigger_ddl_commands() LOOP
        -- A trigger that calls an edge function is the project's, under a name that no service uses.
        -- A condition would run code of the project as the services.
        IF EXISTS (SELECT FROM pg_trigger AS added
                   JOIN pg_proc AS called ON called.oid = added.tgfoid
                   WHERE item.classid = 'pg_trigger'::regclass AND added.oid = item.objid
                     AND added.tgname LIKE 'baseveo\_call\_%' AND added.tgqual IS NULL
                     AND called.proname = 'call_on_change' AND called.pronamespace = to_regnamespace('baseveo_functions')
                     AND called.proowner = 'baseveo_functions'::regrole) THEN
            CONTINUE;
        END IF;
        -- to_jsonb runs the cast of a type to json, and call_on_change uses it on the project's rows
        -- with the rights of baseveo_functions. The casts of extensions belong to the superuser.
        IF EXISTS (SELECT FROM pg_cast AS conversion
                   JOIN pg_proc AS code ON code.oid = conversion.castfunc
                   JOIN pg_roles AS owner ON owner.oid = code.proowner
                   WHERE item.classid = 'pg_cast'::regclass AND conversion.oid = item.objid
                     AND conversion.casttarget IN ('json'::regtype, 'jsonb'::regtype) AND NOT owner.rolsuper) THEN
            RAISE EXCEPTION 'cannot create the cast %', item.object_identity
                USING ERRCODE = 'insufficient_privilege',
                      HINT = 'Baseveo services convert rows to json, and would run it with their own rights. Call a function instead.';
        END IF;
        -- A rename leaves no publication named baseveo_realtime behind.
        IF item.command_tag NOT IN ('CREATE POLICY', 'ALTER POLICY', 'GRANT', 'REVOKE', 'COMMENT')
           AND (item.table_schema = ANY (internal)
                OR (item.object_type = 'publication'
                    AND (item.object_identity = 'baseveo_realtime'
                         OR NOT EXISTS (SELECT FROM pg_publication WHERE pubname = 'baseveo_realtime')))) THEN
            RAISE EXCEPTION 'cannot change internal object %', item.object_identity
                USING ERRCODE = 'insufficient_privilege',
                      HINT = 'Baseveo services own this object; projects may only add policies, grants, comments and baseveo_call_ triggers.';
        END IF;
    END LOOP;
END
$guard$;

SELECT format('CREATE EVENT TRIGGER %I ON %s EXECUTE FUNCTION baseveo_guard.refuse_internal_change()', name, event)
FROM (VALUES ('baseveo_guard_ddl', 'ddl_command_end'), ('baseveo_guard_drop', 'sql_drop')) AS triggers (name, event)
WHERE NOT EXISTS (SELECT FROM pg_event_trigger WHERE evtname = name)
\gexec
-- ALWAYS: they fire even with session_replication_role set to replica.
ALTER EVENT TRIGGER baseveo_guard_ddl ENABLE ALWAYS;
ALTER EVENT TRIGGER baseveo_guard_drop ENABLE ALWAYS;

-- rest's first migration sets these for the user that runs it. On an upgraded volume that was
-- the superuser, so tables Studio creates from now on would not be granted to service_role.
ALTER DEFAULT PRIVILEGES FOR ROLE baseveo_api IN SCHEMA public GRANT ALL ON TABLES TO service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE baseveo_api IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;

COMMIT;
SQL
