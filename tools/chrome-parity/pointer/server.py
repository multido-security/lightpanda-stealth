import http.server, sys, os
root, out = sys.argv[1], sys.argv[2]
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k): super().__init__(*a, directory=root, **k)
    def log_message(self, *a): pass
    def do_POST(self):
        n = int(self.headers.get('content-length', 0))
        body = self.rfile.read(n)
        name = os.path.basename(self.path)
        open(os.path.join(out, name + '.json'), 'wb').write(body)
        self.send_response(204); self.send_header('access-control-allow-origin', '*'); self.end_headers()
http.server.ThreadingHTTPServer(('127.0.0.1', 8773), H).serve_forever()
