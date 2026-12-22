import pytest
from probes import api, env, expect, features, request

routes = [
    ("plex", "/identity", (200,)),
    ("tautulli", "", (200, 302, 303)),
    *((app, "", (200, 302)) for app in ("sonarr", "radarr", "bazarr")),
    ("sabnzbd", "", (200, 302, 303)),
    ("jellyseerr", "/api/v1/settings/public", (200,)),
    ("audiobookshelf", "/healthcheck", (200,)),
    ("homepage", "", (200,)),
    ("caddy-admin", "/config/", (200,)),
]
if "transmission" in features:
    routes.append(("transmission", "", (401,)))
if "homebridge" in features:
    routes.append(("homebridge", "/api/auth/settings", (200,)))


@pytest.mark.parametrize(("app", "path", "codes"), routes, ids=[r[0] for r in routes])
def test_endpoint(app, path, codes):
    expect(request(app, path)[0], codes)


def test_homepage_cards():
    cards = [s["name"] for group in api("homepage", "/api/services") for s in group["services"]]
    assert cards == env["HOMEPAGE_SERVICES"]


if "anibridge" in features:

    def test_scheduler():
        assert api("anibridge", "/readyz")["scheduler_running"] is True
