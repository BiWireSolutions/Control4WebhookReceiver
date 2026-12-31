--[[
  driver.lua - Webhook Receiver (Control4 DriverWorks driver)

  Listens for HTTP webhooks (POST, optionally GET) on a TCP port of the controller and turns
  each one into Control4 programming triggers:
    * a contact sensor output per webhook slot (bindings 101-116): bind one to a Contact Sensor
      proxy in Composer and program on "is closed" / "is opened";
    * a "<name> Received" event per slot (dynamic events 101-116), plus "Any Webhook Received"
      (1) and "Request Rejected" (2);
    * variables: LAST_WEBHOOK_* and WEBHOOK_<n>_CLOSED / WEBHOOK_<n>_COUNT.

  Each slot matches a URL path ("/webhook/1" by default) and, optionally, text the body or query
  string must contain, so one URL can serve several slots.

  Work is split across:
    lib/http.lua    request parser and response builder (pure)
    lib/hooks.lua   slot matching, authorization, cooldown and contact state (pure)

  Runs on Lua 5.1 and LuaJIT 2.1. The only globals defined are Control4 entry points.
]]

local H = require("lib.http")
local K = require("lib.hooks")

local format, concat = string.format, table.concat

local DRIVER_VERSION = "1.0.0"
local MAX_SLOTS = K.MAX_SLOTS
local CONTACT_BASE = 100            -- contact sensor outputs 101..116
local EVENT_ANY = 1
local EVENT_REJECTED = 2
local EVENT_BASE = 100              -- dynamic "<name> Received" events 101..116
local MAX_CLIENTS = 32
local REQUEST_TIMEOUT_MS = 10000
local CLOSE_DELAY_MS = 250          -- let ServerSend flush before ServerCloseClient
local SERVER_RETRY_MS = 10000
local MAX_VAR_BODY = 1024           -- LAST_WEBHOOK_BODY is truncated to this many bytes
local MAX_BODY = 65536

local GLOBAL_VARS = {
  { "LAST_WEBHOOK_NAME", "", "STRING" },
  { "LAST_WEBHOOK_PATH", "", "STRING" },
  { "LAST_WEBHOOK_BODY", "", "STRING" },
  { "LAST_WEBHOOK_SOURCE", "", "STRING" },
  { "LAST_WEBHOOK_TIME", "", "STRING" },
  { "TOTAL_RECEIVED", "0", "INT" },
}

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------

local D = {
  engine = nil,
  port = nil,          -- port the server is (or should be) listening on
  listening = false,
  serverError = nil,
  retryTimer = nil,
  clients = {},        -- [handle] = { parser, addr, timer, responded }
  clientCount = 0,
  total = 0,
  rejected = 0,
  eventsAdded = {},    -- [slot] = name last given to C4:AddEvent
  started = false,
}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function prop(name)
  return (Properties and Properties[name]) or ""
end

local function slotProp(i, field) return prop(format("Webhook %d %s", i, field)) end

local function debugOn() return prop("Debug Mode") == "On" end

local function log(fmt, ...)
  if debugOn() then print("[webhook] " .. format(fmt, ...)) end
end

local function logError(fmt, ...)
  local msg = "[webhook] " .. format(fmt, ...)
  print(msg)
  if C4.ErrorLog then pcall(C4.ErrorLog, C4, msg) end
end

local function c4(fnName, ...)
  local fn = C4[fnName]
  if type(fn) ~= "function" then return false, "C4:" .. fnName .. " unavailable" end
  return pcall(fn, C4, ...)
end

local function nowMs()
  local ok, t = c4("GetTime")
  if ok and tonumber(t) then return tonumber(t) end
  return os.time() * 1000
end

local function timer(ms, fn)
  local ok, t = c4("SetTimer", math.max(1, math.floor(ms)), function() fn() end, false)
  if ok then return t end
  return nil
end

local function cancelTimer(t)
  if t and t.Cancel then pcall(t.Cancel, t) end
end

local function updateProperty(name, value)
  c4("UpdateProperty", name, tostring(value))
end

local function setVar(name, value)
  c4("SetVariable", name, tostring(value))
end

local function setVisible(name, visible)
  c4("SetPropertyAttribs", name, visible and 0 or 1)
end

local function slotCount()
  local n = math.floor(tonumber(prop("Webhook Count")) or 4)
  return math.max(1, math.min(MAX_SLOTS, n))
