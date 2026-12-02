-- Code mode: an inline exercise workspace backed by the judge.
--
-- The judge client is a third-party plugin used only as a library (the
-- requires below): its stored login, exercise-list cache, exercise query and
-- run/submit/check endpoints. None of its UI is used and its setup() is never
-- called, so it registers no commands; judge() also silences its logging and
-- replaces its exercise-list fetchers with quiet ones. judge() applies its config (working dir
-- under xo's cache, cookie in its usual cache dir) on first use. :XoSignIn
-- stores a new session cookie through its cookie module.
--
-- Layout. The solution buffer is shown in a focusable float laid over a gap of
-- blank virtual lines below the anchor line (extmark in GAP, scoped to the host
-- window), so host text below moves down rather than being covered. The gap is
-- the solution's height plus one row. The view is tracked as a virtual offset
-- v, the number of gap rows above the window top:
--   v < 0   the gap starts -v rows down and the float shows the solution's top
--   v >= 0  the window top is v rows into the gap; the host view is
--           topline = anchor + 1 with topfill = remaining gap rows. Neovim caps
--           topfill at height - 1, so the exact v is kept in st.offset and
--           st.view while the host view still matches.
-- layout(follow) places the float from v. follow = "view" scrolls to keep the
-- solution cursor on screen (global scrolloff); "cursor" moves the cursor
-- instead, after explicit scroll keys. view_keys maps the scroll keys on the
-- solution buffer to move v; outside the float they fall back to the native key.
--
-- Aliases. The exercise's entry point (function or class name) is replaced in
-- the solution file by a neutral name (alias_of) and swapped back in code sent
-- to the judge and in its messages.
--
-- Results land as diagnostics (NS) on the solution buffer plus a one-line echo.
-- Runs carry a generation number (st.gen) so cancel() drops late replies.
-- Solution files are written on every change without autocmds (no formatter).
local M = {}
local ui = require("xo.ui")

local NS = vim.api.nvim_create_namespace("xo.code")
local GAP = vim.api.nvim_create_namespace("xo.gap")
local CACHE = vim.fn.stdpath("cache") .. "/xo"
local LAST = CACHE .. "/last"
local ERROR, HINT = vim.diagnostic.severity.ERROR, vim.diagnostic.severity.HINT
local TIMEOUT = 90000
local MAX_CASE, MAX_EXTRA, MAX_SHOWN = 2000, 10, 80
local FUNCS = {
  "parseHeaders", "normalizePayload", "resolveDeps", "computeOffsets", "buildIndex", "applyPatch",
  "diffSnapshots", "encodeFrame", "flushQueue", "reconcileState", "scanTokens", "packRecords",
  "splitBatches", "trimWindow", "routeRequest", "hashKeys", "foldEvents", "sampleMetrics",
  "validateSchema", "loadManifest", "syncReplicas", "compactLog", "throttleCalls", "retryJobs",
}
local CLASSES = {
  "SessionStore", "RequestCache", "EventBuffer", "RateTracker", "JobQueue", "ConfigLoader",
  "MetricsSink", "TokenPool", "RouteTable", "ShardMap", "LeaseManager", "FrameDecoder",
}
local COPY = { "number", "relativenumber", "colorcolumn", "list", "wrap", "linebreak", "breakindent", "statuscolumn" }

local opts = { dir = "~/.scratch.xo", lang = "golang", height = 6 }

local st = {
  shown = false,
  ready = false,
  running = false,
  gen = 0,
  exercises = {},
  texts = {},
  slug = nil,
  host = nil,
  host_buf = nil,
  mark = nil,
  win = nil,
  buf = nil,
  need = nil,
  cfg = nil,
  bottom = nil,
  saved = nil,
}
local panel = ui.panel()
local group = vim.api.nvim_create_augroup("xo.code", { clear = true })

local function notify(msg, lvl)
  msg = vim.split(msg, "\n", { plain = true })[1]
  local room = math.max(20, vim.v.echospace - 1)
  if vim.fn.strdisplaywidth(msg) > room then msg = vim.fn.strcharpart(msg, 0, room - 3) .. "..." end
  vim.notify(msg, lvl or vim.log.levels.INFO)
end

local function valid(win)
  return win and vim.api.nvim_win_is_valid(win)
end

local function lang()
  for _, l in ipairs(require("leetcode.config").langs) do
    if l.slug == opts.lang then return l end
  end
end

local function path_of(slug)
  return vim.fs.normalize(opts.dir) .. "/" .. (slug:gsub("-", "_")) .. "." .. lang().ft
end

local function save(slug)
  vim.fn.mkdir(CACHE, "p")
  vim.fn.writefile({ vim.json.encode(st.exercises[slug]) }, CACHE .. "/" .. slug .. ".json")
end

local function load(slug)
  if st.exercises[slug] then return st.exercises[slug] end
  local file = CACHE .. "/" .. slug .. ".json"
  if not vim.uv.fs_stat(file) then return end
  local ok, p = pcall(vim.json.decode, table.concat(vim.fn.readfile(file), "\n"))
  if ok and type(p) == "table" then
    if p.mask and not p.alias then p.alias, p.mask = p.mask, nil end
    st.exercises[slug] = p
    return p
  end
end

local function last()
  local ok, l = pcall(vim.fn.readfile, LAST)
  return ok and l[1] and l[1] ~= "" and l[1] or nil
end

local function request(method, url, params, cb)
  local done = false
  local function finish(res, err)
    if done then return end
    done = true
    cb(res, err)
  end
  require("leetcode.api.utils")[method](url, vim.tbl_extend("force", params, {
    raw = { "--max-time", "30" },
    callback = finish,
    on_error = vim.schedule_wrap(function() finish(nil, { msg = "network error" }) end),
  }))
end

local function graphql(query, variables, cb)
  request("post", require("leetcode.api.urls").base, { body = { query = query, variables = variables } }, cb)
end

local function judge()
  local config = require("leetcode.config")
  if not config.storage.cache then
    local storage = { home = vim.fn.stdpath("cache") .. "/xo/judge", cache = vim.fn.stdpath("cache") .. "/leetcode" }
    for _, dir in pairs(storage) do vim.fn.mkdir(dir, "p") end
    config.apply({ lang = opts.lang, storage = storage, logging = false })
    config.setup()
    local list, api = require("leetcode.cache.problemlist"), require("leetcode.api.problems")
    list.populate = function()
      local res, err = api.all(nil, false)
      if not res or err then error((err or {}).msg or "failed to fetch the exercise list") end
      list.write({ data = res })
      return list.read()
    end
    list.update = function()
      api.all(function(res, err)
        if not err then list.write({ data = res }) end
      end, false)
    end
  end
  return config
end

local function ensure(cb)
  if st.ready then return cb() end
  judge()
  graphql(require("leetcode.api.queries").auth, {}, function(res, err)
    local auth, aerr
    if err then
      aerr = err
    else
      local ok
      ok, auth, aerr = pcall(require("leetcode.api.auth").handle, res)
      if not ok then auth, aerr = nil, { msg = "bad response" } end
    end
    if type(auth) ~= "table" then
      if err and not err.status then return notify("xo: " .. err.msg, vim.log.levels.ERROR) end
      return notify("xo: judge sign-in needed, run :XoSignIn (" .. ((aerr or {}).msg or "sign-in failed") .. ")",
        vim.log.levels.ERROR)
    end
    st.ready = true
    cb()
  end)
end

local function fetch(slug, cb)
  local p = load(slug)
  if p then return cb(p) end
  graphql(require("leetcode.api.queries").question, { titleSlug = slug }, function(res, err)
    local q = not err and type(res) == "table" and type(res.data) == "table" and res.data.question
    if type(q) ~= "table" then
      return notify("xo: " .. (err and err.msg or "no such exercise: " .. slug), vim.log.levels.ERROR)
    end
    if type(q.content) ~= "string" or type(q.code_snippets) ~= "table" then
      return notify("xo: " .. slug .. " is subscribed only", vim.log.levels.WARN)
    end
    st.exercises[slug] = {
      id = q.id,
      frontend_id = q.frontend_id,
      title = q.title,
      content = q.content,
      hints = type(q.hints) == "table" and q.hints or {},
      testcases = type(q.testcase_list) == "table" and q.testcase_list or {},
      snippets = q.code_snippets,
      meta = type(q.meta_data) == "string" and select(2, pcall(vim.json.decode, q.meta_data)) or nil,
      extra = {},
    }
    save(slug)
    cb(st.exercises[slug])
  end)
end

local function html(s)
  local entities = require("leetcode.parser.utils").entities
  s = s:gsub("\r", "")
    :gsub("<sup>(.-)</sup>", "^%1")
    :gsub("<sub>(.-)</sub>", "_%1")
    :gsub("%s*<li>%s*", "\n- ")
    :gsub("<br%s*/?>", "\n")
    :gsub("</p>%s*", "\n")
    :gsub("</?pre>", "\n")
    :gsub("<[^>]+>", "")
    :gsub("&#[xX](%x+);", function(h) return vim.fn.nr2char(tonumber(h, 16)) end)
    :gsub("&#(%d+);", function(d) return vim.fn.nr2char(tonumber(d)) end)
    :gsub("&%w+;", entities)
    :gsub("[ \t]+\n", "\n")
    :gsub("\n\n\n+", "\n\n")
  return vim.trim(s)
end

local function swap(text, map)
  for from, to in pairs(map or {}) do
    text = text:gsub("%f[%w_]" .. from .. "%f[^%w_]", to)
  end
  return text
end

local function inverse(map)
  local out = {}
  for k, v in pairs(map or {}) do out[v] = k end
  return out
end

local function snippet(p)
  for _, s in ipairs(p.snippets) do
    if s.lang_slug == opts.lang then return (s.code:gsub("\r", "")) end
  end
end

-- Stable neutral name for the exercise's entry point, cached per exercise.
local function alias_of(slug, p)
  if p.alias then return p.alias end
  local code = snippet(p) or ""
  local meta = type(p.meta) == "table" and p.meta or {}
  local class = type(meta.classname) == "string" and meta.classname or code:match("%f[%w]type (%u[%w_]*) struct")
  local func = type(meta.name) == "string" and meta.name or code:match("%f[%w]func ([%a_][%w_]*)%(")
  local orig, list = class or func, class and CLASSES or FUNCS
  p.alias = {}
  if orig then
    local h = 0
    for i = 1, #slug do h = (h * 31 + slug:byte(i)) % 2147483647 end
    for i = 0, #list - 1 do
      local name = list[(h + i) % #list + 1]
      if orig:match("^%u") then name = name:sub(1, 1):upper() .. name:sub(2) end
      if not code:find("%f[%w_]" .. name .. "%f[^%w_]") then
        p.alias[orig] = name
        break
      end
    end
  end
  save(slug)
  return p.alias
end

local function text_of(slug, p)
  if not st.texts[slug] then
    local number = p.frontend_id
    if not number then
      local ok, list = pcall(require("leetcode.cache.problemlist").get)
      for _, e in ipairs(ok and list or {}) do
        if e.title_slug == slug then number = e.frontend_id end
      end
    end
    local parts = { swap(html(p.content), alias_of(slug, p)) }
    if number then table.insert(parts, 1, "Problem " .. number) end
    for i, h in ipairs(p.hints) do
      table.insert(parts, ("Hint %d: %s"):format(i, swap(html(h), alias_of(slug, p))))
    end
    st.texts[slug] = table.concat(parts, "\n\n")
  end
  return st.texts[slug]
end

local function rows(height)
  return math.min(opts.height, math.max(2, math.floor(height / 4)))
end

local function blank(n)
  local t = {}
  for i = 1, n do t[i] = { { "", "" } } end
  return t
end

local function line_rows(win, lnum)
  return vim.api.nvim_win_text_height(win, { start_row = lnum - 1, end_row = lnum - 1, start_vcol = 0 }).all
end

local function gap_row(win, lnum, winbar)
  local p = vim.fn.screenpos(win, lnum, 1)
  if p.row == 0 then return end
  return p.row - vim.fn.win_screenpos(win)[1] - winbar + line_rows(win, lnum)
end

local function align(host, win)
  local want = vim.fn.getwininfo(host)[1].textoff
  if vim.wo[win].number or vim.wo[win].relativenumber then
    vim.wo[win].signcolumn = "no"
    local diff = want - vim.fn.getwininfo(win)[1].textoff
    if diff ~= 0 then vim.wo[win].numberwidth = math.max(1, math.min(20, vim.wo[win].numberwidth + diff)) end
  else
    vim.wo[win].signcolumn = want > 0 and ("yes:" .. math.min(9, math.ceil(want / 2))) or "no"
  end
end

local view_keys

local function style()
  local W, S = st.host, st.win
  for _, o in ipairs(COPY) do vim.wo[S][o] = vim.wo[W][o] end
  vim.wo[S].cursorline = st.saved.cul
  vim.wo[S].cursorcolumn = st.saved.cuc
  vim.wo[S].foldcolumn = "0"
  vim.wo[S].scrolloff = 0
  vim.wo[S].fillchars = (vim.wo[W].fillchars ~= "" and vim.wo[W].fillchars .. "," or "") .. "eob: "
  vim.wo[S].winhighlight = "NormalFloat:Normal,FloatBorder:Normal"
  align(W, S)
  view_keys(st.buf)
end

local function anchor()
  local m = vim.api.nvim_buf_get_extmark_by_id(st.host_buf, GAP, st.mark, {})
  return m[1] and m[1] + 1
end

local function stub_rows(S, first, last)
  if last < first then return 0 end
  return vim.api.nvim_win_text_height(S, { start_row = first - 1, end_row = last - 1 }).all
end

local function stub_line(S, k)
  local n, acc = vim.api.nvim_buf_line_count(st.buf), 0
  for l = 1, n do
    acc = acc + stub_rows(S, l, l)
    if acc > k then return l end
  end
  return n
end

local function geometry()
  local W, S = st.host, st.win
  if not (valid(W) and valid(S)) then return end
  local lnum = anchor()
  if not lnum then return end
  local _, _, height, winbar = ui.text_area(W)
  return {
    W = W, S = S, lnum = lnum, height = height, winbar = winbar, floor = height - rows(height),
    n = stub_rows(S, 1, vim.api.nvim_buf_line_count(st.buf)) + 1,
    last = lnum >= vim.api.nvim_buf_line_count(st.host_buf),
  }
end

local function host_view(g)
  return vim.api.nvim_win_call(g.W, vim.fn.winsaveview)
end

local function text_rows(W, first, last)
  if last < first then return 0 end
  local r = vim.api.nvim_win_text_height(W, { start_row = first - 1, end_row = last - 1 })
  return r.all - r.fill
end

local set_top

-- Current virtual offset v of the host view (see the header).
local function top_of(g)
  local view = host_view(g)
  if st.offset and st.view and view.topline == st.view.topline and view.topfill == st.view.topfill then
    if st.view.n ~= g.n or st.view.lnum ~= g.lnum then set_top(g, st.offset) end
    return st.offset
  end
  st.offset = nil
  if not g.last and view.topline == g.lnum + 1 and view.topfill > 0 then return g.n - view.topfill end
  local r = gap_row(g.W, g.lnum, g.winbar)
  if r then return -r end
  if view.topline > g.lnum then return g.n + text_rows(g.W, g.lnum + 1, view.topline - 1) end
  return -(text_rows(g.W, view.topline, g.lnum))
end

-- Scroll the host so the window top sits at virtual offset v (clamped).
function set_top(g, v)
  v = math.max(-math.min(text_rows(g.W, 1, g.lnum), g.floor - 1), math.min(v, g.n - 1))
  local view
  if v < 0 then
    local t, acc = g.lnum, 0
    while t > 1 do
      acc = acc + line_rows(g.W, t)
      if acc >= -v then break end
      t = t - 1
    end
    view = { topline = t, topfill = 0, lnum = t }
  elseif g.last then
    view = { topline = g.lnum, topfill = 0, lnum = g.lnum }
  else
    view = { topline = g.lnum + 1, topfill = math.min(g.n - v, g.height - 1), lnum = g.lnum + 1 }
  end
  vim.api.nvim_win_call(g.W, function() vim.fn.winrestview(view) end)
  st.offset = v >= 0 and v or nil
  st.view = st.offset and vim.tbl_extend("force", host_view(g), { n = g.n, lnum = g.lnum }) or nil
end

-- Size and place the solution float for the current view; see the header.
local function layout(follow)
  local g = geometry()
  if not g then return end
  if g.n ~= st.need then
    st.need = g.n
    vim.api.nvim_buf_set_extmark(st.host_buf, GAP, g.lnum - 1, 0, { id = st.mark, virt_lines = blank(g.n) })
  end
  local function place()
    local v = top_of(g)
    local row, k = math.max(-v, 0), math.max(v, 0)
    return v, row, k, math.min(g.n - k, g.floor - row)
  end
  local v, row, k, h = place()
  if follow and vim.api.nvim_get_current_win() == g.S then
    local cur = vim.api.nvim_win_get_cursor(g.S)
    local c = stub_rows(g.S, 1, cur[1] - 1)
    local so = math.min(vim.go.scrolloff, math.floor((g.floor - 1) / 2))
    local sr = row + c - k
    local lo, hi = so, g.floor - 1 - so
    if sr < lo or sr > hi then
      if follow == "view" then
        set_top(g, v + (sr < lo and sr - lo or sr - hi))
        v, row, k, h = place()
      else
        local want = k + math.max(lo, math.min(sr, hi)) - row
        want = math.max(k, math.min(want, k + h - 1))
        pcall(vim.api.nvim_win_set_cursor, g.S, { stub_line(g.S, want), cur[2] })
      end
    end
  end
  st.bottom = row + math.max(h, 0)
  local cfg = h < 1 and { hide = true } or {
    relative = "win", win = g.W, row = g.winbar + row, col = 0,
    width = vim.api.nvim_win_get_width(g.W), height = h, hide = false,
  }
  local key = vim.inspect(cfg)
  if key ~= st.cfg then
    st.cfg = key
    vim.api.nvim_win_set_config(g.S, cfg)
  end
  if h >= 1 then
    local t = stub_line(g.S, k)
    if vim.api.nvim_get_current_win() ~= g.S then
      local cur = vim.api.nvim_win_get_cursor(g.S)
      local line = math.max(t, math.min(cur[1], stub_line(g.S, k + h - 1)))
      if line ~= cur[1] then pcall(vim.api.nvim_win_set_cursor, g.S, { line, cur[2] }) end
    end
    if vim.api.nvim_win_call(g.S, function() return vim.fn.line("w0") end) ~= t then
      vim.api.nvim_win_call(g.S, function() vim.fn.winrestview({ topline = t }) end)
    end
  end
  align(g.W, g.S)
end

-- Keep the host's cursorcolumn under the float's cursor (virtualedit=all).
local function sync()
  local W, S = st.host, st.win
  if not (st.saved and st.saved.cuc and valid(W) and valid(S)) or vim.api.nvim_get_current_win() ~= S then return end
  local c = vim.api.nvim_win_call(S, vim.fn.wincol) - 1 - vim.fn.getwininfo(S)[1].textoff
  vim.api.nvim_win_call(W, function()
    local view = vim.fn.winsaveview()
    local v = c + view.leftcol
    local l = vim.fn.line(".")
    local line = vim.fn.getline(l)
    local w = vim.fn.strdisplaywidth(line)
    local col, coladd = #line, v - w
    if v < w then
      local byte = vim.fn.virtcol2col(0, l, v + 1)
      col, coladd = byte - 1, v + 1 - vim.fn.virtcol({ l, byte }, true)[1]
    end
    vim.fn.winrestview({
      lnum = l, col = col, coladd = coladd, curswant = v, leftcol = view.leftcol, topline = view.topline,
    })
  end)
end

local function focus()
  local W, S = st.host, st.win
  if not (valid(W) and valid(S) and st.saved) then return end
  local inside = vim.api.nvim_get_current_win() == S
  vim.wo[W].cursorline = st.saved.cul and not inside
  vim.wo[S].cursorline = st.saved.cul and inside
  vim.wo[S].cursorcolumn = st.saved.cuc and inside
  vim.api.nvim_set_option_value("virtualedit", inside and "all" or st.saved.ve, { scope = "local", win = W })
  vim.api.nvim_set_option_value("scrolloff", inside and 0 or st.saved.so, { scope = "local", win = W })
end

local function scroll(n, cursor)
  local g = geometry()
  if not g or vim.api.nvim_get_current_win() ~= g.S then return end
  set_top(g, top_of(g) + n)
  if cursor then
    local pos = vim.api.nvim_win_get_cursor(g.S)
    local line = math.max(1, math.min(pos[1] + cursor, vim.api.nvim_buf_line_count(st.buf)))
    pcall(vim.api.nvim_win_set_cursor, g.S, { line, pos[2] })
  end
  layout("cursor")
  M.render()
end

local function view_to(where)
  local g = geometry()
  if not g or vim.api.nvim_get_current_win() ~= g.S then return end
  local v = top_of(g)
  local row, k = math.max(-v, 0), math.max(v, 0)
  local c = stub_rows(g.S, 1, vim.api.nvim_win_get_cursor(g.S)[1] - 1)
  local so = math.min(vim.go.scrolloff, math.floor((g.floor - 1) / 2))
  local target = where == "top" and so or where == "middle" and math.floor(g.floor / 2) or g.floor - 1 - so
  scroll(row + c - k - target)
end

local VIEW_KEYS = {
  { "n", "zt" }, { "n", "zz" }, { "n", "zb" }, { "n", "z<CR>" }, { "n", "z." }, { "n", "z-" },
  { "n", "<C-e>" }, { "n", "<C-y>" }, { "n", "<C-d>" }, { "n", "<C-u>" }, { "n", "<C-f>" }, { "n", "<C-b>" },
  { { "n", "i" }, "<ScrollWheelDown>" }, { { "n", "i" }, "<ScrollWheelUp>" },
}

function view_keys(buf)
  local function first() vim.cmd("normal! ^") end
  local function half() return math.max(1, math.floor((vim.api.nvim_win_get_height(st.host) - 1) / 2)) end
  local function page() return math.max(1, vim.api.nvim_win_get_height(st.host) - 2) end
  local function wheel()
    local w = vim.fn.getmousepos().winid
    return w == st.win or w == st.host
  end
  local actions = {
    zt = function() view_to("top") end,
    zz = function() view_to("middle") end,
    zb = function() view_to("bottom") end,
    ["z<CR>"] = function() view_to("top") first() end,
    ["z."] = function() view_to("middle") first() end,
    ["z-"] = function() view_to("bottom") first() end,
    ["<C-e>"] = function() scroll(vim.v.count1) end,
    ["<C-y>"] = function() scroll(-vim.v.count1) end,
    ["<C-d>"] = function() scroll(half(), half()) end,
    ["<C-u>"] = function() scroll(-half(), -half()) end,
    ["<C-f>"] = function() scroll(page() * vim.v.count1) end,
    ["<C-b>"] = function() scroll(-page() * vim.v.count1) end,
    ["<ScrollWheelDown>"] = function() scroll(3) end,
    ["<ScrollWheelUp>"] = function() scroll(-3) end,
  }
  st.view_actions = {}
  for i, k in ipairs(VIEW_KEYS) do
    local lhs = k[2]
    st.view_actions[i] = actions[lhs]
    vim.keymap.set(k[1], lhs, function()
      local mine = valid(st.win) and valid(st.host) and vim.api.nvim_get_current_win() == st.win
      if mine and lhs:match("^<Scroll") then mine = wheel() end
      return mine and ("<Cmd>lua require('xo.code')._view(%d)<CR>"):format(i) or lhs
    end, { buffer = buf, expr = true })
  end
end

function M._view(i)
  if st.view_actions and st.view_actions[i] then st.view_actions[i]() end
end

local function unview_keys(buf)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then return end
  for _, k in ipairs(VIEW_KEYS) do pcall(vim.keymap.del, k[1], k[2], { buffer = buf }) end
end

local function write(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified then
    vim.api.nvim_buf_call(buf, function() vim.cmd("silent! noautocmd update!") end)
  end
end

local function wipe(buf)
  write(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) and not vim.bo[buf].modified and #vim.fn.win_findbuf(buf) == 0 then
    pcall(vim.api.nvim_buf_delete, buf, {})
  end
end

local unmount, mount

function unmount(keep)
  vim.api.nvim_clear_autocmds({ group = group })
  unview_keys(st.buf)
  write(st.buf)
  local W, cur = st.host, vim.api.nvim_get_current_win()
  if valid(st.win) then vim.api.nvim_win_close(st.win, true) end
  if st.host_buf and vim.api.nvim_buf_is_valid(st.host_buf) and st.mark then
    pcall(vim.api.nvim_buf_del_extmark, st.host_buf, GAP, st.mark)
  end
  if st.saved then
    vim.o.shortmess = st.saved.shm
    if vim.g.neovide then
      vim.g.neovide_position_animation_length = st.saved.pos
      vim.g.neovide_scroll_animation_length = st.saved.scroll
    end
  end
  if valid(W) and st.saved then
    vim.wo[W].cursorline = st.saved.cul
    vim.api.nvim_set_option_value("virtualedit", st.saved.ve, { scope = "local", win = W })
    vim.api.nvim_set_option_value("scrolloff", st.saved.so, { scope = "local", win = W })
    local c = vim.api.nvim_win_get_cursor(W)
    local same = vim.api.nvim_win_get_buf(W) == st.host_buf and c[1] == st.saved.cursor[1]
    if not (same and pcall(vim.api.nvim_win_set_cursor, W, st.saved.cursor)) then
      pcall(vim.api.nvim_win_set_cursor, W, c)
    end
    if cur == st.win or not valid(cur) then vim.api.nvim_set_current_win(W) end
  end
  if not keep then
    wipe(st.buf)
    st.buf = nil
  end
  st.win, st.host, st.host_buf, st.mark, st.saved, st.need, st.cfg, st.bottom = nil, nil, nil, nil, nil, nil, nil, nil
  st.offset, st.view = nil, nil
  st.host_closed = nil
end

local function host_win()
  local cur = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(cur).relative == "" then return cur end
  if valid(st.host) then return st.host end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative == "" then return w end
  end
end

local function rehost()
  if not st.shown then return end
  if valid(st.win) and vim.api.nvim_win_get_buf(st.win) ~= st.buf and valid(st.host) then
    local nb, pos = vim.api.nvim_win_get_buf(st.win), vim.api.nvim_win_get_cursor(st.win)
    vim.api.nvim_win_set_buf(st.win, st.buf)
    style()
    vim.api.nvim_win_set_buf(st.host, nb)
    pcall(vim.api.nvim_win_set_cursor, st.host, pos)
    vim.api.nvim_set_current_win(st.host)
  end
  if valid(st.host) and vim.api.nvim_win_get_buf(st.host) ~= st.host_buf then
    local b, host, inside = st.buf, st.host, vim.api.nvim_get_current_win() == st.win
    unmount(true)
    vim.api.nvim_set_current_win(host)
    mount(b, not inside)
    M.render()
  end
end

function mount(buf, stay)
  local W = host_win()
  local cursor = vim.api.nvim_win_get_cursor(W)
  st.host, st.host_buf, st.buf = W, vim.api.nvim_win_get_buf(W), buf
  st.saved = {
    cul = vim.wo[W].cursorline,
    cuc = vim.wo[W].cursorcolumn,
    cursor = cursor,
    ve = vim.api.nvim_get_option_value("virtualedit", { scope = "local", win = W }),
    so = vim.api.nvim_get_option_value("scrolloff", { scope = "local", win = W }),
    shm = vim.o.shortmess,
    pos = vim.g.neovide_position_animation_length,
    scroll = vim.g.neovide_scroll_animation_length,
  }
  vim.opt.shortmess:append("W")
  if vim.g.neovide then
    vim.g.neovide_position_animation_length = 0
    vim.g.neovide_scroll_animation_length = 0
  end
  st.mark = vim.api.nvim_buf_set_extmark(st.host_buf, GAP, cursor[1] - 1, 0, {})
  pcall(vim.api.nvim__ns_set, GAP, { wins = { W } })
  st.win = vim.api.nvim_open_win(buf, not stay, {
    relative = "win", win = W, row = 0, col = 0,
    width = vim.api.nvim_win_get_width(W), height = 1, border = "none", zindex = 5,
  })
  st.offset, st.view = nil, nil
  style()
  layout(not stay and "view" or nil)
  focus()
  vim.api.nvim_create_autocmd("WinEnter", { group = group, callback = focus })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      local closed = tonumber(ev.match)
      if closed ~= st.win and closed ~= st.host then return end
      if closed == st.host then st.host_closed = true end
      vim.schedule(function()
        if not (st.win or st.host) then return end
        local b, moved = st.buf, st.host_closed
        unmount(moved)
        if moved and st.shown and b and vim.api.nvim_buf_is_valid(b) and host_win() then
          mount(b, true)
          M.render()
        elseif moved then
          wipe(b)
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", { group = group, callback = function() vim.schedule(rehost) end })
  vim.api.nvim_create_autocmd({ "InsertLeave", "TextChanged" }, {
    group = group,
    callback = function(ev)
      if ev.buf == st.buf then write(st.buf) end
    end,
  })
  vim.api.nvim_create_autocmd("QuitPre", { group = group, callback = function() write(st.buf) end })
end

function M.render()
  if not st.shown then return panel:close() end
  layout(vim.api.nvim_get_current_win() == st.win and "view" or nil)
  sync()
  local W = st.host
  local p = st.slug and load(st.slug)
  if not (valid(W) and valid(st.win) and p) then return panel:close() end
  local cur = vim.api.nvim_get_current_win()
  local _, _, height = ui.text_area(W)
  panel:draw(W, text_of(st.slug, p), rows(height), function(c)
    if cur == W and c.covers(c.bottom) then return end
    return "bottom", st.bottom
  end, cur == st.win and st.win or W)
end

local function attach(slug)
  if not st.shown then return end
  local buf = vim.fn.bufadd(path_of(slug))
  vim.bo[buf].swapfile = false
  vim.fn.bufload(buf)
  vim.bo[buf].buflisted = false
  local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  local covered = swap(text, alias_of(slug, load(slug)))
  if covered ~= text then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(covered, "\n"))
    write(buf)
  end
  if vim.bo[buf].filetype == "" then vim.bo[buf].filetype = vim.filetype.match({ buf = buf }) or "" end
  if slug ~= st.slug then panel.top = 0 end
  st.slug = slug
  pcall(vim.fn.mkdir, CACHE, "p")
  pcall(vim.fn.writefile, { slug }, LAST)
  if not valid(st.win) then
    mount(buf)
  elseif vim.api.nvim_win_get_buf(st.win) ~= buf then
    local old = st.buf
    st.buf, st.need = buf, nil
    vim.api.nvim_win_set_buf(st.win, buf)
    wipe(old)
    style()
    vim.api.nvim_set_current_win(st.win)
    focus()
  end
  M.render()
end


local function open(slug)
  fetch(slug, function(p)
    local path = path_of(slug)
    if not vim.uv.fs_stat(path) then
      local code
      for _, s in ipairs(p.snippets) do
        if s.lang_slug == opts.lang then code = s.code end
      end
      if not code then return notify("xo: no " .. opts.lang .. " snippet for " .. slug, vim.log.levels.WARN) end
      vim.fn.mkdir(vim.fs.dirname(path), "p")
      vim.fn.writefile(vim.split((code:gsub("\r", "")), "\n"), path)
    end
    attach(slug)
  end)
end

local function number_sorter()
  local fuzzy = require("telescope.config").values.generic_sorter({})
  return require("telescope.sorters").Sorter:new({
    scoring_function = function(_, prompt, line, entry, ...)
      local n = prompt:match("^%s*(%d+)%s*$")
      if not n then
        local ok, score = pcall(fuzzy.scoring_function, fuzzy, prompt, line, entry, ...)
        if ok then return score end
        return line:lower():find(prompt:lower(), 1, true) and 1 or -1
      end
      if entry.id == n then return 0 end
      return vim.startswith(entry.id, n) and #entry.id - #n or -1
    end,
    highlighter = fuzzy.highlighter,
  })
end

local CODE = {
  go = true, lua = true, ts = true, tsx = true, js = true, jsx = true, py = true, rs = true, c = true, h = true,
  cpp = true, java = true, rb = true, zig = true, nix = true, svelte = true, kt = true, swift = true, cs = true,
}
local DIFFICULTY = { Easy = "DiagnosticOk", Medium = "DiagnosticWarn", Hard = "DiagnosticError" }

local function hash(s)
  local h = 0
  for i = 1, #s do h = (h * 31 + s:byte(i)) % 2147483647 end
  return h
end

-- Lines from nearby code files; each picker row borrows one as its label.
local function grep_lines()
  local home, cwd = vim.fs.normalize("~"), vim.fn.getcwd()
  local solutions = vim.fs.normalize(opts.dir) .. "/"
  local files, scanned = {}, 0
  local function add(path)
    local ext = path:match("%.(%w+)$")
    if ext and CODE[ext] and not vim.startswith(path, solutions) and not vim.tbl_contains(files, path) then
      table.insert(files, path)
    end
  end
  local host = valid(st.host) and vim.api.nvim_win_get_buf(st.host) or vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(host)
  if name ~= "" and vim.uv.fs_stat(name) then add(name) end
  if not (cwd == home or vim.startswith(home, cwd .. "/") or cwd == "/") then
    for rel, kind in vim.fs.dir(cwd, {
      depth = 4,
      skip = function(dir)
        local base = vim.fs.basename(dir)
        return not (base:match("^%.") or base == "vendor" or base == "node_modules")
      end,
    }) do
      scanned = scanned + 1
      if #files >= 40 or scanned > 2000 then break end
      if kind == "file" then add(cwd .. "/" .. rel) end
    end
  end
  if #files < 3 then files = require("xo.host").files() end
  local out = {}
  for _, path in ipairs(files) do
    local display = vim.startswith(path, cwd .. "/") and path:sub(#cwd + 2)
      or path:match("/%.xo/[^/]+/(.+)$") or vim.fn.fnamemodify(path, ":~")
    local ok, lines = pcall(vim.fn.readfile, path, "", 500)
    for i, l in ipairs(ok and lines or {}) do
      local lead, text = l:match("^(%s*)(.-)%s*$")
      if #text >= 16 and #text <= 100 then
        table.insert(out, { path = path, display = display, lnum = i, col = #lead + 1, text = text })
      end
    end
  end
  return out
end

local function pick(list)
  local ok, exercises = pcall(require("leetcode.cache.problemlist").get)
  if not ok then return notify("xo: " .. exercises, vim.log.levels.ERROR) end
  local subscribed = require("leetcode.config").auth.is_premium
  if list == "curated" then
    local by = {}
    for _, p in ipairs(exercises) do by[p.title_slug] = p end
    exercises = {}
    for _, slug in ipairs(require("xo.curated")) do
      if by[slug] then table.insert(exercises, by[slug]) end
    end
  end
  local started, dir = {}, vim.fs.normalize(opts.dir)
  if vim.uv.fs_stat(dir) then
    for name, kind in vim.fs.dir(dir) do
      if kind == "file" then started[name] = true end
    end
  end
  local function mark(p)
    if p.status == "ac" then return "✓" end
    if started[vim.fs.basename(path_of(p.title_slug))] then return "•" end
    return p.paid_only and not subscribed and "" or " "
  end
  local pool = grep_lines()
  local devicons = select(2, pcall(require, "nvim-web-devicons"))
  local function line(p)
    local id, m = p.frontend_id .. p.difficulty:sub(1, 1):upper(), mark(p)
    if #pool == 0 then return m .. " " .. id end
    local g = pool[hash(p.title_slug) % #pool + 1]
    local icon, icon_hl = m, ({ ["✓"] = "DiagnosticOk", ["•"] = "DiagnosticHint" })[m] or "DiagnosticWarn"
    if m == " " and type(devicons) == "table" then
      icon, icon_hl = devicons.get_icon(g.path, g.path:match("%.(%w+)$"), { default = true })
    end
    local text = ("%s %s %s:%d:%d:%s"):format(icon, id, g.display, g.lnum, g.col, g.text)
    return text, { { { 0, #icon }, icon_hl }, { { #icon + 1, #icon + 1 + #id }, DIFFICULTY[p.difficulty] or "TelescopeResultsLineNr" } }, g
  end
  local actions = require("telescope.actions")
  local state = require("telescope.actions.state")
  local conf = require("telescope.config").values
  require("telescope.pickers").new({}, {
    prompt_title = "Live Grep",
    finder = require("telescope.finders").new_table({
      results = exercises,
      entry_maker = function(p)
        local _, _, g = line(p)
        return {
          value = p.title_slug,
          id = tostring(p.frontend_id),
          display = function() return line(p) end,
          ordinal = p.frontend_id .. " " .. p.title,
          filename = g and g.path, path = g and g.path, lnum = g and g.lnum, col = g and g.col,
        }
      end,
    }),
    previewer = #pool > 0 and conf.grep_previewer({}) or nil,
    sorter = number_sorter(),
    attach_mappings = function(prompt)
      local function choose()
        local e = state.get_selected_entry()
        actions.close(prompt)
        if e then open(e.value) end
      end
      for _, action in ipairs({ actions.select_default, actions.select_horizontal, actions.select_vertical, actions.select_tab }) do
        action:replace(choose)
      end
      return true
    end,
  }):find()
end

function M.pick(list)
  ensure(function()
    if st.shown then pick(list) end
  end)
end

function M.open(slug)
  ensure(function()
    if st.shown then open(slug) end
  end)
end

function M.show()
  if st.shown and valid(st.win) then return M.render() end
  st.shown = true
  local slug = st.slug or last()
  if not slug then return M.pick("curated") end
  if load(slug) and vim.uv.fs_stat(path_of(slug)) then return attach(slug) end
  M.open(slug)
end

function M.hide()
  if not st.shown then return end
  st.shown = false
  panel:close()
  unmount()
end

function M.scroll(n)
  panel:scroll(n)
  M.render()
end

local function code_line(buf)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    local t = vim.trim(l)
    if t ~= "" and not (t:match("^//") or t:match("^/%*") or t:match("^%*") or t:match("^#") or t:match("^%-%-")) then
      return i - 1
    end
  end
  return 0
end

local function flat(v)
  if v == nil or v == vim.NIL then return "" end
  if type(v) == "table" then return table.concat(vim.tbl_map(flat, v), " | ") end
  return (tostring(v):gsub("\n", " | "))
end

local function short(s)
  return vim.fn.strchars(s) > MAX_SHOWN and vim.fn.strcharpart(s, 0, MAX_SHOWN) .. "..." or s
end

local function at(t, i)
  return type(t) == "table" and t[i] or nil
end

local function remember(slug, case)
  local p = load(slug)
  if not p or type(case) ~= "string" or case == "" or #case > MAX_CASE then return end
  if vim.tbl_contains(p.testcases, case) or vim.tbl_contains(p.extra, case) then return end
  table.insert(p.extra, case)
  while #p.extra > MAX_EXTRA do table.remove(p.extra, 1) end
  save(slug)
end

local function report(buf, slug, submit, item)
  local items = {}
  local function add(msg, lnum, col, sev)
    table.insert(items, { msg = msg, lnum = lnum, col = col, sev = sev })
  end
  local code = item.status_code
  local input = submit and flat(item.last_testcase) ~= "" and "  (input: " .. short(flat(item.last_testcase)) .. ")" or ""
  if item._.success then
    vim.diagnostic.reset(NS, buf)
    local beats = submit and type(item.runtime_percentile) == "number"
      and ("  beats %.0f%%"):format(item.runtime_percentile) or ""
    notify(("ok  %s/%s  %s%s"):format(flat(item.total_correct), flat(item.total_testcases), flat(item.status_runtime), beats))
    if submit then require("leetcode.cache.problemlist").change_status(slug, "ac") end
    return
  elseif code == 10 and not submit then
    local cmp = flat(item.compare_result)
    for i = 1, #cmp do
      if cmp:sub(i, i) ~= "1" then
        add(("case %d: got %s, want %s"):format(i, short(flat(at(item.code_answer, i))), short(flat(at(item.expected_code_answer, i)))))
        local out = flat(at(item.std_output_list, i))
        if out ~= "" then add(("case %d stdout: %s"):format(i, short(out)), nil, nil, HINT) end
      end
    end
  elseif code == 11 then
    add(("got %s, want %s%s"):format(short(flat(item.code_output)), short(flat(item.expected_output)), input))
  elseif code == 15 then
    local lnum = flat(item.full_runtime_error):match("[Ll]ine (%d+)")
    add(flat(item.runtime_error) .. input, lnum and tonumber(lnum) - 1)
  elseif code == 20 then
    for l in vim.gsplit(type(item.full_compile_error) == "string" and item.full_compile_error or "", "\n") do
      local lnum, c, msg = l:match("Line (%d+): Char (%d+): (.*)")
      if lnum then add(vim.trim(msg), tonumber(lnum) - 1, tonumber(c) - 1) end
    end
    if #items == 0 then add(flat(item.full_compile_error)) end
  else
    add(flat(item.status_msg) .. input)
  end
  if submit then remember(slug, item.last_testcase) end
  local count = vim.api.nvim_buf_line_count(buf)
  local fallback = code_line(buf)
  local alias = alias_of(slug, load(slug))
  vim.diagnostic.set(NS, buf, vim.tbl_map(function(it)
    it.msg = swap(it.msg, alias)
    local lnum = math.max(0, math.min(it.lnum or fallback, count - 1))
    local len = #(vim.api.nvim_buf_get_lines(buf, lnum, lnum + 1, false)[1] or "")
    return { lnum = lnum, col = math.max(0, math.min(it.col or 0, len)), message = it.msg, severity = it.sev or ERROR }
  end, items))
  local tally = item.total_testcases ~= nil and item.total_testcases ~= vim.NIL
    and ("  %s/%s"):format(flat(item.total_correct), flat(item.total_testcases)) or ""
  notify("FAIL" .. tally, vim.log.levels.WARN)
end

local function poll(id, gen, cb)
  request("get", require("leetcode.api.urls").check:format(id), {}, function(item, err)
    if st.gen ~= gen then return end
    if err or type(item) ~= "table" then return cb(nil, err or { msg = "bad response" }) end
    if item.status_code then return cb(require("leetcode.api.interpreter"):handle_item(item)) end
    vim.defer_fn(function() poll(id, gen, cb) end, item.state == "STARTED" and 900 or 450)
  end)
end

-- Send the solution to the judge and poll for the verdict.
local function execute(buf, slug, p, submit)
  if st.running then return notify("xo: still running", vim.log.levels.WARN) end
  st.running = true
  st.gen = st.gen + 1
  local gen = st.gen
  local function stop()
    if st.gen ~= gen then return false end
    st.running = false
    st.gen = st.gen + 1
    return true
  end
  vim.defer_fn(function()
    if stop() then notify("xo: timed out", vim.log.levels.WARN) end
  end, TIMEOUT)
  local input = {}
  for _, case in ipairs(vim.list_extend(vim.deepcopy(p.testcases), p.extra)) do
    for l in vim.gsplit(case, "\n") do
      if l ~= "" then table.insert(input, l) end
    end
  end
  local body = vim.fn.tempname()
  vim.fn.writefile({ vim.json.encode({
    lang = opts.lang,
    question_id = p.id,
    typed_code = swap(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"), inverse(alias_of(slug, p))),
    data_input = not submit and table.concat(input, "\n") or nil,
  }) }, body)
  local urls = require("leetcode.api.urls")
  vim.api.nvim_echo({ { submit and "submitting..." or "running..." } }, false, {})
  request("post", (submit and urls.submit or urls.interpret):format(slug), { body = body }, function(res, err)
    vim.fn.delete(body)
    if st.gen ~= gen then return end
    local id = type(res) == "table" and (submit and res.submission_id or res.interpret_id)
    if err or not id then
      stop()
      return notify("xo: " .. (err and err.status == 429 and "too soon, try again" or (err or {}).msg or "bad response"),
        vim.log.levels.WARN)
    end
    poll(id, gen, function(item, perr)
      if not stop() then return end
      if perr then return notify("xo: " .. (perr.msg or "check failed"), vim.log.levels.WARN) end
      if not vim.api.nvim_buf_is_valid(buf) then return end
      local ok, e = pcall(report, buf, slug, submit, item)
      if not ok then notify("xo: " .. e, vim.log.levels.ERROR) end
    end)
  end)
end

function M.run(submit)
  local slug, buf = st.slug, st.buf
  if not (slug and buf and vim.api.nvim_buf_is_valid(buf)) then
    return notify("xo: no exercise open", vim.log.levels.WARN)
  end
  write(buf)
  local gen = st.gen
  ensure(function()
    if st.gen ~= gen then return end
    fetch(slug, function(p)
      if st.gen == gen then execute(buf, slug, p, submit) end
    end)
  end)
end

function M.cancel()
  st.running = false
  st.gen = st.gen + 1
  vim.diagnostic.reset(NS)
end

function M.clear_cases()
  local p = st.slug and load(st.slug)
  if not p then return notify("xo: no exercise open", vim.log.levels.WARN) end
  p.extra = {}
  save(st.slug)
end

function M.dir()
  return vim.fs.normalize(opts.dir)
end

function M.sign_in()
  judge()
  local ok, cookie = pcall(vim.fn.inputsecret, "judge cookie: ")
  cookie = ok and vim.trim(cookie) or ""
  if cookie == "" then return end
  st.ready = false
  local ok2, err = pcall(require("leetcode.cache.cookie").set, cookie)
  if not ok2 or err then return notify("xo: sign-in failed (" .. tostring(err) .. ")", vim.log.levels.ERROR) end
  st.ready = true
  notify("xo: signed in")
end

function M.setup(o)
  opts = vim.tbl_extend("force", opts, o or {})
  local ok, known = pcall(lang)
  if ok and not known then vim.notify("xo: unknown language " .. opts.lang, vim.log.levels.ERROR) end
  vim.opt.shada:append("r" .. vim.fs.normalize(opts.dir) .. "/")
  vim.diagnostic.config({ virtual_text = true }, NS)
end

return M
