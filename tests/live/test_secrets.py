from functools import cache

import pytest
from probes import ProbeError, env, run, secrets

names = [
    *env["REQUIRED_SECRETS"],
    *env["GENERATED_SECRETS"],
    "plex/token",
    "bazarr/api-key",
    "tautulli/api-key",
    "jellyseerr/api-key",
    "audiobookshelf/apikey",
]


@cache
def sizes():
    # Read metadata only. If any path is missing, retain per-file diagnostics.
    try:
        output = run("sudo", "stat", "-L", "-c", "%s", "--", *(secrets / n for n in names))
    except ProbeError:
        return None
    return dict(zip(names, map(int, output.splitlines()), strict=True))


@pytest.mark.parametrize("name", names)
def test_secret(name):
    lengths = sizes()
    if lengths is None:
        run("sudo", "test", "-s", secrets / name)
    else:
        assert lengths[name] > 0
