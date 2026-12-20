import pytest
from probes import env, listening, port

ports = {app: port(app) for app in env["CADDY_HOSTS"]}
ports.update({"caddy-http": 80, "caddy-https": 443, "caddy-admin": port("caddy-admin")})


@pytest.mark.parametrize("service", ports)
def test_tcp(service):
    assert listening(ports[service])
