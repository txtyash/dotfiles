-- xo daemon: chat backend for ai mode. Run with `nvim -l daemon.lua`.
--
-- Clients speak newline-delimited JSON over a unix socket:
--   -> {"id":1,"op":"ask","text":"...","cwd":?,"file":?}   -> {"op":"reset"}
--   <- {"id":1,"delta":"..."}  <- {"id":1,"done":true}  <- {"id":1,"error":"..."}
--   -> {"op":"mode","name":"indi"}   <- {"op":"mode","name":"indi","version":"...","error":?}
--   -> {"op":"quit"}   <- {"op":"quit","error":"busy"} (when a request is in flight)
--   <- {"id":1,"op":"permit","key":"...","tool":"Bash","what":"...","why":"...","always":"rules"}
--   -> {"op":"permit","key":"...","answer":"yes"|"always"|"no"}
--
-- Permissions work as in Claude Code: reads and other safe calls run, anything
-- else is asked of the client that sent the question. "always" allows the
-- suggested rule for the rest of the conversation.
--
-- version is this file's mtime when the daemon started, so a client can tell it
-- is stale and send quit; quit only exits when no request is queued or running.
--
-- The system prompt is prompts/base.md plus prompts/<mode>.md plus a note on the
-- tools. Every mode gets Bash, file reading over the whole filesystem (minus the
-- DENIED credential paths; Read rules cover all file tools) and web access;
-- prompts/<mode>.tools, one name per line, adds tools that run without asking,
-- and any mcp__ name in it also loads the claude.ai connectors. A mode switch
-- or name "base" switches conversation; omitting name only reports the current
-- mode. Each mode keeps its own conversation, resumed across mode switches and
-- daemon restarts (session ids live in stdpath("state")/xo/sessions.json); only
-- reset starts a new one for the current mode. All clients share the
-- conversation, so a reset or mode switch from any client cancels every pending
-- request.

local uv = vim.uv

-- nvim -l still opens an RPC socket in XDG_RUNTIME_DIR; the daemon has no use for it.
pcall(vim.fn.serverstop, vim.v.servername)

-- vim.env can't be read from luv callbacks, so read it all up front.
local RUNTIME_DIR = assert(vim.env.XDG_RUNTIME_DIR, "XDG_RUNTIME_DIR is unset")
local SOCK = RUNTIME_DIR .. "/xo.sock"
local BACKEND = vim.env.XO_BACKEND or "claude"
local MODEL = vim.env.XO_MODEL or "sonnet"
local EFFORT = vim.env.XO_EFFORT or "low"
local SELF = vim.fn.fnamemodify(_G.arg[0], ":p")
local PROMPTS = vim.fs.dirname(SELF) .. "/prompts"
local VERSION = (function()
  local stat = uv.fs_stat(SELF)
  return stat and stat.mtime.sec .. "." .. stat.mtime.nsec
end)()

local mode
local TOOLS = { "Bash", "Read", "Grep", "Glob", "WebSearch", "WebFetch" }
local ALLOWED = { "Read", "Grep", "Glob" }
local DENIED = {}
for _, dir in ipairs({
  "~/.ssh", "~/.gnupg", "~/.password-store", "~/.local/share/keyrings", "~/.config/gh", "~/.claude", "~/.cache/nvim",
  "~/.docker", "~/.aws", "~/.kube", "~/.mozilla", "~/.config/chromium", "~/.config/google-chrome", "~/.zen",
}) do
  table.insert(DENIED, "Read(" .. dir .. "/**)")
end
for _, file in ipairs({ "~/.claude.json", "~/.netrc", "~/.git-credentials", "~/.bash_history", "~/.local/share/fish/fish_history" }) do
  table.insert(DENIED, "Read(" .. file .. ")")
end
if vim.env.XDG_CACHE_HOME then table.insert(DENIED, "Read(/" .. vim.env.XDG_CACHE_HOME .. "/nvim/**)") end
local TOOLS_NOTE = [=[
You can run shell commands with Bash, read any file on this machine with Read, Grep and Glob, and use the web. Commands start in $XDG_RUNTIME_DIR, not in my project. Each message names my editor's working directory and open file, so cd there or use absolute paths when a question is about them.

As in Claude Code, anything beyond reading asks me for approval first, so prefer read-only commands and only run something that changes state when the question needs it.]=]

local function read_prompt(name)
  local f = io.open(PROMPTS .. "/" .. name .. ".md")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function mode_tools()
  local builtin, allowed, mcp = vim.deepcopy(TOOLS), vim.deepcopy(ALLOWED), {}
  local f = mode and io.open(PROMPTS .. "/" .. mode .. ".tools")
  if not f then return builtin, allowed, mcp end
  for line in f:lines() do
    local tool = vim.trim(line)
    if tool:match("^mcp__[%w_-]+$") then
      table.insert(mcp, tool)
    elseif tool:match("^%u%w+$") then
      if not vim.tbl_contains(builtin, tool) then table.insert(builtin, tool) end
      if not vim.tbl_contains(allowed, tool) then table.insert(allowed, tool) end
    elseif tool ~= "" then
      io.stderr:write("xo daemon: ignoring bad line in ", mode, ".tools: ", tool, "\n")
    end
  end
  f:close()
  return builtin, allowed, mcp
