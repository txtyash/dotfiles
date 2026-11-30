local M = {}
local uv = vim.uv

local RUNTIME = vim.env.XDG_RUNTIME_DIR
local SOCK = RUNTIME and RUNTIME .. "/murmur.sock"
local DAEMON = (vim.env.XDG_CONFIG_HOME or vim.fn.expand("~/.config")) .. "/murmur/murmurd.lua"
local PROMPTS = vim.fs.dirname(DAEMON) .. "/prompts"
local LOG = vim.fn.stdpath("state") .. "/murmur.log"
local NVIM = vim.v.progpath
local PAGE = 4
local PROMPT_WIDTH = 80
local NS = vim.api.nvim_create_namespace("murmur")
-- Only these reach the daemon and claude, so project variables (direnv) don't.
-- PATH is fixed for the same reason: a project bin/claude must not win.
local ENV_KEEP = {
  "HOME", "USER", "LOGNAME", "SHELL", "LANG", "TZ", "NIX_SSL_CERT_FILE", "SSL_CERT_FILE",
  "SSL_CERT_DIR", "XDG_RUNTIME_DIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
  "XDG_CACHE_HOME", "MURMUR_BACKEND", "MURMUR_MODEL", "MURMUR_EFFORT",
}
local ENV = {}
for k, v in pairs(vim.fn.environ()) do
  if vim.tbl_contains(ENV_KEEP, k) or k:match("^LC_") then table.insert(ENV, k .. "=" .. v) end
end
table.insert(ENV, "PATH=" .. table.concat({
  "/run/wrappers/bin", vim.env.HOME .. "/.nix-profile/bin", "/etc/profiles/per-user/" .. (vim.env.USER or "") .. "/bin",
  "/nix/var/nix/profiles/default/bin", "/run/current-system/sw/bin",
}, ":"))
local PROSE = {
  [""] = true, text = true, markdown = true, gitcommit = true, typst = true, asciidoc = true,
  rst = true, org = true, mail = true, tex = true, plaintex = true, help = true,
}

local st = {
  active = false,
  pipe = nil,
  waiting = nil,
  req = 0,
  slots = {},
  history = {},
  idx = 0,
  lines = {},
  top = 0,
  size = PAGE,
  tick = 0,
  ticker = nil,
  out = nil,
  prompt_win = nil,
  saved_maps = {},
  saved_opts = {},
}

local function cut_width(s, width)
  local n = width
  local cut = vim.fn.strcharpart(s, 0, n, 1)
  while n > 1 and vim.fn.strdisplaywidth(cut) > width do
    n = n - 1
    cut = vim.fn.strcharpart(s, 0, n, 1)
  end
  return cut
end

