"""Run only packaged tests, including when called as root by the update service."""

import argparse
import os
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent
CATEGORIES = [
    "secrets",
    "services",
    "ports",
    "http",
    "api_auth",
    "integrations",
    "downloads",
    "caddy",
    "docker",
    "storage",
    "security",
    "backups",
]


class Reporter:
    """The auto-updater greps FAIL and reads the last line. Never log captured data."""

    def __init__(self):
        self.passed = self.failed = 0

    def pytest_runtest_logreport(self, report):
        if report.failed:
            self.failed += 1
            print("  FAIL ", report.nodeid, getattr(report, "reason", ""), flush=True)
        elif report.when == "call" and report.passed:
            self.passed += 1
            print("  PASS ", report.nodeid, flush=True)

    def pytest_collectreport(self, report):
        if report.failed:
            self.failed += 1
            print("  FAIL  collection", report.nodeid, "(check SPUDBOX_ENV and packaged tests)")


def main():
    parser = argparse.ArgumentParser(
        prog="spudbox-test", description="Categories: " + ", ".join(CATEGORIES)
    )
    parser.add_argument("categories", nargs="*")
    names = list(dict.fromkeys(parser.parse_args().categories or CATEGORIES))
    for name in names:
        if name not in CATEGORIES:
            parser.error(f"unknown category {name!r}")
    # Ignore caller-supplied pytest options, plugins and parent conftest files.
    for key in ("PYTEST_ADDOPTS", "PYTEST_PLUGINS"):
        os.environ.pop(key, None)
    os.environ["PYTEST_DISABLE_PLUGIN_AUTOLOAD"] = "1"
    reporter = Reporter()
    args = [
        "-c",
        str(ROOT / "pytest.ini"),
        "--confcutdir",
        str(ROOT),
        "-p",
        "no:terminal",
        "-p",
        "no:cacheprovider",
        "--assert=plain",
    ]
    status = pytest.main(
        [*args, *(str(ROOT / f"test_{name}.py") for name in names)], plugins=[reporter]
    )
    if (status or not reporter.passed) and not reporter.failed:
        print(f"  FAIL  pytest did not finish any usable suite (exit {status})")
        reporter.failed += 1
    print(f"{reporter.passed} passed, {reporter.failed} failed")
    return int(status) or int(bool(reporter.failed))