end

local function system_prompt()
  local base = assert(read_prompt("base"), "missing " .. PROMPTS .. "/base.md") .. "\n\n" .. TOOLS_NOTE
  if not mode then return base end
  return base .. "\n\n" .. assert(read_prompt(mode), "missing " .. PROMPTS .. "/" .. mode .. ".md")
end

local function send(client, msg)
  if not client:is_closing() then
    client:write(vim.json.encode(msg) .. "\n")
  end
end

local SESSIONS = vim.fn.stdpath("state") .. "/xo/sessions.json"

local function sessions()
  local f = io.open(SESSIONS)
  if not f then return {} end
  local ok, t = pcall(vim.json.decode, f:read("*a"))
  f:close()
  return ok and type(t) == "table" and t or {}
end

local function remember(key, id)
  local t = sessions()
  if t[key] == id then return end
  t[key] = id
  uv.fs_mkdir(vim.fs.dirname(SESSIONS), tonumber("700", 8))
  local f = io.open(SESSIONS, "w")
  if not f then return end
  f:write(vim.json.encode(t))
  f:close()
end

do
  local saved = sessions()._mode
  if type(saved) == "string" and saved:match("^[%w_-]+$") and read_prompt(saved) then mode = saved end
end

local backends = {}

backends.echo = {
  ask = function(text, on_delta, on_done)
    on_delta((mode and "echo(" .. mode .. "): " or "echo: ") .. text)
    on_done()
  end,
  reset = function() end,
  forget = function() end,
}

backends.claude = (function()
  local proc, cur, run

  local function finish(err)
    local c = cur
    cur = nil
    if c then c.on_done(err) end
  end

  local function control(id, response)
    if proc then
      proc:write(vim.json.encode({ type = "control_response", response = vim.tbl_extend("force", { request_id = id }, response) }) .. "\n")
    end
  end

  local function on_line(line)
    local ok, ev = pcall(vim.json.decode, line)
    if not ok or type(ev) ~= "table" then return end
    if ev.type == "control_request" then
      local r = type(ev.request) == "table" and ev.request or {}
      if r.subtype ~= "can_use_tool" or not (cur and cur.on_permit) then
        return control(ev.request_id, { subtype = "error", error = "unsupported" })
      end
      return cur.on_permit(r, function(resp) control(ev.request_id, { subtype = "success", response = resp }) end)
    end
    if ev.type == "system" and ev.subtype == "init" and type(ev.session_id) == "string" and run then
      run.ready = true
      remember(run.key, ev.session_id)
    end
    if not cur then return end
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
      if run and run.resumed and not run.ready and vim.json.encode(ev.errors or {}):find("No conversation found", 1, true) then
        run.missing = true
        if proc then proc:kill("sigterm") end
        return
      end
      finish(ev.is_error and (ev.result or ev.subtype) or nil)
    end
  end

  local function start()
    local buf, p = "", nil
    local key = mode or "base"
    local id = sessions()[key]
    local this = { key = key, resumed = id ~= nil }
    run = this
    local prompt = system_prompt()
    local builtin, allowed, mcp = mode_tools()
    -- claude.ai connectors only load with user settings; hooks stay off.
    local sources = #mcp > 0
      and { "--setting-sources", "user", "--settings", '{"disableAllHooks":true}' }
      or { "--strict-mcp-config", "--setting-sources", "" }
    p = vim.system(vim.list_extend({
      "claude", "-p",
      "--input-format", "stream-json", "--output-format", "stream-json",
      "--verbose", "--include-partial-messages",
      "--tools", table.concat(builtin, ","),
      "--allowedTools", table.concat(vim.list_extend(allowed, mcp), ","),
      "--disallowedTools", table.concat(DENIED, ","),
      "--permission-prompt-tool", "stdio",
      "--add-dir", "/",
      "--model", MODEL,
      "--effort", EFFORT,
      "--system-prompt", prompt,
    }, vim.list_extend(id and { "--resume", id } or {}, sources)), {
      cwd = RUNTIME_DIR,
      stdin = true,
      stderr = function(_, data)
        if not data then return end
        this.err = (this.err or "") .. data
        io.stderr:write(data)
      end,
      stdout = function(_, data)
        if not data or proc ~= p then return end
        buf = buf .. data
        for line in buf:gmatch("([^\n]*)\n") do
          local ok, err = pcall(on_line, line)
          if not ok then io.stderr:write("xo daemon: bad claude event: ", tostring(err), "\n") end
        end
        buf = buf:match("[^\n]*$")
      end,
    }, function(res)
      if proc ~= p then return end
      proc = nil
      local missing = this.missing or (this.err or ""):find("No conversation found", 1, true)
      if this.resumed and not this.ready and cur and missing then
        io.stderr:write("xo daemon: could not resume ", id, ", starting a new conversation\n")
        remember(key, nil)
        start()
        proc:write(cur.payload)
        return
      end
      finish(res.signal ~= 0 and "claude killed by signal " .. res.signal
        or "claude exited with code " .. res.code)
    end)
    proc = p
  end

  return {
    ask = function(text, on_delta, on_done, on_permit)
      if not proc then start() end
      local payload = vim.json.encode({
        type = "user", message = { role = "user", content = os.date("Today is %Y-%m-%d.\n\n") .. text },
      }) .. "\n"
      proc:write(payload)
      cur = { on_delta = on_delta, on_done = on_done, on_permit = on_permit, payload = payload }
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
    forget = function()
      remember(mode or "base", nil)
    end,
  }
end)()

