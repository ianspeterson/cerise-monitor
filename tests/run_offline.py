"""Run CeriseMonitor.lua offline: real sockets, mocked grandMA3 UI.

Needs Python 3 with lupa (pip install lupa), which bundles Lua 5.4.

    python run_offline.py ../cerise_monitor/CeriseMonitor.lua edit
        Starts fake_cerise.py on 127.0.0.1:8089 and drives every edit path
        (live-output guard, universe, merge, radio, power, Fill).

    python run_offline.py ../cerise_monitor/CeriseMonitor.lua scan
        Runs Discover on your real network, then shows the first Cerise found.

    python run_offline.py ../cerise_monitor/CeriseMonitor.lua view <ip>
        Shows one real Cerise.

scan and view are read-only: the socket shim refuses every request to a real
device except GET /overview/get.json.
"""
import socket, sys, time, errno, json, os, subprocess, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp(prefix="cerise_test_")
from lupa import lua54

PLUGIN = sys.argv[1]
SCRIPT = sys.argv[2] if len(sys.argv) > 2 else "scan"
L = lua54.LuaRuntime(unpack_returned_tuples=True, encoding=None)

socks = {}
LOCAL = set()
blocked_posts = []
nid = [0]

def _new(kind):
    nid[0] += 1
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM if kind in ("tcp", b"tcp") else socket.SOCK_DGRAM)
    socks[nid[0]] = s
    return nid[0]

def _s(x): return x.decode() if isinstance(x, bytes) else x
def tcp_connect(i, ip, port):
    ip = _s(ip); s = socks[i]; s.setblocking(False)
    if ip == "127.0.0.1" and int(port) == 80: port = 8089; LOCAL.add(i)
    try: s.connect((ip, int(port)))
    except BlockingIOError: return (None, b"timeout")
    except OSError as e: return (None, str(e).encode())
    return (1,)

def peer(i):
    try: return socks[i].getpeername()[0]
    except OSError: return None

def tcp_send(i, data, start):
    data = bytes(data)
    if i not in LOCAL and not data.startswith(b"GET /overview/get.json "):
        blocked_posts.append(data.decode("latin-1"))
        return (None, b"closed", 0)          # refuse: never write to the live node
    chunk = data[int(start) - 1:]
    try: n = socks[i].send(chunk)
    except BlockingIOError: return (None, b"timeout", int(start) - 1)
    except OSError as e: return (None, str(e).encode(), int(start) - 1)
    return (int(start) - 1 + n,)

def tcp_recv(i, n):
    try: d = socks[i].recv(int(n))
    except BlockingIOError: return (None, b"timeout", b"")
    except OSError as e: return (None, b"closed", b"")
    if not d: return (None, b"closed", b"")
    return (d,)

def close(i):
    s = socks.pop(i, None)
    if s: s.close()

def udp_opt(i, name):
    name = _s(name); s = socks[i]
    opt = {"reuseaddr": socket.SO_REUSEADDR, "reuseport": socket.SO_REUSEPORT, "broadcast": socket.SO_BROADCAST}[name]
    s.setsockopt(socket.SOL_SOCKET, opt, 1)

def udp_bind(i, host, port):
    host = _s(host)
    try: socks[i].bind(("0.0.0.0" if host == "*" else host, int(port))); socks[i].setblocking(False); return (1,)
    except OSError as e: return (None, str(e).encode())

def udp_sendto(i, data, ip, port):
    try: socks[i].sendto(bytes(data), (_s(ip), int(port)))
    except OSError as e: return (None, str(e).encode())
    return (1,)

def udp_recvfrom(i):
    try: d, a = socks[i].recvfrom(2048)
    except (BlockingIOError, OSError): return (None, b"timeout")
    return (d, a[0].encode(), a[1])

def peer2(i):
    r = peer(i); return r.encode() if r else None
L.globals()  # noqa
py = dict(new=_new, tcp_connect=tcp_connect, peer=peer2, tcp_send=tcp_send, tcp_recv=tcp_recv,
          close=close, udp_opt=udp_opt, udp_bind=udp_bind, udp_sendto=udp_sendto, udp_recvfrom=udp_recvfrom,
          sleep=time.sleep)
L.globals()[b"TMPDIR"] = TMP.encode()
L.globals()[b"PY"] = L.table_from({k.encode(): v for k, v in py.items()})

