"""Loopback HTTP server for browser-driven checks."""

import http.server


class ThreadingHTTPServer(http.server.ThreadingHTTPServer):
    # Python before 3.15 listens with a backlog of 5. Windows refuses, rather
    # than delays, the excess when several pages load their assets at once.
    request_queue_size = 128
