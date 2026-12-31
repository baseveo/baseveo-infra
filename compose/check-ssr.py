"""Run applications of the four framework guides, two instances each behind a load balancer without
sticky routing, against the real services: users kept apart, races, limits in time and outages.

    BASEVEO_VERSION=v1.0.0-rc.1 python3 compose/check-ssr.py

Run only against a local Docker engine, with Node.js, npm and the sibling baseveo-* checkouts, of
which baseveo-site holds the guides (`pnpm install` there). Without BASEVEO_VERSION, it builds the
services from the checkouts. PACKAGES are what npm installs, "@baseveo/baseveo-js @baseveo/ssr" by
default: the paths of two tarballs for a candidate. CHROMIUM is the path of a browser, if Playwright
has none. It creates the stack in a project with a random name, publishes only the gateway, on a
random loopback port, and removes everything at the end. About three minutes.

Every fault is outside the services and the packages: containers stopped or paused, and instances
killed.

With a command, it runs that instead, with URL, ANON_KEY, SERVICE_ROLE_KEY, APPLICATION_KEY and
POSTGRES_CONTAINER in its environment: the load test of baseveo-gateway. DIRECT_URL is the address of
the gateway's container, which only Linux reaches: the proxy of Docker behind URL stops under load.
"""
import base64
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid

here = Path(__file__).resolve().parent
site = here.parent.parent / "baseveo-site"
version = os.environ.get("BASEVEO_VERSION", "")
project = f"ssr-{uuid.uuid4().hex[:12]}"
folder = tempfile.TemporaryDirectory()
environment_file = Path(folder.name) / ".env"
ports_file = Path(folder.name) / "ports.yml"
command = sys.argv[1:]
clean = {name: value for name, value in os.environ.items() if not name.startswith("COMPOSE_")}
applications = {name: secrets.token_hex(32) for name in ("web", "other")}
settings = {name: secrets.token_hex(32) for name in (
    "POSTGRES_PASSWORD", "AUTH_DB_PASSWORD", "ANON_KEY", "SERVICE_ROLE_KEY", "AUTH_SERVICE_SECRET", "API_DB_PASSWORD",
    "AUTHENTICATOR_DB_PASSWORD", "PLATFORM_DB_PASSWORD", "REST_SERVICE_SECRET", "REALTIME_DB_PASSWORD",
    "REALTIME_SERVICE_SECRET", "STORAGE_SERVICE_SECRET")}
settings |= {
    "COMPOSE_PROFILES": "backend", "JWT_SIGNING_KEY": "pending", "JWT_PUBLIC_KEYS": "pending",
    "SSR_APPLICATION_KEYS": ",".join(f"{name}:{key}" for name, key in applications.items()),
    "MFA_ENCRYPTION_KEY": base64.b64encode(secrets.token_bytes(32)).decode(),
    # The load test sends all its requests as one application, a little above the default limit.
    "SSR_APPLICATION_RATE_LIMIT_PER_MINUTE": "600000", "SSR_APPLICATION_AUTH_RATE_LIMIT_PER_MINUTE": "60000",
}
started = time.monotonic()


def free_ports(count):
    # Below 32768: Linux gives the ports above to outgoing connections.
    found = []
    while len(found) < count:
        candidate = 20000 + secrets.randbelow(12000)
        with socket.socket() as probe:
            if candidate not in found and probe.connect_ex(("127.0.0.1", candidate)):
                found.append(candidate)
    return found


# Chosen here, since the applications must find the gateway at the same address after a restart.
port, = free_ports(1)
ports_file.write_text(f'services:\n  gateway:\n    ports: !override ["127.0.0.1:{port}:8000"]\n')


def step(message):
    print(f"[{time.monotonic() - started:5.0f}s] {message}", flush=True)


def expect(condition, message):
    if not condition:
        raise RuntimeError(message)


def docker_compose():
    files = ["docker-compose.yml"] + (["docker-compose.release.yml"] if version else [])
    words = ["docker", "compose", "--project-name", project, "--env-file", str(environment_file)]
    for name in files:
        words += ["--file", str(here / name)]
    return [*words, "--file", str(ports_file)]


def run(*arguments, check=True):
    result = subprocess.run([*docker_compose(), *arguments], env=clean, text=True, capture_output=True, timeout=1500)
    if check and result.returncode:
        raise RuntimeError(f"failed: {arguments}\n{result.stdout}{result.stderr}")
    return result


def compose(*arguments, **options):
    return run(*arguments, **options).stdout.strip()


