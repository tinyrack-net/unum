import http.server
import socket
import unittest

from loopback_http import ThreadingHTTPServer


class LoopbackHTTPTests(unittest.TestCase):
    def test_burst_queues_before_the_server_accepts(self):
        # No accept loop runs, so every connection has to fit in the backlog.
        with ThreadingHTTPServer(('127.0.0.1', 0), http.server.SimpleHTTPRequestHandler) as server:
            for _ in range(24):
                client = socket.create_connection(server.server_address, timeout=5)
                self.addCleanup(client.close)


if __name__ == '__main__':
    unittest.main()
