"""Keep the files in an S3 bucket: install, back up and restore, with the real services.

    python3 compose/check-s3.py

Run only against a local Docker engine, with the baseveo-auth, baseveo-gateway and
baseveo-storage checkouts next to this one, and curl 7.75 or later. It uses the stack's own
files and scripts in a project with a random name, with a disposable S3 server, and removes
everything at the end.
"""
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import tempfile
import time

here = Path(__file__).resolve().parent
project = f"check-s3-{secrets.token_hex(6)}"
s3_image = "versity/versitygw:v1.12.0@sha256:6c597c8e9f7aa4ea25ebc1c414349949d1b385a08eac84705e1ec2a876bb8158"
bucket = "files"
started = time.monotonic()
contents = {}


def step(message):
    print(f"[{time.monotonic() - started:5.0f}s] {message}", flush=True)


def expect(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(*command, refused=None):
    """Runs a command in the fixture; with refused, expects it to fail with that text."""
    result = subprocess.run([str(part) for part in command], cwd=fixture, env=environment, text=True,
                            capture_output=True, timeout=900)
    output = result.stdout + result.stderr
    if refused is not None:
        expect(result.returncode and refused in output, f"expected a refusal with {refused!r}: {command}\n{output}")
    elif result.returncode:
        raise RuntimeError(f"failed: {command}\n{output}")
    return output if refused is not None else result.stdout


def compose(*arguments):
    return run("docker", "compose", *arguments).strip()


def container(name):
    return compose("ps", "--all", "--quiet", name)


def configure(**changes):
    settings.update(changes)
    (fixture / ".env").write_text("".join(f"{name}={value}\n" for name, value in settings.items()))


def s3(method, path):
    port = run("docker", "port", server, "7070").strip().split(":")[-1]
    return run("curl", "-sS", "--fail-with-body", "--retry", "20", "--retry-all-errors", "--retry-delay", "1", "-X", method,
               "--aws-sigv4", "aws:amz:us-east-1:s3", "--user", f"{settings['S3_ACCESS_KEY_ID']}:{settings['S3_SECRET_ACCESS_KEY']}",
               f"http://127.0.0.1:{port}/{bucket}{path}")


def keys():
    return set(re.findall(r"<Key>([^<]+)</Key>", s3("GET", "?list-type=2")))


def request(method, path, body=None):
    port = int(compose("port", "gateway", "8000").split(":")[-1])
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    kind = "application/json" if path == "/bucket" else "application/octet-stream"
    try:
        connection.request(method, "/storage/v1" + path, body, {"apikey": settings["SERVICE_ROLE_KEY"], "Content-Type": kind})
        answer = connection.getresponse()
        return answer.status, answer.read()
    finally:
        connection.close()


def upload(name, size):
    content = secrets.token_bytes(size)
    status, answer = request("POST", f"/object/private/{name}", content)
    expect(status == 201, f"{name}: {status} {answer}")
    return hashlib.sha256(content).hexdigest()


def check_contents():
    for name, expected in contents.items():
        status, content = request("GET", f"/object/private/{name}")
        expect(status == 200 and hashlib.sha256(content).hexdigest() == expected, f"{name} is lost: {status}")


def up():
    compose("up", "--detach", "--no-build", "--wait", "--wait-timeout", "120", "gateway", "storage")


def check():
    s3("PUT", "")
    up()
    status, answer = request("POST", "/bucket", json.dumps({"id": "private"}))
    expect(status == 201, f"no bucket: {status} {answer}")
    contents.update({"small.txt": upload("small.txt", 1000), "parts.bin": upload("parts.bin", 20 << 20)})
    check_contents()
    known = keys()
    expect(len(known) == 3 and all(key.startswith("baseveo/") for key in known), f"the bucket holds {known}")
    volume = run("docker", "run", "--rm", "--volumes-from", container("storage"), "--entrypoint", "find", database_image, "/data", "-type", "f")
    expect(not volume.strip(), f"files are left on the server: {volume}")
    step("the files are in the bucket, none on the server")

    before = run("docker", "inspect", "--format", "{{.Id}} {{.State.StartedAt}}", container("storage"))
    run("./backup.sh", "archive")
    expect(before == run("docker", "inspect", "--format", "{{.Id}} {{.State.StartedAt}}", container("storage")), "the backup stopped storage")
    names = {file.name for file in (fixture / "archive").iterdir()}
    expect(names == {"database.dump", "storage.s3", "SHA256SUMS"}, f"the backup holds {names}")
    location = (fixture / "archive" / "storage.s3").read_text()
    expect(location == f"s3://{bucket}/baseveo/ at http://{server}:7070\n", f"the backup names {location}")
    configure(STORAGE_BACKEND="")
    run("./backup.sh", "stale", refused="does not keep its files where the configuration says")
    configure(STORAGE_BACKEND="s3")
    step("backed up without stopping storage; a configuration that is not applied is refused")

    upload("since.txt", 1000)
    known = keys()
    compose("down", "--volumes")
    # Older than the hour that spares an upload in progress: the search may delete them.
    run("docker", "exec", server, "find", "/data", "-exec", "touch", "-d", f"@{int(time.time()) - 7200}", "{}", "+")

    run("./restore.sh", "archive", refused="set S3_MAX_ORPHANS=0")
    configure(STORAGE_BACKEND="", S3_MAX_ORPHANS="0")
    run("./restore.sh", "archive", refused="mismatched Storage mode")
    configure(STORAGE_BACKEND="s3")
    run("./restore.sh", "--check", "archive")
    run("./restore.sh", "archive")
    up()
    check_contents()
    deadline = time.monotonic() + 30
    while "orphan files kept" not in compose("logs", "storage"):
        expect(time.monotonic() < deadline, "storage does not log the file that the backup does not know")
        time.sleep(0.5)
    expect(keys() == known, "a file of the bucket was deleted")
    step("restored: every file downloads with its SHA-256, and one newer than the backup is still in the bucket")

    logs = compose("logs")
    expect(settings["S3_SECRET_ACCESS_KEY"] not in logs and settings["S3_ACCESS_KEY_ID"] not in logs, "a log holds the credentials")
    expect(all(settings["S3_SECRET_ACCESS_KEY"].encode() not in file.read_bytes() for file in (fixture / "archive").iterdir()), "the backup holds the credentials")


with tempfile.TemporaryDirectory(prefix="check-s3-") as folder:
    # The scripts read .env next to them: they run in a copy, never on the .env of this checkout.
    fixture, server = Path(folder), f"{project}-server"
    for name in ("docker-compose.yml", "backup.sh", "restore.sh", "volumes.sh"):
        shutil.copy(here / name, fixture)
    shutil.copytree(here / "postgres", fixture / "postgres")
    (fixture / "local.yml").write_text(json.dumps({"services": {
        "gateway": {"build": {"context": str(here.parent.parent / "baseveo-gateway")}},
        "auth": {"build": {"context": str(here.parent.parent / "baseveo-auth")}},
        "storage": {"build": {"context": str(here.parent.parent / "baseveo-storage")}},
    }}))
    (fixture / "ports.yml").write_text('services:\n  gateway:\n    ports: !override ["127.0.0.1::8000"]\n    depends_on: !override [storage]\n')
    environment = {name: value for name, value in os.environ.items() if not name.startswith(("COMPOSE_", "S3_", "STORAGE_"))}
    environment |= {"COMPOSE_FILE": "docker-compose.yml:local.yml:ports.yml"}
    settings = {name: secrets.token_hex(32) for name in (
        "POSTGRES_PASSWORD", "AUTH_DB_PASSWORD", "API_DB_PASSWORD", "AUTHENTICATOR_DB_PASSWORD", "PLATFORM_DB_PASSWORD",
        "REALTIME_DB_PASSWORD", "ANON_KEY", "SERVICE_ROLE_KEY", "AUTH_SERVICE_SECRET", "REST_SERVICE_SECRET",
        "REALTIME_SERVICE_SECRET", "STORAGE_SERVICE_SECRET")}
    settings |= {"JWT_SIGNING_KEY": "later", "JWT_PUBLIC_KEYS": "later"}
    configure(COMPOSE_PROJECT_NAME=project, COMPOSE_PROFILES="backend", STORAGE_BACKEND="s3", S3_ENDPOINT=f"http://{server}:7070",
              S3_REGION="us-east-1", S3_BUCKET=bucket, S3_PREFIX="baseveo/", S3_ACCESS_KEY_ID=secrets.token_hex(10),
              S3_SECRET_ACCESS_KEY=secrets.token_hex(20))
    try:
        compose("build", "postgres", "auth", "gateway", "storage")
        images = {name: compose("config", "--images", name).splitlines() for name in ("auth", "postgres")}
        auth_image = next(image for image in images["auth"] if image.endswith("-auth"))
        database_image = next(image for image in images["postgres"] if "postgres" in image)
        configure(**dict(line.split("=", 1) for line in run("docker", "run", "--rm", auth_image, "generate-signing-key").splitlines() if line.startswith("JWT_")))
        step("built")
        # Outside the project, so that the bucket outlives its volumes.
        run("docker", "network", "create", f"{project}-s3")
        run("docker", "run", "--detach", "--rm", "--name", server, "--network", f"{project}-s3", "--publish", "127.0.0.1::7070",
            "--tmpfs", "/data", "--env", f"ROOT_ACCESS_KEY={settings['S3_ACCESS_KEY_ID']}",
            "--env", f"ROOT_SECRET_KEY={settings['S3_SECRET_ACCESS_KEY']}", s3_image, "posix", "/data")
        (fixture / "ports.yml").write_text(f"""services:
  gateway:
    ports: !override ["127.0.0.1::8000"]
    depends_on: !override [storage]
  storage:
    networks: [default, s3]
networks:
  s3: {{name: {project}-s3, external: true}}
""")
        check()
        step("done")
    except BaseException:
        print(subprocess.run(["docker", "compose", "logs", "--tail", "20"], cwd=fixture, env=environment, text=True, capture_output=True).stdout)
        raise
    finally:
        subprocess.run(["docker", "compose", "--profile", "*", "down", "--volumes", "--rmi", "local"], cwd=fixture, env=environment, capture_output=True)
        subprocess.run(["docker", "rm", "--force", server], capture_output=True)
        subprocess.run(["docker", "network", "rm", f"{project}-s3"], capture_output=True)