end

local function slotName(i)
  local n = slotProp(i, "Name")
  if n == "" then n = "Webhook " .. i end
  return n
end

local function controllerIp()
  local ok, ip = c4("GetControllerNetworkAddress")
  if ok and type(ip) == "string" and ip ~= "" then return ip end
  return "<controller-ip>"
end

local function nowString()
  local ok, s = pcall(os.date, "%Y-%m-%d %H:%M:%S")
  return ok and s or ""
end

---------------------------------------------------------------------------
-- Contacts, events and variables
---------------------------------------------------------------------------

local function sendContact(i, closed)
  c4("SendToProxy", CONTACT_BASE + i, closed and "CLOSED" or "OPENED", {}, "NOTIFY")
end

local function persistContacts()
  if type(PersistData) ~= "table" then return end
  local t = {}
  for i = 1, MAX_SLOTS do t[i] = D.engine:isClosed(i) and true or false end
  PersistData.closed = t
end

local function onContact(i, closed)
  sendContact(i, closed)
  setVar(format("WEBHOOK_%d_CLOSED", i), closed and "1" or "0")
  persistContacts()
  log("contact %d (%s) %s", i, slotName(i), closed and "CLOSED" or "OPENED")
end

local function syncEvents()
  local n = slotCount()
  for i = 1, MAX_SLOTS do
    local want = (i <= n) and (slotName(i) .. " Received") or nil
    if want and D.eventsAdded[i] ~= want then
      local ok = c4("AddEvent", EVENT_BASE + i, want, format("A webhook matched slot %d (%s).", i, slotName(i)))
      if ok then D.eventsAdded[i] = want end
    elseif not want and D.eventsAdded[i] then
      c4("DeleteEvent", EVENT_BASE + i)
      D.eventsAdded[i] = nil
    end
  end
end

local function fireSlotEvent(i)
  local ok = c4("FireEventByID", EVENT_BASE + i)
  if not ok and D.eventsAdded[i] then c4("FireEvent", D.eventsAdded[i]) end
end

local function fireEvent(id, name)
  local ok = c4("FireEventByID", id)
  if not ok then c4("FireEvent", name) end
end

---------------------------------------------------------------------------
-- Status and URL properties
---------------------------------------------------------------------------

local function urlFor(i)
  local path = D.engine and D.engine.slots[i] and D.engine.slots[i].path or K.defaultPath(i)
  local url = format("http://%s:%d%s", controllerIp(), D.port or 0, path)
  local token = prop("Access Token")
  if token ~= "" then
    url = url .. "?token=" .. (string.gsub(token, "[^%w%-%._~]", function(c)
      return format("%%%02X", string.byte(c))
    end))
  end
  return url
end

local function updateStatus()
  local s
  if D.listening then
    s = format("Listening on port %d \194\183 %d received", D.port, D.total)
    if D.rejected > 0 then s = s .. format(" \194\183 %d rejected", D.rejected) end
  elseif D.serverError then
    s = format("Not listening on port %s: %s (retrying)", tostring(D.port), D.serverError)
  else
    s = "Starting"
  end
  updateProperty("Status", s)
end

local function applyVisibility()
  local n = slotCount()
  for i = 1, MAX_SLOTS do
    local show = i <= n
    for _, f in ipairs({ "Name", "Path", "Body Filter", "Contact Mode", "Pulse Seconds",
                         "Cooldown Seconds", "URL" }) do
      setVisible(format("Webhook %d %s", i, f), show)
    end
    if show then
      setVisible(format("Webhook %d Pulse Seconds", i), slotProp(i, "Contact Mode") ~= K.MODE_LATCH
        and slotProp(i, "Contact Mode") ~= K.MODE_TOGGLE)
    end
  end
end

local function updateUrls()
  for i = 1, MAX_SLOTS do
    updateProperty(format("Webhook %d URL", i), i <= slotCount() and urlFor(i) or "")
  end
end

local function renameBindings()
  for i = 1, slotCount() do c4("RenameBinding", CONTACT_BASE + i, slotName(i)) end
end

---------------------------------------------------------------------------
-- Configuration
---------------------------------------------------------------------------