def configure():
    environment_file.write_text("".join(f"{name}={value}\n" for name, value in settings.items()))
    environment_file.chmod(0o600)


def up():
    compose("up", "--detach", "--no-build", "--wait", "--wait-timeout", "180")



def sql(statement):
    return compose("exec", "-T", "postgres", "psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-U", "baseveo", "-d", "baseveo", "-c", statement)


def send(to, method, path, body=None, headers=None, timeout=30):
    """One answer, on its own connection: status, headers, body and seconds. A lost one has status 0."""
    begun = time.monotonic()
    connection = http.client.HTTPConnection("127.0.0.1", to, timeout=timeout)
    try:
        connection.request(method, path, body, headers or {})
        response = connection.getresponse()
        return response.status, response.headers, response.read().decode(), time.monotonic() - begun
    except OSError as error:
        return 0, {}, str(error), time.monotonic() - begun
    except http.client.HTTPException as error:
        return 0, {}, repr(error), time.monotonic() - begun
    finally:
        connection.close()


def api(method, path, body=None, credential=None, status=200):
    headers = {"apikey": settings["ANON_KEY"], "Baseveo-Application-Key": applications["web"], "Content-Type": "application/json"}
    if credential:
        headers["Authorization"] = "Bearer " + credential
    answered, _, text, _ = send(port, method, path, None if body is None else json.dumps(body), headers)
    expect(answered == status, f"{path}: expected {status}, received {answered} {text[:300]}")
    return json.loads(text) if text else None


def wait_for(condition, message, seconds=60):
    deadline = time.monotonic() + seconds
    while not condition():
        expect(time.monotonic() < deadline, f"not within {seconds} seconds: {message}")
        time.sleep(0.2)


class Person:
    """A user with a session, a row of their own, and the pages they get with their cookie."""

    def __init__(self, name):
        self.email, self.title = f"{name}-{uuid.uuid4().hex[:8]}@example.com", f"row-of-{name}-{uuid.uuid4().hex}"
        answer = api("POST", "/auth/v1/signup", {"email": self.email, "password": secrets.token_hex(12)}, status=201)
        self.credential = answer["session"]["credential"]
        api("POST", "/rest/v1/todos", {"title": self.title}, self.credential, status=201)

    def session(self, change):
        """Changes the only session of the user in the database, to move it in time."""
        sql(f"UPDATE auth.sessions SET {change} WHERE user_id = (SELECT id FROM auth.users WHERE email = '{self.email}')")

    def writes(self):
        return int(sql(f"SELECT count(*) FROM checks.uses WHERE user_id = (SELECT id FROM auth.users WHERE email = '{self.email}')"))


