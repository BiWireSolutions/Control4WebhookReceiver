--[[
  lib/http.lua - minimal HTTP/1.x request parser and response builder (pure Lua 5.1, no C4 calls).

  The controller hands us raw TCP chunks (C4:CreateServer with an empty delimiter), so a request
  can arrive split across several OnServerDataIn calls, or several requests can never arrive at
  once (we answer with "Connection: close"). One Parser per client connection:

    local p = H.newParser({ maxHeader = 16384, maxBody = 65536 })
    local status, req = p:feed(chunk)
      status == "incomplete"  -> wait for more data (req == nil)
      status == "continue"    -> client sent "Expect: 100-continue"; send H.CONTINUE, keep feeding
      status == "complete"    -> req = { method, target, path, query = {k=v}, version,
                                         headers = {lower-name = value}, body }
      status == "error"       -> req = { code = 400|413|431|501, reason = "..." }

  Helpers: H.urlDecode(s), H.parseQuery(s), H.normalizePath(s), H.response(code, body, ctype).
]]

local H = {}

local find, sub, lower, gsub, match, format, char =
  string.find, string.sub, string.lower, string.gsub, string.match, string.format, string.char

H.CONTINUE = "HTTP/1.1 100 Continue\r\n\r\n"

H.REASONS = {
  [200] = "OK", [400] = "Bad Request", [401] = "Unauthorized", [404] = "Not Found",
  [405] = "Method Not Allowed", [408] = "Request Timeout", [413] = "Payload Too Large",
  [429] = "Too Many Requests", [431] = "Request Header Fields Too Large",
  [500] = "Internal Server Error", [501] = "Not Implemented", [503] = "Service Unavailable",
}

function H.urlDecode(s)
  if not s then return "" end
  s = gsub(s, "+", " ")
  s = gsub(s, "%%(%x%x)", function(h) return char(tonumber(h, 16)) end)
  return s
end

-- "a=1&b=two%20words&flag" -> { a = "1", b = "two words", flag = "" }. Keys are lower-cased;
-- the first occurrence of a key wins.
function H.parseQuery(q)
  local out = {}
  if not q or q == "" then return out end
  for pair in string.gmatch(q, "[^&;]+") do
    local k, v = match(pair, "^([^=]*)=(.*)$")
    if not k then k, v = pair, "" end
    k = lower(H.urlDecode(k))
    if k ~= "" and out[k] == nil then out[k] = H.urlDecode(v) end
  end
  return out
end

-- Canonical form for matching: decoded, lower-case, one leading "/", no trailing "/",
-- repeated slashes collapsed. "" and "/" both become "/".
function H.normalizePath(p)
  p = H.urlDecode(p or "")
  p = lower(p)
  p = gsub(p, "^%s+", "")
  p = gsub(p, "%s+$", "")
  p = gsub(p, "\\", "/")
  if sub(p, 1, 1) ~= "/" then p = "/" .. p end
  p = gsub(p, "/+", "/")
  if #p > 1 then p = gsub(p, "/+$", "") end
  return p
end

local Parser = {}
Parser.__index = Parser

function H.newParser(opts)
  opts = opts or {}
  return setmetatable({
    buf = "",
    maxHeader = opts.maxHeader or 16384,
    maxBody = opts.maxBody or 65536,
    head = nil,          -- parsed request line + headers, once the blank line has arrived
    sentContinue = false,
    done = false,
  }, Parser)
end

local function fail(self, code, reason)
  self.done = true
  self.buf = ""
  return "error", { code = code, reason = reason }
end

