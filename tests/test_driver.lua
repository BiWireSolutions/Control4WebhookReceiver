local M = require("tests.c4mock")

-- A trimmed UniFi Protect Alarm Manager webhook body.
local PROTECT = '{"alarm":{"name":"Front Door Person","sources":[{"device":"F4E2C6000000","type":"include"}],'
  .. '"conditions":[{"condition":{"type":"is","source":"person"}}],'
  .. '"triggers":[{"key":"person","device":"F4E2C6000000","eventId":"abc"}]},"timestamp":1767225600000}'

local S = {}

function S.startup(t)
  local env = M.load()
  t.eq(env.props["Driver Version"], "1.0.0")
  t.has(env.props["Status"], "Listening on port 8095")
  t.eq(env.props["Webhook 1 URL"], "http://192.168.1.10:8095/webhook/1")
  t.eq(env.props["Webhook 5 URL"], "")
  t.eq(env.attribs["Webhook 5 Name"], 1, "slot 5 hidden")
  t.eq(env.attribs["Webhook 4 Name"], 0, "slot 4 shown")
  t.eq(env.events[101], "Webhook 1 Received")
  t.eq(env.events[105], nil)
  t.eq(env.contacts[101], "OPENED")
  t.eq(env.vars["WEBHOOK_16_COUNT"], "0")
end

function S.post_triggers_contact_event_and_vars(t)
  local env = M.load({ ["Webhook 1 Name"] = "Front Door" })
  local resp = env.post("/webhook/1", PROTECT)
  t.eq(env.status(resp), 200)
  t.has(resp, '"triggered":["Front Door"]')
  t.eq(env.contacts[101], "CLOSED")
  t.eq(env.vars["WEBHOOK_1_CLOSED"], "1")
  t.eq(env.vars["WEBHOOK_1_COUNT"], "1")
  t.eq(env.vars["LAST_WEBHOOK_NAME"], "Front Door")
  t.eq(env.vars["LAST_WEBHOOK_SOURCE"], "192.168.1.50")
  t.has(env.vars["LAST_WEBHOOK_BODY"], "Front Door Person")
  t.eq(env.vars["TOTAL_RECEIVED"], "1")
  t.eq(env.fired[1], 101)
  t.eq(env.fired[2], 1)
  env.advance(2000)
  t.eq(env.contacts[101], "OPENED")
  t.eq(env.vars["WEBHOOK_1_CLOSED"], "0")
end

function S.connection_closed_after_response(t)
  local env = M.load()
  local _, h = env.post("/webhook/1", "{}")
  t.ok(not env.closed[h])
  env.advance(300)
  t.ok(env.closed[h])
end

