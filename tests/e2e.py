"""berth against real Docker, on throwaway containers only (all named berth-e2e-*).

Run: python3 -I tests/e2e.py zig-out/bin/berth
Needs the alpine and redis:8.10-alpine images (docker pull them first). Removes what it made.

berth never talks to Docker directly here: every run goes through a small filter on its own
socket, which shows only berth-e2e-* containers and refuses anything that touches another one.
So no bug in berth or in these tests can start, stop or change a container you care about.
"""
import http.client
import json
import os
import pty
import re
import secrets
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime

BERTH = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/berth")
# Unique per run, so two runs (or a leftover of an old one) never share a name.
PREFIX = f"berth-e2e-{secrets.token_hex(3)}-"
ALPINE = "alpine:latest"
REDIS = "redis:8.10-alpine"
passed = 0
failed = []
REAL_HOST = os.environ.get("DOCKER_HOST", "unix:///var/run/docker.sock")
if not REAL_HOST.startswith("unix://"):
    sys.exit("e2e: DOCKER_HOST must be a unix:// socket")
REAL_SOCKET = REAL_HOST[len("unix://"):]


def docker(*args, check=True):
    env = {**os.environ, "DOCKER_HOST": REAL_HOST}
    return subprocess.run(["docker", *args], capture_output=True, text=True, check=check, env=env).stdout.strip()


