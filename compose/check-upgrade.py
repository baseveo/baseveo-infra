"""Upgrade a previous release in place and restore both backups, with the real services and CLIs."""
import base64
import hmac
import http.client
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time

fixture = Path(sys.argv[1])
identifier = sys.argv[2]
settings = dict(line.split("=", 1) for line in (fixture / "environment").read_text().splitlines()
                if line and not line.startswith("#") and "=" in line)
existing, restored, old_backup = (f"existing-{identifier}", f"restored-{identifier}", f"old-backup-{identifier}")
cli = {version: fixture / version / "build" / "baseveo" for version in ("previous", "current")}
work = fixture / "project"
credentials = {"email": "upgrade@example.org", "password": secrets.token_hex(20)}
object_path = "/storage/v1/object/files/marker"
expected_owners = {
    "schema baseveo": "baseveo_platform", "schema rest": "baseveo_platform",
    "schema storage": "baseveo_platform", "schema realtime": "baseveo_platform",
    "storage.objects": "baseveo_api", "realtime.messages": "baseveo_api",
    "storage.buckets": "baseveo_platform", "storage.upload_tokens": "baseveo_platform",
    "rest.schema_migrations": "baseveo_platform", "publication baseveo_realtime": "baseveo_api",
}
port = 0
last_counter = 0


def run(command, *, cwd=None, environment=None, refused=None):
    """Runs a command; with refused, expects it to fail with that text in its output."""
    result = subprocess.run([str(part) for part in command], cwd=cwd, env=environment, text=True,
                            capture_output=True, timeout=600)
    output = result.stdout + result.stderr
    if refused is not None:
        if result.returncode == 0 or refused not in output:
            raise RuntimeError(f"expected a refusal with {refused!r}: {command}\n{output}")
        return output
    if result.returncode:
        raise RuntimeError(f"failed: {command}\n{output}")
    return result.stdout.strip()


def compose(version, project, *arguments, refused=None):
    return run(["docker", "compose", "-p", project, "-f", "docker-compose.yml", "-f", "live.yml", *arguments],
               cwd=fixture / version / "compose", refused=refused)


def sql(version, project, statement, role="baseveo", refused=None):
    return compose(version, project, "exec", "-T", "postgres", "psql", "-XAt", "-v", "ON_ERROR_STOP=1",
                   "-U", role, "-d", "baseveo", "-c", statement, refused=refused)


def script(version, project, name, *arguments):
    environment = {**os.environ, "COMPOSE_PROJECT_NAME": project, "COMPOSE_FILE": "docker-compose.yml:live.yml"}
    return run([f"./{name}", *arguments], cwd=fixture / version / "compose", environment=environment)


def database_url(version, project, user, password):
    address = compose(version, project, "port", "postgres", "5432")
    return f"postgres://{user}:{password}@127.0.0.1:{address.split(':')[-1]}/baseveo?sslmode=disable"


def push(version, url, refused=None):
    return run([cli[version], "db", "push", "--remote", "--yes"], cwd=work,
               environment={**os.environ, "BASEVEO_DB_URL": url}, refused=refused)


def request(path, body=None, *, status=200, token=None, admin=False):
    headers = {"apikey": settings["SERVICE_ROLE_KEY" if admin else "ANON_KEY"]}
    if token:
        headers["Authorization"] = "Bearer " + token
    if isinstance(body, (dict, list)):
        headers["Content-Type"] = "application/json"
        body = json.dumps(body)
    elif body is not None:
        headers["Content-Type"] = "application/octet-stream"
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        connection.request("POST" if body is not None else "GET", path, body, headers)
        response = connection.getresponse()
        data = response.read()
        if response.status != status:
            raise RuntimeError(f"{path}: expected {status}, received {response.status}")
        if status < 300 and response.getheader("Content-Type", "").startswith("application/json"):
            return json.loads(data)
        return data
    finally:
        connection.close()


