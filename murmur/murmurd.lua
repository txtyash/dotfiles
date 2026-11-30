-- murmurd: editor-agnostic chat daemon. Run with `nvim -l murmurd.lua`.
--
-- Clients speak newline-delimited JSON over a unix socket:
--   -> {"id":1,"op":"ask","text":"..."}   -> {"op":"reset"}
--   <- {"id":1,"delta":"..."}  <- {"id":1,"done":true}  <- {"id":1,"error":"..."}
--   -> {"op":"mode","name":"hindi"}   <- {"op":"mode","name":"hindi","error":?}
--
-- The system prompt is prompts/base.md plus prompts/<mode>.md. prompts/<mode>.tools,
-- one name per line, replaces the default WebSearch,WebFetch with that mode's full
-- tool list; any mcp__ name in it also loads the claude.ai connectors. A mode switch
-- or name "base" starts a new conversation; omitting name only reports the
-- current mode. All clients share one conversation, so a reset or mode switch
-- from any client cancels every pending request.

local uv = vim.uv

-- nvim -l still opens an RPC socket in XDG_RUNTIME_DIR; the daemon has no use for it.
pcall(vim.fn.serverstop, vim.v.servername)

-- vim.env can't be read from luv callbacks, so read it all up front.
local RUNTIME_DIR = assert(vim.env.XDG_RUNTIME_DIR, "XDG_RUNTIME_DIR is unset")
local SOCK = RUNTIME_DIR .. "/murmur.sock"
local BACKEND = vim.env.MURMUR_BACKEND or "claude"
local MODEL = vim.env.MURMUR_MODEL or "sonnet"
local EFFORT = vim.env.MURMUR_EFFORT or "low"
local PROMPTS = vim.fs.dirname(vim.fn.fnamemodify(_G.arg[0], ":p")) .. "/prompts"

local mode

local function read_prompt(name)
  local f = io.open(PROMPTS .. "/" .. name .. ".md")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function mode_tools()
  local f = mode and io.open(PROMPTS .. "/" .. mode .. ".tools")
  if not f then return { "WebSearch", "WebFetch" }, {} end
  local builtin, mcp = {}, {}
  for line in f:lines() do
    local tool = vim.trim(line)
    if tool:match("^mcp__[%w_-]+$") then
      table.insert(mcp, tool)
    elseif tool:match("^%u%w+$") then
      table.insert(builtin, tool)
    elseif tool ~= "" then
      io.stderr:write("murmurd: ignoring bad line in ", mode, ".tools: ", tool, "\n")
    end
  end
  f:close()
  return builtin, mcp
end

local function system_prompt()
  local base = assert(read_prompt("base"), "missing " .. PROMPTS .. "/base.md")
  if not mode then return base end
  return base .. "\n\n" .. assert(read_prompt(mode), "missing " .. PROMPTS .. "/" .. mode .. ".md")
end

local function send(client, msg)
  if not client:is_closing() then
    client:write(vim.json.encode(msg) .. "\n")
  end
end

local backends = {}

backends.echo = {
  ask = function(text, on_delta, on_done)
    on_delta((mode and "echo(" .. mode .. "): " or "echo: ") .. text)
    on_done()
  end,
  reset = function() end,
}

