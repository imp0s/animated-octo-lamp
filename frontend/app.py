"""Minimal sample frontend. Demonstrates the platform convention:
the sibling service address comes from an environment variable
(BACKEND_URL), never a hardcoded hostname."""

import json
import os
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8080"))
BACKEND_URL = os.environ.get("BACKEND_URL", "http://backend:8080")

PAGE = """<!doctype html>
<html><head><title>Sample citizen-dev app</title></head>
<body style="font-family: sans-serif; max-width: 40rem; margin: 3rem auto;">
  <h1>Sample citizen-dev app</h1>
  <p>Frontend is running. Backend said:</p>
  <pre style="background:#f4f4f4;padding:1rem;">{backend}</pre>
  <p><small>Backend address (from env): <code>{backend_url}</code></small></p>
</body></html>
"""


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/healthz":
            self._send(200, b'{"status":"ok"}', "application/json")
            return
        try:
            with urllib.request.urlopen(f"{BACKEND_URL}/api/hello", timeout=5) as resp:
                backend = json.dumps(json.loads(resp.read()), indent=2)
        except (urllib.error.URLError, OSError, ValueError) as exc:
            backend = f"unreachable: {exc}"
        html = PAGE.format(backend=backend, backend_url=BACKEND_URL)
        self._send(200, html.encode(), "text/html")

    def _send(self, code, payload, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, fmt, *args):
        print("frontend: " + fmt % args)


if __name__ == "__main__":
    print(f"frontend listening on :{PORT}, backend at {BACKEND_URL}")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
