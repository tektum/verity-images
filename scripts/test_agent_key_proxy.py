#!/usr/bin/env python3
"""The proxy swaps the placeholder credential for the real key and streams the reply."""

from __future__ import annotations

import http.client
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import agent_key_proxy as proxy

SEEN: list[dict[str, str]] = []


class Upstream(BaseHTTPRequestHandler):
    def do_POST(self) -> None:
        body = self.rfile.read(int(self.headers["Content-Length"]))
        SEEN.append({"path": self.path, "body": body.decode(), **{k.lower(): v for k, v in self.headers.items()}})
        self.send_response(201)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for part in (b"data: one\n\n", b"data: two\n\n"):
            self.wfile.write(part)
            self.wfile.flush()

    def log_message(self, format: str, *args: object) -> None:
        pass


def start(server: ThreadingHTTPServer) -> int:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_address[1]


def post(port: int, headers: dict[str, str]) -> tuple[int, str, bytes]:
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    connection.request("POST", "/v1/messages?beta=true", body=b'{"q":1}',
                       headers={"Content-Type": "application/json", **headers})
    response = connection.getresponse()
    return response.status, response.getheader("Content-Type", ""), response.read()


def main() -> None:
    upstream = start(ThreadingHTTPServer(("127.0.0.1", 0), Upstream))
    port = start(proxy.serve(f"http://127.0.0.1:{upstream}", "real-key", 0))

    # An Anthropic-style credential is replaced; path, query, body, status and stream pass through.
    status, content_type, body = post(port, {"x-api-key": "placeholder", "anthropic-version": "2023-06-01"})
    assert (status, content_type, body) == (201, "text/event-stream", b"data: one\n\ndata: two\n\n")
    assert SEEN[0]["x-api-key"] == "real-key"
    assert SEEN[0]["path"] == "/v1/messages?beta=true" and SEEN[0]["body"] == '{"q":1}'
    assert SEEN[0]["anthropic-version"] == "2023-06-01"

    # An OpenAI-style bearer credential is replaced too.
    post(port, {"Authorization": "Bearer placeholder"})
    assert SEEN[1]["authorization"] == "Bearer real-key"
    assert "placeholder" not in str(SEEN)

    print("passed scripts/test_agent_key_proxy.py")


if __name__ == "__main__":
    main()
