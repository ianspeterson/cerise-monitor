--[[
===========================================================
Cerise Monitor  //  v1.0.0
Discover FTSLED Cerise CRMX transmitters on the show network and set each
output's universe, merge mode, radio and TX power from grandMA3.
===========================================================
HOW IT TALKS TO THE CERISE (read from its own web app, firmware 1.8.11):
  GET /overview/get.json                  everything: name, outputs, radios, signal
  GET /config/set.json?...Slot<i>=...     universe + merge mode of output i (0-based)
  GET /timotwo/txpower/set.json?slot=i&power=P&radioEnabled=0|1&radioEnabledPersistent=0|1
                                          (Enable radio / Enable radio on boot-up)
  GET /timotwo/link.json?slot=i           start linking receivers
  GET /timotwo/unlink.json?slot=i         unlink all receivers
  GET /timotwo/writeLinkingKey.json?slot=i&key=NNNNNNNN   set the CRMX linking key
      (current keys: overview lkeys[i], one byte per digit, "ff ..." = none)

  Each output has one universe: sACN N is Art-Net N-1, kept in step the same
  way the web app does it. Signal comes from each output's source metadata
  (protocol, source IP, last-update time) inside overview/get.json.

DISCOVERY: non-blocking sweep of port 80 across the /24 of each console
interface (plus the /24 of devices already listed). A host is a Cerise when
/overview/get.json has a productName containing "Cerise".

GUIDING PRINCIPLE: the device is the source of truth. After a write the cell
shows orange until the device's own overview reports the new value.
Outputs that are receiving data ask for confirmation before any change.
===========================================================
--]]

local pluginName    = select(1, ...)
local componentName = select(2, ...)
local signalTable   = select(3, ...)
local my_handle     = select(4, ...)

local socket_lib = (function()
  local ok, m = pcall(require, "socket")
  if ok then return m end
  return nil
end)()

-- ============================================================
-- CONFIG
-- ============================================================
local YIELD_S          = 0.05   -- main loop tick
local POLL_SEL_TICKS   = 40     -- ~2 s: poll the selected device
local POLL_OTHER_TICKS = 200    -- ~10 s: poll the other devices (online/offline only)
local REQ_TICKS        = 80     -- ~4 s: deadline for one HTTP request
local FAILS_OFFLINE    = 2      -- consecutive failed polls before a device shows offline
local PENDING_TICKS    = 160    -- ~8 s: how long a write may stay unconfirmed
local SCAN_INFLIGHT    = 64     -- concurrent half-open sweep connects
local SCAN_CONN_TICKS  = 10     -- ~0.5 s per sweep connect
local PROBE_INFLIGHT   = 16     -- concurrent HTTP probes
local PROBE_TICKS      = 40     -- ~2 s: deadline for one discovery probe
local SIGNAL_MS        = 3000   -- data newer than this counts as live

local TAG = "[Cerise] "
local function L(fmt, ...)
  local ok, s = pcall(string.format, fmt, ...)
  if not ok then s = tostring(fmt) end
  Printf("%s", TAG .. s)
end

local function sget(f)
  local ok, v = pcall(f)
  if ok then return v end
  return nil
end

-- ============================================================
-- COLOURS
-- ============================================================
local C_ON    = "Global.SuccessText"
local C_ERR   = "Global.AlertText"
local C_PEND  = "Global.ErrorText"     -- orange: waiting for the device to confirm
local C_OFF   = "Global.Default"
local C_DEAD  = "Global.Background"
local C_TRANS = "Global.Transparent"
local C_IDLE  = "Global.ErrorText"

local function setup_colors()
  local cg = sget(function() return Root().ColorTheme.ColorGroups.Global end)
  if not cg then return end
  local function acq(rgba, fallback)
    local ok, c = pcall(function() return cg:Acquire() end)
    if not ok or not c then return fallback end
    pcall(function() c:Set("rgba", rgba) end)
    return c
  end
  C_ON   = acq("008000FF", C_ON)
  C_ERR  = acq("800000FF", C_ERR)
  C_DEAD = acq("181818FF", C_DEAD)
  C_IDLE = acq("6A5300FF", C_IDLE)
end

