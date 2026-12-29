#!/usr/bin/env python3
"""Stand-in for the Consus gateway, used only by the deployment verification
in this directory. It lets a test decide exactly how slow or how chatty the
"model" is, which a real gateway never will. Fabricated responses only.

  /v1/slow?s=N         one JSON response after N seconds of silence
  /v1/sse?n=N&gap=G    N server-sent events, G seconds apart; each event
                       carries the time it was sent, so a client can measure
                       how long anything in between held it back
  anything else        an immediate JSON echo of how many bytes arrived

Python standard library only; listens on :4001.
"""
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def respond(self):
        url = urlparse(self.path)
        query = parse_qs(url.query)
        want = int(self.headers.get("Content-Length") or 0)
        got = 0
        while got < want:
            chunk = self.rfile.read(min(65536, want - got))
            if not chunk:
                break
            got += len(chunk)

        if url.path.endswith("/sse"):
            count = int(query.get("n", ["10"])[0])
            gap = float(query.get("gap", ["1"])[0])
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("x-consus-request-id", "req_stub_sse")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for i in range(count):
                event = ('data: {"i":%d,"t":%.3f}\n\n' % (i, time.time())).encode()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(event), event))
                self.wfile.flush()
                if i < count - 1:
                    time.sleep(gap)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            return

        if url.path.endswith("/slow"):
            time.sleep(float(query.get("s", ["30"])[0]))
        body = json.dumps({"ok": True, "path": url.path, "request_bytes": got}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("x-consus-request-id", "req_stub")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_HEAD = respond


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 4001), Handler).serve_forever()
