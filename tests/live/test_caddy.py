import pytest
from probes import ProbeError, caddy, env


@pytest.mark.parametrize("app", env["CADDY_HOSTS"])
def test_proxy(app):
    code = caddy(app)
    if code in (502, 503, 0):
        raise ProbeError(f"HTTP {code}")