class Application:
    """The production build of a guide: two instances, which share nothing, and their load balancer."""

    create = {
        "nextjs": "create-next-app@latest {} --yes --skip-install --disable-git",
        "nuxt": "create-nuxt@latest {} --template minimal --packageManager npm --no-modules --no-install --gitInit=false",
        "sveltekit": "sv create {} --template minimal --types ts --no-add-ons --no-install",
        "tanstack-start": "@tanstack/cli@latest create {} --framework React --package-manager npm --yes --no-install --no-git",
    }
    more = {"sveltekit": ["@sveltejs/adapter-node"], "tanstack-start": ["nitro"]}
    types = {"nextjs": "lib", "nuxt": "server/utils", "sveltekit": "src/lib", "tanstack-start": "src"}
    start = {
        "nextjs": "node_modules/next/dist/bin/next start --hostname 127.0.0.1", "nuxt": ".output/server/index.mjs",
        "sveltekit": "build", "tanstack-start": ".output/server/index.mjs",
    }

    def __init__(self, name):
        self.name, self.folder = name, Path(folder.name) / name
        self.port, *self.ports = free_ports(3)
        self.origin, self.instances = f"http://localhost:{self.port}", {}
        url, anon, key = f"http://127.0.0.1:{port}", settings["ANON_KEY"], applications["web"]
        self.environment = clean | {
            "CI": "1", "npm_config_yes": "true", "HOST": "127.0.0.1", "NODE_ENV": "production",
            "BASEVEO_URL": url, "BASEVEO_ANON_KEY": anon, "BASEVEO_APPLICATION_KEY": key, "APP_ORIGIN": self.origin, "ORIGIN": self.origin,
            "NUXT_BASEVEO_URL": url, "NUXT_BASEVEO_ANON_KEY": anon, "NUXT_BASEVEO_APPLICATION_KEY": key, "NUXT_BASEVEO_ORIGIN": self.origin,
            "NEXT_SERVER_ACTIONS_ENCRYPTION_KEY": base64.b64encode(secrets.token_bytes(32)).decode(), "NEXT_TELEMETRY_DISABLED": "1",
        }

    def shell(self, *arguments, cwd=None, development=False):
        environment = {name: value for name, value in self.environment.items() if not development or name != "NODE_ENV"}
        result = subprocess.run(arguments, cwd=cwd or self.folder, env=environment, text=True, capture_output=True, timeout=600)
        expect(result.returncode == 0, f"{self.name}: {arguments}\n{result.stdout[-3000:]}{result.stderr[-3000:]}")
        return result.stdout

    def build(self):
        self.shell("npx", *self.create[self.name].format(self.name).split(), cwd=folder.name, development=True)
        packages = os.environ.get("PACKAGES", "@baseveo/baseveo-js @baseveo/ssr").split()
        self.shell("npm", "install", "--no-audit", "--no-fund", *packages, "zod", *self.more.get(self.name, []), development=True)
        self.shell("node", str(site / "scripts/guide-app.mjs"), self.name, ".")
        types = self.folder / self.types[self.name]
        types.mkdir(parents=True, exist_ok=True)
        # What `baseveo gen types` writes for the table.
        (types / "database.ts").write_text("import { z } from 'zod';\nexport const todosRow = "
                                           "z.object({ id: z.string(), owner: z.string(), title: z.string() });\n")
        if self.name == "sveltekit":
            configuration = self.folder / "vite.config.ts"
            configuration.write_text(configuration.read_text().replace("adapter-auto", "adapter-node"))
        self.shell("npm", "run", "build")
        lock = json.loads((self.folder / "package-lock.json").read_text())["packages"]
        return {name: lock[f"node_modules/{name}"] for name in ("@baseveo/baseveo-js", "@baseveo/ssr")}

    def run(self, index):
        instance = self.ports[index]
        log = open(self.folder / f"instance-{index}.log", "a")
        self.instances[index] = subprocess.Popen(["node", *self.start[self.name].split()], cwd=self.folder, stdout=log, stderr=log,
                                                 env=self.environment | {"PORT": str(instance)}, start_new_session=True)
        wait_for(lambda: send(instance, "GET", "/")[0] == 200, f"{self.name} starts", 30)

    def kill(self, index, politely=False):
        """Stops an instance at once, or as Docker and systemd do: a signal, then a time to finish."""
        instance = self.instances.pop(index)
        if politely:
            os.killpg(instance.pid, signal.SIGTERM)
            try:
                instance.wait(timeout=3)
                return
            except subprocess.TimeoutExpired:
                # Next.js waits for the idle connections of the load balancer.
                pass
        os.killpg(instance.pid, signal.SIGKILL)
        instance.wait()

    def logs(self):
        return "".join(path.read_text() for path in self.folder.glob("instance-*.log"))

    def balancer(self):
        """The part of the Caddyfile for this application. An instance that is gone is left out for a second."""
        upstreams = " ".join(f"127.0.0.1:{one}" for one in self.ports)
        return (f"http://localhost:{self.port}, http://127.0.0.1:{self.port} {{\n  reverse_proxy {upstreams} {{\n    lb_policy round_robin\n"
                "    lb_try_duration 2s\n    fail_duration 1s\n    header_down X-Instance {upstream_hostport}\n  }\n}\n")

    def page(self, person=None, credential=None):
        credential = credential or (person.credential if person else None)
        headers = {"Host": f"localhost:{self.port}"} | ({"Cookie": f"baseveo-session={credential}"} if credential else {})
        return send(self.port, "GET", "/", headers=headers)

    def pages(self, people):
        """One page for each of them, all at once."""
        with ThreadPoolExecutor(len(people)) as pool:
            return list(pool.map(self.page, people))

    def judge(self, person, answer, others=()):
        """The page is the person's own, no cache keeps it, and it holds no secret."""
        status, headers, body, _ = answer
        expect(status == 200, f"{self.name}: {status} {body[-300:]}")
        expect("no-store" in headers.get("Cache-Control", ""), f"{self.name}: a cache may keep the page: {headers.get('Cache-Control')}")
        expect("Set-Cookie" not in headers, f"{self.name}: a page wrote a cookie")
        expect(not any(value in body for value in ("bvs_", applications["web"], settings["ANON_KEY"])), f"{self.name}: a page holds a secret")
        expect(person is None or person.title in body, f"{self.name}: a page lacks the rows of its user: {body[-600:]}")
        expect(person is not None or 'type="password"' in body, f"{self.name}: no sign-in form: {body[-600:]}")
        expect(not any(other.title in body or other.email in body for other in others), f"{self.name}: a page shows someone else")

    def check(self):
        for check in (self.check_people, self.check_instances, self.check_sign_out, self.check_clock, self.check_browser):
            step(f"{self.name}: {check()}")

    def check_people(self):
        alice, bob = Person("alice"), Person("bob")
        # Due for a new last use, which 100 requests then write once.
        alice.session("last_used_at = now() - interval '6 minutes'")
        before = alice.writes()
        answers = self.pages([alice] * 100)
        for answer in answers:
            self.judge(alice, answer, [bob])
        expect(len({headers["X-Instance"] for _, headers, _, _ in answers}) == 2, f"{self.name}: one instance served every page")
        written = alice.writes() - before
        expect(written == 1, f"{self.name}: 100 requests wrote the last use {written} times")

        # A visitor after a user, on the same instance, finds what a cache would have kept.
        people = [alice, bob, None] * 60
        for person, answer in zip(people, self.pages(people)):
            self.judge(person, answer, [one for one in (alice, bob) if one is not person])
        forged = Person("forged")
        forged.credential = "bvs_" + "A" * 43
        self.judge(None, self.page(forged), [alice, bob, forged])
        return "100 pages of one session at once, one write; 180 pages of two users and a visitor, each their own"

    def check_instances(self):
        """An instance dies, another goes on; a new one, which never saw the session, serves it at once."""
        carol = Person("carol")
        answers, going = [], True

        def reload():
            while going:
                answers.append((time.monotonic(), self.page(carol)))

        with ThreadPoolExecutor(8) as pool:
            readers = [pool.submit(reload) for _ in range(8)]
            try:
                time.sleep(0.5)
                killed = time.monotonic()
                self.kill(0)
                time.sleep(2)
                self.run(0)
                # The new instance alone, then both.
                self.judge(carol, send(self.ports[0], "GET", "/", headers={"Cookie": f"baseveo-session={carol.credential}"}))
                self.kill(1, politely=True)
                time.sleep(1)
                self.run(1)
                time.sleep(1)
            finally:
                going = False
            for reader in readers:
                reader.result()
        lost = [answer for _, answer in answers if answer[0] != 200]
        # Only what an instance was answering when it stopped: 8 pages at most, twice.
        expect(len(lost) <= 16 and all(status in (0, 502, 503) for status, *_ in lost), f"{self.name}: {len(lost)} pages lost: {lost[:3]}")
        for _, answer in answers:
            if answer[0] == 200:
                self.judge(carol, answer)
        expect(answers[-1][0] > killed + 4 and len({answer[1]["X-Instance"] for _, answer in answers[-40:]}) == 2, f"{self.name}: the instances are not both back")
        return f"{len(answers)} pages while both instances were replaced, {len(lost)} lost with them, nobody signed out"

    def check_sign_out(self):
        """No page asked for after the answer to the sign-out is the user's."""
        dave = Person("dave")
        with ThreadPoolExecutor(101) as pool:
            def ask(delay):
                time.sleep(delay)
                return time.monotonic(), self.page(dave)

            asked = [pool.submit(ask, index * 0.01) for index in range(100)]
            time.sleep(0.4)
            api("POST", "/auth/v1/logout", credential=dave.credential, status=204)
            ended = time.monotonic()
            answers = [one.result() for one in asked]
        late = [answer for sent, answer in answers if sent > ended]
        expect(late and len(late) < 100, f"{self.name}: the sign-out was not during the requests")
        for answer in late:
            self.judge(None, answer, [dave])
        for sent, (status, _, body, _) in answers:
            expect(status == 200 or "Try again" in body or status in (401, 500, 503), f"{self.name}: a page got {status} during the sign-out")
        return f"signed out during 100 pages: none of the {len(late)} asked for afterwards is the user's"

    def check_clock(self):
        """Both limits, just before and just after."""
        erin = Person("erin")
        for change, ended in (
            ("last_used_at = now() - interval '7 days' + interval '20 seconds'", False),
            ("last_used_at = now() - interval '7 days' - interval '1 second'", True),
            ("last_used_at = now(), expires_at = now() + interval '20 seconds'", False),
            ("last_used_at = now(), expires_at = now() - interval '1 second'", True),
        ):
            erin.session(change)
            self.judge(None if ended else erin, self.page(erin), [erin] if ended else [])
        return "both ends of a session: accepted just before, refused just after"

    def check_browser(self):
        """The site's own test, with every request of the browsers through the load balancer."""
        result = subprocess.run(["node", "scripts/check-guide-app.mjs", self.origin, self.origin, *filter(None, [os.environ.get("CHROMIUM")])],
                                cwd=site, env=self.environment, text=True, capture_output=True, timeout=180)
        expect(result.returncode == 0, f"{self.name}: {result.stdout}{result.stderr}")
        return "two people sign up, in and out in real browsers, whichever instance answers"

    def check_outage(self, person, limit):
        """An error, soon, which is neither the page of the user nor that of a visitor, and keeps the cookie."""
        status, headers, body, seconds = self.page(person)
        expect(status != 0 and 'type="password"' not in body, f"{self.name}: taken for a visitor: {status} {body[-400:]}")
        expect(person.title not in body, f"{self.name}: a page came from a cache")
        # Next.js chooses the status of its error page, as its guide says.
        expect(status == 503 or (self.name == "nextjs" and "rror" in body), f"{self.name}: {status} {body[-400:]}")
        expect("Set-Cookie" not in headers, f"{self.name}: an outage changed the cookie")
        expect(seconds < limit, f"{self.name}: the error took {seconds:.1f}s")
        return seconds


