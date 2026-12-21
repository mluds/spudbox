from concurrent.futures import ThreadPoolExecutor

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


# Only the I/O runs concurrently. Keep fixtures, assertions, skips and
# reporting in pytest's normal order, with one future per selected case.
_result = pytest.StashKey()


def pytest_collection_finish(session):
    if session.config.option.collectonly or session.testsfailed:
        return
    pool = ThreadPoolExecutor(max_workers=8)
    session.config.add_cleanup(pool.shutdown)
    cases = []
    for item in session.items:
        marker = item.get_closest_marker("probe")
        if marker and not item.get_closest_marker("skip"):
            cases.append((item, marker.kwargs["func"]))
    # Start remote and long-running commands before short local requests.
    for item, func in sorted(cases, key=lambda case: case[0].get_closest_marker("slow") is None):
        params = item.callspec.params if hasattr(item, "callspec") else {}
        item.stash[_result] = pool.submit(func, **params)


@pytest.fixture
def probe(request):
    return request.node.stash[_result].result()