class _Upstream(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("docker", timeout=180)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(REAL_SOCKET)


def _ask_docker(method, path, body=None, headers=None):
    conn = _Upstream()
    try:
        conn.request(method, path, body=body, headers=headers or {})
        r = conn.getresponse()
        return r.status, r.reason, r.getheader("Content-Type", "application/json"), r.read()
    finally:
        conn.close()


# Full IDs of the containers this run created. Nothing else is ever listed, changed or removed.
CREATED = set()
ID = {}


def cid(name):
    """The full ID of a container this run created, checked with Docker before any use."""
    full = ID[name]
    assert is_ours(full), f"{name} is no longer the container this run created"
    return full


def _own_name(name):
    """A container's own name, like /berth-e2e-x. A legacy link alias (/berth-e2e-x/db) is
    another container's name for it, so it does not count."""
    return name.startswith("/" + PREFIX) and name.count("/") == 1


def is_ours(cid):
    """Docker looks up an exact name before an ID, so the ID is checked by asking Docker what
    it resolves to: the same full ID, with one of our own names, created by this run."""
    if not re.fullmatch(r"[0-9a-f]{64}", cid) or cid not in CREATED:
        return False
    status, _, _, body = _ask_docker("GET", f"/containers/{cid}/json")
    if status != 200:
        return False
    info = json.loads(body)
    return info.get("Id") == cid and _own_name(info.get("Name", ""))


def remove_ours(ids):
    for full in ids:
        if is_ours(full):
            docker("rm", "-f", full, check=False)


ALLOWED = re.compile(r"^(?:/v\d+\.\d+)?(/version|/_ping|/containers/json|/containers/([0-9a-f]{64})/(json|start|stop|unpause|update))(?:\?.*)?$")
refused = []


def _serve(conn):
    """One request, one reply, as berth sends them (Connection: close)."""
    with conn:
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(65536)
            if not chunk:
                return
            data += chunk
        head, _, body = data.partition(b"\r\n\r\n")
        lines = head.decode("latin-1").split("\r\n")
        method, target, _ = lines[0].split(" ", 2)
        headers = dict(line.split(": ", 1) for line in lines[1:] if ": " in line)
        length = int(headers.get("Content-Length", "0"))
        while len(body) < length:
            chunk = conn.recv(65536)
            if not chunk:
                return
            body += chunk
        if method == "GET" and re.match(r"^(?:/v\d+\.\d+)?/events\?", target):
            # The event stream would tell of every container; the test stream stays quiet
            # (open, no events) until berth hangs up.
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
            while conn.recv(4096):
                pass
            return
        m = ALLOWED.match(target)
        ok = bool(m) and (m.group(2) is None or is_ours(m.group(2)))
        if ok and m.group(2) is None and m.group(1) != "/containers/json":
            ok = method == "GET"
        if ok and m.group(1) == "/containers/json":
            ok = method == "GET"
        if not ok:
            refused.append(f"{method} {target}")
            reply = b'{"message":"refused by the e2e filter"}'
            conn.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s" % (len(reply), reply))
            return
        fwd = {k: v for k, v in headers.items() if k.lower() == "content-type"}
        status, reason, ctype, reply = _ask_docker(method, target, body or None, fwd)
        if m.group(1) == "/containers/json" and status == 200:
            reply = json.dumps([c for c in json.loads(reply) if c.get("Id") in CREATED]).encode()
        # Chunked, like Docker's own list replies, so berth's chunked reading is exercised too.
        out = b"HTTP/1.1 %d %s\r\nContent-Type: %s\r\nTransfer-Encoding: chunked\r\n\r\n" % (status, reason.encode(), ctype.encode())
        for i in range(0, len(reply), 4096):
            part = reply[i:i + 4096]
            out += b"%x\r\n%s\r\n" % (len(part), part)
        conn.sendall(out + b"0\r\n\r\n")


def start_filter():
    folder = tempfile.mkdtemp(prefix="berth-e2e-")
    path = os.path.join(folder, "docker.sock")
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    server.listen(64)

    def accept():
        while True:
            try:
                conn, _ = server.accept()
            except OSError:
                return
            threading.Thread(target=_serve, args=(conn,), daemon=True).start()
    threading.Thread(target=accept, daemon=True).start()
    os.environ["DOCKER_HOST"] = "unix://" + path
    return server, folder


def berth(*args, env=None):
    p = subprocess.run([BERTH, *args], capture_output=True, text=True, env={**os.environ, **(env or {})}, timeout=180)
    return p.returncode, p.stdout, p.stderr


def cleanup():
    """Removes what this run created, by full ID, each confirmed with Docker first. Nothing
    else: not even an old run's leftovers, which `docker ps -a --filter name=^berth-e2e-`
    shows, to be looked at and removed by hand."""
    remove_ours(list(CREATED))


def create(name, project, image, *cmd, health=None, retries=1, depends=None, service=None, restart="no", labels=()):
    args = ["create", "--name", PREFIX + name, "--init", "--restart", restart]
    for label in labels:
        args += ["--label", label]
    if project:
        args += ["--label", f"com.docker.compose.project={PREFIX}{project}"]
        args += ["--label", f"com.docker.compose.service={service or name}"]
    if depends is not None:
        args += ["--label", f"com.docker.compose.depends_on={depends}"]
    if health:
        args += ["--health-cmd", health, "--health-interval", "1s", "--health-retries", str(retries), "--health-start-period", "0s"]
    full = docker(*args, image, *cmd)
    assert re.fullmatch(r"[0-9a-f]{64}", full), full
    CREATED.add(full)
    ID[name] = full


def inspect(name):
    return json.loads(docker("inspect", "--type", "container", cid(name)))[0]


def started_at(name):
    text = inspect(name)["State"]["StartedAt"]
    return datetime.fromisoformat(text[:26].rstrip("Z") + "+00:00").timestamp()


def project(ref):
    """A project by its ref: PREFIX + ref, or /PREFIX + ref for a loose namesake."""
    want = ("/" + PREFIX + ref[1:]) if ref.startswith("/") else PREFIX + ref
    code, out, _ = berth("list", "--json")
    assert code == 0
    for p in json.loads(out)["projects"]:
        if p["ref"] == want:
            return p
    return None


def test(fn):
    global passed
    try:
        fn()
        passed += 1
        print("PASS ", fn.__name__)
    except Exception as e:  # noqa: BLE001
        failed.append(fn.__name__)
        print("FAIL ", fn.__name__, repr(e))


SLEEP = ["sh", "-c", "sleep 100000"]


def setup():
    cleanup()
    # a: no depends_on, so the data store goes first and must be healthy before the app starts.
    create("a-cache", "a", REDIS, health="redis-cli ping", service="cache")
    create("a-app", "a", ALPINE, *SLEEP, service="app")
    # b: compose depends_on, three waves: db (healthy), then api, then worker.
    create("b-db", "b", ALPINE, "sh", "-c", "sleep 2; touch /tmp/ready; sleep 100000",
           health="test -f /tmp/ready", retries=5, service="db", depends="")
    create("b-api", "b", ALPINE, *SLEEP, service="api", depends="db:service_healthy:false")
    create("b-worker", "b", ALPINE, *SLEEP, service="worker", depends="api:service_started:false")
    # c: the data store never gets healthy, so the app must not start.
    create("c-db", "c", REDIS, health="false", service="db")
    create("c-app", "c", ALPINE, *SLEEP, service="app")
    # A loose container, with no project.
    create("loose", None, ALPINE, *SLEEP)
    # A one-off from `docker compose run` in project a: never part of the project.
    create("a-run-1", "a", ALPINE, *SLEEP, service="app", labels=("com.docker.compose.oneoff=True",))
    # A loose container named like project d, and project d: a job that must finish first.
    create("d", None, ALPINE, *SLEEP)
    create("d-migrate", "d", ALPINE, "sh", "-c", "sleep 1; exit 0", service="migrate", depends="")
    create("d-api", "d", ALPINE, *SLEEP, service="api", depends="migrate:service_completed_successfully:false")
    # e: the job fails, so the api must not start.
    create("e-migrate", "e", ALPINE, "sh", "-c", "exit 3", service="migrate", depends="")
    create("e-api", "e", ALPINE, *SLEEP, service="api", depends="migrate:service_completed_successfully:false")
    # f: depends on a service with no container; g: waits for health on a service without a check.
    create("f-api", "f", ALPINE, *SLEEP, service="api", depends="db:service_started:false")
    create("g-db", "g", ALPINE, *SLEEP, service="db", depends="")
    create("g-api", "g", ALPINE, *SLEEP, service="api", depends="db:service_healthy:false")
    # h: one service waits for the task to be healthy, another for it to finish. Each must
    # start at its own moment, whichever is looked at first.
    create("h-task", "h", ALPINE, "sh", "-c", "touch /tmp/ok; sleep 4; exit 0",
           health="test -f /tmp/ok", retries=3, service="task", depends="")
    create("h-a-after", "h", ALPINE, *SLEEP, service="a-after", depends="task:service_completed_successfully:false")
    create("h-b-healthy", "h", ALPINE, *SLEEP, service="b-healthy", depends="task:service_healthy:false")
    # Never started: boot on must not claim it boots.
    create("never", None, ALPINE, *SLEEP)


def lists_projects_and_loose_containers():
    a = project("a")
    assert a and a["total"] == 2 and not a["loose"] and a["state"] == "stopped", a
    assert all("run-1" not in c["name"] for c in a["containers"]), "one-off container counted"
    assert {c["service"] for c in a["containers"]} == {"cache", "app"}
    loose = project("loose")
    assert loose and loose["loose"] and loose["total"] == 1, loose
    code, out, _ = berth("list")
    assert code == 0 and PREFIX + "a" in out and "PROJECT" in out


def start_waits_for_the_data_store():
    code, out, err = berth("start", PREFIX + "a")
    assert code == 0, (out, err)
    assert "Started" in out, out
    cache, app = inspect("a-cache"), inspect("a-app")
    assert cache["State"]["Health"]["Status"] == "healthy"
    assert app["State"]["Running"]
    assert started_at("a-app") - started_at("a-cache") >= 0.8, "app started before the cache was healthy"


def memory_is_reported_while_running():
    a = project("a")
    assert a["state"] == "running" and a["up"] == 2
    assert a["memory_bytes"] and a["memory_bytes"] > 0, a
    assert all(c["memory_bytes"] for c in a["containers"])


def starting_again_is_not_an_error():
    code, out, _ = berth("start", PREFIX + "a", "--json")
    assert code == 0
    r = json.loads(out)
    assert r["ok"] and r["results"][0]["changed"] == 0 and r["results"][0]["already"] == 2, r


def stop_is_quick_and_complete():
    began = time.monotonic()
    code, out, err = berth("stop", PREFIX + "a")
    took = time.monotonic() - began
    assert code == 0, (out, err)
    assert project("a")["state"] == "stopped"
    assert took < 8, f"stop took {took:.1f} s"


def compose_depends_on_sets_the_waves():
    code, out, err = berth("start", PREFIX + "b", "--json")
    assert code == 0, (out, err)
    db, api, worker = started_at("b-db"), started_at("b-api"), started_at("b-worker")
    assert api - db >= 1.5, f"api {api - db:.2f} s after db: did not wait for healthy"
    assert worker >= api, "worker started before api"
    code, _, _ = berth("stop", PREFIX + "b")
    assert code == 0 and project("b")["state"] == "stopped"


def an_unhealthy_data_store_stops_the_start():
    code, out, err = berth("start", PREFIX + "c", "--json")
    assert code == 1, (code, out, err)
    r = json.loads(out)
    assert not r["ok"] and r["results"][0]["failures"][0]["container"] == PREFIX + "c-db", r
    assert not inspect("c-app")["State"]["Running"], "app started although the db was unhealthy"
    berth("stop", PREFIX + "c")


def boot_on_and_off():
    code, _, _ = berth("boot", "on", PREFIX + "a", PREFIX + "loose")
    assert code == 0
    assert inspect("a-app")["HostConfig"]["RestartPolicy"]["Name"] == "always"
    assert project("a")["boot"] == "yes", "project a has run, so always means it boots"
    assert inspect("loose")["HostConfig"]["RestartPolicy"]["Name"] == "always"
    assert project("loose")["boot"] == "no", "never started, so Docker will not start it at boot"
    code, _, _ = berth("boot", "off", PREFIX + "a", PREFIX + "loose")
    assert code == 0
    assert inspect("a-cache")["HostConfig"]["RestartPolicy"]["Name"] == "no"
    assert project("a")["boot"] == "no"


def mistakes_exit_2_and_change_nothing():
    for args in (["start", PREFIX + "nope"], ["start"], ["boot", "maybe", PREFIX + "a"], ["frobnicate"],
                 ["list", "x"], ["--bogus"], ["start", "--all", PREFIX + "a"]):
        code, out, err = berth(*args)
        assert code == 2, (args, code, out, err)
        assert err.startswith("berth: "), (args, err)
    assert project("a")["state"] == "stopped"


def unreachable_docker_exits_3():
    code, _, err = berth("list", env={"DOCKER_HOST": "unix:///nonexistent/docker.sock"})
    assert code == 3 and "cannot reach Docker" in err, (code, err)
    code, _, _ = berth("list", env={"DOCKER_HOST": "tcp://127.0.0.1:2375"})
    assert code == 2


def docker_status_and_mistakes():
    # Read-only: the state of the real Docker service, through systemd.
    code, out, err = berth("docker", "--json", env={"DOCKER_HOST": ""})
    assert code == 0, (code, out, err)
    status = json.loads(out)
    assert set(status) == {"state", "boot", "memory_bytes"}, status
    assert status["state"] == "running", status
    assert status["boot"] in ("yes", "no", "on-demand", "unknown"), status
    # Through the test filter, DOCKER_HOST is not the system's Docker: berth docker refuses
    # before it even reads which docker command it is (an unknown one shows that). No real
    # start, stop or boot is ever run here: a broken guard must not be able to switch the
    # host's Docker off.
    for args in (["docker"], ["docker", "--json"], ["docker", "frobnicate"]):
        code, out, err = berth(*args)
        assert code == 2 and "DOCKER_HOST" in err and out == "", (args, code, out, err)
    for args in (["docker", "boot"], ["docker", "boot", "maybe"], ["docker", "frobnicate"], ["docker", "--all"], ["docker", "status", "x"]):
        code, out, err = berth(*args, env={"DOCKER_HOST": ""})
        assert code == 2 and err.startswith("berth: ") and out == "", (args, code, out, err)


def help_is_complete():
    for args in (["--help"], ["-h"], ["help"]):
        code, out, _ = berth(*args)
        assert code == 0 and "Exit status" in out and "--json" in out and "TUI keys" in out and "DOCKER:" in out
    code, out, _ = berth("--version")
    assert code == 0 and out.startswith("berth ")


def not_a_terminal_means_list():
    code, out, _ = berth()
    assert code == 0 and "PROJECT" in out


def tui_starts_stops_and_restores_the_terminal():
    pid, fd = pty.fork()
    if pid == 0:
        os.environ["NO_COLOR"] = "1"
        os.execv(BERTH, [BERTH])
    seen = b""

    def read_until(text, timeout=30):
        nonlocal seen
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                try:
                    seen += os.read(fd, 65536)
                except OSError:
                    break
            if text in seen:
                return
        raise AssertionError(f"never saw {text!r}")

    read_until(b"\x1b[?1049h")
    read_until((PREFIX + "loose").encode())
    # Walk down to the loose container (projects first, then loose ones, all sorted).
    names = [p["ref"] for p in json.loads(berth("list", "--json")[1])["projects"]]
    os.write(fd, b"j" * names.index(PREFIX + "loose"))
    # Enter only once the highlighted row is the throwaway container: never act on a guess.
    read_until(b"\x1b[7m > " + (PREFIX + "loose").encode())
    os.write(fd, b"\r")
    read_until(b"Started " + (PREFIX + "loose").encode())
    assert inspect("loose")["State"]["Running"]
    seen = b""
    read_until(b"\x1b[7m > " + (PREFIX + "loose").encode())
    os.write(fd, b"\r")
    read_until(b"Stopped " + (PREFIX + "loose").encode())
    # x stops too.
    seen = b""
    read_until(b"\x1b[7m > " + (PREFIX + "loose").encode())
    os.write(fd, b"\r")
    read_until(b"Started " + (PREFIX + "loose").encode())
    seen = b""
    read_until(b"\x1b[7m > " + (PREFIX + "loose").encode())
    os.write(fd, b"x")
    read_until(b"Stopped " + (PREFIX + "loose").encode())
    # A burst longer than one read, ending in a move and Enter: still one burst.
    seen = b""
    read_until(b"\x1b[7m > " + (PREFIX + "loose").encode())
    os.write(fd, b"\x00" * 63 + b"j\r")
    read_until(b"\x1b[7m > " + (PREFIX + "never").encode())
    time.sleep(1)
    assert not inspect("never")["State"]["Running"], "Enter after a split burst acted"
    os.write(fd, b"k")
    # A move and Enter in one burst: the new row was never shown, so Enter must do nothing.
    seen = b""
    read_until(b"\x1b[7m > " + (PREFIX + "loose").encode())
    os.write(fd, b"j\r")
    read_until(b"\x1b[7m > " + (PREFIX + "never").encode())
    time.sleep(2.5)
    assert not inspect("never")["State"]["Running"], "Enter acted on a row that was never shown"
    # b on a never-run container: sets always, then back to no (BOOT stays no throughout).
    os.write(fd, b"b")
    read_until(b"once it has run once")
    assert inspect("never")["HostConfig"]["RestartPolicy"]["Name"] == "always"
    seen = b""
    read_until(b"\x1b[7m > " + (PREFIX + "never").encode())
    os.write(fd, b"b")
    read_until(b"won't start at boot")
    assert inspect("never")["HostConfig"]["RestartPolicy"]["Name"] == "no"
    os.write(fd, b"q")
    read_until(b"\x1b[?1049l")
    _, status = os.waitpid(pid, 0)
    os.close(fd)
    assert os.waitstatus_to_exitcode(status) == 0
    assert not inspect("loose")["State"]["Running"]


def same_name_project_and_container():
    d, loose = project("d"), project("/d")
    assert d and not d["loose"] and loose and loose["loose"], (d, loose)
    code, out, _ = berth("list")
    assert "/" + PREFIX + "d " in out, out
    code, out, err = berth("start", "/" + PREFIX + "d")
    assert code == 0, (out, err)
    assert inspect("d")["State"]["Running"] and not inspect("d-api")["State"]["Running"]
    berth("stop", "/" + PREFIX + "d")


def a_job_must_finish_before_the_rest():
    code, out, err = berth("start", PREFIX + "d", "--json")
    assert code == 0, (out, err)
    m = inspect("d-migrate")["State"]
    assert m["Status"] == "exited" and m["ExitCode"] == 0
    assert started_at("d-api") - started_at("d-migrate") >= 0.8, "api started before the job finished"
    assert project("d")["state"] == "running", "a job that finished counts as done"
    berth("stop", PREFIX + "d")


def each_service_starts_when_its_own_wait_is_over():
    code, out, err = berth("start", PREFIX + "h", "--json")
    assert code == 0, (out, err)
    assert inspect("h-a-after")["State"]["Running"] and inspect("h-b-healthy")["State"]["Running"]
    t = inspect("h-task")["State"]
    assert t["Status"] == "exited" and t["ExitCode"] == 0
    # The health waiter started while the task ran; the other only once it had finished.
    assert started_at("h-a-after") - started_at("h-b-healthy") >= 1.5
    berth("stop", PREFIX + "h")


def a_failed_job_stops_the_start():
    code, out, _ = berth("start", PREFIX + "e", "--json")
    assert code == 1, out
    r = json.loads(out)["results"][0]
    assert r["failures"][0]["container"] == PREFIX + "e-migrate" and "error" in r["failures"][0]["message"], r
    assert not inspect("e-api")["State"]["Running"]


def broken_dependencies_change_nothing():
    for name, word in (("f", "no container"), ("g", "no health check")):
        code, out, _ = berth("start", PREFIX + name, "--json")
        assert code == 1, (name, out)
        r = json.loads(out)["results"][0]
        assert r["changed"] == 0 and word in r["failures"][0]["message"], (name, r)
        assert project(name)["state"] == "stopped"


def paused_containers_are_stopped_and_unpaused():
    berth("start", PREFIX + "loose")
    docker("pause", cid("loose"))
    code, out, _ = berth("start", PREFIX + "loose", "--json")
    assert code == 0 and json.loads(out)["results"][0]["changed"] == 1, out
    assert inspect("loose")["State"]["Status"] == "running"
    docker("pause", cid("loose"))
    assert project("loose")["up"] == 1
    code, _, _ = berth("stop", PREFIX + "loose")
    assert code == 0 and inspect("loose")["State"]["Status"] == "exited"


def never_started_does_not_claim_boot():
    code, _, _ = berth("boot", "on", PREFIX + "never")
    assert code == 0 and inspect("never")["HostConfig"]["RestartPolicy"]["Name"] == "always"
    assert project("never")["boot"] == "no"
    berth("boot", "off", PREFIX + "never")


def only_throwaway_containers_are_visible():
    code, out, _ = berth("list", "--json")
    assert code == 0
    for p in json.loads(out)["projects"]:
        assert p["ref"].lstrip("/").startswith(PREFIX), p["ref"]
    # The filter itself refuses another container's id outright.
    conn = _FilterConn()
    try:
        conn.request("POST", "/containers/" + "0" * 64 + "/start")
        assert conn.getresponse().status == 403
    finally:
        conn.close()


class _FilterConn(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("docker", timeout=10)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(os.environ["DOCKER_HOST"][len("unix://"):])


def output_that_cannot_be_written_is_an_error():
    r, w = os.pipe()
    os.close(r)
    p = subprocess.run([BERTH, "list"], stdout=w, stderr=subprocess.DEVNULL)
    os.close(w)
    assert p.returncode == 1, f"closed pipe gave {p.returncode}"
    with open("/dev/full", "w") as full:
        p = subprocess.run([BERTH, "list", "--json"], stdout=full, stderr=subprocess.DEVNULL)
    assert p.returncode == 1, f"full disk gave {p.returncode}"


def tui_session(cols, rows):
    """Starts the TUI on a pty of the given size; returns (pid, fd, read_until)."""
    import fcntl
    import struct
    import termios
    pid, fd = pty.fork()
    if pid == 0:
        os.environ["NO_COLOR"] = "1"
        os.execv(BERTH, [BERTH])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    seen = bytearray()

    def read_until(text, timeout=15):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                try:
                    seen.extend(os.read(fd, 65536))
                except OSError:
                    break
            if text in seen:
                return bytes(seen)
        raise AssertionError(f"never saw {text!r}")
    return pid, fd, read_until


def tui_small_window_says_so():
    pid, fd, read_until = tui_session(30, 6)
    read_until(b"make the window")
    os.write(fd, b"q")
    read_until(b"\x1b[?1049l")
    _, status = os.waitpid(pid, 0)
    os.close(fd)
    assert os.waitstatus_to_exitcode(status) == 0


def tui_survives_every_window_size():
    for cols in (20, 45, 46, 47, 50, 60, 80, 120):
        for rows in (3, 5, 6, 7, 8, 12, 30):
            pid, fd, read_until = tui_session(cols, rows)
            screen = read_until(b"\x1b[?1049h")
            time.sleep(0.25)
            os.write(fd, b"jjkq")
            try:
                screen = read_until(b"\x1b[?1049l", timeout=5)
            finally:
                _, status = os.waitpid(pid, 0)
                os.close(fd)
            assert b"panic" not in screen, (cols, rows, screen[-600:])
            assert os.waitstatus_to_exitcode(status) == 0, (cols, rows, os.waitstatus_to_exitcode(status))


def tui_does_not_act_after_a_resize():
    import fcntl
    import struct
    import termios
    pid, fd, read_until = tui_session(100, 30)
    read_until((PREFIX + "never").encode())
    names = [p["ref"] for p in json.loads(berth("list", "--json")[1])["projects"]]
    os.write(fd, b"j" * names.index(PREFIX + "never"))
    read_until(b"\x1b[7m > " + (PREFIX + "never").encode())
    time.sleep(0.5)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 6, 30, 0, 0))
    os.write(fd, b"\r")
    time.sleep(2)
    assert not inspect("never")["State"]["Running"], "Enter acted in a window that changed size"
    os.write(fd, b"q")
    read_until(b"\x1b[?1049l")
    _, status = os.waitpid(pid, 0)
    os.close(fd)
    assert os.waitstatus_to_exitcode(status) == 0


