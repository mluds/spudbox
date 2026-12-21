import re
from urllib.parse import urlparse

import pytest
from probes import api, domain, env, features, run, secrets

if "auto-update" in features:

    def check_deploy_key():
        ssh = f"ssh -i {secrets}/auto-update/deploy-key -o IdentitiesOnly=yes -o BatchMode=yes"
        return run(
            "sudo",
            "env",
            "GIT_SSH_COMMAND=" + ssh,
            "git",
            "ls-remote",
            "--exit-code",
            env["AUTO_UPDATE_REPOSITORY"],
            "refs/heads/" + env["AUTO_UPDATE_BRANCH"],
        )

    @pytest.mark.slow
    @pytest.mark.probe(func=check_deploy_key)
    def test_update_deploy_key(probe):
        # git ls-remote --exit-code must find the configured branch.
        assert probe


@pytest.mark.parametrize("app", ["radarr", "sonarr"])
class TestArr:
    def test_download_client(self, app):
        assert any("SABnzbd" in c["name"] for c in api(app, "downloadclient"))

    @pytest.mark.parametrize("indexer", env["INDEXERS"])
    def test_indexer(self, app, indexer):
        assert any(c["name"] == indexer for c in api(app, "indexer"))

    def test_profiles(self, app):
        assert api(app, "qualityprofile")

    def test_cleanup(self, app):
        client = api(app, "downloadclient")[0]
        assert client["removeCompletedDownloads"] and client["removeFailedDownloads"]

    def test_minimum_sizes(self, app):
        if app == "radarr":
            levels = api(app, "qualitydefinition")
        else:
            levels = [
                level
                for group in api(app, "qualityprofile/1")["items"]
                for level in (group["items"] or [group])
            ]
        assert levels and all(level["minSize"] >= 1 for level in levels)

    def test_manual_rescan(self, app):
        assert api(app, "config/mediamanagement")["rescanAfterRefresh"] == "afterManual"

    def test_root(self, app):
        assert ("movies" if app == "radarr" else "tv") in api(app, "rootfolder")[0]["path"]

    def test_category(self, app):
        fields = {f["name"]: f.get("value") for f in api(app, "downloadclient")[0]["fields"]}
        key, value = ("movieCategory", "movies") if app == "radarr" else ("tvCategory", "tv")
        assert fields[key] == value

    def test_jellyseerr_link(self, app):
        assert api("jellyseerr", "settings/" + app)[0]["hostname"] == "localhost"

    def test_external_url(self, app):
        assert (
            urlparse(api("jellyseerr", "settings/" + app)[0]["externalUrl"]).hostname
            == f"{app}.{domain}"
        )


def test_sonarr_tvdb():
    assert "{tvdb-{TvdbId}}" in api("sonarr", "config/naming")["seriesFolderFormat"]


def test_jellyseerr_initialized():
    assert api("jellyseerr", "settings/public")["initialized"]


if "pushover" in features:

    def test_pushover():
        assert api("jellyseerr", "settings/notifications/pushover")["enabled"]


def test_library_enabled():
    assert any(lib["enabled"] for lib in api("jellyseerr", "settings/plex")["libraries"])


def test_periodic_scan():
    assert api("jellyseerr", "settings/plex")["periodicScanning"] > 0


@pytest.mark.parametrize("provider", env["SUBTITLE_PROVIDERS"])
def test_bazarr_provider(provider):
    assert provider in api("bazarr", "system/settings")["general"]["enabled_providers"]


if "animetosho_net" in env["SUBTITLE_PROVIDERS"]:

    def test_anidb_client():
        assert api("bazarr", "system/settings")["anidb"]["api_client"]


def test_bazarr_health():
    # A healthy server can return an empty array.
    assert api("bazarr", "system/health")["data"] is not None


def test_skip_hashing():
    assert api("bazarr", "system/settings")["general"]["skip_hashing"]


def test_tautulli_plex():
    assert api("tautulli", "get_server_info")["response"]["result"] == "success"


@pytest.mark.parametrize("library", ["Movies", "TV Shows", "Videos"])
def test_plex_library(library):
    assert f'title="{library}"' in api("plex", "/library/sections")


def test_plex_remote():
    assert re.search('id="PublishServerOnPlexOnlineKey"[^>]*value="1"', api("plex", "/:/prefs"))


def test_plex_connections():
    assert re.search(
        "customConnections[^>]*" + re.escape("plex." + domain), api("plex", "/:/prefs")
    )


def test_audiobooks_library():
    assert api("audiobookshelf", "libraries")["libraries"][0]["name"] == "Audiobooks"


def test_audiobooks_path():
    folder = api("audiobookshelf", "libraries")["libraries"][0]["folders"][0]
    assert folder["fullPath"] == env["STORAGE_DIR"] + "/data/media/audiobooks"
