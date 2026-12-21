"""Shared read-only probes. Credentials stay in memory, never on argv."""

import base64
import json
import os
import shlex
import subprocess
from functools import cache
from http.client import HTTPConnection
from pathlib import Path
from urllib.parse import urlencode


class ProbeError(Exception):
    pass


def load_env(path):
    # common/env.nix uses lib.toShellVar for scalars and indexed arrays.
    result = {}
    for line in Path(path).read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        key, value = line.removeprefix("declare -a ").split("=", 1)
        if line.startswith("declare -a "):
            if not (value.startswith("(") and value.endswith(")")):
                raise ValueError(key)
            result[key] = shlex.split(value[1:-1])
        else:
            result[key] = "".join(shlex.split(value))
    return result


# pytest changes PYTEST_CURRENT_TEST between phases. Pass an explicit environment
# to every subprocess so a concurrent exec never reads a changing environ.
child_env = os.environ.copy()
env = load_env(os.environ.get("SPUDBOX_ENV", "/etc/spudbox/env"))
features = set(env["FEATURES"])
secrets = Path(env["SECRETS_DIR"])
domain = env["DOMAIN"]


def run(*args, allowed=(0,), extra=None, merge=False, timeout=30):
    result = subprocess.run(  # noqa: S603 - fixed commands with separate arguments, no shell
        args,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT if merge else subprocess.DEVNULL,
        env=child_env | (extra or {}),
        timeout=timeout,
        check=False,
    )
    if result.returncode not in allowed:
        raise ProbeError(f"{args[0]} exited {result.returncode}")
    return result.stdout.decode(errors="replace").strip()


@cache
def secret(name):
    value = run("sudo", "cat", secrets / name)
    if not value:
        raise ProbeError("empty credential")
    return value


def port(app):
    return env[app.upper().replace("-", "_") + "_PORT"]


def request(app, path="", *, auth=False, form=None, session=None):
    headers = {}
    body = None
    if auth:
        if app in ("transmission", "anibridge"):
            login = secret("admin/username") + ":" + secret(app + "/password")
            headers["Authorization"] = "Basic " + base64.b64encode(login.encode()).decode()
        elif app == "plex":
            headers["X-Plex-Token"] = secret("plex/token")
        elif app == "audiobookshelf":
            headers["Authorization"] = "Bearer " + secret("audiobookshelf/apikey")
        elif app in ("sabnzbd", "tautulli"):
            body = urlencode({"apikey": secret(app + "/api-key"), **form})
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            headers["X-Api-Key"] = secret(app + "/api-key")
    if session:
        headers["X-Transmission-Session-Id"] = session
        body = json.dumps({"method": "session-get", "arguments": {"fields": ["download-dir"]}})
        headers["Content-Type"] = "application/json"
    conn = HTTPConnection("localhost", int(port(app)), timeout=5)
    try:
        conn.request("POST" if body else "GET", path or "/", body, headers)
        response = conn.getresponse()
        return response.status, response.read(), response.getheader("X-Transmission-Session-Id")
    finally:
        conn.close()


def expect(status, codes):
    if status not in codes:
        raise ProbeError(f"HTTP {status}, expected {codes}")


@cache
def api(app, path):
    prefix = {
        "sonarr": "/api/v3/",
        "radarr": "/api/v3/",
        "bazarr": "/api/",
        "jellyseerr": "/api/v1/",
        "audiobookshelf": "/api/",
    }
    form = None
    if app == "sabnzbd":
        mode, _, section = path.partition("/")
        form = {"mode": mode, "output": "json"}
        if section:
            form["section"] = section
        path = "/api"
    elif app == "tautulli":
        form = {"cmd": path}
        path = "/api/v2"
    elif app in prefix:
        path = prefix[app] + path
    status, data, _ = request(
        app, path, auth=bool(form or app in prefix or app == "plex"), form=form
    )
    expect(status, (200,))
    if app == "plex":
        return data.decode()
    return json.loads(data)


def caddy(app, path="/"):
    host = f"{app}.{domain}"
    tls = []
    if "tls-cloudflare" not in features:
        # Pass the private installation's CA through stdin, never a public temp file.
        tls = ["--cacert", "/dev/stdin"]
    ca = (
        run("sudo", "cat", "/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt")
        if tls
        else None
    )
    result = subprocess.run(  # noqa: S603 - fixed commands with separate arguments, no shell
        [
            "curl",
            "-q",
            "-s",
            "--noproxy",
            "*",
            "--max-time",
            "5",
            "-o",
            "/dev/null",
            "-w",
            "%{http_code}",
            "--resolve",
            f"{host}:443:127.0.0.1",
            *tls,
            f"https://{host}{path}",
        ],
        input=ca,
        env=child_env,
        text=True,
        capture_output=True,
        timeout=10,
        check=True,
    )
    return int(result.stdout)


def properties(unit, *names):
    lines = run("systemctl", "show", unit, "--property=" + ",".join(names))
    return dict(line.split("=", 1) for line in lines.splitlines())


@cache
def sockets(proto):
    by_port = {}
    for line in run("ss", f"-{proto}lnH").splitlines():
        number = line.split()[3].rsplit(":", 1)[1]
        by_port.setdefault(number, []).append(line)
    return by_port


def listening(number, proto="t"):
    return "\n".join(sockets(proto).get(str(number), []))


def states(units):
    output = run("systemctl", "show", "--property=Id,LoadState,ActiveState", "--", *units)
    result = {}
    for block in output.split("\n\n"):
        state = dict(line.split("=", 1) for line in block.splitlines())
        result[state["Id"]] = state
    return result


def check_job(unit, state=None):
    # Successful timer jobs can be inactive. is-failed alone also returns
    # nonzero for an unknown unit, so require systemd to have loaded it.
    if state is None:
        state = properties(unit, "LoadState", "ActiveState")
    if state["LoadState"] != "loaded" or state["ActiveState"] == "failed":
        raise ProbeError(f"{unit} {state['LoadState']} / {state['ActiveState']}")
