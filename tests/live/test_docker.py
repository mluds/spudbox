from functools import cache

import pytest
from probes import features, listening, run

containers = sorted(features & {"homebridge", "anibridge"})
if containers:

    @cache
    def running():
        return run("sudo", "docker", "ps", "--format", "{{.Names}}").splitlines()

    def test_daemon():
        running()

    @pytest.mark.parametrize("name", containers)
    def test_running(name):
        assert name in running()


if "homebridge" in features:

    def test_homebridge_state():
        mount = run(
            "sudo",
            "docker",
            "inspect",
            "homebridge",
            "--format",
            '{{.HostConfig.NetworkMode}} {{range .Mounts}}{{if eq .Destination "/homebridge"}}{{.Source}}{{end}}{{end}}',
        )
        assert mount == "host /var/lib/homebridge/volumes"

    def test_hap():
        assert listening(51215)

    def test_avahi():
        run("systemctl", "is-active", "--quiet", "avahi-daemon")

    def test_mdns():
        assert listening(5353, "u")


if "anibridge" in features:

    def test_anibridge_uid():
        lines = run("sudo", "docker", "top", "anibridge", "-eo", "pid,uid,args").splitlines()
        assert {line.split()[1] for line in lines if "main.py" in line} == {
            run("id", "-u", "anibridge")
        }

    def test_log_driver():
        assert (
            run(
                "sudo",
                "docker",
                "inspect",
                "anibridge",
                "--format",
                "{{.HostConfig.LogConfig.Type}}",
            )
            == "none"
        )