function S.split_request_and_continue(t)
  local env = M.load()
  env.connect(50)
  env.send(50, "POST /webhook/2 HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
  t.eq(env.sent[50], "HTTP/1.1 100 Continue\r\n\r\n")
  env.send(50, "{}")
  t.has(env.sent[50], "HTTP/1.1 200 OK")
  t.eq(env.contacts[102], "CLOSED")
end

function S.unknown_path_404(t)
  local env = M.load()
  local resp = env.post("/nope", "{}")
  t.eq(env.status(resp), 404)
  t.eq(env.fired[#env.fired], 2)
  t.has(env.props["Status"], "1 rejected")
end

function S.token(t)
  local env = M.load({ ["Access Token"] = "s3c ret" })
  t.eq(env.props["Webhook 1 URL"], "http://192.168.1.10:8095/webhook/1?token=s3c%20ret")
  t.eq(env.status(env.post("/webhook/1", "{}")), 401)
  t.eq(env.contacts[101], "OPENED")
  t.eq(env.status(env.post("/webhook/1?token=s3c%20ret", "{}")), 200)
  t.eq(env.status(env.post("/webhook/1", "{}", { "X-Webhook-Token: s3c ret" })), 200)
end

function S.get_handling(t)
  local env = M.load()
  local resp = env.request("GET / HTTP/1.1\r\n\r\n")
  t.eq(env.status(resp), 200)
  t.has(resp, "running")
  t.eq(env.status(env.request("GET /webhook/1 HTTP/1.1\r\n\r\n")), 405)
  env.setProperty("Accept GET Requests", "Yes")
  t.eq(env.status(env.request("GET /webhook/1 HTTP/1.1\r\n\r\n")), 200)
  t.eq(env.contacts[101], "CLOSED")
end

function S.body_filter_routes_one_url(t)
  local env = M.load({
    ["Webhook 1 Path"] = "/protect", ["Webhook 1 Body Filter"] = "front door",
    ["Webhook 2 Path"] = "/protect", ["Webhook 2 Body Filter"] = "driveway",
  })
  local resp = env.post("/protect", PROTECT)
  t.has(resp, '"triggered":["Webhook 1"]')
  t.eq(env.contacts[101], "CLOSED")
  t.ok(env.contacts[102] ~= "CLOSED")
  -- Path matched, filter didn't: still 200 so the sender doesn't retry.
  resp = env.post("/protect", '{"alarm":{"name":"Garage"}}')
  t.eq(env.status(resp), 200)
  t.has(resp, '"triggered":[]')
end

function S.property_changes(t)
  local env = M.load()
  env.setProperty("Webhook Count", "6")
  t.eq(env.events[106], "Webhook 6 Received")
  t.eq(env.attribs["Webhook 6 Name"], 0)
  env.setProperty("Webhook 6 Name", "Garage")
  t.eq(env.events[106], "Garage Received")
  env.setProperty("Webhook 6 Path", "garage/")
  t.eq(env.props["Webhook 6 URL"], "http://192.168.1.10:8095/garage")
  t.eq(env.status(env.post("/Garage", "")), 200)
  env.setProperty("Webhook Count", "2")
  t.eq(env.events[106], nil)
  env.setProperty("Listen Port", "9000")
  t.has(env.props["Status"], "port 9000")
  t.eq(env.props["Webhook 1 URL"], "http://192.168.1.10:9000/webhook/1")
  env.setProperty("Webhook 1 Contact Mode", "Latch Closed")
  t.eq(env.attribs["Webhook 1 Pulse Seconds"], 1)
end

function S.commands(t)
  local env = M.load({ ["Webhook 3 Name"] = "Doorbell" })
  local list = GetCommandParamList("Simulate Webhook", "Webhook")
  t.eq(#list, 4)
  t.eq(list[3], "3 - Doorbell")
  ExecuteCommand("Simulate Webhook", { Webhook = "3 - Doorbell" })
  t.eq(env.contacts[103], "CLOSED")
  t.eq(env.vars["LAST_WEBHOOK_SOURCE"], "programming")
  ExecuteCommand("Open Contact", { Webhook = "3 - Doorbell" })
  t.eq(env.contacts[103], "OPENED")
  ExecuteCommand("Close Contact", { Webhook = "3" })
  t.eq(env.contacts[103], "CLOSED")
  ExecuteCommand("Reset All Contacts", {})
  t.eq(env.contacts[103], "OPENED")
  ExecuteCommand("LUA_ACTION", { ACTION = "Show Webhook URLs" })
  t.has(table.concat(env.prints, "\n"), "http://192.168.1.10:8095/webhook/3")
  ExecuteCommand("LUA_ACTION", { ACTION = "Reset Counters" })
  t.eq(env.vars["TOTAL_RECEIVED"], "0")
end

function S.latched_state_survives_restart(t)
  local persist = {}
  local env = M.load({ ["Webhook 1 Contact Mode"] = "Latch Closed" }, { persist = persist })
  env.post("/webhook/1", "")
  t.eq(env.contacts[101], "CLOSED")
  local env2 = M.load({ ["Webhook 1 Contact Mode"] = "Latch Closed" }, { persist = persist })
  t.eq(env2.contacts[101], "CLOSED")
end

function S.server_failure_retries(t)
  local env = M.load(nil, { createServerFails = true })
  t.has(env.props["Status"], "Not listening")
  local n = 0
  for _, c in ipairs(env.calls) do if c.fn == "CreateServer" then n = n + 1 end end
  env.advance(10000)
  local n2 = 0
  for _, c in ipairs(env.calls) do if c.fn == "CreateServer" then n2 = n2 + 1 end end
  t.eq(n2, n + 1)
end

function S.request_timeout(t)
  local env = M.load()
  env.connect(77)
  env.send(77, "POST /webhook/1 HTTP/1.1\r\nContent-Length: 10\r\n\r\nabc")
  env.advance(10000)
  t.has(env.sent[77], "408")
  t.eq(env.contacts[101], "OPENED")
end

function S.malformed_and_too_large(t)
  local env = M.load()
  t.eq(env.status(env.request("hello\r\n\r\n")), 400)
  t.eq(env.status(env.request("POST /webhook/1 HTTP/1.1\r\nContent-Length: 999999\r\n\r\n")), 413)
end

function S.cooldown_through_http(t)
  local env = M.load({ ["Webhook 1 Cooldown Seconds"] = "30" })
  env.post("/webhook/1", "")
  local resp = env.post("/webhook/1", "")
  t.has(resp, '"triggered":[]')
  t.eq(env.vars["WEBHOOK_1_COUNT"], "1")
end

-- Every property the driver reads or writes exists in driver.xml, and every command/action too.
function S.xml_consistency(t)
  local xml = io.open("src/driver.xml"):read("*a")
  local names = {}
  for block in xml:gmatch("<property>(.-)</property>") do names[block:match("<name>(.-)</name>")] = true end
  local lua = io.open("src/driver.lua"):read("*a")
  for _, n in ipairs({ "Driver Version", "Status", "Last Webhook", "Listen Port", "Access Token",
                       "Accept GET Requests", "Debug Mode", "Webhook Count" }) do
    t.ok(names[n], "missing property " .. n)
    t.has(lua, '"' .. n .. '"')
  end
  for i = 1, 16 do
    for _, f in ipairs({ "Name", "URL", "Path", "Body Filter", "Contact Mode", "Pulse Seconds", "Cooldown Seconds" }) do
      t.ok(names["Webhook " .. i .. " " .. f], "missing Webhook " .. i .. " " .. f)
    end
    t.has(xml, "<id>" .. (100 + i) .. "</id>")
  end
  for _, c in ipairs({ "Simulate Webhook", "Close Contact", "Open Contact", "Reset All Contacts" }) do
    t.has(xml, "<name>" .. c .. "</name>")
    t.has(lua, '"' .. c .. '"')
  end
  for a in xml:gmatch("<action>.-<command>(.-)</command>") do t.has(lua, '["' .. a .. '"]', "action " .. a) end
  for _, m in ipairs({ "Pulse", "Toggle", "Latch Closed" }) do t.has(xml, "<item>" .. m .. "</item>") end
end

return S
