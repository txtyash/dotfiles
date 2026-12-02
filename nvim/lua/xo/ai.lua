-- Ai mode client.
--
-- Talks to daemon.lua over $XDG_RUNTIME_DIR/xo.sock, spawning it on demand with a
-- filtered environment. Answers stream into st.history (one history table per
-- persona; request slots point at the table they belong to) and render in a
-- Panel on the bottom edge, or the top edge when the cursor is near the bottom.
--
-- Prompt (M.prompt): a float typed on the cursor line. While text is appended
-- at the end, a cover float repaints the host line's own cells over it so the
-- line looks unchanged; the newest character shows for FLASH_MS. The first
-- Backspace, or moving the cursor, reveals the prompt styled like the host line
-- (comment line: leader + Comment; code line: host syntax; prose: plain).
--
-- The daemon may ask permission for a tool call (op = "permit"); the answer
-- must be typed (yes / always), and it is "no" whenever xo is off.
local M = {}
local uv = vim.uv
local ui = require("xo.ui")

local RUNTIME = vim.env.XDG_RUNTIME_DIR
local SOCK = RUNTIME and RUNTIME .. "/xo.sock"
local DIR = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
local DAEMON = DIR .. "/daemon.lua"
local PROMPTS = DIR .. "/prompts"
local LOG = vim.fn.stdpath("state") .. "/xo.log"
local NVIM = vim.v.progpath
local PAGE = 4
local FLASH_MS = 500
local NS = vim.api.nvim_create_namespace("xo.ai")
local LEADER = vim.api.nvim_create_namespace("xo.ai.leader")
-- Only these reach the daemon and claude, so project variables (direnv) don't.
-- PATH is fixed for the same reason: a project bin/claude must not win.
local ENV_KEEP = {
  "HOME", "USER", "LOGNAME", "SHELL", "LANG", "TZ", "NIX_SSL_CERT_FILE", "SSL_CERT_FILE",
  "SSL_CERT_DIR", "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
  "XDG_CACHE_HOME", "XO_BACKEND", "XO_MODEL", "XO_EFFORT",
}
local ENV = {}
for k, v in pairs(vim.fn.environ()) do
  if vim.tbl_contains(ENV_KEEP, k) or k:match("^LC_") then table.insert(ENV, k .. "=" .. v) end
end
table.insert(ENV, "PATH=" .. table.concat({
  "/run/wrappers/bin", vim.env.HOME .. "/.nix-profile/bin", "/etc/profiles/per-user/" .. (vim.env.USER or "") .. "/bin",
  "/nix/var/nix/profiles/default/bin", "/run/current-system/sw/bin",
}, ":"))

local st = {
  shown = false,
  pipe = nil,
  waiting = nil,
  req = 0,
  slots = {},
  histories = {},
  history = {},
  idx = 0,
  tick = 0,
  ticker = nil,
  prompt_win = nil,
  anchor = nil,
}
local panel = ui.panel()

local function has_fg(g)
  return g and vim.api.nvim_get_hl(0, { name = g, link = false }).fg ~= nil
end

local function ts_groups(buf, row, last_byte)
  local groups = {}
  local ok, parser = pcall(vim.treesitter.get_parser, buf)
  if not ok or not parser then return groups end
  parser:for_each_tree(function(tree, ltree)
    local lang = ltree:lang()
    local query = vim.treesitter.query.get(lang, "highlights")
    if not query then return end
    for id, node in query:iter_captures(tree:root(), buf, row, row + 1) do
      local name = query.captures[id]
      local g = has_fg("@" .. name .. "." .. lang) and "@" .. name .. "." .. lang or has_fg("@" .. name) and "@" .. name
      if g then
        local sr, sc, er, ec = node:range()
        local from, to = sr < row and 0 or sc, er > row and last_byte or math.min(ec - 1, last_byte)
        for b = from, to do groups[b] = g end
      end
    end
  end)
  return groups
end