FOLLOW = """
const [url, token] = process.argv.slice(1)
const socket = new WebSocket(url)
socket.onopen = () => socket.send(JSON.stringify({ type: 'auth', access_token: token }))
socket.onmessage = ({ data }) => { if (JSON.parse(data).type === 'authenticated') console.log('ready') }
socket.onclose = ({ code }) => { console.log(code) }
"""


def follow(credential):
    """A page connected to realtime with the session: the process prints the code that closes it."""
    token = api("POST", "/auth/v1/realtime-token", credential=credential)["token"]
    page = subprocess.Popen(["node", "-e", FOLLOW, f"ws://127.0.0.1:{port}/realtime/v1/websocket?apikey={settings['ANON_KEY']}", token],
                            stdout=subprocess.PIPE, text=True)
    expect(page.stdout.readline() == "ready\n", "realtime did not take the token")
    return page


def check_outages(built):
    """What each failure of the contract's table gives, on every framework at once."""
    person = Person("frank")
    with ThreadPoolExecutor(len(built)) as pool:
        for message, stop, start, service in (
            ("auth stopped", "stop", "start", "auth"), ("auth cut off, without an answer", "pause", "unpause", "auth"),
            ("PostgreSQL stopped", "stop", "start", "postgres"), ("PostgreSQL cut off, without an answer", "pause", "unpause", "postgres"),
            ("gateway stopped", "stop", "start", "gateway"), ("rest stopped", "stop", "start", "rest"),
        ):
            for application in built:
                application.judge(person, application.page(person))
            socket_page = follow(person.credential) if service == "postgres" else None
            # Not with Compose, which would wait for the health of what the service depends on.
            container = compose("ps", "--quiet", service)
            subprocess.run(["docker", stop, container], check=True, capture_output=True)
            lost = time.monotonic()
            if socket_page:
                code = int(socket_page.stdout.readline())
                seconds = time.monotonic() - lost
                expect(seconds <= 5 and code in (1013, 4001), f"{message}: realtime closed the page after {seconds:.1f}s with {code}")
                step(f"{message}: realtime closed the page after {seconds:.1f}s")
            # 2 seconds for the check, and what a page adds.
            slowest = max(pool.map(lambda one: one.check_outage(person, 2.6), built))
            if service in ("auth", "postgres"):
                direct = send(port, "GET", "/rest/v1/todos", headers={
                    "apikey": settings["ANON_KEY"], "Baseveo-Application-Key": applications["web"], "Authorization": "Bearer " + person.credential})
                expect(direct[0] == 503 and "session_check_unavailable" in direct[2] and direct[3] < 2.3, f"{message}: the gateway answered {direct}")
            subprocess.run(["docker", start, container], check=True, capture_output=True)
            back = time.monotonic()
            wait_for(lambda: all(answer[0] == 200 and person.title in answer[2] for answer in pool.map(lambda one: one.page(person), built)),
                     f"the pages are back after: {message}", 30)
            step(f"{message}: an error within {slowest:.1f}s, the same cookie works {time.monotonic() - back:.1f}s after the return")