backends.claude = (function()
  local proc, cur

  local function finish(err)
    local c = cur
    cur = nil
    if c then c.on_done(err) end
  end

  local function on_line(line)
    local ok, ev = pcall(vim.json.decode, line)
    if not ok or type(ev) ~= "table" or not cur then return end
    if ev.type == "stream_event" then
      local e = ev.event
      if e.type == "message_start" then
        cur.sep = cur.has_text
      elseif e.type == "content_block_delta" and e.delta.type == "text_delta" then
        if cur.sep then
          cur.sep = false
          cur.on_delta("\n\n")
        end
        cur.has_text = true
        cur.on_delta(e.delta.text)
      end
    elseif ev.type == "user" and type(ev.message) == "table" and type(ev.message.content) == "table" then
      for _, c in ipairs(ev.message.content) do
        if c.type == "tool_result" and c.is_error then
          io.stderr:write("tool error: ", vim.json.encode(c.content):sub(1, 500), "\n")
        end
      end
    elseif ev.type == "result" then
      finish(ev.is_error and (ev.result or ev.subtype) or nil)
    end
  end

  local function start()
    local buf, p = "", nil
    local prompt = system_prompt()
    local builtin, mcp = mode_tools()
    -- claude.ai connectors only load with user settings; hooks stay off.
    local sources = #mcp > 0
      and { "--setting-sources", "user", "--settings", '{"disableAllHooks":true}' }
      or { "--strict-mcp-config", "--setting-sources", "" }
    p = vim.system(vim.list_extend({
      "claude", "-p",
      "--input-format", "stream-json", "--output-format", "stream-json",
      "--verbose", "--include-partial-messages",
      "--tools", table.concat(builtin, ","),
      "--allowedTools", table.concat(vim.list_extend(vim.list_extend({}, builtin), mcp), ","),
      "--no-session-persistence",
      "--model", MODEL,
      "--effort", EFFORT,
      "--system-prompt", prompt,
    }, sources), {
      cwd = RUNTIME_DIR,
      stdin = true,
      stderr = function(_, data)
        if data then io.stderr:write(data) end
      end,
      stdout = function(_, data)
        if not data or proc ~= p then return end
        buf = buf .. data
        for line in buf:gmatch("([^\n]*)\n") do
          local ok, err = pcall(on_line, line)
          if not ok then io.stderr:write("murmurd: bad claude event: ", tostring(err), "\n") end
        end
        buf = buf:match("[^\n]*$")
      end,
    }, function(res)
      if proc ~= p then return end
      proc = nil
      finish(res.signal ~= 0 and "claude killed by signal " .. res.signal
        or "claude exited with code " .. res.code)
    end)
    proc = p
  end

  return {
    ask = function(text, on_delta, on_done)
      if not proc then start() end
      proc:write(vim.json.encode({
        type = "user", message = { role = "user", content = os.date("Today is %Y-%m-%d.\n\n") .. text },
      }) .. "\n")
      cur = { on_delta = on_delta, on_done = on_done }
    end,
    reset = function(why)
      local c = cur
      cur = nil
      if proc then
        proc:kill("sigterm")
        proc = nil
      end
      if c then c.on_done(why) end
    end,
  }
end)()

local backend = assert(backends[BACKEND], "unknown backend: " .. BACKEND)

local queue, active, clients = {}, nil, {}

local function pump()
  if active or #queue == 0 then return end
  local req = table.remove(queue, 1)
  active = req
  local function done(err)
    if active ~= req then return end
    active = nil
    send(req.client, err and { id = req.id, error = err } or { id = req.id, done = true })
    pump()
  end
  local ok, err = pcall(backend.ask, req.text, function(delta)
    send(req.client, { id = req.id, delta = delta })
  end, done)
  if not ok then done(tostring(err)) end
end

local function drop(match, why)
  queue = vim.tbl_filter(function(req)
    if not match(req) then return true end
    send(req.client, { id = req.id, error = why })
    return false
  end, queue)
end

local function handle(client, line)
  local ok, msg = pcall(vim.json.decode, line)
  if not ok or type(msg) ~= "table" then return end
  if msg.op == "ask" then
    table.insert(queue, { client = client, id = msg.id, text = msg.text })
    pump()
  elseif msg.op == "reset" then
    drop(function() return true end, "reset")
    backend.reset("reset")
  elseif msg.op == "mode" then
    local name = type(msg.name) == "string" and msg.name or nil
    if name and name ~= "base" then
      if not name:match("^[%w_-]+$") or not read_prompt(name) then
        return send(client, { op = "mode", name = name, error = "no such mode" })
      end
    end
    if name == nil then
      return send(client, { op = "mode", name = mode or "base" })
    end
    mode = name ~= "base" and name or nil
    drop(function() return true end, "mode switched")
    backend.reset("mode switched")
    for c in pairs(clients) do send(c, { op = "mode", name = mode or "base" }) end
  end
end

local function on_close(client)
  clients[client] = nil
  drop(function(req) return req.client == client end, "client closed")
end

local function listen()
  local server = uv.new_pipe(false)
  local ok, err = server:bind(SOCK)
  if not ok then
    server:close()
    return nil, err
  end
  assert(uv.fs_chmod(SOCK, tonumber("600", 8)))
  server:listen(16, function()
    local client = uv.new_pipe(false)
    server:accept(client)
    clients[client] = true
    local rx = ""
    client:read_start(function(err, data)
      if err or not data then
        client:close()
        return on_close(client)
      end
      rx = rx .. data
      for line in rx:gmatch("([^\n]*)\n") do handle(client, line) end
      rx = rx:match("[^\n]*$")
    end)
  end)
  return true
end

-- A socket file that refuses connections is left over from a dead daemon.
if not listen() then
  local probe = uv.new_pipe(false)
  probe:connect(SOCK, function(err)
    probe:close()
    if not err then os.exit(0) end
    os.remove(SOCK)
    local ok, lerr = listen()
    if not ok then
      io.stderr:write("murmurd: ", lerr, "\n")
      os.exit(1)
    end
  end)
end

while true do vim.wait(1e9, function() return false end) end