-- ============================================================
-- SMALL JSON DECODER (objects, arrays, strings, numbers, bools, null)
-- ============================================================
local json_decode
do
  local function skip(s, i)
    local _, e = s:find("^[ \n\r\t]*", i)
    return e + 1
  end
  local parse
  local esc = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
  local function pstring(s, i)            -- s:sub(i,i) == '"'
    local out, j = {}, i + 1
    while true do
      local c = s:sub(j, j)
      if c == "" then error("unterminated string") end
      if c == '"' then return table.concat(out), j + 1 end
      if c == "\\" then
        local n = s:sub(j + 1, j + 1)
        if n == "u" then
          local cp = tonumber(s:sub(j + 2, j + 5), 16) or 63
          out[#out + 1] = (cp < 128) and string.char(cp) or utf8.char(cp)
          j = j + 6
        else
          out[#out + 1] = esc[n] or n
          j = j + 2
        end
      else
        out[#out + 1] = c
        j = j + 1
      end
    end
  end
  parse = function(s, i)
    i = skip(s, i)
    local c = s:sub(i, i)
    if c == "{" then
      local t = {}
      i = skip(s, i + 1)
      if s:sub(i, i) == "}" then return t, i + 1 end
      while true do
        i = skip(s, i)
        if s:sub(i, i) ~= '"' then error("expected key at " .. i) end
        local k
        k, i = pstring(s, i)
        i = skip(s, i)
        if s:sub(i, i) ~= ":" then error("expected : at " .. i) end
        t[k], i = parse(s, i + 1)
        i = skip(s, i)
        local d = s:sub(i, i)
        if d == "}" then return t, i + 1 end
        if d ~= "," then error("expected , at " .. i) end
        i = i + 1
      end
    elseif c == "[" then
      local t = {}
      i = skip(s, i + 1)
      if s:sub(i, i) == "]" then return t, i + 1 end
      while true do
        t[#t + 1], i = parse(s, i)
        i = skip(s, i)
        local d = s:sub(i, i)
        if d == "]" then return t, i + 1 end
        if d ~= "," then error("expected , at " .. i) end
        i = i + 1
      end
    elseif c == '"' then
      return pstring(s, i)
    elseif s:sub(i, i + 3) == "true" then return true, i + 4
    elseif s:sub(i, i + 4) == "false" then return false, i + 5
    elseif s:sub(i, i + 3) == "null" then return nil, i + 4
    else
      local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
      if not num or num == "" then error("bad value at " .. i) end
      return tonumber(num), i + #num
    end
  end
  json_decode = function(s)
    if type(s) ~= "string" then return nil end
    local ok, v = pcall(parse, s, 1)
    if ok then return v end
    return nil
  end
end

-- ============================================================
-- IP HELPERS
-- ============================================================
local function ip_to_int(s)
  if type(s) ~= "string" then return nil end
  local a, b, c, d = s:match("^%s*(%d+)%.(%d+)%.(%d+)%.(%d+)%s*$")
  if not a then return nil end
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  if a > 255 or b > 255 or c > 255 or d > 255 then return nil end
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function int_to_ip(n)
  return string.format("%d.%d.%d.%d", (n >> 24) & 255, (n >> 16) & 255, (n >> 8) & 255, n & 255)
end

-- Normalise "192.168.000.088" (leading zeros) to "192.168.0.88".
local function norm_ip(s)
  local n = ip_to_int(s)
  return n and int_to_ip(n) or nil
end

-- Interfaces MA allows for DMX: { name, ip, mask }. Empty on some onPC setups.
local function list_interfaces()
  local out = {}
  local ifs = sget(function() return Root().Interfaces end)
  local n = ifs and sget(function() return ifs:Count() end) or 0
  for i = 1, n do
    local itf = sget(function() return ifs:Ptr(i) end)
    if itf and sget(function() return itf.AllowedForDMX end) ~= false then
      local name = sget(function() return itf.Name end) or ("If" .. i)
      local m = sget(function() return itf:Count() end) or 0
      for j = 1, m do
        local e  = sget(function() return itf:Ptr(j) end)
        local ip = e and sget(function() return e.IP end)
        if type(ip) == "string" and ip_to_int(ip) and ip ~= "0.0.0.0" and not ip:match("^127%.") then
          out[#out + 1] = { name = name, ip = ip, mask = sget(function() return e.Mask end) or "255.255.255.0" }
        end
      end
    end
  end
  return out
end

-- ============================================================
-- NON-BLOCKING HTTP
-- A request is a small state machine advanced once per tick: it never waits on
-- the network, so the console stays responsive even if a device vanishes.
-- ============================================================
local function http_new(ip, method, path, body, sock, max_ticks)
  local req = {
    ip = ip, state = "connect", buf = {}, ticks = 0, sock = sock, max_ticks = max_ticks or REQ_TICKS,
    data = string.format("%s %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n", method, path, ip),
  }
  if body then
    req.data = req.data .. "Content-Type: application/x-www-form-urlencoded; charset=UTF-8\r\n" ..
               "X-Requested-With: XMLHttpRequest\r\n" ..
               "Content-Length: " .. #body .. "\r\n\r\n" .. body
  else
    req.data = req.data .. "\r\n"
  end
  req.sent = 0
  if not sock then
    if not socket_lib then req.state = "fail"; req.err = "no socket library"; return req end
    local s = socket_lib.tcp()
    if not s then req.state = "fail"; req.err = "tcp() failed"; return req end
    s:settimeout(0)
    pcall(function() s:connect(ip, 80) end)
    req.sock = s
  else
    req.state = "send"
  end
  return req
end

local function http_close(req)
  if req and req.sock then pcall(function() req.sock:close() end); req.sock = nil end
end

local function http_finish(req)
  local raw = table.concat(req.buf)
  local status = tonumber(raw:match("^HTTP/%d%.%d%s+(%d+)"))
  local hdr_end = raw:find("\r\n\r\n", 1, true)
  req.status = status
  req.body = hdr_end and raw:sub(hdr_end + 4) or ""
  req.state = (status == 200) and "done" or "fail"
  if req.state == "fail" then req.err = "HTTP " .. tostring(status) end
  http_close(req)
end

-- Returns true when the request has finished (req.state = "done" | "fail").
local function http_step(req)
  if req.state == "done" or req.state == "fail" then return true end
  req.ticks = req.ticks + 1
  if req.ticks > req.max_ticks then
    req.err = "timeout (" .. req.state .. ")"; req.state = "fail"; http_close(req); return true
  end
  local s = req.sock
  if req.state == "connect" then
    local ok, peer = pcall(function() return s:getpeername() end)
    if ok and peer then req.state = "send" else return false end
  end
  if req.state == "send" then
    local i, e, partial = s:send(req.data, req.sent + 1)
    local n = i or partial or req.sent
    req.sent = n
    if e and e ~= "timeout" then req.state = "fail"; req.err = "send: " .. e; http_close(req); return true end
    if req.sent >= #req.data then req.state = "recv" else return false end
  end
  if req.state == "recv" then
    for _ = 1, 16 do
      local chunk, e, partial = s:receive(8192)
      local got = chunk or partial
      if got and #got > 0 then req.buf[#req.buf + 1] = got end
      if e == "closed" then http_finish(req); return true end
      if e == "timeout" or not chunk then break end
    end
    -- Finish early once Content-Length is satisfied (some servers keep the socket open).
    local raw = table.concat(req.buf)
    local he = raw:find("\r\n\r\n", 1, true)
    if he then
      local cl = tonumber(raw:sub(1, he):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
      if cl and #raw - (he + 3) >= cl then req.buf = { raw }; http_finish(req); return true end
    end
  end
  return false
end


-- encodeURIComponent-style query encoding
local function qenc(v)
  v = tostring(v)
  v = v:gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", c:byte()) end)
  return v
end

-- ============================================================
-- BASE64 (output source metadata)
-- ============================================================
local B64 = {}
do
  local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  for i = 1, 64 do B64[chars:byte(i)] = i - 1 end
end
local function b64dec(s)
  if type(s) ~= "string" then return "" end
  local out, bits, n = {}, 0, 0
  for i = 1, #s do
    local v = B64[s:byte(i)]
    if v then
      bits = (bits << 6) | v; n = n + 6
      if n >= 8 then
        n = n - 8
        out[#out + 1] = string.char((bits >> n) & 0xFF)
      end
    end
  end
  return table.concat(out)
end

-- Source metadata: prio u8, proto u8, port u16le, ip[4], lastUpdate u32le (ms), cid[16]
local PROTO_SRC = { [0] = "Web", [1] = "Art-Net", [2] = "sACN", [3] = "Web" }
local function parse_meta(s)
  local b = b64dec(s)
  if #b < 12 then return nil end
  local last = string.unpack("<I4", b, 9)
  if last == 0 then return nil end
  return {
    proto = PROTO_SRC[b:byte(2)] or "?",
    ip = string.format("%d.%d.%d.%d", b:byte(5), b:byte(6), b:byte(7), b:byte(8)),
    last = last,
  }
end

-- ============================================================
-- PERSISTENCE (device list only; settings always come from the device)
-- ============================================================
local function cfg_path()
  local ok, rdir = false, nil
  if type(GetPath) == "function" then ok, rdir = pcall(GetPath, "resource") end
  local base = (ok and type(rdir) == "string" and rdir) or "."
  return base .. "/cerise_devices.lua"
end

local function save_devices(devs)
  local t = { "return {\n" }
  for _, d in ipairs(devs) do
    t[#t + 1] = string.format("  { ip=%q, name=%q },\n", d.ip, d.name or d.ip)
  end
  t[#t + 1] = "}\n"
  local f, e = io.open(cfg_path(), "w")
  if not f then L("cannot save device list: %s", tostring(e)); return end
  f:write(table.concat(t)); f:close()
end

local function new_device(ip, name)
  return {
    ip = ip, name = name or ip, online = false, fails = 0,
    ov = nil, q = {}, req = nil, since = 10000, pending = {},
  }
end

local function load_devices()
  local f = io.open(cfg_path(), "r")
  if not f then return {} end
  local src = f:read("*a"); f:close()
  local fn = load(src, "cerise_devices", "t", {})
  local ok, data = pcall(fn or function() return nil end)
  local out = {}
  if ok and type(data) == "table" then
    for _, r in ipairs(data) do
      if type(r) == "table" and norm_ip(r.ip) then out[#out + 1] = new_device(norm_ip(r.ip), r.name) end
    end
  end
  L("loaded %d device(s) from %s", #out, cfg_path())
  return out
end

-- ============================================================
-- CERISE MODEL HELPERS
-- ============================================================
local LETTERS = { "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L" }
local MERGE_NAMES = { [0] = "LTP", [1] = "HTP", [2] = "Prio" }
local POWER_NAMES = { [2] = "100 mW", [3] = "40 mW", [4] = "13 mW", [5] = "3 mW" }
local POWER_ORDER = { "100 mW", "40 mW", "13 mW", "3 mW" }
local POWER_VAL   = { ["100 mW"] = 2, ["40 mW"] = 3, ["13 mW"] = 4, ["3 mW"] = 5 }

-- "07 02 08 07 02 08 01 05" -> "72872815"; "" when unset ("ff ff ...") or unreadable.
local function lkey_decode(s)
  if type(s) ~= "string" then return "" end
  local out = {}
  for b in s:gmatch("%x+") do
    local d = tonumber(b, 16)
    if not d or d > 9 then return "" end
    out[#out + 1] = tostring(d)
  end
  if #out ~= 8 then return "" end
  return table.concat(out)
end

-- Output i (1-based) -> { patch, port, radio (bool), slot, lkey }
local function outputs(dev)
  local ov = dev.ov
  if not ov or type(ov.patch) ~= "table" then return {} end
  local list = {}
  for i, p in ipairs(ov.patch) do
    if type(p) == "table" then
      local port = (ov.ports or {})[i] or {}
      list[#list + 1] = {
        idx = i - 1, patch = p, port = port,
        radio = (port.type == "crmx") and i <= (tonumber(ov.numTimoTwoMax) or 0),
        slot = (ov.slots or {})[i],
        letter = LETTERS[i] or tostring(i),
        lkey = lkey_decode((ov.lkeys or {})[i]),
      }
    end
  end
  return list
end

-- Newest live source of an output: { proto, ip, age_ms } or nil.
local function output_signal(dev, o)
  local now = tonumber(dev.ov and dev.ov.curTimeMs)
  if not now then return nil end
  local best
  for _, k in ipairs({ "mS0", "mS1" }) do
    local m = parse_meta(o.patch[k])
    if m and (not best or m.last > best.last) then best = m end
  end
  if not best then return nil end
  best.age = now - best.last
  return best
end

local function is_live(dev, o)
  local s = output_signal(dev, o)
  return s ~= nil and s.age >= 0 and s.age < SIGNAL_MS
end

-- ============================================================
-- DEVICE NETWORK QUEUE (one request at a time per device)
-- ============================================================
local dash, app       -- forward

local function enqueue(dev, path, on_done, kind)
  dev.q[#dev.q + 1] = { path = path, cb = on_done, kind = kind or "read" }
end

local function check_pending(dev)
  local outs = outputs(dev)
  for idx, pend in pairs(dev.pending) do
    local o = outs[idx + 1]
    if o then
      local match = true
      for k, v in pairs(pend.want) do
        local have = (pend.where == "port") and o.port[k] or (pend.where == "lkey") and o.lkey or o.patch[k]
        if tostring(have) ~= tostring(v) then match = false end
      end
      if match then dev.pending[idx] = nil; L("%s output %s confirmed by device", dev.name, o.letter) end
    end
  end
end

local function on_overview(dev, req)
  local t = json_decode(req.body)
  if type(t) == "table" and type(t.patch) == "table" then
    dev.ov = t
    if (dev.name == dev.ip or dev.name == "") and t.boardName and t.boardName ~= "" then
      dev.name = t.boardName; dash.list_dirty = true
    end
    check_pending(dev)
    dash.dirty = true
  end
end

local function poll(dev)
  enqueue(dev, "/overview/get.json", on_overview)
end

local function set_online(dev, on)
  if dev.online ~= on then
    dev.online = on
    L("%s (%s) is %s", dev.name, dev.ip, on and "ONLINE" or "OFFLINE")
    dash.dirty = true; dash.list_dirty = true
  end
end

local function dev_tick(dev, is_sel)
  dev.since = dev.since + 1
  for idx, pend in pairs(dev.pending) do
    pend.ticks = pend.ticks + 1
    if pend.ticks > PENDING_TICKS then
      dev.pending[idx] = nil
      dash.dirty = true
      app.warn = { title = "Not confirmed",
                   msg = string.format("%s did not confirm the change on output %s.\nThe display shows what the device reports.",
                                       dev.name, LETTERS[idx + 1] or "?") }
    end
  end
  if dev.req then
    if http_step(dev.req) then
      local req, job = dev.req, dev.job
      dev.req, dev.job = nil, nil
      if req.state == "done" then
        dev.fails = 0
        set_online(dev, true)
        if job.cb then pcall(job.cb, dev, req) end
      else
        dev.fails = dev.fails + 1
        L("%s GET %s failed: %s", dev.ip, job.path, tostring(req.err))
        if job.kind == "write" then
          app.warn = { title = "Write failed", msg = string.format("%s %s\n%s", dev.ip, job.path, tostring(req.err)) }
        end
        if dev.fails >= FAILS_OFFLINE then set_online(dev, false) end
        local keep = {}
        for _, j in ipairs(dev.q) do if j.kind == "write" then keep[#keep + 1] = j end end
        dev.q = keep
      end
    end
    return
  end
  if #dev.q > 0 then
    local job = table.remove(dev.q, 1)
    dev.job = job
    dev.req = http_new(dev.ip, "GET", job.path, nil, nil)
    return
  end
  local every = is_sel and POLL_SEL_TICKS or POLL_OTHER_TICKS
  if dev.since >= every then
    dev.since = 0
    poll(dev)
  end
end

local function write(dev, idx, path, want, where)
  L("%s output %s write: %s", dev.name, LETTERS[idx + 1] or "?", path)
  dev.pending[idx] = { want = want, where = where or "patch", ticks = 0 }
  enqueue(dev, path, nil, "write")
  enqueue(dev, "/overview/get.json", on_overview)
  dev.since = 0
  dash.dirty = true
end

-- Universe and merge mode go together, exactly as the web app's slot editor sends them.
local function write_patch(dev, o, sacn, mmode)
  local p = o.patch
  local an = tonumber(p.artNetInput) or 0
  if sacn <= 32768 then an = sacn - 1 end
  local net, sub, uni = (an >> 8) & 127, (an >> 4) & 15, an & 15
  local i = o.idx
  local path = string.format("/config/set.json?ArtNetNetSlot%d=%d&ArtNetSubNetSlot%d=%d&ArtNetUniverseSlot%d=%d&SacnUniverseSlot%d=%d&MergeModeSlot%d=%d",
    i, net, i, sub, i, uni, i, sacn, i, mmode)
  if o.slot and o.slot.exist and o.slot.universeColor then
    path = path .. string.format("&UniverseColor%d=%s", i, qenc(o.slot.universeColor))
  end
  write(dev, i, path, { sacnInput = sacn, artNetInput = an, mMode = mmode }, "patch")
end

-- enabled = "Enable radio", boot = "Enable radio on boot-up" (independent, as in the web page)
local function write_radio(dev, o, power, enabled, boot)
  local path = string.format("/timotwo/txpower/set.json?slot=%d&power=%d&radioEnabled=%s&radioEnabledPersistent=%s",
    o.idx, power, enabled and "1" or "0", boot and "1" or "0")
  write(dev, o.idx, path, { txPower = power, radioEnabled = enabled, radioEnabledPersist = boot }, "port")
end

local function write_lkey(dev, o, key)
  write(dev, o.idx, "/timotwo/writeLinkingKey.json?slot=" .. o.idx .. "&key=" .. key, { lkey = key }, "lkey")
end

-- Same rules as the Cerise web page. Returns error, warning.
local function lkey_check(dev, o, key)
  if not key:match("^%d%d%d%d%d%d%d%d$") then return "Use exactly 8 digits." end
  if key:find("0000", 1, true) then return "Contains 0000, which breaks CRMX linking." end
  for _, other in ipairs(outputs(dev)) do
    if other.idx ~= o.idx and other.radio and other.lkey == key then
      return "Already used on output " .. other.letter .. "."
    end
  end
  if key:match("^(%d)%1%1%1%1%1%1%1$") or key == "01234567" or key == "12345678"
     or key == "87654321" or key == "98765432" then
    return nil, "Valid, but easy to guess."
  end
  return nil
end

-- ============================================================
-- DISCOVERY (port-80 sweep; probe = GET /overview/get.json)
-- ============================================================
local function scan_hosts()
  local seen, hosts, seeds = {}, {}, {}
  local self_ip = {}
  for _, itf in ipairs(list_interfaces()) do seeds[#seeds + 1] = itf.ip; self_ip[itf.ip] = true end
  for _, d in ipairs(dash.devices) do seeds[#seeds + 1] = d.ip end
  if socket_lib and socket_lib.dns then
    local h = sget(function() return socket_lib.dns.gethostname() end)
    local ip = h and sget(function() return socket_lib.dns.toip(h) end)
    if ip and ip_to_int(ip) and not ip:match("^127%.") then seeds[#seeds + 1] = ip end
  end
  for _, s in ipairs(seeds) do
    local base = ip_to_int(s) & 0xFFFFFF00
    for h = 1, 254 do
      local ip = int_to_ip(base + h)
      if not seen[ip] and not self_ip[ip] then seen[ip] = true; hosts[#hosts + 1] = ip end
    end
  end
  return hosts
end

local function scan_start()
  if not socket_lib then app.warn = { title = "No network", msg = "require('socket') failed on this console." }; return end
  local hosts = scan_hosts()
  app.scan = { hosts = hosts, next_host = 1, total = #hosts, conns = {}, probes = {}, probe_q = {},
               queued = {}, found = {}, ticks = 0 }
  L("scan: sweeping %d host(s) on port 80", #hosts)
  dash.dirty = true
end

local function scan_close(sc)
  for _, c in ipairs(sc.conns) do pcall(function() c.sock:close() end) end
  for _, p in ipairs(sc.probes) do http_close(p) end
  for _, p in ipairs(sc.probe_q) do if p.sock then pcall(function() p.sock:close() end) end end
  sc.conns, sc.probes, sc.probe_q = {}, {}, {}
end

local function scan_tick()
  local sc = app.scan
  if not sc then return end
  sc.ticks = sc.ticks + 1
  while #sc.conns < SCAN_INFLIGHT and sc.next_host <= sc.total do
    local ip = sc.hosts[sc.next_host]; sc.next_host = sc.next_host + 1
    local s = socket_lib.tcp()
    if s then
      s:settimeout(0)
      pcall(function() s:connect(ip, 80) end)
      sc.conns[#sc.conns + 1] = { ip = ip, sock = s, ticks = 0 }
    end
  end
  local keep = {}
  for _, c in ipairs(sc.conns) do
    c.ticks = c.ticks + 1
    local ok, peer = pcall(function() return c.sock:getpeername() end)
    if ok and peer then
      if not sc.queued[c.ip] then sc.queued[c.ip] = true; sc.probe_q[#sc.probe_q + 1] = { ip = c.ip, sock = c.sock }
      else pcall(function() c.sock:close() end) end
    elseif c.ticks > SCAN_CONN_TICKS then
      pcall(function() c.sock:close() end)
    else
      keep[#keep + 1] = c
    end
  end
  sc.conns = keep
  while #sc.probes < PROBE_INFLIGHT and #sc.probe_q > 0 do
    local p = table.remove(sc.probe_q, 1)
    sc.probes[#sc.probes + 1] = http_new(p.ip, "GET", "/overview/get.json", nil, p.sock, PROBE_TICKS)
  end
  local pk = {}
  for _, r in ipairs(sc.probes) do
    if http_step(r) then
      if r.state == "done" then
        local t = json_decode(r.body)
        local pn = type(t) == "table" and tostring(t.productName or "") or ""
        if pn:lower():find("cerise") then
          sc.found[#sc.found + 1] = { ip = r.ip, name = (t.boardName ~= "" and t.boardName) or pn, ov = t }
          L("scan: found %s '%s' at %s", pn, tostring(t.boardName), r.ip)
        end
      end
    else
      pk[#pk + 1] = r
    end
  end
  sc.probes = pk
  local pct = sc.total > 0 and math.floor((sc.next_host - 1) * 100 / sc.total) or 100
  if #sc.probes > 0 or #sc.probe_q > 0 then pct = math.min(pct, 99) end
  if pct ~= sc.pct then sc.pct = pct; dash.scan_dirty = true end
  if sc.next_host > sc.total and #sc.conns == 0 and #sc.probes == 0 and #sc.probe_q == 0 then
    scan_close(sc)
    local added = 0
    for _, f in ipairs(sc.found) do
      local have = false
      for _, d in ipairs(dash.devices) do if d.ip == f.ip then have = true end end
      if not have then
        local d = new_device(f.ip, f.name)
        d.ov = f.ov
        dash.devices[#dash.devices + 1] = d
        added = added + 1
      end
    end
    if added > 0 then save_devices(dash.devices) end
    L("scan: done - %d Cerise(s), %d new", #sc.found, added)
    app.scan = nil
    app.warn = { title = "Discover", msg = string.format("Found %d Cerise(s), %d new.", #sc.found, added) }
    dash.list_dirty = true; dash.dirty = true; dash.scan_dirty = true
    if dash.sel == 0 and #dash.devices > 0 then dash.sel = 1 end
  end
end

local function scan_cancel()
  if app.scan then scan_close(app.scan); app.scan = nil; L("scan: cancelled") end
  dash.scan_dirty = true
end

-- ============================================================
-- LAYOUT
-- ============================================================
local WIN_W, WIN_H = 1000, 626
local INNER_H = WIN_H - 60
local BTN_H, LBL_H = 40, 26
local LEFT_W = 168
local RX = 200                 -- right panel x
local RW = WIN_W - RX - 50     -- right panel width (750); 50 px clears the DialogFrame padding
local SB_DISC_Y = INNER_H - 30 - BTN_H
local SB_ADD_Y  = SB_DISC_Y - BTN_H - 8
local LIST_Y    = 10
local DEV_ROW   = 46
local DEV_PER_PAGE = math.floor((SB_ADD_Y - 8 - LIST_Y) / DEV_ROW)

-- table columns (x relative to RX)
local COLS = {
  { key = "out",    title = "Output",   x = 0,   w = 70  },
  { key = "univ",   title = "Universe", x = 74,  w = 74  },
  { key = "art",    title = "Art-Net",  x = 152, w = 70  },
  { key = "merge",  title = "Merge",    x = 226, w = 60  },
  { key = "radio",  title = "Radio",    x = 290, w = 56  },
  { key = "boot",   title = "On Boot",  x = 350, w = 66  },
  { key = "power",  title = "Power",    x = 420, w = 76  },
  { key = "lkey",   title = "Link Key", x = 500, w = 92  },
  { key = "link",   title = "",         x = 596, w = 70  },
  { key = "unlink", title = "",         x = 670, w = 70  },
}
local EDITABLE = { univ = true, merge = true, radio = true, boot = true, power = true, lkey = true, link = true, unlink = true }
local TABLE_Y = 132

dash = {
  devices = {}, sel = 0, page = 0,
  base = nil, left = nil, right = nil,
  act_of = {}, cells = {},
  dirty = false, list_dirty = false, scan_dirty = false,
}
app = { done = false, actions = {}, scan = nil, warn = nil }

local function add(parent, class, cfg)
  local child
  local ok, e = pcall(function()
    child = parent:Append(class)
    if cfg then cfg(child) end
  end)
  if not ok then L("append %s failed: %s", class, tostring(e)) end
  return child
end

local function label(host, x, y, w, h, text, color, bg)
  return add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = x, y, w, h or LBL_H
    o.Text = text or ""
    pcall(function() o.BackColor = bg or C_TRANS; o.Interactive = false end)
    if color then pcall(function() o.TextColor = color end) end
  end)
end

local function button(host, x, y, w, h, text, action, bg)
  local b = add(host, "Button", function(o)
    o.X, o.Y, o.W, o.H = x, y, w, h or BTN_H
    o.Text = text or ""
    o.PluginComponent = my_handle
    o.Clicked = "OnAction"
    if bg then pcall(function() o.BackColor = bg end) end
  end)
  if b and action then dash.act_of[tostring(b)] = action end
  return b
end

local function set_cell(o, text, bg, fg)
  if not o then return end
  pcall(function()
    if o.Text ~= text then o.Text = text end
    o.BackColor = bg or C_OFF
    o.TextColor = fg or "Global.Text"
  end)
end

-- ---------- left panel ----------
local function build_left()
  local lh = dash.left
  if not lh then return end
  pcall(function() lh:ClearUIChildren() end)
  local n = #dash.devices
  local pages = math.max(1, math.ceil(n / DEV_PER_PAGE))
  dash.page = math.min(math.max(0, dash.page), pages - 1)
  local first = dash.page * DEV_PER_PAGE + 1
  local last = math.min(n, first + DEV_PER_PAGE - 1)
  for i = first, last do
    local d = dash.devices[i]
    local y = LIST_Y + (i - first) * DEV_ROW
    label(lh, 12, y, 8, BTN_H, "", nil, d.online and C_ON or C_ERR)
    local b = button(lh, 24, y, LEFT_W - 12, BTN_H, d.name .. "\n" .. d.ip, { kind = "select", i = i },
                     i == dash.sel and C_OFF or C_DEAD)
    if b and not d.online then pcall(function() b.TextColor = "Global.LabelText" end) end
  end
  if pages > 1 then
    local py = SB_ADD_Y - BTN_H - 8
    button(lh, 12, py, 54, BTN_H, "<", { kind = "page", d = -1 })
    label(lh, 66, py + 7, 60, LBL_H, string.format("%d/%d", dash.page + 1, pages))
    button(lh, 126, py, 54, BTN_H, ">", { kind = "page", d = 1 })
  end
  dash.list_dirty = false
end

local function scan_text()
  local sc = app.scan
  if sc then return string.format("Scanning %d%%  (tap to stop)", sc.pct or 0) end
  return "Discover"
end

local function update_scan_button()
  if dash.scan_btn then pcall(function() dash.scan_btn.Text = scan_text() end) end
  if dash.scan_fill then
    local pct = app.scan and (app.scan.pct or 0) or 0
    pcall(function() dash.scan_fill.W = math.max(0, math.floor(pct / 100 * LEFT_W)) end)
  end
  dash.scan_dirty = false
end

-- ---------- right panel ----------
-- Returns { key = { text, bg, fg } } for one output row.
local function row_cells(dev, o)
  local p, port = o.patch, o.port
  local pend = dev.pending[o.idx]
  local c = {}
  c.out = { o.letter .. "  " .. (o.radio and "CRMX" or "Wired") }
  c.univ = { tostring(p.sacnInput or "?") }
  local an = tonumber(p.artNetInput) or 0
  c.art = { string.format("%d:%d:%d", (an >> 8) & 127, (an >> 4) & 15, an & 15), C_DEAD }
  c.merge = { MERGE_NAMES[tonumber(p.mMode)] or tostring(p.mMode) }
  if o.radio then
    c.radio = { port.radioEnabled and "On" or "Off", port.radioEnabled and C_ON or C_OFF }
    c.boot = { port.radioEnabledPersist and "On" or "Off", port.radioEnabledPersist and C_ON or C_OFF }
    c.power = { POWER_NAMES[tonumber(port.txPower)] or tostring(port.txPower) }
    c.lkey   = { o.lkey ~= "" and o.lkey or "None" }
    c.link   = { "Link" }
    c.unlink = { "Unlink" }
  else
    c.radio = { "-", C_DEAD }; c.boot = { "-", C_DEAD }; c.power = { "-", C_DEAD }; c.lkey = { "", C_TRANS }
    c.link = { "", C_TRANS }; c.unlink = { "", C_TRANS }
  end
  if pend then
    local map = { sacnInput = "univ", mMode = "merge", txPower = "power", radioEnabled = "radio", radioEnabledPersist = "boot", lkey = "lkey" }
    for k in pairs(pend.want) do
      local key = map[k]
      if key then c[key][2] = C_PEND; c[key][3] = "Global.Background" end
    end
  end
  return c
end

local function header_text(dev)
  local ov = dev.ov or {}
  local parts = { dev.ip }
  if ov.productName then table.insert(parts, 1, ov.productName) end
  if ov.version then parts[#parts + 1] = "FW " .. ov.version end
  local e0 = ov.net and ov.net.e0
  if e0 and e0.mac then parts[#parts + 1] = e0.mac end
  return table.concat(parts, "   |   ")
end

local function editable(key, v)
  return EDITABLE[key] and v[2] ~= C_DEAD and v[1] ~= ""
end

local function build_right()
  local rh = dash.right
  if not rh then return end
  pcall(function() rh:ClearUIChildren() end)
  dash.cells = {}
  local dev = dash.devices[dash.sel]
  if not dev then
    label(rh, RX, 200, RW, LBL_H, "No Cerise yet - tap Discover, or + to add one by IP.", "Global.LabelText")
    dash.shape = nil
    return
  end
  dash.hdr_name = label(rh, RX, 10, RW - 150, 32, dev.name)
  dash.hdr_state = label(rh, RX + RW - 140, 10, 140, 32, dev.online and "ONLINE" or "OFFLINE", nil,
                         dev.online and C_ON or C_ERR)
  dash.hdr_info = label(rh, RX, 46, RW, LBL_H, header_text(dev), "Global.LabelText")
  local bw = math.floor((RW - 3 * 8) / 4)
  button(rh, RX,                  80, bw, BTN_H, "Fill Universes...", { kind = "fill" })
  button(rh, RX + (bw + 8),       80, bw, BTN_H, "Rename",            { kind = "rename" })
  button(rh, RX + 2 * (bw + 8),   80, bw, BTN_H, "Change IP...",      { kind = "ip" })
  button(rh, RX + 3 * (bw + 8),   80, bw, BTN_H, "Refresh",           { kind = "refresh" })
  for _, col in ipairs(COLS) do
    label(rh, RX + col.x, TABLE_Y, col.w, LBL_H, col.title, "Global.LabelText")
  end
  local outs = outputs(dev)
  local n = #outs
  if n == 0 then
    label(rh, RX, TABLE_Y + 40, RW, LBL_H,
          dev.online and "Reading outputs..." or "Waiting for the device to answer on " .. dev.ip .. " ...",
          "Global.LabelText")
    dash.shape = dev.ip .. "|0"
    return
  end
  local avail = INNER_H - 30 - (TABLE_Y + 32)
  local row = math.min(BTN_H + 6, math.floor(avail / n))
  local h = math.max(24, row - 6)
  for r, o in ipairs(outs) do
    local y = TABLE_Y + 32 + (r - 1) * row
    local c = row_cells(dev, o)
    local cells = {}
    for _, col in ipairs(COLS) do
      local v = c[col.key]
      local ed = editable(col.key, v)
      local obj
      if ed then
        obj = button(rh, RX + col.x, y, col.w, h, v[1], { kind = col.key, idx = o.idx }, v[2] or C_OFF)
      else
        obj = label(rh, RX + col.x, y, col.w, h, v[1], nil, v[2] or C_DEAD)
      end
      set_cell(obj, v[1], v[2] or (ed and C_OFF or C_DEAD), v[3])
      cells[col.key] = { obj = obj, editable = ed }
    end
    dash.cells[r] = cells
  end
  dash.shape = dev.ip .. "|" .. n
end

local function refresh_right()
  local dev = dash.devices[dash.sel]
  local outs = dev and outputs(dev) or {}
  local shape = dev and (dev.ip .. "|" .. #outs) or nil
  if shape ~= dash.shape then build_right(); dash.dirty = false; return end
  if not dev then dash.dirty = false; return end
  pcall(function()
    dash.hdr_name.Text = dev.name
    dash.hdr_state.Text = dev.online and "ONLINE" or "OFFLINE"
    dash.hdr_state.BackColor = dev.online and C_ON or C_ERR
    dash.hdr_info.Text = header_text(dev)
  end)
  for r, o in ipairs(outs) do
    local c, cells = row_cells(dev, o), dash.cells[r]
    if cells then
      for _, col in ipairs(COLS) do
        local v, cell = c[col.key], cells[col.key]
        if editable(col.key, v) ~= cell.editable then build_right(); dash.dirty = false; return end
        set_cell(cell.obj, v[1], v[2] or (cell.editable and C_OFF or C_DEAD), v[3])
      end
    end
  end
  dash.dirty = false
end

local function base_alive()
  local ok, v = pcall(function() return dash.base.W end)
  return ok and v ~= nil
end

local function build(display)
  local overlay = display.ScreenOverlay
  if not overlay then L("no ScreenOverlay"); return false end
  pcall(function() overlay:ClearUIChildren() end)
  dash.act_of = {}
  local base = overlay:Append("BaseInput")
  if not base then return false end
  dash.base = base
  base.W, base.H = WIN_W, WIN_H
  pcall(function() base.Columns = 1; base.Rows = 2 end)
  pcall(function() base[1][1].SizePolicy = "Fixed"; base[1][1].Size = "60" end)
  pcall(function() base[1][2].SizePolicy = "Stretch" end)
  pcall(function() base.AutoClose = false; base.AlignmentH = "Center"; base.AlignmentV = "Center" end)
  add(base, "TitleBar", function(tb)
    tb.Anchors = "0,0"
    pcall(function() tb.Columns = 2; tb.Rows = 1 end)
    pcall(function() tb[2][2].SizePolicy = "Fixed"; tb[2][2].Size = "50" end)
    local t = tb:Append("TitleButton")
    pcall(function() t.Anchors = "0,0" end)
    t.Text = "Cerise Monitor"
    local x = tb:Append("CloseButton")
    pcall(function() x.Anchors = "1,0" end)
  end)
  local frame = add(base, "DialogFrame", function(f)
    pcall(function() f.Anchors = "0,1"; f.W = "100%"; f.H = "100%" end)
  end)
  local host = frame or base

  dash.left = add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 0, 0, RX - 10, INNER_H
    pcall(function() o.BackColor = C_TRANS; o.Interactive = false end)
  end)
  local half = math.floor((LEFT_W - 4) / 2)
  button(host, 12, SB_ADD_Y, half, BTN_H, "", { kind = "remove" })
  add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 12 + math.floor((half - 28) / 2), SB_ADD_Y + 6, 28, 28
    pcall(function() o.BackColor = C_ERR; o.Texture = "minus"; o.Interactive = false end)
  end)
  button(host, 12 + half + 4, SB_ADD_Y, half, BTN_H, "", { kind = "add" })
  add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 12 + half + 4 + math.floor((half - 28) / 2), SB_ADD_Y + 6, 28, 28
    pcall(function() o.BackColor = C_ON; o.Texture = "plus"; o.Interactive = false end)
  end)
  label(host, 12, SB_DISC_Y, LEFT_W, BTN_H, "", nil, C_OFF)
  dash.scan_fill = label(host, 12, SB_DISC_Y, 0, BTN_H, "", nil, C_ON)
  dash.scan_btn = button(host, 12, SB_DISC_Y, LEFT_W, BTN_H, scan_text(), { kind = "scan" }, C_TRANS)

  dash.right = add(host, "UIObject", function(o)
    o.X, o.Y, o.W, o.H = 0, 0, WIN_W, INNER_H
    pcall(function() o.BackColor = C_TRANS; o.Interactive = false end)
  end)
  build_left()
  build_right()
  update_scan_button()
  pcall(function() base:WaitInit() end)
  return true
end

-- ============================================================
-- SIGNALS
-- ============================================================
signalTable.OnAction = function(caller)
  local a = dash.act_of[tostring(caller)]
  if a then app.actions[#app.actions + 1] = a end
end

-- ============================================================
-- ACTIONS
-- ============================================================
local function popup(display, title, items)
  local ok, idx, val = pcall(PopupInput, { title = title, caller = display, items = items })
  if not ok then L("PopupInput failed: %s", tostring(idx)); return nil end
  if type(val) == "string" and val ~= "" then return val end
  if type(idx) == "number" then return items[idx] end
  return nil
end

local function confirm(title, msg)
  if type(Confirm) == "function" then return Confirm(title, msg) end
  return true
end

-- Outputs that are carrying data need an explicit yes before anything changes.
local function ok_to_touch(dev, o, what)
  if not is_live(dev, o) then return true end
  return confirm("Output " .. o.letter .. " is live",
    string.format("Output %s on %s is receiving data right now.\nChange its %s anyway?", o.letter, dev.name, what))
end

local function do_action(display, a)
  local k = a.kind
  if k == "select" then
    dash.sel = a.i; dash.devices[a.i].since = 10000
    build_left(); build_right(); return
  elseif k == "page" then
    dash.page = dash.page + a.d; build_left(); return
  elseif k == "scan" then
    if app.scan then scan_cancel() else scan_start() end
    update_scan_button(); return
  elseif k == "add" then
    local res = TextInput("Add Cerise by IP address", "192.168.0.")
    local ip = norm_ip(res)
    if not ip then if res and res ~= "" then app.warn = { title = "Add", msg = "Not a valid IP: " .. res } end; return end
    for i, d in ipairs(dash.devices) do if d.ip == ip then dash.sel = i; build_left(); build_right(); return end end
    dash.devices[#dash.devices + 1] = new_device(ip)
    dash.sel = #dash.devices
    save_devices(dash.devices)
    build_left(); build_right(); return
  elseif k == "remove" then
    local d = dash.devices[dash.sel]
    if not d then return end
    if not confirm("Remove device", "Remove " .. d.name .. " (" .. d.ip .. ") from this list?\nThe device itself is not changed.") then return end
    if d.req then http_close(d.req) end
    table.remove(dash.devices, dash.sel)
    dash.sel = math.min(dash.sel, #dash.devices)
    save_devices(dash.devices)
    build_left(); build_right(); return
  end

  local dev = dash.devices[dash.sel]
  if not dev then return end
  if k == "refresh" then
    dev.since = 0; poll(dev); return
  elseif k == "rename" then
    local res = TextInput("List name for " .. dev.ip, dev.name)
    if res and res ~= "" then dev.name = res; save_devices(dash.devices); build_left(); dash.dirty = true end
    return
  elseif k == "ip" then
    local res = TextInput("Device IP (list only - set the device's own IP in its web page)", dev.ip)
    local ip = norm_ip(res)
    if ip and ip ~= dev.ip then
      if dev.req then http_close(dev.req); dev.req = nil end
      dev.ip = ip; dev.online = false; dev.ov = nil; dev.q = {}; dev.since = 10000
      save_devices(dash.devices); build_left(); build_right()
    end
    return
  end

  if not dev.online or not dev.ov then
    app.warn = { title = "Offline", msg = dev.name .. " is not answering - can't change outputs." }
    return
  end
  local outs = outputs(dev)

  if k == "fill" then
    local res = TextInput("Start sACN universe for outputs A-" .. (LETTERS[#outs] or "?") ..
                          " (consecutive; live outputs are skipped)", tostring(outs[1] and outs[1].patch.sacnInput or 1))
    local start = tonumber(res)
    if not start then return end
    start = math.floor(start)
    if start < 1 or start + #outs - 1 > 63999 then
      app.warn = { title = "Fill", msg = "Universes must stay within 1-63999." }; return
    end
    local skipped = {}
    for n, o in ipairs(outs) do
      local u = start + n - 1
      if is_live(dev, o) then
        skipped[#skipped + 1] = o.letter
      elseif u ~= tonumber(o.patch.sacnInput) then
        write_patch(dev, o, u, tonumber(o.patch.mMode) or 1)
      end
    end
    if #skipped > 0 then
      app.warn = { title = "Fill", msg = "Skipped live output(s): " .. table.concat(skipped, ", ") ..
                   "\nChange those one at a time if you really mean to." }
    end
    return
  end

  local o = outs[(a.idx or -1) + 1]
  if not o then return end
  local p, port = o.patch, o.port

  if k == "univ" then
    local cur = tonumber(p.sacnInput) or 1
    local res = TextInput(string.format("%s  Output %s  sACN universe (1-63999, Art-Net = sACN - 1)", dev.name, o.letter), tostring(cur))
    local u = tonumber(res)
    if not u then return end
    u = math.floor(u)
    if u < 1 or u > 63999 then app.warn = { title = "Universe", msg = u .. " is out of range (1-63999)." }; return end
    if u == cur or not ok_to_touch(dev, o, "universe") then return end
    write_patch(dev, o, u, tonumber(p.mMode) or 1)
  elseif k == "merge" then
    local v = popup(display, string.format("%s  Output %s  merge mode", dev.name, o.letter), { "HTP", "LTP", "Prio" })
    local m = ({ LTP = 0, HTP = 1, Prio = 2 })[v or ""]
    if m == nil or m == tonumber(p.mMode) or not ok_to_touch(dev, o, "merge mode") then return end
    write_patch(dev, o, tonumber(p.sacnInput) or 1, m)
  elseif k == "radio" then
    local on = not port.radioEnabled
    if not ok_to_touch(dev, o, "radio") then return end
    if not on and not confirm("Radio off", "Turn the CRMX radio on output " .. o.letter .. " off?\nLinked receivers will lose signal.") then return end
    write_radio(dev, o, tonumber(port.txPower) or 2, on, port.radioEnabledPersist and true or false)
  elseif k == "boot" then
    -- only changes what happens at the next power-up; the radio now is untouched
    write_radio(dev, o, tonumber(port.txPower) or 2, port.radioEnabled and true or false, not port.radioEnabledPersist)
  elseif k == "power" then
    local v = popup(display, string.format("%s  Output %s  TX power", dev.name, o.letter), POWER_ORDER)
    local pw = POWER_VAL[v or ""]
    if not pw or pw == tonumber(port.txPower) or not ok_to_touch(dev, o, "TX power") then return end
    write_radio(dev, o, pw, port.radioEnabled and true or false, port.radioEnabledPersist and true or false)
  elseif k == "lkey" then
    local res = TextInput(string.format("%s  Output %s  CRMX linking key (8 digits)", dev.name, o.letter), o.lkey)
    if not res then return end
    local key = res:gsub("%s", "")
    if key == "" or key == o.lkey then return end
    local err, warn = lkey_check(dev, o, key)
    if err then app.warn = { title = "Linking key", msg = key .. ": " .. err }; return end
    if warn and not confirm("Linking key", key .. " is " .. warn:lower() .. "\nUse it anyway?") then return end
    if not ok_to_touch(dev, o, "linking key") then return end
    write_lkey(dev, o, key)
  elseif k == "link" then
    L("%s output %s: link", dev.name, o.letter)
    enqueue(dev, "/timotwo/link.json?slot=" .. o.idx, nil, "write")
  elseif k == "unlink" then
    if not confirm("Unlink", "Unlink every receiver from output " .. o.letter .. " on " .. dev.name .. "?\nThey stop receiving until linked again.") then return end
    L("%s output %s: unlink", dev.name, o.letter)
    enqueue(dev, "/timotwo/unlink.json?slot=" .. o.idx, nil, "write")
  end
end

local function show_warn(w)
  L("%s: %s", w.title, w.msg)
  pcall(function()
    MessageBox({ title = w.title, message = w.msg, commands = { { value = 1, name = "OK" } }, timeout = 4000 })
  end)
end

-- ============================================================
-- MAIN
-- ============================================================
local function close_all()
  if app.scan then scan_close(app.scan); app.scan = nil end
  for _, d in ipairs(dash.devices) do
    if d.req then http_close(d.req); d.req = nil end
    d.q = {}
  end
end

local function Main(display_handle)
  L("start")
  if not socket_lib then L("WARNING: require('socket') failed - networking disabled") end
  setup_colors()
  local display = display_handle or (GetFocusDisplay and GetFocusDisplay())
  if not display then L("no display"); return end

  dash.devices = load_devices()
  dash.sel = (#dash.devices > 0) and 1 or 0
  dash.page = 0
  app.done, app.actions, app.scan, app.warn = false, {}, nil, nil
  if not build(display) then return end
  if #dash.devices == 0 then scan_start(); update_scan_button() end

  local tick = 0
  while not app.done do
    coroutine.yield(YIELD_S)
    tick = tick + 1
    if not base_alive() then L("window closed"); break end

    if app.warn then local w = app.warn; app.warn = nil; show_warn(w) end
    if #app.actions > 0 then
      local a = table.remove(app.actions, 1)
      local ok, e = pcall(do_action, display, a)
      if not ok then L("action %s failed: %s", tostring(a.kind), tostring(e)) end
    end

    if app.scan then scan_tick() end
    for i, d in ipairs(dash.devices) do dev_tick(d, i == dash.sel) end

    if dash.list_dirty then build_left() end
    if dash.dirty then refresh_right() end
    if dash.scan_dirty then update_scan_button() end
  end
  close_all()
  pcall(function() CloseAllOverlays() end)
  L("end")
end

local function Cleanup()
  close_all()
  if type(CloseAllOverlays) == "function" then pcall(CloseAllOverlays) end
end

return Main, Cleanup
