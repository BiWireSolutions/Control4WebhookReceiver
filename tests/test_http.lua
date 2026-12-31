local H = require("lib.http")

local S = {}

function S.simple_post(t)
  local p = H.newParser()
  local st, req = p:feed("POST /Webhook/1/?token=abc%20d&x=1 HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello")
  t.eq(st, "complete")
  t.eq(req.method, "POST")
  t.eq(req.path, "/webhook/1")
  t.eq(req.query.token, "abc d")
  t.eq(req.query.x, "1")
  t.eq(req.headers["content-length"], "5")
  t.eq(req.body, "hello")
end

function S.split_across_chunks(t)
  local p = H.newParser()
  local raw = "POST /a HTTP/1.1\r\nContent-Length: 11\r\n\r\nhello world"
  for i = 1, #raw - 1 do
    local st = p:feed(raw:sub(i, i))
    t.eq(st, "incomplete", "byte " .. i)
  end
  local st, req = p:feed(raw:sub(-1))
  t.eq(st, "complete")
  t.eq(req.body, "hello world")
end

function S.bare_lf_and_no_body(t)
  local st, req = H.newParser():feed("GET /x HTTP/1.0\nHost: y\n\n")
  t.eq(st, "complete")
  t.eq(req.body, "")
  t.eq(req.headers.host, "y")
end

function S.chunked(t)
  local p = H.newParser()
  local st = p:feed("POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n")
  t.eq(st, "incomplete")
  local st2, req = p:feed("6;ext=1\r\n world\r\n0\r\n\r\n")
  t.eq(st2, "complete")
  t.eq(req.body, "hello world")
end

function S.expect_continue(t)
  local p = H.newParser()
  local st = p:feed("POST /c HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 3\r\n\r\n")
  t.eq(st, "continue")
  local st2, req = p:feed("abc")
  t.eq(st2, "complete")
  t.eq(req.body, "abc")
end

function S.errors(t)
  local st, e = H.newParser():feed("garbage\r\n\r\n")
  t.eq(st, "error"); t.eq(e.code, 400)
  st, e = H.newParser({ maxBody = 10 }):feed("POST / HTTP/1.1\r\nContent-Length: 11\r\n\r\n")
  t.eq(st, "error"); t.eq(e.code, 413)
  st, e = H.newParser({ maxHeader = 20 }):feed("POST / HTTP/1.1\r\nX-Long: aaaaaaaaaaaaaaaaaaaaaaa")
  t.eq(st, "error"); t.eq(e.code, 431)
  st, e = H.newParser():feed("POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n")
  t.eq(st, "error"); t.eq(e.code, 501)
  st, e = H.newParser():feed("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n")
  t.eq(st, "error"); t.eq(e.code, 400)
end

function S.absolute_target(t)
  local st, req = H.newParser():feed("POST http://host:8095/hook?a=b HTTP/1.1\r\n\r\n")
  t.eq(st, "complete")
  t.eq(req.path, "/hook")
  t.eq(req.query.a, "b")
end

function S.normalize(t)
  t.eq(H.normalizePath(""), "/")
  t.eq(H.normalizePath("/"), "/")
  t.eq(H.normalizePath("webhook/1"), "/webhook/1")
  t.eq(H.normalizePath("  //Front%20Door//  "), "/front door")
end

function S.response(t)
  local r = H.response(200, '{"ok":true}')
  t.has(r, "HTTP/1.1 200 OK\r\n")
  t.has(r, "Content-Length: 11\r\n")
  t.has(r, "Connection: close\r\n")
  t.ok(r:sub(-11) == '{"ok":true}')
  t.eq(H.jsonString('a"b\\c\n'), '"a\\"b\\\\c\\n"')
end

return S