def tui_never_acts_on_a_guess():
    pid, fd, read_until = tui_session(100, 30)
    read_until((PREFIX + "never").encode())
    names = [p["ref"] for p in json.loads(berth("list", "--json")[1])["projects"]]
    os.write(fd, b"j" * names.index(PREFIX + "loose"))
    read_until(b"\x1b[7m > " + (PREFIX + "loose").encode())
    time.sleep(0.3)
    # Refresh and Enter at once: the new data was not shown yet, so Enter does nothing.
    os.write(fd, b"r\r")
    time.sleep(1.5)
    assert not inspect("loose")["State"]["Running"], "Enter acted on data not yet shown"
    # A Down arrow cut in two reads: a move, never the b (boot) key.
    policy = inspect("never")["HostConfig"]["RestartPolicy"]["Name"]
    os.write(fd, b"\x1b[")
    time.sleep(0.01)
    os.write(fd, b"B")
    read_until(b"\x1b[7m > " + (PREFIX + "never").encode())
    time.sleep(1)
    assert inspect("never")["HostConfig"]["RestartPolicy"]["Name"] == policy, "a split arrow changed boot"
    os.write(fd, b"q")
    read_until(b"\x1b[?1049l")
    _, status = os.waitpid(pid, 0)
    os.close(fd)
    assert os.waitstatus_to_exitcode(status) == 0