local function parseHead(self, headText)
  local lines = {}
  for line in string.gmatch(headText .. "\n", "([^\n]*)\n") do
    line = gsub(line, "\r$", "")
    lines[#lines + 1] = line
  end
  -- Tolerate stray blank lines before the request line (RFC 9112 2.2).
  while lines[1] == "" do table.remove(lines, 1) end
  local method, target, version = match(lines[1] or "", "^(%u+)%s+(%S+)%s+HTTP/(%d%.%d)$")
  if not method then return nil, "malformed request line" end
  local headers = {}
  local last
  for i = 2, #lines do
    local line = lines[i]
    if line ~= "" then
      local k, v = match(line, "^([^:%s]+)%s*:%s*(.-)%s*$")
      if k then
        k = lower(k)
        if headers[k] then headers[k] = headers[k] .. ", " .. v else headers[k] = v end
        last = k
      elseif last and match(line, "^%s") then
        headers[last] = headers[last] .. " " .. (match(line, "^%s*(.-)%s*$"))   -- obsolete folding
      else
        return nil, "malformed header line"
      end
    end
  end
  local rawPath, rawQuery = match(target, "^([^?#]*)%??([^#]*)")
  -- Absolute-form targets ("http://host:port/path") reduce to their path.
  local absPath = match(rawPath, "^%a[%w+.-]*://[^/]*(/.*)$")
  if absPath then rawPath = absPath elseif match(rawPath, "^%a[%w+.-]*://[^/]*$") then rawPath = "/" end
  return {
    method = method,
    target = target,
    version = version,
    rawPath = rawPath,
    path = H.normalizePath(rawPath),
    query = H.parseQuery(rawQuery),
    headers = headers,
  }
end

-- Decodes as much of a chunked body as is buffered. Returns body | nil (incomplete) | false, err.
local function dechunk(s, maxBody)
  local pos, parts, total = 1, {}, 0
  while true do
    local e = find(s, "\r\n", pos, true)
    if not e then return nil end
    local sizeHex = match(sub(s, pos, e - 1), "^%s*(%x+)")
    if not sizeHex then return false, "bad chunk size" end
    local size = tonumber(sizeHex, 16)
    if size == 0 then
      -- Trailer section ends with an empty line; it may be just "\r\n".
      local rest = sub(s, e + 2)
      if sub(rest, 1, 2) == "\r\n" or find(rest, "\r\n\r\n", 1, true) then
        return table.concat(parts)
      end
      return nil
    end
    total = total + size
    if total > maxBody then return false, "too large" end
    local dataStart = e + 2
    if #s < dataStart + size + 1 then return nil end
    parts[#parts + 1] = sub(s, dataStart, dataStart + size - 1)
    pos = dataStart + size + 2           -- skip the CRLF after the chunk data
  end
end

function Parser:feed(chunk)
  if self.done then return "incomplete" end
  if chunk and chunk ~= "" then self.buf = self.buf .. chunk end

  if not self.head then
    local s, e = find(self.buf, "\r\n\r\n", 1, true)
    local s2, e2 = find(self.buf, "\n\n", 1, true)
    if s2 and (not s or s2 < s) then s, e = s2, e2 end
    if not s then
      if #self.buf > self.maxHeader then return fail(self, 431, "headers too large") end
      return "incomplete"
    end
    if s - 1 > self.maxHeader then return fail(self, 431, "headers too large") end
    local head, err = parseHead(self, sub(self.buf, 1, s - 1))
    if not head then return fail(self, 400, err) end
    self.head = head
    self.buf = sub(self.buf, e + 1)

    local te = lower(head.headers["transfer-encoding"] or "")
    if te ~= "" and te ~= "identity" then
      if not find(te, "chunked", 1, true) then return fail(self, 501, "unsupported transfer-encoding") end
      self.chunked = true
    else
      local cl = head.headers["content-length"]
      if cl then
        if not match(cl, "^%d+$") then return fail(self, 400, "bad content-length") end
        self.length = tonumber(cl)
        if self.length > self.maxBody then return fail(self, 413, "body too large") end
      else
        self.length = 0
      end
    end

    if lower(head.headers["expect"] or "") == "100-continue" and not self.sentContinue
      and (self.chunked or self.length > 0) and self.buf == "" then
      self.sentContinue = true
      return "continue"
    end
  end

  local body
  if self.chunked then
    local b, err = dechunk(self.buf, self.maxBody)
    if b == false then
      if err == "too large" then return fail(self, 413, "body too large") end
      return fail(self, 400, err)
    end
    if b == nil then
      if #self.buf > self.maxBody + 8192 then return fail(self, 413, "body too large") end
      return "incomplete"
    end
    body = b
  else
    if #self.buf < self.length then return "incomplete" end
    body = sub(self.buf, 1, self.length)
  end

  self.done = true
  self.buf = ""
  local req = self.head
  req.body = body
  return "complete", req
end

-- Escapes a Lua string as a JSON string literal (ASCII control characters only; UTF-8 passes).
function H.jsonString(s)
  s = tostring(s)
  s = gsub(s, '[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\"
    elseif c == "\n" then return "\\n" elseif c == "\r" then return "\\r" elseif c == "\t" then return "\\t" end
    return format("\\u%04x", string.byte(c))
  end)
  return '"' .. s .. '"'
end

function H.response(code, body, contentType, extraHeaders)
  body = body or ""
  local lines = {
    format("HTTP/1.1 %d %s", code, H.REASONS[code] or "Unknown"),
    "Content-Type: " .. (contentType or "application/json"),
    "Content-Length: " .. #body,
    "Connection: close",
    "Cache-Control: no-store",
    "Server: Control4-Webhook-Receiver",
  }
  for _, h in ipairs(extraHeaders or {}) do lines[#lines + 1] = h end
  return table.concat(lines, "\r\n") .. "\r\n\r\n" .. body
end

return H
