"""Minimal fake Ollama HTTP server for CI integration tests (no GPU required)."""

from __future__ import annotations

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class FakeOllamaHandler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:  # noqa: N802
        if self.path == "/api/version":
            body = json.dumps({"version": "0.40.26"}).encode("utf-8")
        elif self.path == "/api/tags":
            body = json.dumps({"models": [{"name": "gemma4:12b", "model": "gemma4:12b"}]}).encode("utf-8")
        elif self.path == "/api/ps":
            body = json.dumps({"models": []}).encode("utf-8")
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self) -> None:  # noqa: N802
        length = int(self.headers.get("Content-Length", "0") or "0")
        raw = self.rfile.read(length) if length > 0 else b"{}"
        try:
            payload = json.loads(raw.decode("utf-8"))
        except Exception:
            payload = {}
        if self.path == "/api/chat":
            body = json.dumps({
                "model": payload.get("model", "gemma4:12b"),
                "message": {"role": "assistant", "content": "ci-ok"},
                "done": True,
            }).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()

    def log_message(self, format: str, *args) -> None:  # noqa: A002
        return


def main() -> None:
    server = ThreadingHTTPServer(("0.0.0.0", 11434), FakeOllamaHandler)
    server.serve_forever()


if __name__ == "__main__":
    main()