def start(version, project):
    global port
    compose(version, project, "up", "--pull", "never", "--no-build", "--detach", "--wait",
            "postgres", "auth", "rest", "realtime", "storage", "meta", "gateway")
    port = int(compose(version, project, "port", "gateway", "8000").split(":")[-1])
    deadline = time.monotonic() + 30
    while True:
        try:
            for service in ("auth", "rest", "realtime", "storage"):
                request(f"/{service}/v1/healthz")
            request("/meta/v1/healthz", admin=True)
            request("/storage/v1/bucket", admin=True)
            return
        except (OSError, RuntimeError, http.client.HTTPException):
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.3)


def second_factor(session, factor):
    """Verifies a fresh TOTP code: auth refuses a time step it already accepted."""
    global last_counter
    while int(time.time()) // 30 <= last_counter:
        time.sleep(0.2)
    last_counter = int(time.time()) // 30
    path = "/auth/v1/factors/" + factor["id"]
    token = session["access_token"]
    challenge = request(path + "/challenge", {}, token=token)
    secret = base64.b32decode(factor["totp"]["secret"])
    digest = hmac.digest(secret, last_counter.to_bytes(8, "big"), "sha1")
    offset = digest[-1] & 15
    number = int.from_bytes(digest[offset:offset + 4], "big") & 0x7fffffff
    verified = request(path + "/verify", {"challenge_id": challenge["id"], "code": f"{number % 1000000:06}"},
                       token=token)
    claims = verified["access_token"].split(".")[1]
    if json.loads(base64.urlsafe_b64decode(claims + "==="))["aal"] != "aal2":
        raise RuntimeError("Missing second factor assurance")
    return verified["access_token"]


def enrol(session):
    """Sends the password only if asked: v0.19 and older need no proof, and refuse the field."""
    body = {"factor_type": "totp", "issuer": "Upgrade"}
    try:
        return request("/auth/v1/factors", body, token=session["access_token"])
    except RuntimeError as refusal:
        if "received 401" not in str(refusal):
            raise
    return request("/auth/v1/factors", {**body, "current_password": credentials["password"]},
                   token=session["access_token"])


def internal_state(version, project):
    """Definitions, owners and privileges of the internal objects, without the project's policies."""
    return sql(version, project, """
        SELECT string_agg(item, E'\\n' ORDER BY item) FROM (
            SELECT format('schema %s %s %s', nspname, nspowner::regrole, nspacl) AS item
            FROM pg_namespace WHERE nspname IN ('baseveo', 'rest', 'storage', 'realtime')
            UNION ALL
            SELECT format('relation %s %s %s %s', oid::regclass, relowner::regrole, relacl, relrowsecurity)
            FROM pg_class WHERE relnamespace::regnamespace::text IN ('baseveo', 'rest', 'storage', 'realtime')
            UNION ALL
            SELECT format('function %s.%s %s %s %s', pronamespace::regnamespace, oid::regprocedure, proowner::regrole,
                          proacl, md5(pg_get_functiondef(oid)))
            FROM pg_proc WHERE pronamespace::regnamespace::text IN ('baseveo', 'rest', 'storage', 'realtime')
            UNION ALL
            SELECT format('publication %s %s', pubname, pubowner::regrole) FROM pg_publication
        ) AS items""")


