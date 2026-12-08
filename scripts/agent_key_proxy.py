#!/usr/bin/env python3
"""Forward model API requests to the real endpoint with the real key.

The maintenance agent runs as a separate user that never sees the model key.
It talks to this proxy on 127.0.0.1 with a placeholder key; the proxy, which
runs as the job user, replaces the credential header and streams the response
back unchanged.

How to run:
  AGENT_API_BASE=https://api.example.com AGENT_API_KEY=... agent_key_proxy.py PORT
"""

from __future__ import annotations

import http.client
import os
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Final

HOP_BY_HOP: Final = frozenset({
    "connection", "content-length", "host", "keep-alive", "proxy-authenticate",
    "proxy-authorization", "te", "trailer", "transfer-encoding", "upgrade",
})


def handler(upstream: str, key: str) -> type[BaseHTTPRequestHandler]:
    target = urllib.parse.urlsplit(upstream)
    connect = http.client.HTTPSConnection if target.scheme == "https" else http.client.HTTPConnection

    class Proxy(BaseHTTPRequestHandler):
        def forward(self) -> None:
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            headers = {name: value for name, value in self.headers.items() if name.lower() not in HOP_BY_HOP}
            for name in headers:
                if name.lower() == "x-api-key":
                    headers[name] = key
                elif name.lower() == "authorization":
                    headers[name] = f"Bearer {key}"
            connection = connect(target.netloc, timeout=600)
            try:
                connection.request(self.command, self.path, body=body, headers=headers)
                response = connection.getresponse()
                self.send_response(response.status)
                for name, value in response.getheaders():
                    if name.lower() not in HOP_BY_HOP:
                        self.send_header(name, value)
                self.send_header("Connection", "close")
                self.end_headers()
                while chunk := response.read1(65536):
                    self.wfile.write(chunk)
                    self.wfile.flush()
            finally:
                connection.close()

        do_GET = forward
        do_POST = forward

        def log_message(self, format: str, *args: object) -> None:
            """Stay silent: request lines are not needed and must never carry a header."""

    return Proxy


def serve(upstream: str, key: str, port: int) -> ThreadingHTTPServer:
    return ThreadingHTTPServer(("127.0.0.1", port), handler(upstream, key))


if __name__ == "__main__":
    serve(os.environ["AGENT_API_BASE"], os.environ["AGENT_API_KEY"], int(sys.argv[1])).serve_forever()