local function token_group(buf, row, byte)
  local ok, tokens = pcall(vim.lsp.semantic_tokens.get_at_pos, buf, row, byte)
  if not ok or not tokens then return end
  for i = #tokens, 1, -1 do
    local g = tokens[i].opts and tokens[i].opts.hl_group
    if has_fg(g) then return g end
  end
end

local function line_cells(win, lnum, skip)
  local buf = vim.api.nvim_win_get_buf(win)
  local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1]
  local ts = vim.bo[buf].tabstop
  local _, span = ui.text_area(win)
  local last_byte = #line - 1
  local ok_vc, byte_end = pcall(vim.fn.virtcol2col, win, lnum, skip + span + 1)
  if ok_vc and byte_end > 0 then last_byte = math.min(last_byte, byte_end + 3) end
  local groups = ts_groups(buf, lnum - 1, last_byte)
  local cells, col, byte = {}, 0, 0
  for _, ch in ipairs(vim.fn.split(line:sub(1, last_byte + 1), "\\zs")) do
    if col >= skip + span then break end
    local w = ch == "\t" and ts - col % ts or vim.fn.strdisplaywidth(ch)
    if col + w > skip then
      local hl = token_group(buf, lnum - 1, byte) or groups[byte]
      if not hl then
        local id = vim.fn.synIDtrans(vim.fn.synID(lnum, byte + 1, 1))
        hl = id > 0 and has_fg(vim.fn.synIDattr(id, "name")) and vim.fn.synIDattr(id, "name") or "Normal"
      end
      if col < skip or ch == "\t" then
        table.insert(cells, { string.rep(" ", col + w - math.max(col, skip)), hl, col + w - math.max(col, skip) })
      else
        table.insert(cells, { ch, hl, w })
      end
    end
    col, byte = col + w, byte + #ch
  end
  return cells
end

local function host_cells(win)
  local lnum, ccol = unpack(vim.api.nvim_win_get_cursor(win))
  local first, cur = vim.fn.screenpos(win, lnum, 1).row, vim.fn.screenpos(win, lnum, ccol + 1).row
  local leftcol = vim.api.nvim_win_call(win, function() return vim.fn.winsaveview().leftcol end)
  local _, width = ui.text_area(win)
  return line_cells(win, lnum, leftcol + ((first > 0 and cur > first) and (cur - first) * width or 0))
end

local function cells_width(cells)
  local w = 0
  for _, c in ipairs(cells) do w = w + c[3] end
  return w
end

local function indent_of(cells)
  local w = 0
  for _, c in ipairs(cells) do
    if c[1]:match("%S") then break end
    w = w + c[3]
  end
  return w
end

local function fill_cover(buf, rows, width)
  vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
  local text, marks = {}, {}
  for r, row in ipairs(rows) do
    local parts, col, bytes = {}, 0, 0
    for _, c in ipairs(row.cells) do
      if col + c[3] > math.min(row.shown, width) then break end
      table.insert(parts, c[1])
      if c[2] ~= "Normal" then table.insert(marks, { r - 1, bytes, bytes + #c[1], c[2] }) end
      col, bytes = col + c[3], bytes + #c[1]
    end
    table.insert(parts, string.rep(" ", width - col))
    text[r] = table.concat(parts)
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, text)
  for r, row in ipairs(rows) do
    if row.cursorline then
      vim.api.nvim_buf_set_extmark(buf, NS, r - 1, 0, { line_hl_group = "CursorLine", priority = 1 })
    end
  end
  for _, mk in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, NS, mk[1], mk[2], { end_col = mk[3], hl_group = mk[4] })
  end
end

local function waiting(i)
  if st.history[i] ~= "" then return false end
  for _, s in pairs(st.slots) do
    if s.h == st.history and s.i == i then return true end
  end
  return false
end

local start_ticker

local function place(c)
  if c.covers(c.bottom) then
    if c.covers(0) then return end
    return "top"
  end
  return "bottom"
end

function M.render()
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(win).relative == "" then
    st.anchor = win
  elseif st.anchor and vim.api.nvim_win_is_valid(st.anchor) then
    win = st.anchor
  else
    return panel:close()
  end
  local text = st.history[st.idx] or ""
  if waiting(st.idx) then
    text = string.rep(".", st.tick % 3 + 1)
    start_ticker()
  end
  if not st.shown then return panel:close() end
  panel:draw(win, text, PAGE, place, win)