def tui_ctrl_c_cancels_a_start():
    berth("stop", PREFIX + "b")
    pid, fd, read_until = tui_session(100, 30)
    read_until((PREFIX + "b").encode())
    names = [p["ref"] for p in json.loads(berth("list", "--json")[1])["projects"]]
    os.write(fd, b"j" * names.index(PREFIX + "b"))
    read_until(b"\x1b[7m > " + (PREFIX + "b").encode())
    time.sleep(0.3)
    os.write(fd, b"\r")
    read_until(b"Starting " + (PREFIX + "b").encode())
    time.sleep(0.3)
    os.write(fd, b"\x03")
    screen = read_until(b"\x1b[?1049l", timeout=10)
    assert b"\x1b[?25h" in screen
    _, status = os.waitpid(pid, 0)
    os.close(fd)
    assert os.waitstatus_to_exitcode(status) == 0
    # The db takes 2 s to get healthy; Ctrl+C came first, so the rest never started.
    assert not inspect("b-worker")["State"]["Running"], "Ctrl+C did not cancel the start"
    berth("stop", PREFIX + "b")


def tui_sigterm_restores_the_terminal():
    pid, fd, read_until = tui_session(80, 24)
    read_until(b"PROJECT")
    os.kill(pid, 15)
    screen = read_until(b"\x1b[?1049l")
    assert b"\x1b[?7h" in screen and b"\x1b[?25h" in screen, "wrap or cursor not restored"
    _, status = os.waitpid(pid, 0)
    os.close(fd)
    assert os.waitstatus_to_exitcode(status) == 0