def check_protected(version, project):
    owners = dict(line.split("|") for line in sql(version, project, """
        SELECT 'schema ' || nspname, nspowner::regrole::text FROM pg_namespace
        WHERE nspname IN ('baseveo', 'rest', 'storage', 'realtime')
        UNION ALL
        SELECT oid::regclass::text, relowner::regrole::text FROM pg_class
        WHERE oid IN ('storage.objects'::regclass, 'realtime.messages'::regclass, 'storage.buckets'::regclass,
                      'storage.upload_tokens'::regclass, 'rest.schema_migrations'::regclass)
        UNION ALL
        SELECT 'publication ' || pubname, pubowner::regrole::text FROM pg_publication""").splitlines())
    if owners != expected_owners:
        raise RuntimeError(f"unexpected owners: {owners}")
    if sql(version, project, "SELECT count(*) FROM pg_event_trigger "
                             "WHERE evtname LIKE 'baseveo\\_guard\\_%' AND evtenabled = 'A'") != "2":
        raise RuntimeError("guard missing")
    if sql(version, project, "SELECT count(*) FROM pg_proc WHERE pronamespace = 'baseveo'::regnamespace "
                             "AND proowner <> 'baseveo_platform'::regrole") != "0":
        raise RuntimeError("a helper does not belong to baseveo_platform")
    for role in ("baseveo_platform", "baseveo_auth", "baseveo_realtime"):
        if sql(version, project, "SHOW search_path", role=role) != "pg_catalog, pg_temp":
            raise RuntimeError(f"{role} takes the search_path of the database")
    # What Studio and db push run as.
    sql(version, project, "ALTER TABLE storage.objects ADD COLUMN extra text", role="baseveo_api",
        refused="internal object")
    sql(version, project, "CREATE OR REPLACE FUNCTION baseveo.role() RETURNS text LANGUAGE sql AS $$ SELECT 'x' $$",
        role="baseveo_api", refused="permission denied for schema baseveo")
    sql(version, project, "DROP PUBLICATION baseveo_realtime", role="baseveo_api", refused="internal object")


def check_project(token, *note_ids):
    """The account's files, notes and policies work through the gateway. note_ids are the forms
    accepted for the bigint key of the note: rest wrote a JSON number up to v0.10, and writes a
    string since."""
    request(object_path, status=404)
    if request(object_path, token=token) != contents:
        raise RuntimeError("file bytes differ")
    notes = request("/rest/v1/notes?select=id,title", token=token)
    if notes not in [[{"id": note_id, "title": "kept"}] for note_id in note_ids]:
        raise RuntimeError(f"notes differ: {notes}")
    # anon has no grant on notes: refused outright.
    request("/rest/v1/notes?select=id", status=403)


def check_scripts(project, token, *names):
    """Studio's saved scripts, which meta keeps in a schema that it creates when it starts."""
    saved = request("/meta/v1/studio/scripts", admin=True)["scripts"]
    contents = {one["name"]: request(f"/meta/v1/studio/scripts/{one['id']}", admin=True)["content"] for one in saved}
    if contents != {name: "SELECT 'kept'" for name in names}:
        raise RuntimeError(f"saved scripts differ: {contents}")
    request("/meta/v1/studio/scripts", status=403)
    request("/meta/v1/studio/scripts", status=403, token=token)
    for role in ("anon", "authenticated", "service_role"):
        if sql("current", project, f"SELECT has_schema_privilege('{role}', 'baseveo_studio', 'USAGE')") != "f":
            raise RuntimeError(f"{role} reaches the schema of the saved scripts")


def sign_in():
    session = request("/auth/v1/token?grant_type=password", credentials)
    return second_factor(session, factor)


# 1. A previous release, used through its own CLI as its documentation describes.
start("previous", existing)
work.mkdir()
run([cli["previous"], "init", "--project-id", "upgrade"], cwd=work)
migrations = work / "baseveo" / "migrations"
(migrations / "20261201100000_notes.sql").write_text("""
CREATE TABLE public.notes (id bigint PRIMARY KEY, owner uuid NOT NULL DEFAULT baseveo.user_id(), title text);
ALTER TABLE public.notes ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT ON public.notes TO authenticated;
CREATE POLICY own_notes ON public.notes USING (owner = baseveo.user_id()) WITH CHECK (owner = baseveo.user_id());
CREATE POLICY own_files ON storage.objects FOR ALL TO authenticated
    USING (owner = baseveo.user_id()) WITH CHECK (owner = baseveo.user_id());
CREATE POLICY rooms ON realtime.messages FOR SELECT TO authenticated USING (topic = 'room');
ALTER PUBLICATION baseveo_realtime ADD TABLE public.notes;
""")
push("previous", database_url("previous", existing, "baseveo_api", settings["API_DB_PASSWORD"]))
session = request("/auth/v1/signup", credentials, status=201)
factor = enrol(session)
token = second_factor(session, factor)
request("/storage/v1/bucket", {"id": "files"}, status=201, admin=True)
contents = secrets.token_bytes(256 * 1024)
request(object_path, contents, status=201, token=token)
request("/rest/v1/notes", {"id": 1, "title": "kept"}, status=201, token=token)
check_project(token, 1, "1")
older_meta = sql("previous", existing, "SELECT to_regclass('baseveo_studio.scripts') IS NULL") == "t"
if older_meta:
    print("The previous release saves no script", flush=True)