end

function start_ticker()
  if st.ticker then return end
  st.ticker = uv.new_timer()
  st.ticker:start(400, 400, vim.schedule_wrap(function()
    if not st.ticker then return end
    if not st.shown or not waiting(st.idx) then
      st.ticker:stop()
      st.ticker:close()
      st.ticker = nil
      return
    end
    st.tick = st.tick + 1
    M.render()
  end))
end

local clear, send

local function version()
  local stat = uv.fs_stat(DAEMON)
  return stat and stat.mtime.sec .. "." .. stat.mtime.nsec
end

local function on_msg(msg)
  if msg.op == "permit" then
    local answer = "no"
    pcall(function()
      if not st.live then return end
      while vim.fn.getchar(0) ~= 0 do end
      local function str(v) return type(v) == "string" and v or "" end
      local always = str(msg.always) ~= "" and "always allows " .. msg.always .. " for this conversation"
        or "always = only this once (no reusable rule offered)"
      local lines = { { ("xo: allow %s?\n"):format(str(msg.tool)), "WarningMsg" }, { str(msg.what) .. "\n" } }
      if str(msg.why) ~= "" then table.insert(lines, { msg.why .. "\n", "Comment" }) end
      table.insert(lines, { always .. "\n", "Comment" })
      vim.api.nvim_echo(lines, false, {})
      local typed = vim.trim(vim.fn.input("type yes, always or no: ")):lower()
      if typed == "yes" or typed == "always" then answer = typed end
    end)
    return send({ op = "permit", key = msg.key, answer = answer })
  end
  if msg.op == "quit" then
    st.restarted = false
    return
  end
  if msg.op == "mode" then
    local asked = st.asked_persona
    local mine = asked == true or asked == msg.name
    if mine then st.asked_persona = nil end
    if msg.error then
      if mine then vim.notify("xo: " .. msg.error .. ": " .. msg.name, vim.log.levels.ERROR) end
      return
    end
    if st.persona and st.persona ~= msg.name then
      st.histories[st.persona] = { history = st.history, idx = st.idx }
      local saved = st.histories[msg.name] or { history = {}, idx = 0 }
      st.history, st.idx, panel.top = saved.history, saved.idx, 0
      M.render()
    end
    st.persona = msg.name
    vim.cmd.redrawstatus({ bang = true })
    if mine then vim.notify("xo persona: " .. msg.name) end
    if msg.version ~= version() and not st.restarted then
      st.restarted = true
      if msg.version then
        st.requery = true
        send({ op = "quit" })
      else
        vim.notify("xo: an outdated daemon is running; stop it with `pkill -f xo/daemon.lua`", vim.log.levels.WARN)
      end
    end
    return
  end
  local slot = st.slots[msg.id]
  if not slot then return end
  local h, i = slot.h, slot.i
  if msg.delta then
    h[i] = h[i] .. msg.delta
  else
    st.slots[msg.id] = nil
    if msg.error then h[i] = h[i] .. "\n[error] " .. msg.error end
  end
  if h == st.history and st.idx == i then M.render() end
end

local function fail_pending(err)
  for id in pairs(st.slots) do on_msg({ id = id, error = err }) end
end

local function spawn_daemon()
  local fd = uv.fs_open(LOG, "a", tonumber("600", 8))
  uv.fs_chmod(LOG, tonumber("600", 8))
  local handle
  handle = uv.spawn(NVIM, {
    args = { "-l", DAEMON }, env = ENV, cwd = RUNTIME, stdio = { nil, fd, fd }, detached = true,
  }, function()
    handle:close()
  end)
  if fd then uv.fs_close(fd) end
  if handle then handle:unref() end
end

