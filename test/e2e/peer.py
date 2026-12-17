"""他マシン役の HTTPS サーバー。受けた SNI と Host ヘッダーを応答に含める。"""
import http.server
import ssl


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = "sni=%s host=%s\n" % (getattr(self.request, "sni_name", None), self.headers.get("Host"))
        data = body.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, fmt, *args):
        print(fmt % args, flush=True)


ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("/cert.pem", "/key.pem")
ctx.sni_callback = lambda sock, name, _ctx: setattr(sock, "sni_name", name)
httpd = http.server.ThreadingHTTPServer(("0.0.0.0", 443), Handler)
httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
httpd.serve_forever()
