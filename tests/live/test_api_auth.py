import pytest
from probes import caddy, expect, features, request

routes = {
    "radarr": "/api/v3/system/status",
    "sonarr": "/api/v3/system/status",
    "bazarr": "/api/system/status",
    "jellyseerr": "/api/v1/settings/main",
    "audiobookshelf": "/api/libraries",
}
if "transmission" in features:
    routes["transmission"] = "/transmission/rpc"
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


def credential_status(app):
    forms = {"sabnzbd": {"mode": "version", "output": "json"}, "tautulli": {"cmd": "arnold"}}
    return request(app, authenticated[app], auth=True, form=forms.get(app))[0]


@pytest.mark.parametrize("app", authenticated)
@pytest.mark.probe(func=credential_status)
def test_credentials(app, probe):
    expect(probe, (409,) if app == "transmission" else (200,))


def anonymous_status(app, route):
    path = anonymous[app]
    return caddy(app, path) if route == "caddy" else request(app, path)[0]


@pytest.mark.parametrize("app", anonymous)
@pytest.mark.parametrize("route", ["direct", "caddy"])
@pytest.mark.probe(func=anonymous_status)
def test_reject_anonymous(app, route, probe):
    codes = {"sabnzbd": (403,), "tautulli": (400, 401), "jellyseerr": (401, 403)}
    expect(probe, codes.get(app, (401,)))
