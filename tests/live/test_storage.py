import pytest
from probes import api, env, features, run

storage = env["STORAGE_DIR"]
cache = env["CACHE_DIR"]


def test_mount():
    run("mountpoint", "-q", storage)


@pytest.mark.parametrize(
    "path",
    [
        *(storage + "/data/media/" + name for name in ("movies", "tv", "audiobooks", "videos")),
        cache + "/data",
        *(
            cache + "/data/" + app + "/" + kind
            for app in (["usenet", "torrents"] if "transmission" in features else ["usenet"])
            for kind in ("complete", "incomplete")
        ),
        env["BACKUP_DIR"],
    ],
)
def test_directory(path):
    run("test", "-d", path)


def test_owner():
    assert run("stat", "-c", "%U:%G", storage + "/data/media/movies") == "media:media"


def test_noatime():
    mounts = run("findmnt", "-rn", "-t", "xfs", "-o", "OPTIONS").splitlines()
    assert mounts and all("noatime" in opts.split(",") for opts in mounts)


if "hdd-spindown" in features:

    @pytest.mark.parametrize("device", env["STORAGE_DEVICES"])
    def test_drive_status(device):
        assert api("drive-status", f"/status_{device}.json")["device"]
