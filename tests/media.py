"""Exercise both installed Rust commands against local fixtures, without live credentials."""

import json
import os
import subprocess
import tempfile
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread
from urllib.parse import unquote


class Requests(BaseHTTPRequestHandler):
    def respond(self):
        payload = self.rfile.read(int(self.headers.get("content-length", 0)))
        path = unquote(self.path)
        self.server.calls.append((self.command, path, json.loads(payload or "null")))
        token_header = "X-Plex-Token" if path.startswith("/library") else "X-Api-Key"
        if self.headers.get(token_header) != "mock":
            self.send_error(401)
            return
        if self.command != "GET" or "/refresh?" in path:
            result = {}
        elif path.startswith("/api/v3/queue"):
            result = {"records": []}
        else:
            result = self.server.responses.get(path)
        if result is None:
            self.send_error(503)
            return
        body = json.dumps(result).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_DELETE = respond


class Media(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.server = HTTPServer(("127.0.0.1", 0), Requests)
        self.addCleanup(self.server.server_close)
        self.server.calls = []
        self.server.responses = {
            "/api/v1/movie/9": {"title": "Test", "mediaInfo": {"status": 3, "id": 2}},
            "/api/v3/movie?tmdbId=9": [{"id": 3, "path": "/movies/Test", "hasFile": True}],
            "/library/sections": {
                "MediaContainer": {
                    "Directory": [
                        {"type": "movie", "key": "1", "Location": [{"path": "/movies"}]},
                        {"type": "show", "key": "2", "Location": [{"path": temp.name}]},
                    ]
                }
            },
            "/library/sections/1/all?title=Test&includeGuids=1": {"MediaContainer": {"size": 0}},
        }
        Thread(target=self.server.serve_forever, args=(0.02,), daemon=True).start()
        self.addCleanup(self.server.shutdown)
        self.env = dict(
            os.environ,
            STORAGE_DIR=temp.name,
            WORK_DIR=temp.name,
            TV_DIR=temp.name,
            CREDENTIALS_DIRECTORY=temp.name,
            DRY_RUN="",
        )
        for app in ("PLEX", "RADARR", "SONARR", "JELLYSEERR"):
            self.env[app + "_PORT"] = str(self.server.server_port)
            key = app.lower() + ("-token" if app == "PLEX" else "-api-key")
            (self.root / key).write_text("mock\n")

    def cli(self, *args, dry=False, success=True):
        result = subprocess.run(  # noqa: S603 - tests use fixed commands
            ["spudbox-media", *args],
            env=self.env | {"DRY_RUN": "1" if dry else ""},
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )
        self.assertEqual(result.returncode == 0, success, result.stderr)
        return result.stdout + result.stderr

    def test_commands(self):
        self.server.responses["/api/v1/search?query=one & two&page=1"] = {
            "results": [{"mediaType": "movie", "id": 9, "title": "Test"}]
        }
        self.assertIn("Test", self.cli("search", "one & two"))
        self.assertIn("Nothing downloading", self.cli("queue"))
        self.assertIn("Downloaded", self.cli("status", "movie", "9"))
        self.assertIn("DRY RUN: GET plex", self.cli("rescan", "movie", "9", dry=True))
        self.cli("retry", "movie", "9", dry=True)
        self.server.responses["/api/v3/movie?tmdbId=9"] = []
        self.assertIn("DRY RUN: DELETE", self.cli("request", "movie", "9", dry=True))
        self.assertTrue(all(m == "GET" and "/refresh" not in p for m, p, _ in self.server.calls))
        self.cli("request", "movie", "9")
        self.assertEqual(
            self.server.calls[-2:],
            [
                ("DELETE", "/api/v1/media/2", None),
                ("POST", "/api/v1/request", {"mediaType": "movie", "mediaId": 9}),
            ],
        )

    def test_show(self):
        self.server.responses.update(
            {
                "/api/v1/tv/9": {"name": "Test", "externalIds": {"tvdbId": 45}},
                "/api/v3/series?tvdbId=45": [
                    {"id": 3, "seasons": [{"seasonNumber": 1, "monitored": False}]}
                ],
                "/api/v3/episode?seriesId=3": [
                    {
                        "id": 8,
                        "seasonNumber": 1,
                        "hasFile": False,
                        "monitored": False,
                        "airDateUtc": "2000-01-01T10:00:00Z",
                    }
                ],
            }
        )
        self.cli("request", "tv", "9", "1", dry=True)
        self.assertTrue(all(m == "GET" for m, _, _ in self.server.calls))
        self.cli("request", "tv", "9", "1")
        self.assertEqual(
            self.server.calls[-3:],
            [
                (
                    "PUT",
                    "/api/v3/series/3",
                    {"id": 3, "seasons": [{"seasonNumber": 1, "monitored": True}]},
                ),
                ("PUT", "/api/v3/episode/monitor", {"episodeIds": [8], "monitored": True}),
                ("POST", "/api/v3/command", {"name": "EpisodeSearch", "episodeIds": [8]}),
            ],
        )

    def test_failure_is_not_absence(self):
        self.server.responses["/api/v3/movie?tmdbId=9"] = []
        del self.server.responses["/library/sections"]
        self.cli("request", "movie", "9", success=False)
        self.assertTrue(all(m == "GET" for m, _, _ in self.server.calls))

    def test_batch(self):
        directory = self.root / "TV & More"
        directory.mkdir()
        self.server.responses["/api/v3/series"] = [{"path": str(directory), "id": 7}]
        srt = self.root / "in.srt"
        srt.write_text('1\n00:00:00,000 --> 00:00:00,700\n<font size="2">Test</font>\n\n')
        episodes = [directory / f"{n}.mkv" for n in [1, 2]]
        subprocess.run(  # noqa: S603 - fixed fixture
            [
                "ffmpeg",
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "color=size=64x64:duration=1",
                "-i",
                srt,
                "-c:v",
                "ffv1",
                "-c:s",
                "srt",
                episodes[0],
            ],
            check=True,
        )
        episodes[1].write_bytes(episodes[0].read_bytes())
        subprocess.run(["media-fixup", *episodes], env=self.env, check=True, timeout=20)  # noqa: S603 - fixture
        self.assertEqual(
            self.server.calls,
            [
                ("GET", "/library/sections", None),
                ("GET", f"/library/sections/2/refresh?path={directory}", None),
                ("GET", "/api/v3/series", None),
                ("POST", "/api/v3/command", {"name": "RescanSeries", "seriesId": 7}),
            ],
        )


if __name__ == "__main__":
    unittest.main()
