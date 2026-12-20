import re
from pathlib import Path

import pytest
from probes import api, env, features, listening, port, properties, request, run, secret, secrets


def stat(path):
    return run("sudo", "stat", "-c", "%a %U:%G", path)


def test_secrets_private():
    assert not run(
        "sudo",
        "find",
        secrets,
        "(",
        "!",
        "-user",
        "root",
        "-o",
        "!",
        "-group",
        "root",
        "-o",
        "-perm",
        "/077",
        ")",
        "-print",
        "-quit",
    )


def test_secret_directory():
    assert stat(secrets) == "700 root:root"


def test_no_plaintext_logins():
    assert not run(
        "sudo", "find", secrets, "-path", str(secrets / "users/*/plaintext"), "-print", "-quit"
    )


def test_backup_credentials():
    dirs = [secrets / "restic"]
    if "offsite-backup" in features:
        dirs.append(secrets / "r2")
    assert not run(
        "sudo",
        "find",
        *dirs,
        "-type",
        "f",
        "(",
        "!",
        "-user",
        "root",
        "-o",
        "-perm",
        "/077",
        ")",
        "-print",
        "-quit",
    )


def test_secret_setup():
    assert "MISSING" not in run(
        "sudo", "journalctl", "-b", "-u", "spudbox-secrets", "-o", "cat", "--no-pager"
    )


if "claude-desktop" in features:
    display = "DISPLAY=" + env["CLAUDE_DESKTOP_DISPLAY"]
    user = env["CLAUDE_DESKTOP_USER"]
    directory = env["CLAUDE_DESKTOP_RUN_DIR"]

    def test_display_denies_anonymous():
        run("env", display, "XAUTHORITY=/dev/null", env["XDPYINFO"], allowed=(1,))

    def test_display_cookie():
        run(
            "sudo",
            "-u",
            user,
            "env",
            display,
            "XAUTHORITY=" + directory + "/Xauthority",
            env["XDPYINFO"],
        )

    def test_display_directory():
        assert run("sudo", "stat", "-c", "%a %U", directory) == "700 " + user


@pytest.mark.parametrize("account", ["sabnzbd", "plex"])
def test_state_isolation(account):
    names = {
        "plex",
        "plexpy",
        "audiobookshelf",
        "jellyseerr",
        "transmission",
        "sabnzbd",
        "sonarr",
        "radarr",
        "bazarr",
    }
    names.update(features & {"homebridge", "anibridge"})
    paths = ["/var/lib/" + name for name in sorted(names - {account})]
    # Permission denied on a private directory is expected.
    run("sudo", "-u", account, "true")
    assert not run(
        "sudo",
        "-u",
        account,
        "find",
        *paths,
        "-type",
        "f",
        "-readable",
        "-print",
        "-quit",
        allowed=(0, 1),
    )


def test_unique_passwords():
    passwords = [secret(service + "/password") for service in env["PASSWORD_SERVICES"]]
    assert len(set(passwords)) == len(passwords)


def test_homepage_read_only():
    info = api("audiobookshelf", "me")
    assert (info["username"], info["type"]) == ("homepage", "user")


sandboxed = ["bazarr", "sabnzbd", "audiobookshelf", "tautulli", "plex", "seerr", "caddy"]
dynamic = ["sabnzbd-resume", "radarr-auto-import"]
capabilities = {"caddy": "cap_net_bind_service", "plex": "", "seerr": ""}
if "hdd-spindown" in features:
    sandboxed.append("drive-status-http")
    dynamic.append("drive-status-http")
if "media-fixup" in features:
    sandboxed.append("media-fixup")
    capabilities["media-fixup"] = "cap_chown"

    def test_media_fixup_account():
        assert properties("media-fixup", "User")["User"] == "media-fixup"


@pytest.mark.parametrize("unit", sandboxed)
def test_sandbox(unit):
    assert properties(unit, "NoNewPrivileges", "ProtectProc") == {
        "NoNewPrivileges": "yes",
        "ProtectProc": "invisible",
    }


