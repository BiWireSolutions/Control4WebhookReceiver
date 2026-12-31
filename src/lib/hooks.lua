--[[
  lib/hooks.lua - webhook slots: matching, authorization, cooldown and contact state.
  Pure Lua 5.1; Control4 is reached only through the callbacks passed to new().

    local K = require("lib.hooks")
    local e = K.new({
      now      = function() return ms end,           -- monotonic-ish clock in milliseconds
      timer    = function(ms, fn) return handle end,  -- one-shot; handle:Cancel() or handle.cancel()
      onContact = function(slot, closed) end,         -- contact state changed (also on reset)
      onTrigger = function(slot, info) end,           -- a webhook for this slot was accepted
    })
    e:configure(count, slots)   slots[i] = { name, path, filter, mode, pulseMs, cooldownMs }
    e:authorize(req, token)  -> true | false
    e:match(req)             -> { slot indices }, pathMatched (bool)
    e:trigger(i, info)       -> "triggered" | "cooldown" | "inactive"
    e:setContact(i, closed)  e:resetAll()  e:isClosed(i)  e:count(i)  e:resetCounts()

  Contact modes:
    K.MODE_PULSE   close, then open again after pulseMs; a new webhook while closed restarts the time
    K.MODE_TOGGLE  every webhook flips the contact
    K.MODE_LATCH   every webhook closes it; it stays closed until programming opens it
]]

local K = {}
K.__index = K

K.MAX_SLOTS = 16
K.MODE_PULSE = "Pulse"
K.MODE_TOGGLE = "Toggle"
K.MODE_LATCH = "Latch Closed"
K.MODES = { K.MODE_PULSE, K.MODE_TOGGLE, K.MODE_LATCH }

local lower, find, gsub = string.lower, string.find, string.gsub

local function noop() end

local function cancel(h)
  if not h then return end
  if type(h) == "table" or type(h) == "userdata" then
    if h.Cancel then pcall(h.Cancel, h) elseif h.cancel then pcall(h.cancel) end
  end
end

function K.defaultPath(i) return "/webhook/" .. i end

function K.new(opts)
  opts = opts or {}
  local self = setmetatable({}, K)
  self.now = opts.now or function() return 0 end
  self.timer = opts.timer or function() return nil end
  self.onContact = opts.onContact or noop
  self.onTrigger = opts.onTrigger or noop
  self.normalizePath = opts.normalizePath or function(p) return p end
  self.active = 0
  self.slots = {}
  self.closed = {}
  self.counts = {}
  self.last = {}       -- [i] = now() of the last accepted trigger
  self.pulse = {}      -- [i] = pending pulse-release timer
  for i = 1, K.MAX_SLOTS do
    self.closed[i] = false
    self.counts[i] = 0
  end
  return self
end

function K:configure(count, slots)
  count = math.max(0, math.min(K.MAX_SLOTS, math.floor(tonumber(count) or 0)))
  self.active = count
  for i = 1, K.MAX_SLOTS do
    local s = slots[i] or {}
    local path = s.path
    if not path or gsub(path, "%s", "") == "" then path = K.defaultPath(i) end
    local mode = s.mode
    if mode ~= K.MODE_TOGGLE and mode ~= K.MODE_LATCH then mode = K.MODE_PULSE end
    self.slots[i] = {
      name = (s.name and s.name ~= "") and s.name or ("Webhook " .. i),
      path = self.normalizePath(path),
      filter = lower(s.filter or ""),
      mode = mode,
      pulseMs = math.max(100, tonumber(s.pulseMs) or 2000),
      cooldownMs = math.max(0, tonumber(s.cooldownMs) or 0),
    }
    -- A slot switched to another mode must not be left closed by a pulse that never ends.
    if self.pulse[i] and mode ~= K.MODE_PULSE then
      cancel(self.pulse[i])
      self.pulse[i] = nil
      self:setContact(i, false)
    end
  end
  -- Slots beyond the active count are reset so a hidden contact never stays closed.
  for i = count + 1, K.MAX_SLOTS do
    if self.closed[i] then self:setContact(i, false) end
  end
end

-- token "" disables the check. Accepted: ?token=..., X-Webhook-Token: ..., Authorization: Bearer ...
function K:authorize(req, token)
  if not token or token == "" then return true end
  local h = req.headers or {}
  if (req.query or {}).token == token then return true end
  if h["x-webhook-token"] == token then return true end
  local auth = h["authorization"]
  if auth then
    local bearer = string.match(auth, "^[Bb][Ee][Aa][Rr][Ee][Rr]%s+(.-)%s*$")
    if bearer == token then return true end
  end
  return false
end

function K:match(req)
  local hits, pathMatched = {}, false
  local body
  for i = 1, self.active do
    local s = self.slots[i]
    if s and s.path == req.path then
      pathMatched = true
      if s.filter == "" then
        hits[#hits + 1] = i
      else
        body = body or lower((req.body or "") .. "\n" .. (req.target or ""))
        if find(body, s.filter, 1, true) then hits[#hits + 1] = i end
      end
    end
  end
  return hits, pathMatched
end

function K:setContact(i, closed)
  closed = closed and true or false
  if closed == false and self.pulse[i] then
    cancel(self.pulse[i])
    self.pulse[i] = nil
  end
  local changed = self.closed[i] ~= closed
  self.closed[i] = closed
  self.onContact(i, closed, changed)
end

function K:isClosed(i) return self.closed[i] == true end
function K:count(i) return self.counts[i] or 0 end

function K:resetAll()
  for i = 1, K.MAX_SLOTS do
    if self.closed[i] or self.pulse[i] then self:setContact(i, false) end
  end
end

function K:resetCounts()
  for i = 1, K.MAX_SLOTS do self.counts[i] = 0 end
end

function K:trigger(i, info)
  local s = self.slots[i]
  if not s or i > self.active then return "inactive" end
  local t = self.now()
  if s.cooldownMs > 0 and self.last[i] and (t - self.last[i]) < s.cooldownMs then
    return "cooldown"
  end
  self.last[i] = t
  self.counts[i] = (self.counts[i] or 0) + 1

  if s.mode == K.MODE_TOGGLE then
    self:setContact(i, not self.closed[i])
  elseif s.mode == K.MODE_LATCH then
    self:setContact(i, true)
  else
    cancel(self.pulse[i])
    self.pulse[i] = nil
    self:setContact(i, true)
    self.pulse[i] = self.timer(s.pulseMs, function()
      self.pulse[i] = nil
      self:setContact(i, false)
    end)
  end

  self.onTrigger(i, info or {})
  return "triggered"
end

function K:stop()
  for i = 1, K.MAX_SLOTS do
    cancel(self.pulse[i])
    self.pulse[i] = nil
  end
end

return K
