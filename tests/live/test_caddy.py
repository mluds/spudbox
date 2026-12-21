import pytest
from probes import ProbeError, caddy, env


@pytest.mark.parametrize("app", env["CADDY_HOSTS"])
@pytest.mark.probe(func=caddy)
def test_proxy(app, probe):
    code = probe
    if code in (502, 503, 0):
        raise ProbeError(f"HTTP {code}")
