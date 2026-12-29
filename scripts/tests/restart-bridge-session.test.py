#!/usr/bin/env python3
"""Runs restart-bridge-session.sh against a fake gateway and a fake devicectl. No phone needed."""
import http.server
import json
import os
import pathlib
import subprocess
import tempfile
import threading
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "restart-bridge-session.sh"
LIVE = {"bridgeConnected": True, "paused": False, "locked": False,
        "wdaReady": True, "wdaAuthorized": True, "wsConnects": 2}


class RestartTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.log = pathlib.Path(self.tmp.name, "launch.log")
        self.xcrun = pathlib.Path(self.tmp.name, "xcrun")

    def run_script(self, before, after=None, args=(), launch_rc=0, wait="2"):
        self.xcrun.write_text(f'#!/bin/sh\necho "$@" >> "{self.log}"\nexit {launch_rc}\n')
        self.xcrun.chmod(0o755)
        log = self.log

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                state = after if after is not None and log.exists() else before
                body = state if isinstance(state, bytes) else json.dumps(state).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        env = dict(os.environ, T3_XCRUN=str(self.xcrun), T3_RESTART_WAIT_SECS=wait,
                   T3_PHONE_CTL_URL=f"http://127.0.0.1:{server.server_port}")
        return subprocess.run([str(SCRIPT), "--device", "Test Phone", "--bundle-id", "com.example.app", *args],
                              env=env, capture_output=True, text=True, timeout=30)

    def assert_untouched(self, result, code):
        self.assertEqual(result.returncode, code, result.stderr)
        self.assertFalse(self.log.exists(), "the phone must not be touched")

    def test_restarts_a_live_session(self):
        result = self.run_script(LIVE, dict(LIVE, wsConnects=3))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log.read_text().strip(),
                         "devicectl device process launch --device Test Phone --terminate-existing "
                         "--payload-url t3bridge://start com.example.app")

    def test_leaves_a_paused_phone_alone(self):
        self.assert_untouched(self.run_script(dict(LIVE, paused=True), args=["--start"]), 4)

    def test_leaves_a_locked_phone_alone(self):
        self.assert_untouched(self.run_script(dict(LIVE, locked=True), args=["--start"]), 4)

    def test_does_not_undo_a_stop(self):
        self.assert_untouched(self.run_script(dict(LIVE, bridgeConnected=False)), 5)

    def test_start_flag_allows_a_cold_start(self):
        result = self.run_script(dict(LIVE, bridgeConnected=False), dict(LIVE, wsConnects=3), ["--start"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_check_does_not_launch(self):
        self.assert_untouched(self.run_script(LIVE, args=["--check"]), 0)

    def test_refuses_an_unexpected_status_body(self):
        self.assert_untouched(self.run_script(b"<html>nope</html>"), 3)

    def test_old_connection_is_not_success(self):
        self.assertEqual(self.run_script(LIVE, LIVE).returncode, 7)

    def test_reports_when_face_id_is_needed(self):
        after = dict(LIVE, wsConnects=3, wdaAuthorized=False, wdaReady=False)
        self.assertEqual(self.run_script(LIVE, after).returncode, 6)

    def test_reports_a_failed_launch(self):
        self.assertEqual(self.run_script(LIVE, launch_rc=1).returncode, 8)


if __name__ == "__main__":
    unittest.main()
