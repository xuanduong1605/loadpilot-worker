#!/usr/bin/env python3
"""Fixed synthetic verification endpoints on the dedicated canary interface."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import time


class Canary(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/ready':
            self.send_response(204)
            self.end_headers()
        elif self.path == '/stall':
            # Local verifier permits a maximum 5 second request timeout.
            time.sleep(10)
            try:
                self.send_response(204)
                self.end_headers()
            except OSError:
                pass
        else:
            self.send_error(404)

    def log_message(self, *_):
        pass


if __name__ == '__main__':
    ThreadingHTTPServer(('198.19.255.2', 18092), Canary).serve_forever()