local function on_connect(pipe)
  st.pipe = pipe
  local rx = ""
  pipe:read_start(function(err, data)
    if err or not data then
      pipe:close()
      return vim.schedule(function()
        fail_pending("daemon disconnected")
        if st.requery then
          st.requery = false
          send({ op = "mode" })
        end
      end)
    end
    rx = rx .. data
    for line in rx:gmatch("([^\n]*)\n") do
      local ok, msg = pcall(vim.json.decode, line)
      if ok then vim.schedule(function() on_msg(msg) end) end
    end
    rx = rx:match("[^\n]*$")
  end)
  local cbs = st.waiting
  st.waiting = nil
  vim.schedule(function()
    for _, cb in ipairs(cbs) do cb() end
  end)
end

local function connect(cb)
  if st.pipe and not st.pipe:is_closing() then return cb() end
  if st.waiting then return table.insert(st.waiting, cb) end
  st.waiting = { cb }
  local function try(tries)
    local pipe = uv.new_pipe(false)
    pipe:connect(SOCK, function(err)
      if not err then return on_connect(pipe) end
      pipe:close()
      if tries == 0 then spawn_daemon() end
      if tries > 30 then
        st.waiting = nil
        return vim.schedule(function()
          local loud = next(st.slots) or st.asked_persona
          st.asked_persona = nil
          fail_pending("daemon unreachable")
          if loud then vim.notify("xo: daemon unreachable, see " .. LOG, vim.log.levels.ERROR) end
        end)
      end
      vim.defer_fn(function() try(tries + 1) end, 100)
    end)
  end
  try(0)
end

function send(msg)
  if not SOCK then
    local loud = next(st.slots) or st.asked_persona
    st.asked_persona = nil
    fail_pending("XDG_RUNTIME_DIR is unset")
    if loud then vim.notify("xo: XDG_RUNTIME_DIR is unset", vim.log.levels.ERROR) end
    return
  end
  connect(function() st.pipe:write(vim.json.encode(msg) .. "\n") end)
end

function M.ask(text)
  if vim.trim(text) == "" then return end
  st.req = st.req + 1
  table.insert(st.history, "")
  st.slots[st.req] = { h = st.history, i = #st.history }
  st.idx, st.tick, panel.top = #st.history, 0, 0
  M.render()
  local win = st.anchor and vim.api.nvim_win_is_valid(st.anchor) and st.anchor or 0
  send({
    id = st.req, op = "ask", text = text,
    cwd = vim.fn.getcwd(), file = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)),
  })
end

local function commented(buf, lnum)
  local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
  local first = line:find("%S")
  if not first then return false end
  local ok, caps = pcall(vim.treesitter.get_captures_at_pos, buf, lnum - 1, first - 1)
  for _, c in ipairs(ok and caps or {}) do
    if c.capture:match("comment") then return true end
  end
  if vim.fn.synIDattr(vim.fn.synIDtrans(vim.fn.synID(lnum, first, 1)), "name"):match("Comment") then return true end
  local left = vim.bo[buf].commentstring:match("^(.-)%s*%%s")
  return left ~= nil and vim.trim(left) ~= "" and vim.startswith(line:sub(first), vim.trim(left))
end

