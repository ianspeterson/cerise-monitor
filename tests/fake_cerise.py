"""A stand-in Cerise 4U on 127.0.0.1:8089, built from a real unit's overview (tests/fixtures).
Output A looks live (sACN from 192.168.0.200); the others look idle. The write
pages update the overview the way the real firmware's web app expects."""
import base64, json, os, struct, time, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")
ov = json.load(open(os.path.join(D, "overview.json")))
T0 = time.time()
def now(): return int((time.time() - T0) * 1000) + 100000
def meta(proto, ip, last):
    b = struct.pack("<BBH4BI", 100, proto, 0x15c0, *[int(x) for x in ip.split(".")], last) + bytes(16)
    return base64.b64encode(b).decode()
WRITES = []
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, obj):
        b = json.dumps(obj).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        u = urllib.parse.urlparse(self.path); q = dict(urllib.parse.parse_qsl(u.query))
        if u.path == "/overview/get.json":
            t = now(); ov["curTimeMs"] = t
            for i, p in enumerate(ov["patch"]):
                p["mS0"] = meta(2, "192.168.0.200", t - 50 if i == 0 else t - 60000)
            return self.reply(ov)
        print("WRITE", self.path, flush=True)
        if u.path == "/config/set.json":
            for k, v in q.items():
                for name, field in (("ArtNetNetSlot", "artNetNet"), ("ArtNetSubNetSlot", "artNetSubNet"),
                                    ("ArtNetUniverseSlot", "artNetUniverse"), ("SacnUniverseSlot", "sacnInput"),
                                    ("MergeModeSlot", "mMode")):
                    if k.startswith(name):
                        i = int(k[len(name):])
                        for tbl in (ov["patch"], ov["ports"]): tbl[i][field] = int(v)
            for tbl in (ov["patch"], ov["ports"]):
                for p in tbl: p["artNetInput"] = (p["artNetNet"] << 8) | (p["artNetSubNet"] << 4) | p["artNetUniverse"]
            return self.reply({"result": "ok"})
        if u.path == "/timotwo/txpower/set.json":
            port = ov["ports"][int(q["slot"])]
            port["txPower"] = int(q["power"]); ov["slots"][int(q["slot"])]["txPower"] = int(q["power"])
            port["radioEnabled"] = q["radioEnabled"] == "1"; port["radioEnabledPersist"] = q["radioEnabledPersistent"] == "1"
            return self.reply({"result": "ok"})
        if u.path == "/timotwo/writeLinkingKey.json":
            ov["lkeys"][int(q["slot"])] = " ".join("%02x" % int(c) for c in q["key"])
            return self.reply({"result": "ok"})
        if u.path in ("/timotwo/link.json", "/timotwo/unlink.json"):
            return self.reply({"result": "ok"})
        self.send_response(404); self.end_headers()
HTTPServer(("127.0.0.1", 8089), H).serve_forever()