local function wrap(text, width)
  local out = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    repeat
      local cut = line
      if vim.fn.strdisplaywidth(line) > width then
        cut = cut_width(line, width)
        local sp = cut:match(".*()%s")
        if sp and sp > 1 then cut = cut:sub(1, sp - 1) end
      end
      table.insert(out, cut)
      line = (line:sub(#cut + 1):gsub("^%s", "", 1))
    until line == ""
  end
  return out
end

local function text_area(win)
  local info = vim.fn.getwininfo(win)[1]
  return info.textoff, info.width - info.textoff, info.height, info.winbar
end

local function disguise(win, lnum)
  local buf = vim.api.nvim_win_get_buf(win)
  local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
  local indent = string.rep(" ", vim.api.nvim_win_call(win, function()
    return vim.fn.strdisplaywidth(line:match("^%s*"))
  end))
  local left, right = vim.bo[buf].commentstring:match("^(.-)%s*%%s%s*(.-)$")
  if PROSE[vim.bo[buf].filetype] or not left or left == "" then
    return { lead = indent, tail = "", hl = "Normal" }
  end
  return { lead = indent .. left .. " ", tail = right ~= "" and " " .. right or "", hl = "Comment" }
end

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
  local last_byte = #line - 1
  local ok_vc, byte_end = pcall(vim.fn.virtcol2col, win, lnum, skip + PROMPT_WIDTH + 1)
  if ok_vc and byte_end > 0 then last_byte = math.min(last_byte, byte_end + 3) end
  local groups = ts_groups(buf, lnum - 1, last_byte)
  local cells, col, byte = {}, 0, 0
  for _, ch in ipairs(vim.fn.split(line:sub(1, last_byte + 1), "\\zs")) do
    if col >= skip + PROMPT_WIDTH then break end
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

local function decoy_cells(win)
  local lnum, ccol = unpack(vim.api.nvim_win_get_cursor(win))
  local first, cur = vim.fn.screenpos(win, lnum, 1).row, vim.fn.screenpos(win, lnum, ccol + 1).row
  local leftcol = vim.api.nvim_win_call(win, function() return vim.fn.winsaveview().leftcol end)
  local _, width = text_area(win)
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

local function fill_mask(buf, rows, width)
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

local function close_out()
  if st.out and vim.api.nvim_win_is_valid(st.out.win) then
    vim.api.nvim_win_close(st.out.win, true)
  end
  st.out, st.shown = nil, nil
end

local function waiting(i)
  return st.history[i] == "" and vim.tbl_contains(vim.tbl_values(st.slots), i)
end

local start_ticker

local function render()
  if st.out and not vim.api.nvim_win_is_valid(st.out.win) then st.out = nil end
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(win).relative == "" then
    st.anchor = win
  elseif st.anchor and vim.api.nvim_win_is_valid(st.anchor) then
    win = st.anchor
  else
    return close_out()
  end
  local text = st.history[st.idx] or ""
  if waiting(st.idx) then
    text = string.rep(".", st.tick % 3 + 1)
    start_ticker()
  end
  if not st.active or text == "" then return close_out() end
  local col, width, height, winbar = text_area(win)
  st.size = math.min(PAGE, height)
  if width < 1 or st.size < 1 then return close_out() end
  local first, last, cur = unpack(vim.api.nvim_win_call(win, function()
    return { vim.fn.line("w0"), vim.fn.line("w$"), vim.fn.winline() }
  end))
  local used = vim.api.nvim_win_text_height(win, { start_row = first - 1, end_row = last - 1 }).all
  local function covers(r) return cur - 1 >= r and cur - 1 < r + st.size end
  local bottom = math.min(used, height - st.size)
  if covers(bottom) and covers(0) then return close_out() end
  local at_top = covers(bottom)
  local d = disguise(win, at_top and first or last)
  if width - vim.fn.strdisplaywidth(d.lead .. d.tail) < 1 then d = { lead = "", tail = "", hl = "Normal" } end
  local key = (width - vim.fn.strdisplaywidth(d.lead .. d.tail)) .. "\0" .. text
  if st.wrap_key ~= key then
    st.wrap_key, st.lines = key, wrap(text, width - vim.fn.strdisplaywidth(d.lead .. d.tail))
  end
  st.top = math.min(st.top, math.max(0, #st.lines - st.size))
  local page = vim.list_slice(st.lines, st.top + 1, st.top + st.size)
  local row = at_top and 0 or math.min(used, height - #page)
  local cfg = {
    relative = "win", win = win, row = winbar + row, col = col,
    width = width, height = #page, focusable = false, style = "minimal", zindex = 10,
  }
  local shown = table.concat({ win, cfg.row, col, width, d.hl, d.lead, d.tail, unpack(page) }, "\0")
  if st.out and st.shown == shown then return end
  st.shown = shown
  if not st.out then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    st.out = { buf = buf, win = vim.api.nvim_open_win(buf, false, cfg) }
  else
    vim.api.nvim_win_set_config(st.out.win, cfg)
  end
  vim.wo[st.out.win].winhighlight = "Normal:" .. d.hl .. ",NormalFloat:" .. d.hl
  vim.api.nvim_buf_set_lines(st.out.buf, 0, -1, false, vim.tbl_map(function(l)
    return d.lead .. l .. d.tail
  end, page))
end

function start_ticker()
  if st.ticker then return end
  st.ticker = uv.new_timer()
  st.ticker:start(400, 400, vim.schedule_wrap(function()
    if not st.ticker then return end
    if not st.active or not waiting(st.idx) then
      st.ticker:stop()
      st.ticker:close()
      st.ticker = nil
      return
    end
    st.tick = st.tick + 1
    render()
  end))
end

local clear

local function on_msg(msg)
  if msg.op == "mode" then
    local asked = st.asked_mode
    st.asked_mode = false
    if msg.error then return vim.notify("murmur: " .. msg.error .. ": " .. msg.name, vim.log.levels.ERROR) end
    if asked or st.active then vim.notify("murmur mode: " .. msg.name) end
    return
  end
  local i = st.slots[msg.id]
  if not i then return end
  if msg.delta then
    st.history[i] = st.history[i] .. msg.delta
  else
    st.slots[msg.id] = nil
    if msg.error then st.history[i] = st.history[i] .. "\n[error] " .. msg.error end
  end
  if st.idx == i then render() end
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
      return vim.schedule(function() fail_pending("daemon disconnected") end)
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
          fail_pending("daemon unreachable")
          vim.notify("murmur: daemon unreachable, see " .. LOG, vim.log.levels.ERROR)
        end)
      end
      vim.defer_fn(function() try(tries + 1) end, 100)
    end)
  end
  try(0)
end

local function send(msg)
  if not SOCK then
    fail_pending("XDG_RUNTIME_DIR is unset")
    return vim.notify("murmur: XDG_RUNTIME_DIR is unset", vim.log.levels.ERROR)
  end
  connect(function() st.pipe:write(vim.json.encode(msg) .. "\n") end)
end

function M.ask(text)
  if vim.trim(text) == "" then return end
  st.req = st.req + 1
  table.insert(st.history, "")
  st.slots[st.req] = #st.history
  st.idx, st.top, st.lines, st.tick = #st.history, 0, {}, 0
  render()
  send({ id = st.req, op = "ask", text = text })
end

function M.prompt()
  if st.prompt_win and vim.api.nvim_win_is_valid(st.prompt_win) then
    vim.api.nvim_set_current_win(st.prompt_win)
    return vim.cmd.startinsert()
  end
  local parent = vim.api.nvim_get_current_win()
  local col, width, _, winbar = text_area(parent)
  local hl = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  local cl = vim.api.nvim_get_hl(0, { name = "CursorLine", link = false })
  hl.bg, hl.ctermbg, hl.underline = cl.bg, cl.ctermbg, cl.underline
  vim.api.nvim_set_hl(0, "MurmurPrompt", hl)
  width = math.min(width, PROMPT_WIDTH)
  local row = winbar + vim.fn.winline() - 1
  local cells = decoy_cells(parent)
  local indent = indent_of(cells)
  if width - indent < 10 then indent = 0 end
  if width - indent < 1 then return vim.notify("murmur: window too narrow", vim.log.levels.WARN) end
  local pbuf = vim.api.nvim_win_get_buf(parent)
  local top = vim.fn.win_screenpos(parent)[1]
  local _, _, win_h = text_area(parent)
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
  local mask_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[mask_buf].bufhidden = "wipe"
  fill_mask(mask_buf, { { cells = cells, shown = indent, cursorline = true } }, width)
  local mask_win = vim.api.nvim_open_win(mask_buf, false, {
    relative = "win", row = row, col = col, width = width, height = 1,
    style = "minimal", focusable = false, zindex = 21,
  })
  vim.wo[mask_win].winhighlight = "NormalFloat:Normal"
  vim.wo[mask_win].wrap = false
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.b[buf].completion = false
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win", row = row, col = col + indent,
    width = width - indent, height = 1, style = "minimal", zindex = 20,
  })
  vim.wo[win].winhighlight = "Normal:MurmurPrompt,NormalFloat:MurmurPrompt"
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win), once = true,
    callback = function()
      if vim.api.nvim_win_is_valid(mask_win) then vim.api.nvim_win_close(mask_win, true) end
    end,
  })
  vim.wo[win].winfixbuf = true
  vim.wo[win].wrap = false
  st.prompt_win = win
  local prev, masked = "", true
  local function mask()
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then return end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local text = table.concat(lines, " ")
    if #lines > 1 then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
      vim.api.nvim_win_set_cursor(win, { 1, #text })
    end
    local at_end = vim.api.nvim_win_get_cursor(win)[2] >= #text
    if text ~= prev then
      masked = at_end and #text > #prev and text:sub(1, #prev) == prev
      prev = text
    elseif not at_end then
      masked = false
    end
    if not vim.api.nvim_win_is_valid(mask_win) then return end
    if not masked then
      vim.api.nvim_win_set_config(mask_win, { hide = true })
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
    fill_mask(mask_buf, rows, width)
    vim.api.nvim_win_set_config(mask_win, {
      relative = "win", win = parent, row = row, col = col, height = #rows, hide = false,
    })
    vim.api.nvim_win_set_config(win, {
      relative = "win", win = parent, row = last.s.row, col = col + math.min(last.shown, width - 1), width = 1,
    })
  end
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "CursorMoved", "CursorMovedI", "InsertLeave" }, {
    buffer = buf, callback = mask,
  })
  mask()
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
  vim.keymap.set("i", "<C-j>", M.next, o)
  vim.keymap.set("i", "<C-k>", M.prev, o)
  vim.api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = vim.schedule_wrap(close) })
  vim.cmd.startinsert()