function M.prompt()
  if st.prompt_win and vim.api.nvim_win_is_valid(st.prompt_win) then
    vim.api.nvim_set_current_win(st.prompt_win)
    return vim.cmd.startinsert()
  end
  local parent = vim.api.nvim_get_current_win()
  local col, width, _, winbar = ui.text_area(parent)
  local d = ui.style_of(parent, vim.fn.line("."))
  local pbuf = vim.api.nvim_win_get_buf(parent)
  local comment = d.hl == "Comment" and commented(pbuf, vim.fn.line("."))
  local leader = comment and d.lead:gsub("^%s+", "") or ""
  local tail = comment and d.tail or ""
  local hl = vim.api.nvim_get_hl(0, { name = comment and "Comment" or "Normal", link = false })
  local cl = vim.api.nvim_get_hl(0, { name = "CursorLine", link = false })
  hl.bg, hl.ctermbg, hl.underline = cl.bg, cl.ctermbg, cl.underline
  vim.api.nvim_set_hl(0, "XoPrompt", hl)
  local row = winbar + vim.fn.winline() - 1
  local cells = host_cells(parent)
  local indent = indent_of(cells)
  if width - indent < 10 then indent = 0 end
  if width - indent < 1 then return vim.notify("xo: window too narrow", vim.log.levels.WARN) end
  local top = vim.fn.win_screenpos(parent)[1]
  local _, _, win_h = ui.text_area(parent)
  local leftcol = vim.api.nvim_win_call(parent, function() return vim.fn.winsaveview().leftcol end)
  local segs = { { lnum = vim.fn.line("."), row = row, cells = cells, indent = indent } }
  local function seg(i)
    if segs[i] then return segs[i] end
    local lnum = segs[i - 1].lnum + 1
    if lnum > vim.api.nvim_buf_line_count(pbuf) then return end
    local sr = vim.fn.screenpos(parent, lnum, 1).row
    if sr == 0 or sr - top >= winbar + win_h then return end
    local c = line_cells(parent, lnum, leftcol)
    segs[i] = { lnum = lnum, row = sr - top, cells = c, indent = indent_of(c) }
    return segs[i]
  end
  local function layout(typed)
    local out, rest, i = {}, typed, 1
    while true do
      local s = seg(i)
      local cap = math.max(0, math.min(cells_width(s.cells), width) - s.indent)
      if i == 1 and cap == 0 then cap = math.huge end
      local shown = math.min(rest, cap)
      table.insert(out, { s = s, shown = s.indent + shown })
      rest = rest - shown
      if rest <= 0 or not seg(i + 1) then break end
      i = i + 1
    end
    return out
  end
  local cover_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[cover_buf].bufhidden = "wipe"
  fill_cover(cover_buf, { { cells = cells, shown = indent, cursorline = true } }, width)
  local cover_win = vim.api.nvim_open_win(cover_buf, false, {
    relative = "win", row = row, col = col, width = width, height = 1,
    style = "minimal", focusable = false, zindex = 21,
  })
  vim.wo[cover_win].winhighlight = "NormalFloat:Normal"
  vim.wo[cover_win].wrap = false
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.b[buf].completion = false
  local lang = d.hl == "Comment" and not comment and vim.treesitter.language.get_lang(vim.bo[pbuf].filetype)
  if lang then pcall(vim.treesitter.start, buf, lang) end
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win", row = row, col = col + indent,
    width = width - indent, height = 1, style = "minimal", zindex = 20,
  })
  vim.wo[win].winhighlight = "Normal:XoPrompt,NormalFloat:XoPrompt"
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win), once = true,
    callback = function()
      if vim.api.nvim_win_is_valid(cover_win) then vim.api.nvim_win_close(cover_win, true) end
    end,
  })
  vim.wo[win].winfixbuf = true
  vim.wo[win].wrap = false
  st.prompt_win = win
  local prev, covered, flash = "", true, nil
  local function cover()
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then return end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local text = table.concat(lines, " ")
    if #lines > 1 then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
      vim.api.nvim_win_set_cursor(win, { 1, #text })
    end
    local at_end = vim.api.nvim_win_get_cursor(win)[2] >= #text
    if text ~= prev then
      covered = at_end and #text > #prev and text:sub(1, #prev) == prev
      if covered and FLASH_MS > 0 then
        local token = {}
        flash = token
        vim.defer_fn(function()
          if flash ~= token then return end
          flash = nil
          cover()
        end, FLASH_MS)
      else
        flash = nil
      end
      prev = text
    elseif not at_end then
      covered = false
    end
    if not vim.api.nvim_win_is_valid(cover_win) then return end
    vim.api.nvim_buf_clear_namespace(buf, LEADER, 0, -1)
    if not covered then
      if leader ~= "" then
        vim.api.nvim_buf_set_extmark(buf, LEADER, 0, 0, { virt_text = { { leader, "XoPrompt" } }, virt_text_pos = "inline" })
      end
      if tail ~= "" then
        vim.api.nvim_buf_set_extmark(buf, LEADER, 0, 0, { virt_text = { { tail, "XoPrompt" } }, virt_text_pos = "eol" })
      end
      vim.api.nvim_win_set_config(cover_win, { hide = true })
      vim.api.nvim_win_set_config(win, {
        relative = "win", win = parent, row = row, col = col + indent, width = width - indent,
      })
      vim.api.nvim_win_call(win, function() vim.fn.winrestview({ leftcol = 0 }) end)
      return
    end
    local placed = layout(vim.fn.strdisplaywidth(text))
    local last = placed[#placed]
    local rows = {}
    for r = row, last.s.row do rows[r - row + 1] = { cells = {}, shown = 0 } end
    for _, p in ipairs(placed) do
      rows[p.s.row - row + 1] = { cells = p.s.cells, shown = p.shown, cursorline = p == last }
    end
    fill_cover(cover_buf, rows, width)
    if flash then
      local ch = vim.fn.strcharpart(text, vim.fn.strchars(text) - 1)
      local at = last.shown - vim.fn.strdisplaywidth(ch)
      if at >= 0 and at < width then
        vim.api.nvim_buf_set_extmark(cover_buf, NS, last.s.row - row, 0, {
          virt_text = { { ch, "XoPrompt" } }, virt_text_pos = "overlay", virt_text_win_col = at,
        })
      end
    end
    vim.api.nvim_win_set_config(cover_win, {
      relative = "win", win = parent, row = row, col = col, height = #rows, hide = false,
    })
    vim.api.nvim_win_set_config(win, {
      relative = "win", win = parent, row = last.s.row, col = col + math.min(last.shown, width - 1), width = 1,
    })
  end
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "CursorMoved", "CursorMovedI", "InsertLeave" }, {
    buffer = buf, callback = cover,
  })
  cover()
  local function close()
    if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
    vim.cmd.stopinsert()
  end
  local function submit()
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    close()
    M.ask(text)
  end
  local o = { buffer = buf, nowait = true }
  vim.keymap.set({ "n", "i" }, "<CR>", submit, o)
  vim.keymap.set("n", "<Esc>", close, o)
  vim.keymap.set("n", "q", close, o)
  vim.keymap.set("i", "<C-j>", function() M.scroll(1) end, o)
  vim.keymap.set("i", "<C-k>", function() M.scroll(-1) end, o)
  vim.keymap.set("i", "<BS>", function()
    if not covered then return "<BS>" end
    covered = false
    vim.schedule(cover)
    return ""
  end, vim.tbl_extend("force", o, { expr = true }))
  vim.api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = vim.schedule_wrap(close) })
  vim.cmd.startinsert()
