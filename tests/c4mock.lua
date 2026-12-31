--[[
  tests/c4mock.lua - a small Control4 stand-in for the driver tests.

    local M = require("tests.c4mock")
    local env = M.load({ ["Webhook Count"] = "2", ... })   -- fresh driver with these properties
    env.connect(handle, "1.2.3.4")  env.send(handle, data)  env.request(rawHttp) -> response text
    env.advance(ms)                 runs due timers
    env.setProperty(name, value)    updates Properties and calls OnPropertyChanged
    env.calls                       recorded C4 calls: { fn = "SendToProxy", args = {...} }
]]

local M = {}

local function defaults()
  local p = {
    ["Listen Port"] = "8095", ["Access Token"] = "", ["Accept GET Requests"] = "No",
    ["Debug Mode"] = "Off", ["Webhook Count"] = "4",
  }
  for i = 1, 16 do
    p["Webhook " .. i .. " Name"] = "Webhook " .. i
    p["Webhook " .. i .. " Path"] = "/webhook/" .. i
    p["Webhook " .. i .. " Body Filter"] = ""
    p["Webhook " .. i .. " Contact Mode"] = "Pulse"
    p["Webhook " .. i .. " Pulse Seconds"] = "2"
    p["Webhook " .. i .. " Cooldown Seconds"] = "0"
  end
  return p
end

function M.load(overrides, opts)
  opts = opts or {}
  local env = { now = 1000000, timers = {}, calls = {}, sent = {}, closed = {}, vars = {},
                props = {}, attribs = {}, events = {}, fired = {}, contacts = {}, prints = {} }

  local P = defaults()
  for k, v in pairs(overrides or {}) do P[k] = v end
  _G.Properties = P
  _G.PersistData = opts.persist or {}

  local C4 = {}
  local function rec(fn, ...) env.calls[#env.calls + 1] = { fn = fn, args = { ... } } end

  function C4:GetTime() return env.now end
  function C4:SetTimer(ms, fn, rep)
    assert(ms > 0, "SetTimer needs ms > 0")
    local t = { due = env.now + ms, fn = fn, cancelled = false }
    function t:Cancel() self.cancelled = true end
    env.timers[#env.timers + 1] = t
    return t
  end
  function C4:UpdateProperty(name, value)
    assert(type(value) == "string", "UpdateProperty value must be a string")
    env.props[name] = value
    P[name] = value
  end
  function C4:SetPropertyAttribs(name, hidden) env.attribs[name] = hidden end
  function C4:AddVariable(name, value, vtype) rec("AddVariable", name, value, vtype); env.vars[name] = value end
  function C4:SetVariable(name, value)
    assert(env.vars[name] ~= nil, "SetVariable on unknown variable " .. name)
    assert(type(value) == "string", "SetVariable value must be a string")
    env.vars[name] = value
  end
  function C4:AddEvent(id, name, desc) env.events[id] = name end
  function C4:DeleteEvent(id) env.events[id] = nil end
  function C4:FireEventByID(id) env.fired[#env.fired + 1] = id end
  function C4:FireEvent(name) env.fired[#env.fired + 1] = name end
  function C4:SendToProxy(id, cmd, params, mode)
    rec("SendToProxy", id, cmd)
    env.contacts[id] = cmd
  end
  function C4:RenameBinding(id, name) rec("RenameBinding", id, name) end
  function C4:GetControllerNetworkAddress() return "192.168.1.10" end
  function C4:CreateServer(port, delim, udp)
    rec("CreateServer", port, delim, udp)
    if opts.createServerFails then error("port in use") end
  end
  function C4:DestroyServer(port) rec("DestroyServer", port) end
  function C4:ServerSend(h, data)
    env.sent[h] = (env.sent[h] or "") .. data
  end
  function C4:ServerCloseClient(h) env.closed[h] = true end
  function C4:ErrorLog(msg) rec("ErrorLog", msg) end
  _G.C4 = C4

  local realPrint = print
  _G.print = function(...)
    local t = {}
    for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
    env.prints[#env.prints + 1] = table.concat(t, " ")
    if os.getenv("ECHO") then realPrint(...) end
  end

  -- Fresh copies of the driver and its libraries.
  package.loaded["lib.http"], package.loaded["lib.hooks"] = nil, nil
  for _, g in ipairs({ "OnDriverInit", "OnDriverLateInit", "OnDriverDestroyed", "OnPropertyChanged",
                       "ExecuteCommand", "GetCommandParamList", "ReceivedFromProxy", "OnBindingChanged",
                       "OnServerStatusChanged", "OnServerConnectionStatusChanged", "OnServerDataIn" }) do
    _G[g] = nil
  end
  dofile("src/driver.lua")
  OnDriverInit()
  OnDriverLateInit()

  function env.advance(ms)
    local target = env.now + ms
    while true do
      local nextT, idx
      for i, t in ipairs(env.timers) do
        if not t.cancelled and t.due <= target and (not nextT or t.due < nextT.due) then nextT, idx = t, i end
      end
      if not nextT then break end
      table.remove(env.timers, idx)
      env.now = nextT.due
      nextT.fn(nextT)
    end
    env.now = target
  end

  local nextHandle = 1
  function env.connect(h, addr)
    OnServerConnectionStatusChanged(h, 8095, "ONLINE")
    env["addr" .. h] = addr or "192.168.1.50"
  end
  function env.send(h, data) OnServerDataIn(h, data, env["addr" .. h] or "192.168.1.50", "55555") end

  -- One whole request on a fresh connection; returns the response text (or "" if none yet).
  function env.request(raw, addr)
    nextHandle = nextHandle + 1
    local h = nextHandle
    env.connect(h, addr)
    env.send(h, raw)
    return env.sent[h] or "", h
  end

  function env.post(path, body, headers)
    body = body or ""
    local lines = { "POST " .. path .. " HTTP/1.1", "Host: 192.168.1.10:8095",
                    "Content-Type: application/json", "Content-Length: " .. #body }
    for _, hd in ipairs(headers or {}) do lines[#lines + 1] = hd end
    return env.request(table.concat(lines, "\r\n") .. "\r\n\r\n" .. body)
  end

  function env.setProperty(name, value)
    P[name] = value
    OnPropertyChanged(name)
  end

  function env.status(resp) return tonumber(string.match(resp or "", "^HTTP/1%.1 (%d+)")) end

  return env
end

return M