L.execute(r'''
local P = PY
local function bstr(s) return s end
local sock = {}
local TCP = {}; TCP.__index = TCP
function TCP:settimeout() end
function TCP:connect(ip, port) return P.tcp_connect(self.id, ip, port) end
function TCP:getpeername() return P.peer(self.id) end
function TCP:send(d, i) return P.tcp_send(self.id, d, i or 1) end
function TCP:receive(n) return P.tcp_recv(self.id, n) end
function TCP:close() P.close(self.id) end
local UDP = {}; UDP.__index = UDP
function UDP:settimeout() end
function UDP:setoption(n) P.udp_opt(self.id, n) end
function UDP:setsockname(h, p) return P.udp_bind(self.id, h, p) end
function UDP:sendto(d, ip, p) return P.udp_sendto(self.id, d, ip, p) end
function UDP:receivefrom() return P.udp_recvfrom(self.id) end
function UDP:close() P.close(self.id) end
function sock.tcp() return setmetatable({ id = P.new("tcp") }, TCP) end
function sock.udp() return setmetatable({ id = P.new("udp") }, UDP) end
package.preload["socket"] = function() return sock end

-- ---- MA UI mock ----
LOG = {}
local nobj = 0
local function mk(class)
  nobj = nobj + 1
  local o = { _class = class, _kids = {}, _id = nobj }
  return setmetatable(o, {
    __index = function(t, k)
      if type(k) == "number" then local c = mk("cell"); rawset(t, k, c); return c end
      if k == "Append" then return function(self, cls) local c = mk(cls); self._kids[#self._kids+1] = c; ALL[#ALL+1] = c; return c end end
      if k == "ClearUIChildren" then return function(self) for _, c in ipairs(self._kids) do c._dead = true end; self._kids = {} end end
      if k == "WaitInit" then return function() end end
      return nil
    end,
    __tostring = function(t) return "obj#" .. t._id end,
  })
end
ALL = {}
DISPLAY = { ScreenOverlay = mk("Overlay") }
function Printf(fmt, ...) local s = string.format(fmt, ...); print(s) end
function GetPath() return TMPDIR end
function GetFocusDisplay() return DISPLAY end
function Root()
  return { Interfaces = { Count = function() return 1 end, Ptr = function(_, i)
    return { Name = "eth1", AllowedForDMX = true, Count = function() return 1 end,
             Ptr = function() return { IP = "192.168.0.10", Mask = "255.255.0.0" } end } end } }
end
INPUTS = {}
function TextInput(title, def) print("  [TextInput] " .. title .. "  default=" .. tostring(def)); local v = table.remove(INPUTS, 1); print("    -> " .. tostring(v)); return v end
function PopupInput(t) print("  [Popup] " .. t.title); local v = table.remove(INPUTS, 1); print("    -> " .. tostring(v)); return 0, v end
CONFIRMS = {}
function Confirm(t, m) local v = table.remove(CONFIRMS, 1); if v == nil then v = true end; print("  [Confirm] " .. t .. " -> " .. tostring(v)); return v end
function MessageBox(t) print("  [MessageBox] " .. t.title .. ": " .. t.message:gsub("\n", " / ")) end
function CloseAllOverlays() end
''')

src = open(PLUGIN, "rb").read()
fn = L.eval('function(src) local f, e = load(src, "@plugin") if not f then error(e) end return f end')(src)
sig = L.table()
ret = L.eval('function(f, sig) return f("Cerise Monitor", "Cerise Monitor", sig, nil) end')(fn, sig)
main = ret[0] if isinstance(ret, tuple) else ret
SIG = sig

L.eval('function(main) CO = coroutine.create(function() main(DISPLAY) end) end')(main)
_res = L.eval('function() local ok, e = coroutine.resume(CO) if not ok then error(debug.traceback(CO, e)) end return coroutine.status(CO) end')
resume = lambda co: _res()
co = None

dump = L.eval(r'''function()
  local out = {}
  for _, o in ipairs(ALL) do
    if not o._dead and o.Text and o.Text ~= "" then out[#out+1] = string.format("%-6s y=%s x=%s %s", o._class, tostring(o.Y), tostring(o.X), (o.Text:gsub("\n", " | "))) end
  end
  return table.concat(out, "\n")
end''')
click = L.eval(r'''function(sig, text, nth)
  local n = 0
  for _, o in ipairs(ALL) do
    if not o._dead and o._class == "Button" and o.Text == text then
      n = n + 1
      if n == (nth or 1) then sig.OnAction(o); print("  [click] " .. o.Text:gsub("\n"," | ")); return true end
    end
  end
  print("  [click] NOT FOUND " .. text); return false
end''')
close_win = L.eval('function() for _, o in ipairs(ALL) do if o._class == "BaseInput" then o.W = nil end end end')