local backend = assert(backends[BACKEND], "unknown backend: " .. BACKEND)

local queue, active, clients, permits = {}, nil, {}, {}

local function session(suggestions)
  local rules = {}
  for _, s in ipairs(type(suggestions) == "table" and suggestions or {}) do
    if s.type == "addRules" then table.insert(rules, vim.tbl_extend("force", s, { destination = "session" })) end
  end
  return rules
end

local function permit(req, r, reply)
  local key = tostring(r.tool_use_id or vim.uv.hrtime())
  local input = type(r.input) == "table" and r.input or {}
  local rules = session(r.permission_suggestions)
  permits[key] = { client = req.client, input = input, rules = rules, reply = reply }
  local function text(v) return type(v) == "string" and v or nil end
  local grants = {}
  for _, s in ipairs(rules) do
    for _, rule in ipairs(type(s.rules) == "table" and s.rules or {}) do
      table.insert(grants, tostring(rule.toolName) .. (type(rule.ruleContent) == "string" and "(" .. rule.ruleContent .. ")" or ""))
    end
  end
  send(req.client, {
    id = req.id, op = "permit", key = key, tool = tostring(r.display_name or r.tool_name or "tool"),
    what = text(input.command) or text(input.url) or text(input.query) or text(input.file_path) or text(input.pattern)
      or vim.json.encode(input):sub(1, 300),
    why = text(r.description) or text(input.description) or "",
    always = table.concat(grants, ", "),
  })
end

local function answer(key, choice)
  local p = permits[key]
  if not p then return end
  permits[key] = nil
  if choice == "yes" or choice == "always" then
    local resp = { behavior = "allow", updatedInput = p.input }
    if choice == "always" and #p.rules > 0 then resp.updatedPermissions = p.rules end
    p.reply(resp)
  else
    p.reply({ behavior = "deny", message = "The user declined this." })
  end
end

local function abandon(match)
  for key, p in pairs(permits) do
    if match(p) then answer(key, "no") end
  end
end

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
  end, done, function(r, reply) permit(req, r, reply) end)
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
    local text = msg.text
    if type(msg.cwd) == "string" then
      local file = type(msg.file) == "string" and msg.file ~= "" and "\nOpen file: " .. msg.file or ""
      text = "Editor working directory: " .. msg.cwd .. file .. "\n\n" .. text
    end
    table.insert(queue, { client = client, id = msg.id, text = text })
    pump()
  elseif msg.op == "permit" then
    answer(msg.key, msg.answer)
  elseif msg.op == "reset" then
    permits = {}
    drop(function() return true end, "reset")
    backend.forget()
    backend.reset("reset")
  elseif msg.op == "mode" then
    local name = type(msg.name) == "string" and msg.name or nil
    if name and name ~= "base" then
      if not name:match("^[%w_-]+$") or not read_prompt(name) then
        return send(client, { op = "mode", name = name, error = "no such persona" })
      end
    end
    if name == nil then
      return send(client, { op = "mode", name = mode or "base", version = VERSION })
    end
    mode = name ~= "base" and name or nil
    remember("_mode", mode)
    permits = {}
    drop(function() return true end, "mode switched")
    backend.reset("mode switched")
    for c in pairs(clients) do send(c, { op = "mode", name = mode or "base", version = VERSION }) end
  elseif msg.op == "quit" then
    if active or #queue > 0 then return send(client, { op = "quit", error = "busy" }) end
    backend.reset("quit")
    os.remove(SOCK)
    os.exit(0)
  end
end

local function on_close(client)
  clients[client] = nil
  abandon(function(p) return p.client == client end)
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
      io.stderr:write("xo daemon: ", lerr, "\n")
      os.exit(1)
    end
  end)
end

while true do vim.wait(1e9, function() return false end) end