end

function M.next()
  if st.top + st.size < #st.lines then
    st.top = st.top + 1
    render()
  end
end

function M.prev()
  st.top = math.max(0, st.top - 1)
  render()
end

function M.older()
  if st.idx > 1 then
    st.idx, st.top = st.idx - 1, 0
    render()
  end
end

function M.newer()
  if st.idx < #st.history then
    st.idx, st.top = st.idx + 1, 0
    render()
  end
end

function clear()
  st.slots, st.history, st.idx, st.top = {}, {}, 0, 0
  close_out()
end

function M.reset()
  clear()
  send({ op = "reset" })
end

local function mode_names()
  local names = { "base" }
  for file in vim.fs.dir(PROMPTS) do
    local name = file:match("^([%w_-]+)%.md$")
    if name and name ~= "base" then table.insert(names, name) end
  end
  return names
end

function M.mode(name)
  if name then
    if not vim.tbl_contains(mode_names(), name) then
      return vim.notify("murmur: no such mode: " .. name, vim.log.levels.ERROR)
    end
    clear()
  end
  st.asked_mode = true
  send({ op = "mode", name = name })
end

local KEYS = {
  ["<leader>n"] = M.prompt,
  ["<leader>r"] = M.reset,
  ["<C-j>"] = M.next,
  ["<C-k>"] = M.prev,
  ["<C-h>"] = M.older,
  ["<C-l>"] = M.newer,
}

