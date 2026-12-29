"""Serves one folder over HTTP with byte ranges, which ffmpeg needs in order to seek. Prints its port."""
import http.server, os, re, socketserver, sys, threading

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_): pass
    def do_HEAD(self): self.reply(False)
    def do_GET(self): self.reply(True)
    def reply(self, body):
        path = os.path.join(sys.argv[1], os.path.basename(self.path.split("?")[0]))
        if not os.path.isfile(path):
            self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
        size = os.path.getsize(path); start, end = 0, size - 1
        m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if m: start, end = int(m[1]), min(int(m[2] or end), end)
        self.send_response(206 if m else 200)
        self.send_header("Content-Type", "video/mp4"); self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        if m: self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if not body: return
        try:
            with open(path, "rb") as f:
                f.seek(start); left = end - start + 1
                while left > 0 and (chunk := f.read(min(65536, left))):
                    self.wfile.write(chunk); left -= len(chunk)
        except (BrokenPipeError, ConnectionResetError): pass

class Server(http.server.ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer looks up the host's full name here, which can take 35 seconds on a Mac.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

def quit_with_parent():
    sys.stdin.read()  # Ends when the test process goes away, even in a crash.
    os._exit(0)

threading.Thread(target=quit_with_parent, daemon=True).start()
server = Server(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