DEAD = [False]
def run(ticks):
    for _ in range(ticks):
        if DEAD[0]: return False
        st = resume(co)
        if st in ("dead", b"dead"): DEAD[0] = True; return False
        time.sleep(0.05)
    return True

def inputs(*vals):
    t = L.globals()[b"INPUTS"]
    for v in vals: t[len(t) + 1] = v.encode()

import os
cfg = os.path.join(TMP, "cerise_devices.lua")
server = None
if SCRIPT == "edit":
    server = subprocess.Popen([sys.executable, os.path.join(HERE, "fake_cerise.py")], stdout=subprocess.PIPE, text=True)
    time.sleep(1)
    open(cfg, "w").write('return { { ip="127.0.0.1", name="FAKE CERISE" } }\n')
if SCRIPT == "view":
    open(cfg, "w").write('return { { ip="%s", name="%s" } }\n' % (sys.argv[3], sys.argv[3]))

def ui():
    d = dump(); return d.decode() if isinstance(d, bytes) else d
def confirms(*vals):
    t = L.globals()[b"CONFIRMS"]
    for v in vals: t[len(t) + 1] = v

t0 = time.time()
run(10)
while time.time() - t0 < 60:
    run(20)
    if "Discover" in ui() and "Scanning" not in ui(): break
print("startup/scan took %.1fs" % (time.time() - t0))
run(60)
print("==== UI ====")
print(ui())
if SCRIPT == "edit":
    inputs("99"); confirms(False); click(SIG, b"21"); run(10)   # A is live: decline -> no write
    inputs("50"); click(SIG, b"2"); run(60)                      # B universe 2 -> 50
    inputs("LTP"); click(SIG, b"HTP", 2); run(60)                # B merge HTP -> LTP
    click(SIG, b"Off", 3); run(60)                               # C radio on (boot stays off)
    click(SIG, b"Off", 3); run(60)                               # C on boot -> on
    inputs("13 mW"); click(SIG, b"100 mW", 4); run(60)           # D power -> 13 mW
    inputs("101"); click(SIG, b"Fill Universes..."); run(200)    # A skipped (live), B-H 102-108
    click(SIG, b"Link", 3); run(40)                              # C link: no question asked
    confirms(False); click(SIG, b"Unlink", 3); run(40)           # C unlink declined -> no write
    confirms(True); click(SIG, b"Unlink", 4); run(40)            # D unlink confirmed
    inputs("22222222"); click(SIG, b"33333333"); run(20)        # C key = B's key -> refused
    inputs("4815 1623"); click(SIG, b"33333333"); run(60)       # C key -> 48151623
    confirms(False); inputs("55555555"); click(SIG, b"None"); run(20)  # D easy key, declined
    print("==== UI after ====")
    print(ui())
close_win()
run(3)
print("==== blocked requests to real devices ====")
for p in blocked_posts: print(p.split("\r\n", 1)[0])

rc = 0
if server:
    import urllib.request
    ov = json.loads(urllib.request.urlopen("http://127.0.0.1:8089/overview/get.json").read())
    got = [(p["sacnInput"], p["artNetInput"], p["mMode"]) for p in ov["patch"]]
    radio = [(q.get("radioEnabled"), q.get("radioEnabledPersist"), q.get("txPower")) for q in ov["ports"][:4]]
    want = [(21, 20, 1), (102, 101, 0), (103, 102, 1), (104, 103, 1), (105, 104, 1), (106, 105, 1), (107, 106, 1), (108, 107, 1)]
    want_radio = [(True, True, 2), (False, False, 2), (True, True, 2), (False, False, 4)]
    print("patch (sACN, Art-Net, merge):", got)
    print("radios (on, on boot, power):", radio)
    server.terminate()
    writes = server.stdout.read()
    links = [l.split()[1] for l in writes.splitlines() if "link.json" in l]
    want_links = ["/timotwo/link.json?slot=2", "/timotwo/unlink.json?slot=3"]
    print("link writes:", links)
    keys = ov["lkeys"]
    want_keys = ["01 01 01 01 01 01 01 01", "02 02 02 02 02 02 02 02", "04 08 01 05 01 06 02 03", "ff ff ff ff ff ff ff ff"]
    print("link keys:", keys)
    ok = got == want and radio == want_radio and links == want_links and keys == want_keys
    print("PASS" if ok else "FAIL: expected %s / %s" % (want, want_radio))
    rc = 0 if ok else 1
    print("==== writes the fake device received ====")
    print(writes)
sys.exit(rc)
