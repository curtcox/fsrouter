local mime = require("mime")
local socket = require("socket")
local system = require("system")

local HTTP_METHODS = {
  GET = true,
  HEAD = true,
  POST = true,
  PUT = true,
  DELETE = true,
  PATCH = true,
  OPTIONS = true,
}

local MIME_TYPES = {
  [".json"] = "application/json",
  [".txt"] = "text/plain",
  [".html"] = "text/html",
  [".js"] = "application/javascript",
  [".css"] = "text/css",
  [".xml"] = "application/xml",
  [".png"] = "image/png",
  [".jpg"] = "image/jpeg",
  [".jpeg"] = "image/jpeg",
  [".gif"] = "image/gif",
  [".svg"] = "image/svg+xml",
}

local path_sep = package.config:sub(1, 1)

-- JSON keeps {} apart from [] and null from nothing, so that schemas reach a client as they were written.
-- Any other table is encoded as an array or object by its keys.
local JSON_NULL = {}
local Object = {} -- keys: the names in order; values: by name
local Array = {}
local Number = {} -- text: the number as it was written

local function object_set(object, key, value)
  if object.values[key] == nil then
    object.keys[#object.keys + 1] = key
  end
  object.values[key] = value
  return object
end

-- An object of the given names and values, without the names whose value is nil.
local function new_object(...)
  local object = setmetatable({ keys = {}, values = {} }, Object)
  local items = table.pack(...)
  for i = 1, items.n, 2 do
    if items[i + 1] ~= nil then
      object_set(object, items[i], items[i + 1])
    end
  end
  return object
end

local function new_array(items)
  return setmetatable(items, Array)
end

local function is_object(value)
  return getmetatable(value) == Object
end

local function to_utf8(value)
  if utf8.len(value) then
    return value
  end
  local parts = {}
  local position = 1
  while position <= #value do
    local length, bad = utf8.len(value, position)
    if length then
      parts[#parts + 1] = value:sub(position)
      break
    end
    parts[#parts + 1] = value:sub(position, bad - 1) .. "\u{FFFD}"
    position = bad + 1
  end
  return table.concat(parts)
end

local JSON_ESCAPES = { ["\\"] = "\\\\", ['"'] = '\\"', ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function json_string(value)
  return '"' .. to_utf8(value):gsub('[\0-\31\\"]', function(character)
    return JSON_ESCAPES[character] or string.format("\\u%04x", character:byte())
  end) .. '"'
end

local function json_encode(value)
  local t = type(value)
  if t == "nil" or value == JSON_NULL then
    return "null"
  end
  if t == "boolean" then
    return value and "true" or "false"
  end
  if t == "number" then
    return tostring(value)
  end
  if t == "string" then
    return json_string(value)
  end
  if t == "table" then
    local kind = getmetatable(value)
    if kind == Number then
      return value.text
    end
    local parts = {}
    if kind == Object then
      for _, key in ipairs(value.keys) do
        parts[#parts + 1] = json_string(key) .. ":" .. json_encode(value.values[key])
      end
      return "{" .. table.concat(parts, ",") .. "}"
    end
    local is_array = true
    local max_index = 0
    for key, _ in pairs(value) do
      if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
        is_array = false
        break
      end
      if key > max_index then
        max_index = key
      end
    end
    if is_array then
      for i = 1, max_index do
        parts[#parts + 1] = json_encode(value[i])
      end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    for key, item in pairs(value) do
      parts[#parts + 1] = json_encode(tostring(key)) .. ":" .. json_encode(item)
    end
    table.sort(parts)
    return "{" .. table.concat(parts, ",") .. "}"
  end
  error("unsupported json type: " .. t)
end

local JSON_UNESCAPES = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
local JSON_WORDS = { t = { "true", true }, f = { "false", false }, n = { "null", JSON_NULL } }

-- The value that the text holds, or an error that says why it is not JSON.
local function json_decode(text)
  if not utf8.len(text) then
    error("it is not UTF-8", 0)
  end
  local position = 1

  local function fail()
    error("it is not valid JSON at byte " .. position, 0)
  end

  -- The next character that is not white space, which stays unread.
  local function peek()
    position = text:find("[^ \t\n\r]", position) or #text + 1
    return text:sub(position, position)
  end

  local function hex4(at)
    local digits = text:match("^%x%x%x%x", at)
    return digits and tonumber(digits, 16)
  end

  local function read_string()
    local parts = {}
    position = position + 1
    while true do
      local stop = text:find('[\0-\31\\"]', position)
      if not stop then
        fail()
      end
      parts[#parts + 1] = text:sub(position, stop - 1)
      position = stop
      local found = text:sub(stop, stop)
      if found == '"' then
        position = stop + 1
        return table.concat(parts)
      elseif found ~= "\\" then
        fail()
      end
      local escape = text:sub(stop + 1, stop + 1)
      if escape == "u" then
        local code = hex4(stop + 2) or fail()
        position = stop + 6
        if code >= 0xD800 and code < 0xDC00 and text:sub(position, position + 1) == "\\u" then
          local low = hex4(position + 2) or fail()
          if low >= 0xDC00 and low < 0xE000 then
            code = 0x10000 + (code - 0xD800) * 0x400 + low - 0xDC00
            position = position + 6
          end
        end
        -- Half of a pair becomes bytes that are not UTF-8, which every use of the text checks for.
        parts[#parts + 1] = utf8.char(code)
      else
        parts[#parts + 1] = JSON_UNESCAPES[escape] or fail()
        position = stop + 2
      end
    end
  end

  local read_value

  local function read_items(close, read_item)
    position = position + 1
    if peek() == close then
      position = position + 1
      return
    end
    while true do
      read_item()
      local found = peek()
      if found ~= "," and found ~= close then
        fail()
      end
      position = position + 1
      if found == close then
        return
      end
    end
  end

  read_value = function()
    local first = peek()
    if first == "{" then
      local object = new_object()
      read_items("}", function()
        if peek() ~= '"' then
          fail()
        end
        local key = read_string()
        if peek() ~= ":" then
          fail()
        end
        position = position + 1
        object_set(object, key, read_value())
      end)
      return object
    elseif first == "[" then
      local array = new_array({})
      read_items("]", function()
        array[#array + 1] = read_value()
      end)
      return array
    elseif first == '"' then
      return read_string()
    elseif first:match("[%d-]") then
      local number = text:match("^-?%d+", position)
      if not number or number:match("^-?0%d") then
        fail()
      end
      number = number .. (text:match("^%.%d+", position + #number) or "")
      number = number .. (text:match("^[eE][+-]?%d+", position + #number) or "")
      position = position + #number
      return setmetatable({ text = number }, Number)
    end
    local word = JSON_WORDS[first]
    if not word or text:sub(position, position + #word[1] - 1) ~= word[1] then
      fail()
    end
    position = position + #word[1]
    return word[2]
  end

  local value = read_value()
  if peek() ~= "" then
    fail()
  end
  return value
end

local function env_or(key, fallback)
  local value = os.getenv(key)
  if value == nil or value == "" then
    return fallback
  end
  return value
end

local function parse_timeout(value)
  local parsed = tonumber(value)
  if not parsed or parsed <= 0 then
    return 30
  end
  return math.floor(parsed)
end

local function trim_trailing_slash(path)
  if path == "/" then
    return "/"
  end
  return (path:gsub("/+$", ""))
end

local function percent_decode(segment)
  return (segment:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function normalize_request_path(path)
  local collapsed = path:gsub("/+", "/")
  if collapsed == "" then
    collapsed = "/"
  end
  local trimmed = trim_trailing_slash(collapsed)
  local segs = {}
  for segment in trimmed:gmatch("[^/]+") do
    local decoded = percent_decode(segment)
    -- An encoded separator can hide a ".." inside one segment.
    local as_path = "/" .. decoded:gsub("\\", "/") .. "/"
    if decoded:find("\0", 1, true) or as_path:find("/../", 1, true) then
      error("invalid_path")
    end
    segs[#segs + 1] = decoded
  end
  return segs
end

local function path_join(...)
  local parts = { ... }
  return table.concat(parts, path_sep)
end

local function dirname(path)
  local normalized = path:gsub(path_sep .. "+$", "")
  local match = normalized:match("^(.*)" .. path_sep .. "[^" .. path_sep .. "]+$")
  if not match or match == "" then
    return "."
  end
  return match
end

local function basename(path)
  return path:match("[^" .. path_sep .. "]+$") or path
end

local function split_ext(path)
  local ext = path:match("(%.[^%." .. path_sep .. "]+)$")
  return ext
end

local function is_executable(path)
  local process = io.popen("test -x " .. string.format("%q", path) .. " && printf 1 || printf 0", "r")
  if not process then
    return false
  end
  local out = process:read("*a") or ""
  process:close()
  return out:match("1") ~= nil
end

local function list_tree(root)
  local cmd = "find " .. string.format("%q", root) .. " -type f -print"
  local process = assert(io.popen(cmd, "r"))
  local items = {}
  for line in process:lines() do
    items[#items + 1] = line
  end
  local ok = process:close()
  if ok == nil then
    error("failed to scan route dir")
  end
  table.sort(items)
  return items
end

local function new_node(param_name)
  return {
    literal = {},
    literal_order = {},
    param = nil,
    param_name = param_name or "",
    handlers = {},
    implicit_handler = nil,
  }
end

local function build_tree(route_dir)
  local root = new_node()
  local files = list_tree(route_dir)
  for _, file_path in ipairs(files) do
    local method = string.upper(basename(file_path))
    if HTTP_METHODS[method] then
      local rel_dir = dirname(file_path):sub(#route_dir + 1)
      rel_dir = rel_dir:gsub("^" .. path_sep .. "+", "")
      local cur = root
      if rel_dir ~= "" and rel_dir ~= "." then
        for seg in rel_dir:gmatch("[^" .. path_sep .. "]+") do
          if seg:sub(1, 1) == ":" then
            if not cur.param then
              cur.param = new_node(seg:sub(2))
            end
            cur = cur.param
          else
            if not cur.literal[seg] then
              cur.literal[seg] = new_node()
              cur.literal_order[#cur.literal_order + 1] = seg
              table.sort(cur.literal_order)
            end
            cur = cur.literal[seg]
          end
        end
      end
      cur.handlers[method] = file_path
    elseif is_executable(file_path) then
      local rel = file_path:sub(#route_dir + 1)
      rel = rel:gsub("^" .. path_sep .. "+", "")
      local cur = root
      if rel ~= "" and rel ~= "." then
        for seg in rel:gmatch("[^" .. path_sep .. "]+") do
          if seg:sub(1, 1) == ":" then
            if not cur.param then
              cur.param = new_node(seg:sub(2))
            end
            cur = cur.param
          else
            if not cur.literal[seg] then
              cur.literal[seg] = new_node()
              cur.literal_order[#cur.literal_order + 1] = seg
              table.sort(cur.literal_order)
            end
            cur = cur.literal[seg]
          end
        end
      end
      cur.implicit_handler = file_path
    end
  end
  return root
end

local function match_node(root, segs)
  local params = {}
  local cur = root
  for _, seg in ipairs(segs) do
    if cur.literal[seg] then
      cur = cur.literal[seg]
    elseif cur.param then
      params[cur.param.param_name] = seg
      cur = cur.param
    else
      return nil, nil
    end
  end
  return cur, params
end

-- The handler that answers the method at a matched node, or nil.
local function handler_for(node, method)
  return node.handlers[method] or (method == "HEAD" and node.handlers.GET) or node.implicit_handler
end

local function join_prefix(prefix, seg)
  if prefix == "" then
    return seg
  end
  return prefix .. "/" .. seg
end

local function collect_routes(node, prefix, items)
  local route = prefix == "" and "/" or "/" .. prefix
  for method, file_path in pairs(node.handlers) do
    local tag = is_executable(file_path) and "exec" or "static"
    items[#items + 1] = { route = route, method = method, path = file_path, tag = tag }
  end
  if node.implicit_handler then
    local tag = is_executable(node.implicit_handler) and "exec" or "static"
    items[#items + 1] = { route = route, method = "*", path = node.implicit_handler, tag = tag }
  end
  table.sort(node.literal_order)
  for _, seg in ipairs(node.literal_order) do
    collect_routes(node.literal[seg], join_prefix(prefix, seg), items)
  end
  if node.param then
    collect_routes(node.param, join_prefix(prefix, ":" .. node.param.param_name), items)
  end
end

-- Logs every route, and returns them by pattern and then method.
local function print_routes(root, route_dir)
  io.stderr:write("routes from " .. route_dir .. ":\n")
  local items = {}
  collect_routes(root, "", items)
  table.sort(items, function(a, b)
    if a.route == b.route then
      return a.method < b.method
    end
    return a.route < b.route
  end)
  for _, item in ipairs(items) do
    io.stderr:write(string.format("  %-7s %-45s → %s [%s]\n", item.method, item.route, item.path, item.tag))
  end
  io.stderr:flush()
  return items
end

local function split_host_port(value)
  if not value or value == "" then
    return "", ""
  end
  if value:sub(1, 1) == "[" then
    local host, port = value:match("^%[([^%]]+)%]%:(.+)$")
    if host then
      return host, port
    end
    local bare = value:match("^%[([^%]]+)%]$")
    return bare or "", ""
  end
  local a, b = value:match("^(.-):([^:]+)$")
  if a and b and not a:find(":", 1, true) then
    return a, b
  end
  return value, ""
end

local function env_key(value)
  return string.upper((value:gsub("-", "_")))
end

local function parse_query(raw_query)
  local out = {}
  if not raw_query or raw_query == "" then
    return out
  end
  for pair in raw_query:gmatch("[^&]+") do
    local key, value = pair:match("^([^=]*)=(.*)$")
    if key == nil then
      key = pair
      value = ""
    end
    key = percent_decode(key:gsub("+", " "))
    value = percent_decode(value:gsub("+", " "))
    out[#out + 1] = { key = key, value = value }
  end
  return out
end

local function build_env(request, params, listen_addr)
  local env = {}
  for key, value in pairs(request.server_env or {}) do
    env[key] = value
  end
  env.REQUEST_METHOD = request.method
  env.REQUEST_URI = request.target
  env.REQUEST_PATH = request.path
  env.QUERY_STRING = request.query or ""
  env.CONTENT_TYPE = request.headers["content-type"] or ""
  env.CONTENT_LENGTH = request.headers["content-length"] or ""
  env.REMOTE_ADDR = request.remote_addr or ""

  -- An MCP call has the server_host of the connection that carried it, which over stdio is empty.
  local server_name, server_port = split_host_port(request.server_host or request.headers.host or listen_addr)
  env.SERVER_NAME = server_name
  if server_port ~= "" or server_name == "" then
    env.SERVER_PORT = server_port
  end

  for key, value in pairs(params) do
    env["PARAM_" .. env_key(key)] = value
  end

  local seen_query = {}
  for _, item in ipairs(parse_query(request.query)) do
    if not seen_query[item.key] then
      seen_query[item.key] = true
      env["QUERY_" .. env_key(item.key)] = item.value
    end
  end

  local seen_headers = {}
  for key, value in pairs(request.headers) do
    local lower = string.lower(key)
    if not seen_headers[lower] and lower ~= "content-type" and lower ~= "content-length" then
      seen_headers[lower] = true
      env["HTTP_" .. string.upper((key:gsub("-", "_")))] = value
    end
  end

  return env
end

local function exit_to_status(code)
  if code == 0 then
    return 200
  end
  if code == 1 then
    return 400
  end
  return 500
end

local function content_type_for(path)
  local ext = split_ext(path)
  return MIME_TYPES[ext] or "application/octet-stream"
end

local function read_file(path)
  local file = assert(io.open(path, "rb"))
  local data = file:read("*a") or ""
  file:close()
  return data
end

local function write_file(path, data)
  local file = assert(io.open(path, "wb"))
  file:write(data)
  file:close()
end

local function shell_quote(value)
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

-- Runs the handler in place of itself, with the environment from a file, so that no shell sees any of the
-- request. Says in another file why the handler did not start.
local LAUNCHER = [[
my ($seconds, $env, $failed, $cwd, $path) = @ARGV;
open my $in, "<", $env or die "$env: $!";
%ENV = ();
{ local $/ = "\0"; while (<$in>) { chomp; my ($key, $value) = split /=/, $_, 2; $ENV{$key} = $value } }
$SIG{INT} = $SIG{QUIT} = "DEFAULT";
if (chdir $cwd) { alarm $seconds; exec { $path } $path }
my $why = "$!";
open my $out, ">", $failed or die "$failed: $!";
print $out $why;
exit 127;
]]

local CANCELLED = {}

-- Runs a command like os.execute, but lets `wait` do other things until it has ended or is no longer
-- wanted. The shell kills the command when its input ends, so also when this server goes away.
local function run_watched(command, state_path, wait)
  local script = "exec 3<&0; " .. command .. " 3<&- & command=$!; "
    .. "{ read line; kill -9 $command; } <&3 3<&- & watcher=$!; "
    .. "wait $command; code=$?; kill $watcher; echo $code >" .. shell_quote(state_path)
  local shell = assert(io.popen("{ " .. script .. "; } >/dev/null 2>&1", "w"))
  local code
  local wanted = wait(function()
    code = tonumber(read_file(state_path):match("^(%d+)\n"))
    return code ~= nil
  end)
  shell:close()
  if not wanted then
    error(CANCELLED, 0)
  end
  return code
end

local function run_handler(handler_path, request, env, timeout_seconds)
  local env_parts = {}
  for key, value in pairs(env) do
    if key:find("\0", 1, true) or value:find("\0", 1, true) then
      return { exec_error = "the request has a null byte" }
    end
    env_parts[#env_parts + 1] = key .. "=" .. value .. "\0"
  end
  table.sort(env_parts)

  local paths = {}
  for _, name in ipairs({ "env", "failed", "stdin", "stdout", "stderr", "state" }) do
    paths[name] = os.tmpname()
  end
  write_file(paths.env, table.concat(env_parts))
  write_file(paths.stdin, request.body)
  local command = table.concat({
    "perl -e", shell_quote(LAUNCHER),
    shell_quote(tostring(timeout_seconds)),
    shell_quote(paths.env),
    shell_quote(paths.failed),
    shell_quote(dirname(handler_path)),
    shell_quote(handler_path),
    "<" .. shell_quote(paths.stdin),
    ">" .. shell_quote(paths.stdout),
    "2>" .. shell_quote(paths.stderr),
  }, " ")

  local result = {}
  local ok, problem = pcall(function()
    if request.wait then
      result.exit_code = run_watched(command, paths.state, request.wait)
    else
      local _, reason, code = os.execute(command)
      result.exit_code = reason == "signal" and 128 + code or code
    end
    result.stdout = read_file(paths.stdout)
    result.stderr = read_file(paths.stderr)
    local failed = read_file(paths.failed)
    result.exec_error = failed ~= "" and failed or nil
  end)
  for _, path in pairs(paths) do
    os.remove(path)
  end
  if not ok then
    error(problem, 0)
  end
  result.timed_out = result.exit_code == 142 or result.exit_code == 124
  return result
end

local function status_reason(status)
  local map = {
    [200] = "OK",
    [202] = "Accepted",
    [400] = "Bad Request",
    [403] = "Forbidden",
    [404] = "Not Found",
    [405] = "Method Not Allowed",
    [500] = "Internal Server Error",
    [502] = "Bad Gateway",
    [504] = "Gateway Timeout",
  }
  return map[status] or "OK"
end

local function send_response(client, method, status, headers, body)
  if client.capture then
    return client:capture(status, headers, method == "HEAD" and "" or body)
  end
  headers["Content-Length"] = tostring(#body)
  headers["Connection"] = "close"
  client:send(string.format("HTTP/1.1 %d %s\r\n", status, status_reason(status)))
  for key, value in pairs(headers) do
    client:send(key .. ": " .. value .. "\r\n")
  end
  client:send("\r\n")
  if method ~= "HEAD" then
    client:send(body)
  end
end

local function write_json(client, method, status, payload, extra_headers)
  local body = json_encode(payload)
  local headers = extra_headers or {}
  headers["Content-Type"] = "application/json"
  send_response(client, method, status, headers, body)
  return status
end

local function serve_static(client, method, handler_path)
  local ok, data = pcall(read_file, handler_path)
  if not ok then
    return write_json(client, method, 500, { error = "static_read_failed", message = tostring(data) })
  end
  send_response(client, method, 200, { ["Content-Type"] = content_type_for(handler_path) }, data)
  return 200
end

local function is_dir(path)
  local process = io.popen("test -d " .. string.format("%q", path) .. " && printf 1 || printf 0", "r")
  if not process then return false end
  local out = process:read("*a") or ""
  process:close()
  return out:match("1") ~= nil
end

local function is_file(path)
  local f = io.open(path, "r")
  if f then f:close() return true end
  return false
end

local function list_dir_entries(path)
  local process = io.popen("ls -1 " .. string.format("%q", path) .. " 2>/dev/null", "r")
  if not process then return {} end
  local entries = {}
  for line in process:lines() do
    entries[#entries + 1] = line
  end
  process:close()
  table.sort(entries)
  return entries
end

local SINGLE_USER = "fsrouter is a single-user app for your own computer. Everything here runs as you, with no sign-in."

local function serve_dir_listing(client, method, dir_path, request_path)
  local entries = list_dir_entries(dir_path)
  local title = "Index of " .. (request_path or "/")
  local parts = { "<!DOCTYPE html><html><head><title>" .. title .. "</title></head><body><h1>" .. title .. "</h1><ul>" }
  if request_path and request_path ~= "/" then
    parts[#parts + 1] = '<li><a href="../">../</a></li>'
  end
  for _, name in ipairs(entries) do
    local full = dir_path .. "/" .. name
    if is_dir(full) then
      parts[#parts + 1] = '<li><a href="' .. name .. '/">' .. name .. '/</a></li>'
    else
      parts[#parts + 1] = '<li><a href="' .. name .. '">' .. name .. '</a></li>'
    end
  end
  parts[#parts + 1] = "</ul><footer><p>" .. SINGLE_USER .. "</p></footer></body></html>"
  local body = table.concat(parts, "\n")
  send_response(client, method, 200, { ["Content-Type"] = "text/html; charset=utf-8" }, body)
  return 200
end

local handle_handler

local function find_directory_index(dir_path)
  for _, name in ipairs({ "index.html", "index.htm" }) do
    local candidate = dir_path .. "/" .. name
    if is_file(candidate) then
      return "static", candidate
    end
  end

  local entries = list_dir_entries(dir_path)
  for _, name in ipairs(entries) do
    local candidate = dir_path .. "/" .. name
    if name:match("^index%.") and is_file(candidate) and is_executable(candidate) then
      return "exec", candidate
    end
  end
  return nil, nil
end

local function serve_filesystem_fallback(client, request, segs, route_dir, timeout_seconds, listen_addr)
  local parts = { route_dir }
  for _, seg in ipairs(segs) do
    if seg:find("/", 1, true) then
      return write_json(client, request.method, 404, { error = "not_found", path = request.path })
    end
    parts[#parts + 1] = seg
  end
  local fallback = table.concat(parts, "/")
  if is_dir(fallback) then
    local kind, candidate = find_directory_index(fallback)
    if kind then
      return handle_handler(client, request, candidate, {}, timeout_seconds, listen_addr)
    end
    return serve_dir_listing(client, request.method, fallback, request.path)
  end
  if is_file(fallback) then
    return handle_handler(client, request, fallback, {}, timeout_seconds, listen_addr)
  end
  return write_json(client, request.method, 404, { error = "not_found", path = request.path })
end

local function parse_request(client)
  local request_line, err = client:receive("*l")
  if not request_line then
    return nil, err
  end
  local method, target, version = request_line:match("^(%S+)%s+(%S+)%s+(HTTP/%d+%.%d+)$")
  if not method then
    return nil, "bad_request"
  end
  local headers = {}
  while true do
    local line, line_err = client:receive("*l")
    if not line then
      return nil, line_err
    end
    if line == "" then
      break
    end
    local key, value = line:match("^([^:]+):%s*(.*)$")
    if key then
      headers[string.lower(key)] = value
      headers[key] = value
    end
  end
  local path, query = target:match("^([^?]*)%??(.*)$")
  local length = tonumber(headers["content-length"] or "0") or 0
  local body = ""
  if length > 0 then
    body = client:receive(length) or ""
  end
  return {
    method = string.upper(method),
    target = target,
    version = version,
    headers = headers,
    path = path,
    query = query,
    body = body,
  }
end

local function log_result(method, path, status, start_time)
  local elapsed = socket.gettime() - start_time
  io.stderr:write(string.format("%s %s → %d (%.6fs)\n", method, path, status, elapsed))
  io.stderr:flush()
end

handle_handler = function(client, request, handler_path, params, timeout_seconds, listen_addr)
  if not is_executable(handler_path) then
    return serve_static(client, request.method, handler_path)
  end
  local env = build_env(request, params or {}, listen_addr)
  local result = run_handler(handler_path, request, env, timeout_seconds)
  if result.exec_error then
    io.stderr:write("  exec failed: " .. handler_path .. ": " .. result.exec_error .. "\n")
    io.stderr:flush()
    return write_json(client, request.method, 502, { error = "exec_failed", message = result.exec_error })
  end
  if result.timed_out then
    return write_json(client, request.method, 504, { error = "handler_timeout", timeout_seconds = timeout_seconds })
  end
  if result.stderr ~= "" then
    io.stderr:write("  [handler stderr] " .. result.stderr:gsub("[\r\n]+$", "") .. "\n")
    io.stderr:flush()
  end
  local body = result.stdout
  if body == "" and result.exit_code ~= 0 and result.stderr ~= "" then
    body = result.stderr
  end
  local status = exit_to_status(result.exit_code)
  send_response(client, request.method, status, { ["Content-Type"] = "application/json" }, body)
  return status
end

-- MCP definition files (spec/MCP.md §2, §3, §5; section numbers below refer to it)

local DEFINITION = "mcp.json"
local BODY_METHODS = { POST = true, PUT = true, PATCH = true }
local CALL_METHODS = { GET = true, POST = true, PUT = true, PATCH = true, DELETE = true }

local function log_line(text)
  io.stderr:write(text .. "\n")
  io.stderr:flush()
end

local function contains(items, wanted)
  for _, item in ipairs(items) do
    if item == wanted then
      return true
    end
  end
  return false
end

local function is_text(value)
  return type(value) == "string"
end

local function is_schema(value)
  return is_object(value) or type(value) == "boolean"
end

local function is_object_schema(value)
  if not is_object(value) or value.values.type ~= "object" then
    return false
  end
  local properties, required = value.values.properties, value.values.required
  if properties ~= nil then
    if not is_object(properties) then
      return false
    end
    for _, schema in pairs(properties.values) do
      if not is_schema(schema) then
        return false
      end
    end
  end
  if required ~= nil then
    if getmetatable(required) ~= Array then
      return false
    end
    for _, name in ipairs(required) do
      if not is_text(name) then
        return false
      end
    end
  end
  return true
end

local function is_content_header(name)
  local lower = string.lower(name)
  return lower == "content-type" or lower == "content-length"
end

local FILE_FIELDS = {
  tools = { "an object", is_object },
}
local ROOT_FIELDS = {
  default = { '"include" or "exclude"', function(value) return value == "include" or value == "exclude" end },
  name = { "text", is_text },
  instructions = { "text", is_text },
  tools = FILE_FIELDS.tools,
}
local ENTRY_FIELDS = {
  name = { "1 to 64 of A-Z a-z 0-9 _ -", function(value) return is_text(value) and #value <= 64 and value:find("^[%w_-]+$") ~= nil end },
  title = { "text", is_text },
  description = { "text", is_text },
  path = { 'a JSON Schema with "type": "object"', is_object_schema },
  query = { 'a JSON Schema with "type": "object", or false', function(value) return value == false or is_object_schema(value) end },
  headers = { 'a JSON Schema with "type": "object"', is_object_schema },
  body = { "a JSON Schema, true or false", is_schema },
  contentType = { "a content type", function(value) return is_text(value) and not value:find("[\0\r\n]") end },
  method = { "an HTTP method", function(value) return is_text(value) and HTTP_METHODS[value] ~= nil end },
  annotations = { "an object", is_object },
}

local function check_fields(object, fields, where)
  for _, name in ipairs(object.keys) do
    local field = fields[name]
    if not field then
      error(where .. 'unknown field "' .. name .. '"', 0)
    end
    if not field[2](object.values[name]) then
      error(where .. '"' .. name .. '" must be ' .. field[1], 0)
    end
  end
end

local function params_of(route)
  local params = {}
  for segment in route:gmatch("[^/]+") do
    if segment:sub(1, 1) == ":" and not contains(params, segment:sub(2)) then
      params[#params + 1] = segment:sub(2)
    end
  end
  return params
end

-- The regular files directly in a directory, by name: true for those that are executable.
local function files_in(directory)
  local process = assert(io.popen("cd " .. shell_quote(directory) .. ' && for f in * .*; do [ -f "$f" ] || continue; '
    .. 'if [ -x "$f" ]; then printf "x%s\\n" "$f"; else printf -- "-%s\\n" "$f"; fi; done', "r"))
  local files = {}
  for line in process:lines() do
    files[line:sub(2)] = line:sub(1, 1) == "x"
  end
  process:close()
  return files
end

-- The definition file directly in the directory and the files next to it, or nil. An executable one is a
-- handler (§2.1).
local function definition_at(directory)
  local path = path_join(directory, DEFINITION)
  local file, _, code = io.open(path, "rb")
  if file then
    file:close()
  elseif code == 2 or code == 20 then -- ENOENT, ENOTDIR
    return nil
  end
  local files = files_in(directory)
  if files[DEFINITION] ~= false then
    return nil
  end
  return path, files
end

-- What the file says, or an error that says why it is invalid (§5.1).
local function read_definition(server, path, files)
  local directory = dirname(path)
  local at_root = directory == server.route_dir
  local content = json_decode((read_file(path):gsub("^\u{FEFF}", "")))
  if not is_object(content) then
    error("it must hold one JSON object", 0)
  end
  check_fields(content, at_root and ROOT_FIELDS or FILE_FIELDS, "")
  if at_root and content.values.default == nil then
    error('"default" must be ' .. ROOT_FIELDS.default[1], 0)
  end
  local tools = content.values.tools or new_object()
  for _, key in ipairs(tools.keys) do
    local entry = tools.values[key]
    local where = 'tools: "' .. key .. '": '
    local is_method_file = HTTP_METHODS[string.upper(key)]
    if files[key] == nil or not (is_method_file or files[key]) then
      error(where .. "this is not a handler in this directory", 0)
    end
    if type(entry) ~= "boolean" then
      if not is_object(entry) then
        error(where .. "must be true, false or an object", 0)
      end
      check_fields(entry, ENTRY_FIELDS, where)
      entry = entry.values
      if entry.method and is_method_file then
        error(where .. '"method" is only for a handler of all methods', 0)
      end
      local handler = path_join(directory, key)
      -- A handler added since startup has no route yet.
      local route = handler:sub(#server.route_dir + 1)
      for _, item in ipairs(server.routes) do
        if item.path == handler then
          route = item.route
        end
      end
      if entry.path and entry.path.values.properties then
        for _, name in ipairs(entry.path.values.properties.keys) do
          if not contains(params_of(route), name) then
            error(where .. '"path" has "' .. name .. '", which is no parameter of ' .. route, 0)
          end
        end
      end
      if entry.headers and entry.headers.values.properties then
        for _, name in ipairs(entry.headers.values.properties.keys) do
          if is_content_header(name) then
            error(where .. '"headers" cannot have ' .. name, 0)
          end
        end
      end
    end
  end
  return content.values
end

-- §3.
local function tool_name(method, route)
  local parts = {}
  if method ~= "*" then
    parts[1] = string.lower(method)
  end
  for segment in route:gmatch("[^/]+") do
    parts[#parts + 1] = segment:gsub("^:", "by_")
  end
  local name = table.concat(parts, "_")
  return (name:gsub("[\xC2-\xF4][\x80-\xBF]*", "_"):gsub("[^%w_-]", "_"))
end

-- The tool for a route; `entry` has what its definition file says about it (§3, §4.1).
local function new_tool(item, entry)
  local fixed = item.method
  if fixed == "*" then
    fixed = entry.method
  end
  local params = params_of(item.route)
  local properties = new_object()
  local required = {}
  local function offer(name, schema, needed)
    object_set(properties, name, schema)
    if needed then
      required[#required + 1] = name
    end
  end
  local function requires_some(schema)
    return schema.values.required ~= nil and #schema.values.required > 0
  end

  if #params > 0 then
    local schema = new_object("type", "object")
    local all = new_object()
    for _, name in ipairs(params) do
      object_set(all, name, new_object("type", "string"))
    end
    if entry.path then
      for _, key in ipairs(entry.path.keys) do
        object_set(schema, key, entry.path.values[key])
      end
      local written = entry.path.values.properties or new_object()
      for _, name in ipairs(written.keys) do
        object_set(all, name, written.values[name])
      end
    end
    object_set(schema, "properties", all)
    object_set(schema, "required", new_array(params))
    object_set(schema, "additionalProperties", false)
    offer("path", schema, true)
  end
  local query = entry.query
  if query == nil then
    query = new_object("type", "object")
  end
  if query then
    offer("query", query, requires_some(query))
  end
  if entry.headers then
    offer("headers", entry.headers, requires_some(entry.headers))
  end
  local body = entry.body
  if body == nil then
    body = not fixed or BODY_METHODS[fixed] or false
  end
  if body == true then
    offer("body", new_object("description", "The request body. Text is sent as it is, and any other value as JSON."), false)
  elseif body then
    offer("body", body, true)
  end
  if not fixed then
    offer("method", new_object(
      "type", "string",
      "enum", new_array({ "GET", "POST", "PUT", "PATCH", "DELETE" }),
      "description", "Default: POST with a body, and GET without."
    ), false)
  end

  local label = item.method .. " " .. item.route
  local name = entry.name or tool_name(item.method, item.route)
  return {
    name = name,
    label = label,
    route = item.route,
    path = item.path,
    method = fixed,
    content_type = entry.contentType,
    offered = properties,
    required = required,
    definition = new_object(
      "name", name,
      "title", entry.title,
      "description", entry.description or (item.method == "*" and item.route or label),
      "inputSchema", new_object(
        "type", "object",
        "properties", properties,
        "required", #required > 0 and new_array(required) or nil,
        "additionalProperties", false
      ),
      "annotations", entry.annotations
    ),
  }
end

-- What the definition files say now (§5.3): `root` is the content of the root file, nil when MCP is off or
-- that file is invalid, and then `root_problem` says why. Each problem is logged when it appears.
local function load_tools(server)
  local loaded = { tools = {}, invalid = {} }
  local problems = {}
  local read = {}
  local function definition_of(directory)
    if not read[directory] then
      local found = {}
      read[directory] = found
      local path, files = definition_at(directory)
      if path then
        local ok, content = pcall(read_definition, server, path, files)
        if ok then
          found.content = content
        else
          found.problem = path .. ": " .. tostring(content)
          problems[#problems + 1] = found.problem
          loaded.invalid[#loaded.invalid + 1] = found.problem
        end
      end
    end
    return read[directory]
  end

  local root = definition_of(server.route_dir)
  loaded.root = root.content
  loaded.root_problem = root.problem
  if root.content or root.problem then
    local named = {}
    local names = {}
    for _, item in ipairs(server.routes) do
      local file = definition_of(dirname(item.path))
      if root.content and not file.problem then
        local tools = file.content and file.content.tools
        local entry = tools and tools.values[basename(item.path)]
        if entry == nil then
          entry = root.content.default == "include" and item.method ~= "HEAD" and item.method ~= "OPTIONS"
        end
        if entry then
          local tool = new_tool(item, entry == true and {} or entry.values)
          if not named[tool.name] then
            named[tool.name] = {}
            names[#names + 1] = tool.name
          end
          table.insert(named[tool.name], tool)
          loaded.tools[#loaded.tools + 1] = tool
        end
      end
    end
    for _, name in ipairs(names) do
      local why = #name > 64 and "is too long" or #named[name] > 1 and "is not unique"
      if why then
        local labels = {}
        for _, tool in ipairs(named[name]) do
          labels[#labels + 1] = tool.label
          tool.left_out = true
        end
        problems[#problems + 1] = "tool name " .. name .. " " .. why .. ", so MCP leaves out: " .. table.concat(labels, ", ")
      end
    end
    local kept = {}
    for _, tool in ipairs(loaded.tools) do
      if not tool.left_out then
        kept[#kept + 1] = tool
      end
    end
    loaded.tools = kept
  end

  local known = server.mcp_problems or {}
  server.mcp_problems = {}
  for _, problem in ipairs(problems) do
    if not known[problem] then
      log_line("mcp: " .. problem)
    end
    server.mcp_problems[problem] = true
  end
  return loaded
end

-- §5.2. Says whether MCP is on, or gives nil when a file is invalid.
local function start_mcp(server)
  local loaded = load_tools(server)
  if #loaded.invalid > 0 then
    log_line("fsrouter: not started, because of an invalid MCP definition: see above")
    return nil
  end
  for _, tool in ipairs(loaded.tools) do
    log_line("MCP  " .. tool.name .. "  →  " .. tool.label)
  end
  return loaded.root ~= nil
end

-- MCP calls (§4)

local function percent_encode(value)
  return (value:gsub("[^%w_.~-]", function(character)
    return string.format("%%%02X", character:byte())
  end))
end

-- The text of a string, number or boolean, or nil.
local function scalar_text(value)
  if is_text(value) then
    return value
  elseif type(value) == "boolean" then
    return tostring(value)
  end
  return getmetatable(value) == Number and value.text or nil
end

-- The equivalent request (§4.2), or an error table with `argument_problem` (§4.3).
local function equivalent_request(tool, given)
  local function wrong(message)
    error({ argument_problem = message }, 0)
  end
  local function encode(value, where)
    if not utf8.len(value) then
      wrong(where .. " is not valid Unicode")
    end
    return percent_encode(value)
  end
  local function group(name)
    local value = given.values[name]
    if value == nil then
      return new_object()
    end
    return is_object(value) and value or wrong(name .. " must be an object")
  end
  for _, name in ipairs(given.keys) do
    if tool.offered.values[name] == nil then
      wrong("unknown argument " .. name .. "; expected " .. (#tool.offered.keys > 0 and table.concat(tool.offered.keys, ", ") or "none"))
    end
  end

  local params = params_of(tool.route)
  local values = group("path")
  for _, name in ipairs(values.keys) do
    if not contains(params, name) then
      wrong("unknown parameter path." .. name)
    end
  end
  local segments = {}
  for segment in tool.route:gmatch("[^/]+") do
    if segment:sub(1, 1) == ":" then
      local name = segment:sub(2)
      local where = "path." .. name
      if values.values[name] == nil then
        wrong(where .. " is required")
      end
      local value = scalar_text(values.values[name]) or wrong(where .. " must be text, a number or a boolean")
      segment = encode(value, where)
      if value == "" or value == "." or not pcall(normalize_request_path, segment) then
        wrong(where .. " is not a usable path segment")
      end
      segments[#segments + 1] = segment
    else
      segments[#segments + 1] = percent_encode(segment)
    end
  end
  for _, name in ipairs(tool.required) do
    if given.values[name] == nil then
      wrong(name .. " is required")
    end
  end

  local query = {}
  local query_values = group("query")
  for _, name in ipairs(query_values.keys) do
    local value = query_values.values[name]
    for _, item in ipairs(getmetatable(value) == Array and value or { value }) do
      local text = scalar_text(item) or wrong("query." .. name .. " must be text, a number, a boolean or an array of these")
      query[#query + 1] = encode(name, "query") .. "=" .. encode(text, "query." .. name)
    end
  end

  local headers = {}
  local header_values = group("headers")
  for _, name in ipairs(header_values.keys) do
    if not name:find("^[%w!#$%%&'*+.^_`|~-]+$") or is_content_header(name) then
      wrong("headers." .. name .. " is not allowed")
    end
    local text = scalar_text(header_values.values[name])
    if not text or text:find("[\0\r\n]") then
      wrong("headers." .. name .. " must be one line of text, a number or a boolean")
    end
    headers[string.lower(name)] = to_utf8(text)
  end

  local method = given.values.method
  if method ~= nil and not (is_text(method) and CALL_METHODS[method]) then
    wrong("method must be one of GET, POST, PUT, PATCH, DELETE")
  end
  local body = given.values.body
  local data
  if body ~= nil then
    data = is_text(body) and to_utf8(body) or json_encode(body)
    headers["content-type"] = tool.content_type or (is_text(body) and "text/plain; charset=utf-8" or "application/json")
    headers["content-length"] = tostring(#data)
  end
  local path = "/" .. table.concat(segments, "/")
  local query_string = table.concat(query, "&")
  return {
    method = tool.method or method or (data and "POST" or "GET"),
    target = path .. (#query > 0 and "?" .. query_string or ""),
    path = path,
    query = query_string,
    headers = headers,
    body = data or "",
  }
end

local function text_content(text)
  return new_object("type", "text", "text", text)
end

-- §4.4.
local function content_of(content_type, body, path)
  if utf8.len(body) then
    return text_content(body)
  end
  local mime_type = content_type:match("^[^;]*")
  local kind = mime_type:match("^[^/]*")
  local data = mime.b64(body)
  if kind == "image" or kind == "audio" then
    return new_object("type", kind, "data", data, "mimeType", mime_type)
  end
  -- Handler output is labelled JSON whatever it is, and JSON would have been text.
  if mime_type == "application/json" then
    mime_type = "application/octet-stream"
  end
  return new_object("type", "resource", "resource", new_object("uri", "fsrouter:" .. path, "mimeType", mime_type, "blob", data))
end

-- Runs the tool's handler as its equivalent request would. `connection` has the wait, remote_addr and
-- server_host that the request gets.
local function call_tool(server, tool, given, connection)
  local ok, request = pcall(equivalent_request, tool, given)
  if not ok then
    if type(request) ~= "table" or not request.argument_problem then
      error(request, 0)
    end
    local report = json_encode(new_object("error", "invalid_arguments", "message", request.argument_problem))
    return new_object("content", new_array({ text_content(report) }), "isError", true)
  end
  request.server_env = server.env
  request.wait = connection.wait
  request.remote_addr = connection.remote_addr
  request.server_host = connection.server_host
  -- Takes the answer in place of an HTTP client.
  local answer = {}
  function answer:capture(status, headers, body)
    self.status, self.content_type, self.body = status, headers["Content-Type"], body
  end
  local start_time = socket.gettime()
  local node, params = match_node(server.root, normalize_request_path(request.path))
  -- A literal segment can win over the tool's parameter; then this is another handler's URL.
  if not node or handler_for(node, request.method) ~= tool.path then
    write_json(answer, request.method, 404, { error = "not_found", path = request.path })
  else
    handle_handler(answer, request, tool.path, params, server.timeout_seconds, server.listen_addr)
  end
  log_line(string.format("mcp: %s %s → %d (%.6fs)", request.method, request.target, answer.status, socket.gettime() - start_time))
  return new_object(
    "content", new_array({ content_of(answer.content_type, answer.body, request.path) }),
    "isError", answer.status >= 400,
    "_meta", new_object("fsrouter/status", answer.status)
  )
end

-- MCP messages (§6)

local MCP_VERSION = "1.0.0"
local REVISION = "2026-07-28"
local EARLIER = { "2025-11-25", "2025-06-18" }
local REVISIONS = { REVISION, table.unpack(EARLIER) }
local META = "io.modelcontextprotocol/"

-- Fails with an error to answer with: `code` is JSON-RPC's, `status` HTTP's.
local function rpc_error(code, message, status, data)
  error({ rpc_code = code, message = message, status = status or 200, data = data }, 0)
end

local function reply(id, result)
  return new_object("jsonrpc", "2.0", "id", id, "result", result)
end

-- Any error that rpc_error did not make is a mistake in here, or a file that went away.
local function error_reply(id, problem)
  if type(problem) ~= "table" or not problem.rpc_code then
    log_line("error: mcp: " .. tostring(problem))
    problem = { rpc_code = -32603, message = "Internal error", status = 200 }
  end
  local content = new_object("code", problem.rpc_code, "message", problem.message, "data", problem.data)
  return new_object("jsonrpc", "2.0", "id", id, "error", content), problem.status
end

local function parse_message(text)
  local ok, message = pcall(json_decode, text)
  if not ok then
    rpc_error(-32700, "Parse error", 400)
  end
  local values = is_object(message) and message.values or {}
  local id, params = values.id, values.params
  local number = getmetatable(id) == Number and tonumber(id.text)
  local id_fits = id == nil or is_text(id) or (number and number == math.floor(number))
  if values.jsonrpc ~= "2.0" or not is_text(values.method) or not id_fits or not (params == nil or is_object(params)) then
    rpc_error(-32600, "Invalid request: expected one JSON-RPC request or notification", 400)
  end
  return { id = id, method = values.method, params = params and params.values or {} }
end

local function meta_of(message, name)
  local meta = message.params._meta
  if is_object(meta) then
    return meta.values[META .. name]
  end
  return nil
end

local function unsupported_version(version)
  rpc_error(-32022, "Unsupported protocol version", 400, new_object("supported", new_array(REVISIONS), "requested", version))
end

-- The metadata that revision 2026-07-28 wants in each request.
local function check_meta(message)
  local version = meta_of(message, "protocolVersion")
  if version == nil then
    rpc_error(-32602, "Missing _meta " .. META .. "protocolVersion. Supported: " .. table.concat(REVISIONS, ", "), 400)
  end
  if not contains(REVISIONS, version) then
    unsupported_version(version)
  end
  if not is_object(meta_of(message, "clientCapabilities")) then
    rpc_error(-32602, "Missing _meta " .. META .. "clientCapabilities", 400)
  end
end

-- The headers that revision 2026-07-28 wants to match the message.
local function check_headers(message, headers)
  local function check(name, value)
    local header = headers[string.lower(name)]
    if header == nil then
      rpc_error(-32020, "Header mismatch: " .. name .. " is missing", 400)
    end
    local encoded = header:match("^=%?base64%?(.*)%?=$")
    if value ~= nil and (encoded and mime.unb64(encoded) or header) ~= value then
      rpc_error(-32020, "Header mismatch: " .. name .. " '" .. header .. "' does not match the body", 400)
    end
  end
  check("MCP-Protocol-Version", meta_of(message, "protocolVersion"))
  check("Mcp-Method", message.method)
  if message.method == "tools/call" then
    check("Mcp-Name", message.params.name)
  end
end

-- The result for one request. `connection.earlier` is for a client that opened with `initialize`.
local function result_of(server, message, connection)
  local loaded = load_tools(server)
  local root = loaded.root or {}
  local method, params = message.method, message.params
  local server_info = new_object("name", root.name or "fsrouter", "version", MCP_VERSION)
  local instructions = SINGLE_USER .. ((root.instructions or "") ~= "" and "\n\n" .. root.instructions or "")
  local capabilities = new_object("tools", new_object())
  local function complete(result)
    object_set(result, "resultType", "complete")
    return object_set(result, "_meta", object_set(result.values._meta or new_object(), META .. "serverInfo", server_info))
  end
  if method == "server/discover" then
    return complete(new_object(
      "supportedVersions", new_array(REVISIONS),
      "capabilities", capabilities,
      "instructions", instructions,
      "ttlMs", 0,
      "cacheScope", "private"
    ))
  end
  if connection.earlier and method == "initialize" then
    local version = contains(EARLIER, params.protocolVersion) and params.protocolVersion or EARLIER[1]
    return new_object("protocolVersion", version, "capabilities", capabilities, "serverInfo", server_info, "instructions", instructions)
  end
  if connection.earlier and method == "ping" then
    return new_object()
  end
  if method ~= "tools/list" and method ~= "tools/call" then
    rpc_error(-32601, "Method not found: " .. method, connection.earlier and 200 or 404)
  end
  if not loaded.root then
    rpc_error(-32603, loaded.root_problem or "there is no " .. path_join(server.route_dir, DEFINITION))
  end
  if method == "tools/list" then
    local definitions = new_array({})
    for _, tool in ipairs(loaded.tools) do
      definitions[#definitions + 1] = tool.definition
    end
    return complete(new_object("tools", definitions, "ttlMs", 0, "cacheScope", "private"))
  end
  if not is_text(params.name) then
    rpc_error(-32602, "Invalid params: name must be text")
  end
  local given = params.arguments
  if given == nil then
    given = new_object()
  elseif not is_object(given) then
    rpc_error(-32602, "Invalid params: arguments must be an object")
  end
  for _, tool in ipairs(loaded.tools) do
    if tool.name == params.name then
      return complete(call_tool(server, tool, given, connection))
    end
  end
  rpc_error(-32602, "Unknown tool: " .. params.name)
end

-- MCP over HTTP (§7.1)

-- Whether a page at this `Origin` is on this computer.
local function origin_allowed(origin)
  if origin == nil then
    return true
  end
  local authority = origin:match("^%a[%w+.-]*://([^/?#]*)")
  local host = authority and string.lower((authority:gsub(":%d*$", ""))) or ""
  return host == "localhost" or host == "[::1]" or host:find("^127%.%d+%.%d+%.%d+$") ~= nil
end

-- A wait for run_handler that ends early when the client goes away.
local function wait_for_client(client)
  return function(done)
    client:settimeout(0)
    while not done() do
      local _, problem = client:receive(1)
      if problem and problem ~= "timeout" then
        return false
      end
      socket.sleep(0.01)
    end
    client:settimeout(5)
    return true
  end
end

-- Answers one message, and returns the status.
local function answer_mcp(server, client, request)
  local headers = request.headers
  local id
  local ok, result = pcall(function()
    if not origin_allowed(headers.origin) then
      rpc_error(-32600, "Origin is not on this computer", 403)
    end
    local message = parse_message(request.body)
    id = message.id
    if id == nil then
      return nil
    end
    local version = headers["mcp-protocol-version"]
    local modern = meta_of(message, "protocolVersion") ~= nil
    local earlier = not modern and (message.method == "initialize" or contains(EARLIER, version))
    if not earlier then
      if not modern and version ~= nil and not contains(REVISIONS, version) then
        unsupported_version(version)
      end
      check_headers(message, headers)
      check_meta(message)
    end
    return result_of(server, message, {
      earlier = earlier,
      -- For earlier clients a lost connection does not mean that the call is cancelled.
      wait = not earlier and wait_for_client(client) or nil,
      remote_addr = request.remote_addr,
      server_host = headers.host or server.listen_addr,
    })
  end)
  if ok and result == nil then
    send_response(client, request.method, 202, {}, "")
    return 202
  end
  if ok then
    return write_json(client, request.method, 200, reply(id, result))
  end
  if result == CANCELLED then
    error("the client left, so its call was stopped", 0)
  end
  local content, status = error_reply(id, result)
  return write_json(client, request.method, status, content)
end

-- MCP over stdio (§7.2)

local function serve_stdio(server)
  local stdin = { getfd = function() return 0 end } -- as socket.select wants it
  local stdout = { getfd = function() return 1 end }
  local calls = {}
  local opened = false
  local unsent = {}
  io.stdout:setvbuf("no")

  -- A pipe that is ready takes this many bytes without waiting, so a client that does not read stops nothing.
  local CHUNK = 4096

  local function write(message)
    local text = json_encode(message) .. "\n"
    for from = 1, #text, CHUNK do
      unsent[#unsent + 1] = text:sub(from, from + CHUNK - 1)
    end
  end

  -- Sends what the client takes now.
  local function send_unsent()
    local sent = 0
    while sent < #unsent and #select(2, socket.select(nil, { stdout }, 0)) > 0 do
      sent = sent + 1
      if not io.stdout:write(unsent[sent]) then
        sent = #unsent -- The client may leave before it has read everything.
      end
    end
    unsent = table.move(unsent, sent + 1, #unsent, 1, {})
  end

  local function same_id(a, b)
    return a == b or (getmetatable(a) == Number and getmetatable(b) == Number and tonumber(a.text) == tonumber(b.text))
  end

  -- Runs in a coroutine, which `wait` leaves while the handler runs.
  local function answer(call, message)
    local ok, result = pcall(function()
      opened = opened or message.method == "initialize"
      local earlier = opened and meta_of(message, "protocolVersion") == nil
      if not earlier then
        check_meta(message)
      end
      local function wait(done)
        while not done() do
          if call.cancelled then
            return false
          end
          coroutine.yield()
        end
        return true
      end
      return result_of(server, message, { earlier = earlier, wait = wait, remote_addr = "", server_host = "" })
    end)
    if not call.cancelled and result ~= CANCELLED then
      write(ok and reply(call.id, result) or (error_reply(call.id, result)))
    end
  end

  -- Lets every call go on for a moment.
  local function advance()
    for i = #calls, 1, -1 do
      local call = calls[i]
      assert(coroutine.resume(call.thread))
      if coroutine.status(call.thread) == "dead" then
        table.remove(calls, i)
      end
    end
    send_unsent()
  end

  local function handle(line)
    if not line:find("%S") then
      return
    end
    local ok, message = pcall(parse_message, line)
    if not ok then
      return write((error_reply(nil, message)))
    end
    if message.id == nil then
      for _, call in ipairs(calls) do
        if message.method == "notifications/cancelled" and same_id(call.id, message.params.requestId) then
          call.cancelled = true
        end
      end
      return
    end
    local call = { id = message.id }
    call.thread = coroutine.create(function() answer(call, message) end)
    assert(coroutine.resume(call.thread))
    if coroutine.status(call.thread) ~= "dead" then
      calls[#calls + 1] = call
    end
  end

  -- Handles what has arrived, and says whether there can be more.
  local parts = {}
  local function read_input()
    -- Not for longer than this: stdin may share its settings with stdout.
    system.setnonblock(io.stdin, true)
    local lines = {}
    local character, problem
    while true do
      character, problem = io.stdin:read(1)
      if character == "\n" or (not character and not problem) then
        lines[#lines + 1] = table.concat(parts)
        parts = {}
      end
      if not character then
        break
      end
      if character ~= "\n" then
        parts[#parts + 1] = character
      end
    end
    system.setnonblock(io.stdin, false)
    for _, line in ipairs(lines) do
      handle(line)
    end
    return problem ~= nil
  end

  local ok, problem = pcall(function()
    local more = true
    while more do
      -- Handlers and unsent answers are looked at 100 times a second while there are any.
      local ready = socket.select({ stdin }, nil, (#calls > 0 or #unsent > 0) and 0.01 or 0.2)
      if #ready > 0 then
        more = read_input()
      end
      advance()
    end
  end)
  -- Lua turns SIGINT into this error.
  if not ok and not tostring(problem):find("interrupted!", 1, true) then
    error(problem, 0)
  end
  local deadline = socket.gettime() + 5
  while (#calls > 0 or #unsent > 0) and socket.gettime() < deadline do
    socket.sleep(0.01)
    advance()
  end
  for _, call in ipairs(calls) do
    call.cancelled = true
  end
  advance()
  return 0
end

local function parse_listen_addr(addr)
  if addr:sub(1, 1) == ":" then
    return "*", tonumber(addr:sub(2)) or 8080
  end
  local host, port = split_host_port(addr)
  if port ~= "" then
    return host, tonumber(port) or 8080
  end
  return addr, 8080
end

local function snapshot_env()
  return system.getenvs()
end

local function realpath(path)
  local process = io.popen("realpath " .. string.format("%q", path) .. " 2>/dev/null", "r")
  if not process then return path end
  local result = process:read("*l") or path
  process:close()
  return result ~= "" and result or path
end

local function main()
  local route_dir = env_or("ROUTE_DIR", "./routes")
  local listen_addr = env_or("LISTEN_ADDR", "127.0.0.1:8080")
  local timeout_seconds = parse_timeout(env_or("COMMAND_TIMEOUT", "30"))
  local stdio = env_or("MCP_STDIO", "0")
  if stdio ~= "0" and stdio ~= "1" then
    io.stderr:write("fsrouter: invalid MCP_STDIO: " .. stdio .. "\n")
    return 1
  end
  -- Absolute, because a handler starts in its own directory.
  local abs_route_dir = realpath(route_dir)
  local ok, root = pcall(build_tree, abs_route_dir)
  if not ok then
    io.stderr:write("failed to scan " .. route_dir .. ": " .. tostring(root) .. "\n")
    io.stderr:flush()
    return 1
  end

  local app = {
    root = root,
    route_dir = abs_route_dir,
    routes = print_routes(root, route_dir),
    timeout_seconds = timeout_seconds,
    listen_addr = listen_addr,
    env = snapshot_env(),
  }
  local mcp = start_mcp(app)
  if mcp == nil then
    return 1
  end
  if stdio == "1" then
    if not mcp then
      io.stderr:write("fsrouter: MCP_STDIO needs " .. path_join(abs_route_dir, DEFINITION) .. "\n")
      return 1
    end
    io.stderr:write("speaking MCP on stdin and stdout\n" .. SINGLE_USER .. "\n")
    io.stderr:flush()
    return serve_stdio(app)
  end
  local host, port = parse_listen_addr(listen_addr)
  local server = assert(socket.bind(host, port))
  server:settimeout(0.2)
  io.stderr:write(string.format("listening on %s (timeout %ds)\n", listen_addr, timeout_seconds))
  io.stderr:write(SINGLE_USER .. "\n")
  if not (listen_addr:find("^127%.") or listen_addr:find("^localhost:") or listen_addr:find("^%[::1%]:")) then
    io.stderr:write("LISTEN_ADDR=" .. listen_addr .. " also lets other computers in, which fsrouter is not meant for. Use 127.0.0.1.\n")
  end
  io.stderr:flush()

  while true do
    local client = server:accept()
    if client then
      client:settimeout(5)
      local start_time = socket.gettime()
      local request, err = parse_request(client)
      if request then
        request.remote_addr = tostring((select(1, client:getpeername()))) .. ":" .. tostring((select(2, client:getpeername())))
        request.server_env = app.env
        local status
        local ok_handle, handle_err = pcall(function()
          local segs = normalize_request_path(request.path)
          if #segs == 1 and segs[1] == DEFINITION and definition_at(abs_route_dir) then
            if request.method == "POST" then
              status = answer_mcp(app, client, request)
              return
            end
            local accept = string.lower(request.headers.accept or "")
            if request.method == "DELETE" or (request.method == "GET" and accept:find("text/event-stream", 1, true)) then
              status = write_json(client, request.method, 405, { error = "method_not_allowed", allow = { "GET", "POST" } }, { ["Allow"] = "GET, POST" })
              return
            end
          end
          local node, params = match_node(root, segs)
          if not node or (next(node.handlers) == nil and not node.implicit_handler) then
            status = serve_filesystem_fallback(client, request, segs, abs_route_dir, timeout_seconds, listen_addr)
            return
          end
          local handler_path = handler_for(node, request.method)
          if not handler_path then
            local allow = {}
            for method, _ in pairs(node.handlers) do
              allow[#allow + 1] = method
            end
            table.sort(allow)
            status = write_json(client, request.method, 405, { error = "method_not_allowed", allow = allow }, { ["Allow"] = table.concat(allow, ", ") })
            return
          end
          status = handle_handler(client, request, handler_path, params or {}, timeout_seconds, listen_addr)
        end)
        if not ok_handle then
          if tostring(handle_err):find("invalid_path", 1, true) then
            status = write_json(client, request.method, 400, { error = "invalid_path", path = request.path })
          else
            status = write_json(client, request.method, 500, { error = "server_error", message = tostring(handle_err) })
          end
        end
        log_result(request.method, request.path, status, start_time)
      elseif err ~= "timeout" then
        write_json(client, "GET", 400, { error = "bad_request" })
      end
      client:close()
    end
  end
end

os.exit(main())