def check_applications():
    expect((site / "node_modules").is_dir(), f"run pnpm install in {site}")
    sql("""SET ROLE baseveo_api;
        CREATE TABLE public.todos (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, owner uuid NOT NULL DEFAULT baseveo.user_id(), title text NOT NULL);
        ALTER TABLE public.todos ENABLE ROW LEVEL SECURITY;
        GRANT SELECT, INSERT ON public.todos TO authenticated;
        CREATE POLICY own_todos ON public.todos USING (owner = baseveo.user_id()) WITH CHECK (owner = baseveo.user_id());
        RESET ROLE;
        -- Each write of a last use, whoever makes it.
        CREATE SCHEMA checks;
        CREATE TABLE checks.uses (user_id uuid);
        CREATE FUNCTION checks.record_use() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS
            $$ BEGIN INSERT INTO checks.uses VALUES (NEW.user_id); RETURN NULL; END $$;
        CREATE TRIGGER record_use AFTER UPDATE OF last_used_at ON auth.sessions FOR EACH ROW EXECUTE FUNCTION checks.record_use();
        GRANT USAGE ON SCHEMA checks TO baseveo_auth""")
    built = [Application(name) for name in Application.create]
    balancer = f"{project}-balancer"
    try:
        with ThreadPoolExecutor(len(built)) as pool:
            for application, packages in zip(built, pool.map(Application.build, built)):
                step(f"{application.name}: " + ", ".join(f"{name} {one['version']} {one.get('integrity', '')}" for name, one in packages.items()))
            list(pool.map(lambda one: (one.run(0), one.run(1)), built))
        caddyfile = Path(folder.name) / "Caddyfile"
        caddyfile.write_text("{\n  admin off\n  auto_https off\n}\n" + "".join(one.balancer() for one in built))
        image = re.search(r"image: (\S*baseveo-caddy\S*)", (here / "docker-compose.production.yml").read_text())[1]
        subprocess.run(["docker", "run", "--detach", "--name", balancer, "--network", "host", "--volume", f"{caddyfile}:/etc/caddy/Caddyfile:ro", image],
                       check=True, capture_output=True)
        wait_for(lambda: all(one.page()[0] == 200 for one in built), "the load balancer answers", 20)
        step("the four applications run")
        with ThreadPoolExecutor(len(built)) as pool:
            list(pool.map(Application.check, built))
        check_outages(built)
        logs = compose("logs") + "".join(one.logs() for one in built)
        expect("bvs_" not in logs and applications["web"] not in logs, "a log holds a session or the application key")
        print("Server-rendered sessions hold on the four frameworks as documented", flush=True)
    except BaseException:
        for application in built:
            if application.folder.exists():
                print(f"--- {application.name}\n{application.logs()[-1500:]}", flush=True)
        raise
    finally:
        subprocess.run(["docker", "rm", "--force", balancer], capture_output=True)
        for application in built:
            for index in list(application.instances):
                application.kill(index)


