import pytest
from probes import ProbeError


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item, call):
    report = yield
    if call.excinfo:
        # Requests and local assertions may contain credentials. Only explicitly
        # constructed probe errors are safe to include in journal/alerts.
        exc = call.excinfo.value
        report.reason = str(exc) if isinstance(exc, ProbeError) else type(exc).__name__
    return report