@pytest.mark.parametrize("unit", dynamic)
def test_dynamic_user(unit):
    assert properties(unit, "DynamicUser")["DynamicUser"] == "yes"


@pytest.mark.parametrize("unit", capabilities)
def test_capabilities(unit):
    assert properties(unit, "CapabilityBoundingSet")["CapabilityBoundingSet"] == capabilities[unit]


config = Path("/etc/caddy/caddy_config")


def test_lan_only():
    assert config.read_text().count("not remote_ip private_ranges") == len(env["CADDY_HOSTS"])


def test_revision():
    assert env["REVISION"]


def test_homepage_groups():
    groups = properties("homepage-dashboard", "Group", "SupplementaryGroups")
    assert not {"media", "radarr"}.intersection(" ".join(groups.values()).split())


if "tls-cloudflare" in features:

    def test_caddy_config_no_token():
        assert secret("cloudflare/api-token") not in config.read_text()

    def test_caddy_api_no_token():
        status, data, _ = request("caddy-admin", "/config/")
        assert status == 200 and secret("cloudflare/api-token").encode() not in data

    def test_caddy_environment():
        assert stat("/run/caddy-config/caddy.env") == "600 root:root"


if env["USENET_SERVERS"]:

    def test_strict_tls():
        servers = api("sabnzbd", "get_config/servers")["config"]["servers"]
        assert servers and all(s["ssl_verify"] == 3 for s in servers)


def test_sabnzbd_https_disabled():
    assert not listening(8090)


def test_sabnzbd_config():
    assert stat("/var/lib/sabnzbd/sabnzbd.ini") == "600 sabnzbd:media"


images = {
    "homebridge": r"homebridge/homebridge:[0-9-]+",
    "anibridge": r"ghcr.io/anibridge/anibridge:v[0-9.]+",
}


@pytest.mark.parametrize("app", sorted(images.keys() & features))
def test_docker_pin(app):
    image = run("sudo", "docker", "inspect", app, "--format", "{{.Config.Image}}")
    assert re.fullmatch(images[app] + "@sha256:[a-f0-9]{64}", image)


if "anibridge" in features:

    def test_anibridge_config():
        assert stat("/var/lib/anibridge/config.yaml") == "600 anibridge:anibridge"


def test_homebridge_firewall():
    for tool in ["iptables", "ip6tables"]:
        rules = run("sudo", tool, "-S", "nixos-fw", allowed=(0, 1) if tool == "ip6tables" else (0,))
        assert f"--dport {port('homebridge')} " not in rules


def test_tuner_discovery():
    assert re.search(
        r"-s 192\.168\.0\.0/16 .*--sport 65001 -j nixos-fw-accept",
        run("sudo", "iptables", "-S", "nixos-fw"),
    )


@pytest.mark.parametrize(
    "app",
    [
        "homepage",
        "jellyseerr",
        "bazarr",
        "radarr",
        "sabnzbd",
        "tautulli",
        "homebridge",
        "anibridge",
        "sonarr",
        "caddy-admin",
    ],
)
def test_loopback(app):
    for line in listening(port(app)).splitlines():
        assert line.split()[3].startswith(("127.0.0.1:", "[::1]:"))


if "no-ipv6" in features:

    def test_disable_ipv6():
        assert run("sysctl", "-n", "net.ipv6.conf.all.disable_ipv6") == "1"

    def test_no_global_ipv6():
        assert not run("ip", "-6", "-o", "addr", "show", "scope", "global")

    def test_ethernet_ipv6():
        for line in run("nmcli", "-t", "-f", "UUID,TYPE", "con", "show", "--active").splitlines():
            uuid, kind = line.split(":", 1)
            if kind == "802-3-ethernet":
                assert run("nmcli", "-g", "ipv6.method", "con", "show", uuid) == "disabled"
