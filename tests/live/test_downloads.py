import json

from probes import api, env, expect, features, request


def test_queue_accessible():
    assert api("sabnzbd", "queue")["queue"]["status"] is not None


if env["USENET_SERVERS"]:

    def test_usenet_server():
        assert any(
            s["enable"] == 1 for s in api("sabnzbd", "get_config/servers")["config"]["servers"]
        )


def test_categories():
    assert {"movies", "tv"} <= {
        c["name"] for c in api("sabnzbd", "get_config/categories")["config"]["categories"]
    }


if "transmission" in features:

    def test_transmission_directory():
        path = "/transmission/rpc"
        status, _, sid = request("transmission", path, auth=True)
        expect(status, (409,))
        assert sid
        status, data, _ = request("transmission", path, auth=True, session=sid)
        expect(status, (200,))
        assert (
            json.loads(data)["arguments"]["download-dir"]
            == env["STORAGE_DIR"] + "/data/media/videos"
        )
