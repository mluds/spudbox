import re
from pathlib import Path

import pytest
from probes import api, check_job, env, features, properties, run

services = [
    "plex",
    "tautulli",
    "sonarr",
    "radarr",
    "bazarr",
    "sabnzbd",
    "transmission",
    "seerr",
    "audiobookshelf",
    "homepage-dashboard",
    "caddy",
    "smartd",
]
timers = ["sabnzbd-resume", "radarr-auto-import", "restic-backups-local"]
jobs = ["spudbox-secrets", *env["ALERT_UNITS"]]
for feature, service in [
    ("homebridge", "homebridge"),
    ("anibridge", "docker-anibridge"),
    ("claude-desktop", "claude-desktop"),
]:
    if feature in features:
        services.append(service)
if "hdd-spindown" in features:
    services.extend(["drive-status-http", "drive-wake-trace"])
    timers.append("check-drive-status")
if "media-fixup" in features:
    jobs.append("media-fixup")
    timers.append("media-fixup")

    def test_unreadable_path():
        run("systemctl", "is-active", "--quiet", "media-unreadable.path")


if "auto-update" in features:
    timers.append("spudbox-auto-update")
if "anibridge" in features:
    timers.append("anibridge-check")


@pytest.mark.parametrize(
    "unit", [*(s + ".service" for s in services), *(t + ".timer" for t in timers)]
)
def test_active(unit):
    run("systemctl", "is-active", "--quiet", unit)


@pytest.mark.parametrize("job", jobs)
def test_oneshot(job):
    check_job(job + ".service")


@pytest.mark.parametrize("unit", env["SETUP_UNITS"])
def test_setup_stays_active(unit):
    run("systemctl", "is-active", "--quiet", unit + ".service")


if "codex" in features:

    def test_codex_cli():
        run("codex", "remote-control", "start", "--help")

    @pytest.mark.parametrize(
        "path",
        [
            "default.target.wants/codex-remote-control.service",
            "timers.target.wants/codex-remote-check.timer",
        ],
    )
    def test_codex_boot(path):
        assert (Path("/etc/systemd/user") / path).is_file()


if "claude-desktop" in features:

    def test_vnc_socket():
        run("sudo", "test", "-S", env["CLAUDE_DESKTOP_RUN_DIR"] + "/vnc.sock")

    def test_chrome_extension():
        run(
            "sudo",
            "test",
            "-s",
            env["CLAUDE_DESKTOP_HOME"]
            + "/.config/google-chrome/NativeMessagingHosts/com.anthropic.claude_browser_extension.json",
        )


if "pushover" in features:

    def test_smartd_alerts():
        command = properties("smartd.service", "ExecStart")["ExecStart"]
        config = re.search(r"--configfile=([^ ;]+)", command)
        assert config and "smartd-alert" in Path(config[1]).read_text()


def test_media_queues():
    run("sudo", "spudbox-media", "queue")


def test_media_dry_run():
    movie = next((m["tmdbId"] for m in api("radarr", "movie") if m["hasFile"]), None)
    if not movie:
        pytest.skip("no downloaded movies")
    result = run("spudbox-media", "rescan", "movie", str(movie), extra={"DRY_RUN": "1"}, merge=True)
    assert any(
        line.startswith("DRY RUN: GET plex /library/sections/") for line in result.splitlines()
    )


if "claude-code" in features:

    def test_request_media_skill():
        assert (Path(env["CLAUDE_SKILLS_DIR"]) / "request-media/SKILL.md").is_file()


if "auto-reboot" in features:

    def test_reboot_on_panic():
        assert "panic=10" in Path("/run/current-system/kernel-params").read_text().split()

    def test_watchdog():
        assert re.search("^RuntimeWatchdogSec=", Path("/etc/systemd/system.conf").read_text(), re.M)
