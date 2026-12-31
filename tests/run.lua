--[[
  tests/run.lua - tiny test runner. Run from the repository root:
      lua5.1 tests/run.lua        luajit tests/run.lua
  Every tests/test_*.lua returns a table of { name = function(t) ... end }.
]]

package.path = "./src/?.lua;./?.lua;" .. package.path

local files = { "tests/test_http.lua", "tests/test_hooks.lua", "tests/test_driver.lua" }
local pass, fail = 0, 0

local T = {}
function T.eq(a, b, msg)
  if a ~= b then error(string.format("%sexpected %s, got %s", msg and (msg .. ": ") or "",
    tostring(b), tostring(a)), 2) end
end
function T.ok(v, msg) if not v then error(msg or "expected truthy value", 2) end end
function T.has(s, sub, msg)
  if type(s) ~= "string" or not string.find(s, sub, 1, true) then
    error(string.format("%sexpected %q to contain %q", msg and (msg .. ": ") or "", tostring(s), sub), 2)
  end
end

for _, f in ipairs(files) do
  local suite = dofile(f)
  local names = {}
  for name in pairs(suite) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local ok, err = pcall(suite[name], T)
    if ok then
      pass = pass + 1
    else
      fail = fail + 1
      io.write(string.format("FAIL %s :: %s\n     %s\n", f, name, tostring(err)))
    end
  end
end

io.write(string.format("%s: %d passed, %d failed\n", _VERSION .. (jit and (" / " .. jit.version) or ""),
  pass, fail))
os.exit(fail == 0 and 0 or 1)