end

function M.older()
  if st.idx > 1 then
    st.idx, panel.top = st.idx - 1, 0
    M.render()
  end
end

function M.newer()
  if st.idx < #st.history then
    st.idx, panel.top = st.idx + 1, 0
    M.render()
  end
end

function clear()
  st.slots, st.history, st.idx, panel.top = {}, {}, 0, 0
  panel:close()
end

function M.reset()
  clear()
  send({ op = "reset" })
end

local function persona_names()
  local names = { "base" }
  for file in vim.fs.dir(PROMPTS) do
    local name = file:match("^([%w_-]+)%.md$")
    if name and name ~= "base" then table.insert(names, name) end
  end
  return names
end

function M.persona(name)
  if name then
    if not vim.tbl_contains(persona_names(), name) then
      return vim.notify("xo: no such persona: " .. name, vim.log.levels.ERROR)
    end
  end
  st.asked_persona = name or true
  send({ op = "mode", name = name })
end

function M.show()
  if st.shown then return M.render() end
  st.shown = true
  send({ op = "mode" })
  M.render()
end

function M.live(on)
  st.live = on
end

function M.label()
  return st.persona or ""
end

function M.hide()
  if not st.shown then return end
  st.shown = false
  if st.prompt_win and vim.api.nvim_win_is_valid(st.prompt_win) then
    vim.api.nvim_win_close(st.prompt_win, true)
  end
  panel:close()
end

function M.scroll(n)
  panel:scroll(n)
  M.render()
end

M.personas = persona_names

return M