try:
    configure()
    compose("build")
    step("images ready")
    keys = compose("run", "--rm", "--no-deps", "auth", "generate-signing-key")
    settings.update(line.split("=", 1) for line in keys.splitlines() if line.startswith("JWT_"))
    configure()
    up()
    step("the stack is ready")
    versions = compose("images", "--format", "json")
    step("services: " + ", ".join(f"{one['Repository']}:{one['Tag']} {one['ID'][:19]}" for one in json.loads(versions)))
    if not command:
        check_applications()
    else:
        address = subprocess.run(["docker", "inspect", "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}",
                                  compose("ps", "--quiet", "gateway")], check=True, text=True, capture_output=True).stdout.strip()
        subprocess.run(command, check=True, env=clean | {"DIRECT_URL": f"http://{address}:8000",
            "URL": f"http://127.0.0.1:{port}", "ANON_KEY": settings["ANON_KEY"], "SERVICE_ROLE_KEY": settings["SERVICE_ROLE_KEY"],
            "APPLICATION_KEY": applications["web"], "POSTGRES_CONTAINER": compose("ps", "--quiet", "postgres")})
except BaseException:
    # The settings are disposable. The logs of the services never hold them.
    print(run("ps", "--all", check=False).stdout, flush=True)
    print(run("logs", "--tail", "15", "gateway", "auth", "rest", "postgres", check=False).stdout, flush=True)
    raise
finally:
    run("down", "--volumes", "--rmi", "local", "--remove-orphans", check=False)
    folder.cleanup()