local function readSlots()
  local slots = {}
  for i = 1, MAX_SLOTS do
    slots[i] = {
      name = slotName(i),
      path = slotProp(i, "Path"),
      filter = slotProp(i, "Body Filter"),
      mode = slotProp(i, "Contact Mode"),
      pulseMs = (tonumber(slotProp(i, "Pulse Seconds")) or 2) * 1000,
      cooldownMs = (tonumber(slotProp(i, "Cooldown Seconds")) or 0) * 1000,
    }
  end
  return slots
end

local function reconfigure()
  D.engine:configure(slotCount(), readSlots())
  applyVisibility()
  syncEvents()
  renameBindings()
  updateUrls()
end

---------------------------------------------------------------------------
-- HTTP server
---------------------------------------------------------------------------

local startServer

local function stopServer()
  cancelTimer(D.retryTimer)
  D.retryTimer = nil
  for h, cl in pairs(D.clients) do
    cancelTimer(cl.timer)
    c4("ServerCloseClient", h)
  end
  D.clients, D.clientCount = {}, 0
  if D.port then c4("DestroyServer", D.port) end
  D.listening = false
end

local function scheduleRetry()
  cancelTimer(D.retryTimer)
  D.retryTimer = timer(SERVER_RETRY_MS, function()
    D.retryTimer = nil
    if not D.listening then startServer() end
  end)
end

startServer = function()
  stopServer()
  local port = math.floor(tonumber(prop("Listen Port")) or 8095)
  D.port = port
  D.serverError = nil
  local ok, err = c4("CreateServer", port, "", false)
  if ok and err ~= false then
    D.listening = true
    log("listening on TCP port %d", port)
  else
    D.listening = false
    D.serverError = tostring(err or "CreateServer failed")
    logError("could not listen on port %d: %s", port, D.serverError)
    scheduleRetry()
  end
  updateStatus()
  updateUrls()
end

local function dropClient(h)
  local cl = D.clients[h]
  if not cl then return end
  cancelTimer(cl.timer)
  D.clients[h] = nil
  D.clientCount = math.max(0, D.clientCount - 1)
end

local function respond(h, code, body, ctype)
  local cl = D.clients[h]
  if cl then
    if cl.responded then return end
    cl.responded = true
    cancelTimer(cl.timer)
  end
  c4("ServerSend", h, H.response(code, body, ctype))
  local closeTimer = timer(CLOSE_DELAY_MS, function()
    c4("ServerCloseClient", h)
    dropClient(h)
  end)
  if cl then cl.timer = closeTimer end
end

local function jsonError(msg)
  return '{"ok":false,"error":' .. H.jsonString(msg) .. '}'
end

local function reject(h, code, msg, req, addr)
  D.rejected = D.rejected + 1
  log("rejected %s %s from %s: %d %s", req and req.method or "?", req and req.target or "?",
    tostring(addr), code, msg)
  respond(h, code, jsonError(msg))
  fireEvent(EVENT_REJECTED, "Request Rejected")
  updateStatus()
end