local function global_map(lhs)
  local raw = vim.keycode(lhs)
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
    if vim.keycode(m.lhs) == raw then return m end
  end
  return false
end

local group = vim.api.nvim_create_augroup("murmur", { clear = true })

function M.toggle()
  st.active = not st.active
  if st.active then
    for lhs, fn in pairs(KEYS) do
      st.saved_maps[lhs] = global_map(lhs)
      vim.keymap.set("n", lhs, fn)
    end
    st.saved_opts.guicursor = vim.o.guicursor
    vim.o.guicursor = vim.o.guicursor == "" and "n:hor20" or vim.o.guicursor .. ",n:hor20"
    st.saved_opts.shadow = vim.g.neovide_floating_shadow
    vim.g.neovide_floating_shadow = false
    vim.api.nvim_create_autocmd({
      "WinEnter", "BufWinEnter", "WinResized", "VimResized", "WinScrolled", "CursorMoved", "CursorMovedI",
    }, {
      group = group, callback = function() vim.schedule(render) end,
    })
    render()
  else
    for lhs in pairs(KEYS) do
      pcall(vim.keymap.del, "n", lhs)
      if st.saved_maps[lhs] then vim.fn.mapset(st.saved_maps[lhs]) end
    end
    st.saved_maps = {}
    vim.o.guicursor = st.saved_opts.guicursor
    vim.g.neovide_floating_shadow = st.saved_opts.shadow
    vim.api.nvim_clear_autocmds({ group = group })
    if st.prompt_win and vim.api.nvim_win_is_valid(st.prompt_win) then
      vim.api.nvim_win_close(st.prompt_win, true)
    end
    close_out()
  end
end

local function toggle_and_prompt()
  M.toggle()
  if st.active then M.prompt() end
end

function M.setup()
  vim.api.nvim_create_user_command("Ai", function(o)
    if o.args == "" then return toggle_and_prompt() end
    if not st.active then M.toggle() end
    M.ask(o.args)
  end, { nargs = "*", desc = "Toggle murmur, or ask with arguments" })
  vim.keymap.set("n", "<leader>a", toggle_and_prompt)
  local ok, wk = pcall(require, "which-key")
  if ok then
    wk.add({ { "<leader>a", hidden = true }, { "<leader>n", hidden = true }, { "<leader>r", hidden = true } })
  end
  vim.api.nvim_create_user_command("AiNext", M.next, {})
  vim.api.nvim_create_user_command("AiPrev", M.prev, {})
  vim.api.nvim_create_user_command("AiOlder", M.older, {})
  vim.api.nvim_create_user_command("AiNewer", M.newer, {})
  vim.api.nvim_create_user_command("AiReset", M.reset, { desc = "Start a new conversation" })
  vim.api.nvim_create_user_command("AiMode", function(o)
    M.mode(o.args ~= "" and o.args or nil)
  end, {
    nargs = "?",
    desc = "Switch murmur mode, or show the current one",
    complete = function(lead)
      return vim.tbl_filter(function(n) return vim.startswith(n, lead) end, mode_names())
    end,
  })
end

return M
