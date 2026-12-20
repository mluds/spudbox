import pytest
from probes import env, run, secrets


@pytest.mark.parametrize(
    "name",
    [
        *env["REQUIRED_SECRETS"],
        *env["GENERATED_SECRETS"],
        "plex/token",
        "bazarr/api-key",
        "tautulli/api-key",
        "jellyseerr/api-key",
        "audiobookshelf/apikey",
    ],
)
def test_secret(name):
    run("sudo", "test", "-s", secrets / name)
