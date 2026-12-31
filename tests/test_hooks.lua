local K = require("lib.hooks")
local H = require("lib.http")

local function engine(count, slots)
  local env = { now = 0, timers = {}, contacts = {}, triggers = {} }
  env.e = K.new({
    now = function() return env.now end,
    timer = function(ms, fn)
      local t = { due = env.now + ms, fn = fn }
      function t:Cancel() self.cancelled = true end
      env.timers[#env.timers + 1] = t
      return t
    end,
    normalizePath = H.normalizePath,
    onContact = function(i, closed) env.contacts[#env.contacts + 1] = i .. (closed and "C" or "O") end,
    onTrigger = function(i) env.triggers[#env.triggers + 1] = i end,
  })
  env.e:configure(count, slots or {})
  function env.advance(ms)
    env.now = env.now + ms
    for _, t in ipairs(env.timers) do
      if not t.cancelled and not t.done and t.due <= env.now then t.done = true; t.fn() end
    end
  end
  return env
end

local function req(path, body) return { path = H.normalizePath(path), body = body or "", target = path, headers = {}, query = {} } end

local S = {}

function S.default_paths_and_match(t)
  local env = engine(3)
  local hits, pm = env.e:match(req("/webhook/2"))
  t.ok(pm); t.eq(#hits, 1); t.eq(hits[1], 2)
  hits, pm = env.e:match(req("/webhook/4"))   -- slot 4 inactive
  t.ok(not pm); t.eq(#hits, 0)
end

function S.body_filter_shared_path(t)
  local env = engine(2, {
    { path = "/protect", filter = "Front Door" },
    { path = "/protect", filter = "Driveway" },
  })
  local hits, pm = env.e:match(req("/protect", '{"alarm":{"name":"FRONT DOOR person"}}'))
  t.ok(pm); t.eq(#hits, 1); t.eq(hits[1], 1)
  hits, pm = env.e:match(req("/protect", '{"alarm":{"name":"Back yard"}}'))
  t.ok(pm); t.eq(#hits, 0)
end

function S.pulse(t)
  local env = engine(1, { { pulseMs = 2000 } })
  t.eq(env.e:trigger(1), "triggered")
  t.ok(env.e:isClosed(1))
  env.advance(1500)
  t.eq(env.e:trigger(1), "triggered")        -- restarts the pulse
  env.advance(1500)
  t.ok(env.e:isClosed(1), "still closed after restart")
  env.advance(600)
  t.ok(not env.e:isClosed(1))
  t.eq(env.e:count(1), 2)
  t.eq(table.concat(env.contacts, ","), "1C,1C,1O")
end

function S.toggle_and_latch(t)
  local env = engine(2, { { mode = K.MODE_TOGGLE }, { mode = K.MODE_LATCH } })
  env.e:trigger(1); t.ok(env.e:isClosed(1))
  env.e:trigger(1); t.ok(not env.e:isClosed(1))
  env.e:trigger(2); env.advance(100000); t.ok(env.e:isClosed(2))
  env.e:resetAll(); t.ok(not env.e:isClosed(2))
end

function S.cooldown(t)
  local env = engine(1, { { cooldownMs = 5000 } })
  t.eq(env.e:trigger(1), "triggered")
  env.now = 4000
  t.eq(env.e:trigger(1), "cooldown")
  env.now = 5000
  t.eq(env.e:trigger(1), "triggered")
  t.eq(#env.triggers, 2)
end

function S.inactive_slot(t)
  local env = engine(1)
  t.eq(env.e:trigger(2), "inactive")
end

function S.lowering_count_opens_contacts(t)
  local env = engine(2, { {}, { mode = K.MODE_LATCH } })
  env.e:trigger(2)
  env.e:configure(1, { {}, { mode = K.MODE_LATCH } })
  t.ok(not env.e:isClosed(2))
end

function S.mode_change_cancels_pulse(t)
  local env = engine(1)
  env.e:trigger(1)
  env.e:configure(1, { { mode = K.MODE_LATCH } })
  t.ok(not env.e:isClosed(1))
  env.advance(5000)
  t.ok(not env.e:isClosed(1))
end

function S.authorize(t)
  local e = engine(1).e
  t.ok(e:authorize({ headers = {}, query = {} }, ""))
  t.ok(not e:authorize({ headers = {}, query = {} }, "s3cret"))
  t.ok(e:authorize({ headers = {}, query = { token = "s3cret" } }, "s3cret"))
  t.ok(e:authorize({ headers = { ["x-webhook-token"] = "s3cret" }, query = {} }, "s3cret"))
  t.ok(e:authorize({ headers = { authorization = "Bearer s3cret" }, query = {} }, "s3cret"))
  t.ok(not e:authorize({ headers = { authorization = "Bearer nope" }, query = {} }, "s3cret"))
end

return S
