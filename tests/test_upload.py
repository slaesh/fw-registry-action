#!/usr/bin/env python3
"""Integration tests for fw-registry-action upload.sh against a local mock HTTP server."""

import json
import os
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ACTION_DIR = Path(__file__).resolve().parent.parent
UPLOAD_SH = ACTION_DIR / "upload.sh"


def _parse_multipart(content_type: str, body: bytes) -> dict[str, tuple[str | None, bytes]]:
    boundary = content_type.split("boundary=")[-1].strip().encode("utf8")
    parts = body.split(b"--" + boundary)
    result = {}
    for part in parts[1:-1]:
        header_raw, _, payload = part.lstrip(b"\r\n").partition(b"\r\n\r\n")
        payload = payload.rstrip(b"\r\n")
        headers = header_raw.decode("utf8", errors="replace")
        name = None
        filename = None
        for token in headers.split(";"):
            token = token.strip()
            if token.startswith('name="'):
                name = token[6:-1]
            elif token.startswith('filename="'):
                filename = token[10:-1]
        if name:
            result[name] = (filename, payload)
    return result


class MockRegistryServer:
    def __init__(self):
        self.requests = []
        self.fail_first_503 = False

        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length)
                fields = _parse_multipart(self.headers.get("Content-Type", ""), raw)
                outer.requests.append({
                    "path": self.path,
                    "auth": self.headers.get("Authorization"),
                    "fields": {k: (fn, v.decode("utf8", errors="replace") if fn is None else f"<{len(v)}B>") for k, (fn, v) in fields.items()},
                })

                if outer.fail_first_503 and len(outer.requests) == 1:
                    self.send_response(503)
                    self.end_headers()
                    self.wfile.write(b'{"error":"connector offline"}')
                    return

                self.send_response(201)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps({
                    "id": "rel-123",
                    "artifacts": [{"id": "art-456", "sha256": "deadbeef"}],
                }).encode("utf8"))

        self.httpd = HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


def test_upload_with_all_metadata_and_outputs():
    srv = MockRegistryServer()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            fw = Path(tmp) / "firmware.bin"
            fw.write_bytes(b"\xe9\x00\x01\x02" * 16)
            gh_out = Path(tmp) / "gh_output.txt"
            gh_sum = Path(tmp) / "gh_summary.md"

            env = {
                **os.environ,
                "INPUT_FILE": str(fw),
                "INPUT_DEVICE_CLASS": "inwall-relay",
                "INPUT_VERSION": "0.3.0",
                "INPUT_TOKEN": "test-token",
                "INPUT_URL": f"http://127.0.0.1:{srv.port}",
                "INPUT_HARDWARE_REVISION": "1",
                "INPUT_CHANNELS": "dev,beta",
                "INPUT_IS_MANDATORY": "true",
                "INPUT_MIN_REQUIRED_VERSION": "0.2.0",
                "INPUT_RELEASE_URL": "https://github.com/slaesh/inwall-relay-esp32/releases/tag/v0.3.0",
                "INPUT_NOTES": "## Changes\n- **Test:** multiline",
                "INPUT_FORCE_SKIP_VALIDATION": "true",
                "GITHUB_OUTPUT": str(gh_out),
                "GITHUB_STEP_SUMMARY": str(gh_sum),
            }

            res = subprocess.run(["bash", str(UPLOAD_SH)], env=env, capture_output=True, text=True)
            assert res.returncode == 0, res.stderr

            req = srv.requests[0]
            assert req["path"] == "/api/v1/releases/upload?forceSkipValidation=true"
            assert req["auth"] == "Bearer test-token"
            assert req["fields"]["deviceClass"][1] == "inwall-relay"
            assert req["fields"]["version"][1] == "0.3.0"
            assert req["fields"]["hardwareRevision"][1] == "1"
            assert req["fields"]["channels"][1] == "dev,beta"
            assert req["fields"]["isMandatory"][1] == "true"
            assert req["fields"]["minRequiredVersion"][1] == "0.2.0"
            assert req["fields"]["notes"][1] == "## Changes\n- **Test:** multiline"
            assert "release-id=rel-123" in gh_out.read_text()
            assert "fw-registry" in gh_sum.read_text()
    finally:
        srv.close()


def test_dry_run_inspect_and_retry_on_503():
    srv = MockRegistryServer()
    srv.fail_first_503 = True
    try:
        with tempfile.TemporaryDirectory() as tmp:
            fw = Path(tmp) / "firmware.bin"
            fw.write_bytes(b"\x01\x02\x03")
            env = {
                **os.environ,
                "INPUT_FILE": str(fw),
                "INPUT_DEVICE_CLASS": "inwall-relay",
                "INPUT_VERSION": "0.3.0",
                "INPUT_TOKEN": "test-token",
                "INPUT_URL": f"http://127.0.0.1:{srv.port}",
                "INPUT_DRY_RUN": "true",
                "INPUT_RETRIES": "1",
            }
            res = subprocess.run(["bash", str(UPLOAD_SH)], env=env, capture_output=True, text=True)
            assert res.returncode == 0, res.stderr
            assert len(srv.requests) == 2
            assert srv.requests[0]["path"] == "/api/v1/releases/inspect"
    finally:
        srv.close()