else:
    request("/meta/v1/studio/scripts", {"name": "before", "content": "SELECT 'kept'"}, status=201, admin=True)
script("previous", existing, "backup.sh", fixture / "old-archive")
print("Previous release in use and backed up", flush=True)

# 2. Upgrade in place, as the README says: down, then up, which runs the users script first.
compose("previous", existing, "down")
start("current", existing)
check_protected("current", existing)
token = sign_in()
check_project(token, "1")
old_scripts = [] if older_meta else ["before"]
check_scripts(existing, token, *old_scripts)
request("/meta/v1/studio/scripts", {"name": "after", "content": "SELECT 'kept'"}, status=201, admin=True)
if sql("current", existing, "SELECT count(*) FROM pg_publication_tables "
                            "WHERE pubname = 'baseveo_realtime' AND tablename = 'notes'") != "1":
    raise RuntimeError("published table lost")
before = internal_state("current", existing)
print("Upgraded in place: owners, guard, files, notes, scripts, account and second factor verified", flush=True)

# 3. Both CLIs against the upgraded server.
(migrations / "20261202100000_more.sql").write_text("""
CREATE TABLE public.more (id int);
GRANT SELECT ON public.more TO anon;
CREATE POLICY more_files ON storage.objects FOR SELECT TO authenticated USING (bucket_id = 'files');
""")
api_url = database_url("current", existing, "baseveo_api", settings["API_DB_PASSWORD"])
# The CLIs up to v0.10 run their own copy of the helpers: refused, and nothing is applied. The later
# ones apply the migration. Neither changes the internal objects.
older = sys.argv[3].startswith("v0.10.")
push("previous", api_url, refused="none was applied" if older else None)
if internal_state("current", existing) != before or bool(sql("current", existing, "SELECT to_regclass('public.more')")) == older:
    raise RuntimeError("the previous CLI changed the server")
push("current", database_url("current", existing, "baseveo", settings["POSTGRES_PASSWORD"]), refused="superuser")
push("current", database_url("current", existing, "baseveo_platform", settings["PLATFORM_DB_PASSWORD"]),
     refused="act as baseveo_platform")
push("current", api_url)
if internal_state("current", existing) != before or sql("current", existing, "SELECT has_table_privilege('anon', 'public.more', 'SELECT')") != "t":
    raise RuntimeError("the push changed the server, or its grant is missing")
print("Both CLIs left the internal objects unchanged", flush=True)

# 4. A backup of the upgraded server, and the previous release's backup, on fresh installs.
script("current", existing, "backup.sh", fixture / "new-archive")
compose("current", existing, "down")
for project, archive, scripts in ((restored, "new-archive", [*old_scripts, "after"]), (old_backup, "old-archive", old_scripts)):
    script("current", project, "restore.sh", fixture / archive)
    start("current", project)
    check_protected("current", project)
    token = sign_in()
    check_project(token, "1")
    check_scripts(project, token, *scripts)
    if internal_state("current", project) != before:
        raise RuntimeError(f"internal objects differ after restoring {archive}")
    compose("current", project, "down")
    print(f"Restored {archive} on a fresh install: protected, files, notes, scripts, account and second factor verified",
          flush=True)