local function handleRequest(h, req, addr)
  local method = req.method

  -- A browser check of http://controller:port/ answers even when GET triggers are off,
  -- unless a slot really uses "/" as its path.
  if method == "GET" and req.path == "/" and not select(2, D.engine:match(req)) then
    respond(h, 200, "Control4 Webhook Receiver is running. Send a POST to a webhook path.\n", "text/plain")
    return
  end
  if method == "HEAD" or method == "OPTIONS" then
    respond(h, 200, "", "text/plain")
    return
  end
  if method ~= "POST" and method ~= "PUT" and not (method == "GET" and prop("Accept GET Requests") == "Yes") then
    reject(h, 405, "method " .. method .. " not allowed", req, addr)
    return
  end
  if not D.engine:authorize(req, prop("Access Token")) then
    reject(h, 401, "missing or wrong token", req, addr)
    return
  end

  local hits, pathMatched = D.engine:match(req)
  if not pathMatched then
    reject(h, 404, "no webhook is configured for " .. req.path, req, addr)
    return
  end

  local fired, names = {}, {}
  for _, i in ipairs(hits) do
    local r = D.engine:trigger(i, { req = req, addr = addr })
    if r == "triggered" then
      fired[#fired + 1] = i
      names[#names + 1] = H.jsonString(slotName(i))
    else
      log("slot %d (%s) skipped: %s", i, slotName(i), r)
    end
  end

  local body = '{"ok":true,"triggered":[' .. concat(names, ",") .. ']}'
  respond(h, 200, body)

  if #fired > 0 then
    D.total = D.total + 1
    setVar("TOTAL_RECEIVED", D.total)
    fireEvent(EVENT_ANY, "Any Webhook Received")
  end
  updateStatus()
end

-- Called by the engine for every accepted trigger (also from Simulate Webhook).
local function onTrigger(i, info)
  local req = info.req or {}
  local nm = slotName(i)
  log("webhook %d (%s) received from %s: %s %s", i, nm, tostring(info.addr or "programming"),
    tostring(req.method or "-"), tostring(req.target or "-"))
  if debugOn() and req.body and req.body ~= "" then log("body: %s", req.body:sub(1, 2048)) end
  setVar("LAST_WEBHOOK_NAME", nm)
  setVar("LAST_WEBHOOK_PATH", req.path or D.engine.slots[i].path)
  setVar("LAST_WEBHOOK_BODY", (req.body or ""):sub(1, MAX_VAR_BODY))
  setVar("LAST_WEBHOOK_SOURCE", info.addr or "programming")
  setVar("LAST_WEBHOOK_TIME", nowString())
  setVar(format("WEBHOOK_%d_COUNT", i), D.engine:count(i))
  updateProperty("Last Webhook", format("%s \194\183 %s \194\183 %s", nm, nowString(),
    tostring(info.addr or "programming")))
  fireSlotEvent(i)
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------

function OnDriverInit()
  for _, v in ipairs(GLOBAL_VARS) do c4("AddVariable", v[1], v[2], v[3], true, false) end
  for i = 1, MAX_SLOTS do
    c4("AddVariable", format("WEBHOOK_%d_CLOSED", i), "0", "BOOL", true, false)
    c4("AddVariable", format("WEBHOOK_%d_COUNT", i), "0", "INT", true, false)
  end
end

function OnDriverLateInit()
  D.engine = K.new({
    now = nowMs,
    timer = timer,
    normalizePath = H.normalizePath,
    onContact = onContact,
    onTrigger = onTrigger,
  })
  D.eventsAdded = {}
  updateProperty("Driver Version", DRIVER_VERSION)
  reconfigure()

  -- Restore latched / toggled contacts; pulses never survive a restart.
  local saved = type(PersistData) == "table" and PersistData.closed or nil
  for i = 1, MAX_SLOTS do
    local s = D.engine.slots[i]
    local closed = saved and saved[i] == true and i <= slotCount() and s.mode ~= K.MODE_PULSE
    D.engine:setContact(i, closed and true or false)
  end

  D.started = true
  startServer()
end

function OnDriverDestroyed()
  if D.engine then D.engine:stop() end
  stopServer()
end

local SLOT_FIELD = {
  ["Name"] = true, ["Path"] = true, ["Body Filter"] = true, ["Contact Mode"] = true,
  ["Pulse Seconds"] = true, ["Cooldown Seconds"] = true,
}

function OnPropertyChanged(strProperty)
  if not D.started then return end
  if strProperty == "Listen Port" then
    startServer()
  elseif strProperty == "Webhook Count" or strProperty == "Access Token" then
    reconfigure()
  elseif strProperty == "Debug Mode" then
    if debugOn() then print("[webhook] debug logging on") end
  else
    local field = string.match(strProperty, "^Webhook %d+ (.+)$")
    if field and SLOT_FIELD[field] then reconfigure() end
  end
end

-- "3 - Front Door" (DYNAMIC_LIST value) or "3" -> 3
local function slotFromParam(v)
  local n = tonumber(string.match(tostring(v or ""), "^%s*(%d+)"))
  if n and n >= 1 and n <= slotCount() then return n end
  return nil
end

function GetCommandParamList(commandName, paramName)
  local list = {}
  if paramName == "Webhook" then
    for i = 1, slotCount() do list[#list + 1] = format("%d - %s", i, slotName(i)) end
  end
  return list
end

local ACTIONS = {
  ["Show Webhook URLs"] = function()
    print("[webhook] Webhook URLs:")
    for i = 1, slotCount() do
      local s = D.engine.slots[i]
      print(format("  %2d  %-24s %s%s", i, s.name, urlFor(i),
        s.filter ~= "" and ("   (body must contain \"" .. s.filter .. "\")") or ""))
    end
  end,
  ["Reset All Contacts"] = function() D.engine:resetAll() end,
  ["Reset Counters"] = function()
    D.engine:resetCounts()
    D.total, D.rejected = 0, 0
    setVar("TOTAL_RECEIVED", 0)
    for i = 1, MAX_SLOTS do setVar(format("WEBHOOK_%d_COUNT", i), 0) end
    updateStatus()
  end,
  ["Restart Listener"] = function() startServer() end,
}

function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "LUA_ACTION" then
    local fn = ACTIONS[tParams.ACTION or ""]
    if fn then fn() end
    return
  end
  if not D.started then return end
  if strCommand == "Reset All Contacts" then
    D.engine:resetAll()
    return
  end
  local i = slotFromParam(tParams.Webhook)
  if not i then
    logError("%s: unknown webhook %q", strCommand, tostring(tParams.Webhook))
    return
  end
  if strCommand == "Simulate Webhook" then
    local r = D.engine:trigger(i, { req = { method = "SIMULATE", path = D.engine.slots[i].path, body = "" } })
    if r == "triggered" then
      D.total = D.total + 1
      setVar("TOTAL_RECEIVED", D.total)
      fireEvent(EVENT_ANY, "Any Webhook Received")
      updateStatus()
    end
  elseif strCommand == "Open Contact" then
    D.engine:setContact(i, false)
  elseif strCommand == "Close Contact" then
    D.engine:setContact(i, true)
  end
end

-- The contact sensor proxy can ask for the current state; any message on a contact binding
-- is answered with it.
function ReceivedFromProxy(idBinding, strCommand, tParams)
  local i = idBinding - CONTACT_BASE
  if D.engine and i >= 1 and i <= MAX_SLOTS then sendContact(i, D.engine:isClosed(i)) end
end

function OnBindingChanged(idBinding, strClass, bIsBound)
  local i = idBinding - CONTACT_BASE
  if D.engine and bIsBound and i >= 1 and i <= MAX_SLOTS then sendContact(i, D.engine:isClosed(i)) end
end

function OnServerStatusChanged(nPort, strStatus)
  log("server port %s: %s", tostring(nPort), tostring(strStatus))
  if tonumber(nPort) ~= D.port then return end
  local s = string.upper(tostring(strStatus or ""))
  if s == "ONLINE" then
    D.listening, D.serverError = true, nil
  elseif s == "OFFLINE" then
    D.listening, D.serverError = false, "server went offline"
    scheduleRetry()
  end
  updateStatus()
end

function OnServerConnectionStatusChanged(nHandle, nPort, strStatus)
  local s = string.upper(tostring(strStatus or ""))
  if s == "ONLINE" then
    if not D.clients[nHandle] then
      if D.clientCount >= MAX_CLIENTS then
        c4("ServerSend", nHandle, H.response(503, jsonError("too many connections")))
        c4("ServerCloseClient", nHandle)
        return
      end
      D.clients[nHandle] = { parser = H.newParser({ maxBody = MAX_BODY }), responded = false }
      D.clientCount = D.clientCount + 1
      D.clients[nHandle].timer = timer(REQUEST_TIMEOUT_MS, function()
        local cl = D.clients[nHandle]
        if cl and not cl.responded then
          log("client %s timed out", tostring(nHandle))
          respond(nHandle, 408, jsonError("request timed out"))
        end
      end)
    end
  elseif s == "OFFLINE" then
    dropClient(nHandle)
  end
end

function OnServerDataIn(nHandle, strData, strClientAddress, strPort)
  local cl = D.clients[nHandle]
  if not cl then
    OnServerConnectionStatusChanged(nHandle, D.port, "ONLINE")
    cl = D.clients[nHandle]
    if not cl then return end
  end
  if cl.responded then return end
  cl.addr = strClientAddress
  local status, req = cl.parser:feed(strData)
  if status == "continue" then
    c4("ServerSend", nHandle, H.CONTINUE)
  elseif status == "error" then
    reject(nHandle, req.code, req.reason, nil, strClientAddress)
  elseif status == "complete" then
    local ok, err = pcall(handleRequest, nHandle, req, strClientAddress)
    if not ok then
      logError("error handling %s %s: %s", tostring(req.method), tostring(req.target), tostring(err))
      respond(nHandle, 500, jsonError("internal error"))
    end
  end
end
