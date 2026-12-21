import json
from datetime import UTC, datetime, timedelta

import pytest
from probes import ProbeError, check_job, features, properties, run


def snapshots_for(repo):
    return json.loads(
        run("sudo", "restic-" + repo, "snapshots", "--latest", "1", "--json", timeout=120)
    )


@pytest.mark.parametrize("repo", ["local", "r2"] if "offsite-backup" in features else ["local"])
class TestBackup:
    @pytest.mark.slow
    @pytest.mark.probe(func=snapshots_for)
    def test_fresh_snapshot(self, repo, probe):
        snapshots = probe
        if not snapshots:
            raise ProbeError("no snapshots")
        age = datetime.now(UTC) - datetime.fromisoformat(snapshots[-1]["time"])
        if age >= timedelta(hours=48):
            raise ProbeError(f"latest backup is {age // timedelta(hours=1)}h old")

    def test_job(self, repo):
        check_job(f"restic-backups-{repo}.service")

    if "pushover" in features:

        def test_alert(self, repo):
            assert (
                "notify-failure@"
                in properties(f"restic-backups-{repo}.service", "OnFailure")["OnFailure"]
            )
