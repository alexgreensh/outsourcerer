"""The HTTP server class behind Mission Control."""
from http.server import ThreadingHTTPServer
import socketserver


class HubHTTPServer(ThreadingHTTPServer):
    """ThreadingHTTPServer without the reverse-DNS lookup in server_bind. The stock bind calls
    socket.getfqdn(host), which can hang for many seconds on a macOS CI runner before the URL is
    printed (CI run 5: no URL after 24 s). The name is only used for logging; the bind address is it."""
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port