server, folder = start_filter()
try:
    setup()
    for t in (lists_projects_and_loose_containers, start_waits_for_the_data_store, memory_is_reported_while_running,
              starting_again_is_not_an_error, stop_is_quick_and_complete, compose_depends_on_sets_the_waves,
              an_unhealthy_data_store_stops_the_start, boot_on_and_off, mistakes_exit_2_and_change_nothing,
              unreachable_docker_exits_3, docker_status_and_mistakes, help_is_complete, not_a_terminal_means_list,
              same_name_project_and_container, a_job_must_finish_before_the_rest,
              each_service_starts_when_its_own_wait_is_over, a_failed_job_stops_the_start,
              broken_dependencies_change_nothing, paused_containers_are_stopped_and_unpaused,
              never_started_does_not_claim_boot, output_that_cannot_be_written_is_an_error,
              tui_starts_stops_and_restores_the_terminal, tui_small_window_says_so, tui_does_not_act_after_a_resize,
              tui_never_acts_on_a_guess, tui_ctrl_c_cancels_a_start,
              tui_sigterm_restores_the_terminal, tui_survives_every_window_size,
              only_throwaway_containers_are_visible):
        test(t)
finally:
    cleanup()
    server.close()
    shutil.rmtree(folder, ignore_errors=True)

unexpected = [r for r in refused if "0000000000000000" not in r]
if unexpected:
    failed.append("filter_refusals")
    print("FAIL  berth asked for something outside the throwaway containers:", unexpected)

print(f"{passed}/{passed + len(failed)} passed")
sys.exit(1 if failed else 0)
