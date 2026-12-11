#!/usr/bin/env python3
"""Minimal local mock of the Garmin Connect Personal API for the optional
end-to-end smoke test (tests/e2e.sh). Not needed for `zig build test`."""
import base64, io, json, struct, sys, time, zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer

API_KEY = "E2E-KEY"
STATE = {"issued": [], "first_list_401": True, "first_download_503": True}
ACTIVITIES = json.loads(sys.argv[2])  # [[id, "YYYY-MM-DD HH:MM:SS"], ...]

def fit_crc(data):
    t = [0x0000,0xCC01,0xD801,0x1400,0xF001,0x3C00,0x2800,0xE401,0xA001,0x6C00,0x7800,0xB401,0x5000,0x9C01,0x8801,0x4400]
    crc = 0
    for b in data:
        tmp = t[crc & 0xF]; crc = (crc >> 4) & 0x0FFF; crc ^= tmp ^ t[b & 0xF]
        tmp = t[crc & 0xF]; crc = (crc >> 4) & 0x0FFF; crc ^= tmp ^ t[(b >> 4) & 0xF]
    return crc

def make_fit(payload):
    hdr = struct.pack("<BBHI4s", 14, 0x20, 2132, len(payload), b".FIT")
    hdr += struct.pack("<H", fit_crc(hdr))
    body = hdr + payload
    return body + struct.pack("<H", fit_crc(body))

def jwt(exp):
    enc = lambda d: base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()
    return enc({"alg": "none"}) + "." + enc({"exp": exp, "n": len(STATE["issued"])}) + ".sig"

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body=b"", ctype="application/json", extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(body)
    def authed(self):
        a = self.headers.get("Authorization", "")
        return a.startswith("Bearer ") and a[7:] in STATE["issued"]
    def do_POST(self):
        if self.path == "/personalapitoken-service/personal-api/personal-api-key/token":
            if self.headers.get("Authorization") != "ApiKey " + API_KEY: return self.send(401)
            tok = jwt(int(time.time()) + 86400); STATE["issued"].append(tok)
            return self.send(200, tok.encode(), "text/plain")
        self.send(404)
    def do_GET(self):
        if self.path.startswith("/activitylist-service/activities/search/activities"):
            if STATE["first_list_401"]:
                STATE["first_list_401"] = False; return self.send(401)
            if not self.authed(): return self.send(401)
            body = json.dumps([{"activityId": i, "startTimeLocal": t, "activityName": "Run"} for i, t in ACTIVITIES])
            return self.send(200, body.encode())
        if self.path.startswith("/download-service/files/activity/"):
            if not self.authed(): return self.send(401)
            if STATE["first_download_503"]:
                STATE["first_download_503"] = False; return self.send(503)
            aid = int(self.path.rsplit("/", 1)[1])
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr(f"{aid}_ACTIVITY.fit", make_fit((f"activity {aid} " * 50).encode()))
            return self.send(200, buf.getvalue(), "application/zip",
                             {"Content-Disposition": f'attachment; filename="{aid}.zip"'})
        self.send(404)

HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
