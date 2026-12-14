"""TLS reverse proxy for the E2E simulator.

Accepts HTTPS on port 8443 and proxies requests to llm-katan's HTTP
port 8000 on localhost. Used by both the Kind Docker container
(setup-kind.sh) and the OpenShift sidecar (simulator.yaml) to give
the simulator a TLS frontend, which the ExternalProvider controller
requires when auth is configured (CWE-319).
"""

import http.client
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CERT = "/certs/server.crt"
KEY = "/certs/server.key"
PORT = 8443
BACKEND = ("localhost", 8000)


class ProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _proxy(self, method):
        length = int(self.headers.get("content-length", 0))
        body = self.rfile.read(length) if length else None
        try:
            conn = http.client.HTTPConnection(*BACKEND, timeout=30)
            headers = {k: v for k, v in self.headers.items()
                       if k.lower() != "host"}
            conn.request(method, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                if k.lower() not in ("transfer-encoding",):
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data)
            conn.close()
        except ConnectionRefusedError:
            self._send_error(502, "backend not ready")
        except Exception as exc:
            self._send_error(502, str(exc))

    def _send_error(self, status, msg):
        out = f'{{"error": "{msg}"}}'.encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_GET(self):
        self._proxy("GET")

    def do_POST(self):
        self._proxy("POST")

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    server = ThreadingHTTPServer(("", PORT), ProxyHandler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(CERT, KEY)
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    print(f"TLS proxy listening on :{PORT} -> localhost:{BACKEND[1]}",
          flush=True)
    server.serve_forever()
