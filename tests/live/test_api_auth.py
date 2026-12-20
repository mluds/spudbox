import pytest
from probes import caddy, expect, features, request

routes = {
    "radarr": "/api/v3/system/status",
    "sonarr": "/api/v3/system/status",
    "bazarr": "/api/system/status",
    "jellyseerr": "/api/v1/settings/main",
    "audiobookshelf": "/api/libraries",
    "transmission": "/transmission/rpc",
}
authenticated = {**routes, "plex": "/identity", "sabnzbd": "/api", "tautulli": "/api/v2"}
anonymous = {
    **routes,
    "plex": "/library/sections",
    "sabnzbd": "/api?mode=queue&output=json",
    "tautulli": "/api/v2?cmd=arnold",
}
if "anibridge" in features:
    authenticated["anibridge"] = "/api/status"
    anonymous["anibridge"] = "/api/config"
if "homebridge" in features:
    anonymous["homebridge"] = "/api/config-editor"


@pytest.mark.parametrize("app", authenticated)
def test_credentials(app):
    forms = {"sabnzbd": {"mode": "version", "output": "json"}, "tautulli": {"cmd": "arnold"}}
    status = request(app, authenticated[app], auth=True, form=forms.get(app))[0]
    expect(status, (409,) if app == "transmission" else (200,))


@pytest.mark.parametrize("app", anonymous)
@pytest.mark.parametrize("route", ["direct", "caddy"])
def test_reject_anonymous(app, route):
    codes = {"sabnzbd": (403,), "tautulli": (400, 401), "jellyseerr": (401, 403)}
    path = anonymous[app]
    status = caddy(app, path) if route == "caddy" else request(app, path)[0]
    expect(status, codes.get(app, (401,)))
