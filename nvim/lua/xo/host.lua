-- Host selection. When xo is turned on, make sure the host window shows a
-- screen dense enough for the inline floats to sit on. A screen passes when
-- enough rows are non-blank, the text is wide, indentation is shallow and there
-- is no sparse run (score). Order of preference:
--   current view -> nearest passing region of the same file -> qualifying
--   buffers already open under cwd -> .go files under cwd (skipped from $HOME)
--   -> the bundled sample project, copied to ~/.xo/relay and opened for real.
-- Files from ~/.xo never count as good enough while a user file qualifies, and
-- unused ~/.xo buffers are closed once a user file is chosen.
local M = {}

local BUNDLE = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/project"
local HOME = vim.fs.normalize("~")
local PROJECT = HOME .. "/.xo"
local SKIP = { vendor = true, node_modules = true, testdata = true }
local MAX_SCAN, MAX_SIZE, MAX_READS = 4000, 256 * 1024, 60

local opts = { filled = 0.9, width = 34, indent = 16, block = 5, block_filled = 0.8, depth = 4 }
local exclude = {}

local function indentation(line, ts)
  local w = 0
  for c in line:match("^[ \t]*"):gmatch(".") do
    w = c == "\t" and w + ts - w % ts or w + 1
  end
  return w
end

local function profile(lines, ts)
  local filled, width, indent = { [0] = 0 }, { [0] = 0 }, { [0] = 0 }
  for i, l in ipairs(lines) do
    local text = l:match("^%s*(.-)%s*$")
    local on = text ~= ""
    filled[i] = filled[i - 1] + (on and 1 or 0)
    width[i] = width[i - 1] + (on and vim.fn.strdisplaywidth(text) or 0)
    indent[i] = indent[i - 1] + (on and indentation(l, ts) or 0)
  end
  return { filled = filled, width = width, indent = indent, count = #lines }
end

-- Density score of rows s..s+h-1, or nil when the screen fails a threshold.
local function score(p, s, h)
  if s < 1 or s > p.count then return end
  local e = math.min(s + h - 1, p.count)
  local f, w = p.filled, p.width
  local filled = f[e] - f[s - 1]
  if filled / h < opts.filled then return end
  local width = (w[e] - w[s - 1]) / math.max(filled, 1)
  if width < opts.width then return end
  if (p.indent[e] - p.indent[s - 1]) / math.max(filled, 1) > opts.indent then return end
  local b = math.min(opts.block, h)
  local need = math.ceil(b * opts.block_filled)
  for j = s, s + h - b do
    local last = math.min(j + b - 1, p.count)
    if (last >= j and f[last] - f[j - 1] or 0) < need then return end
  end
  return filled / h * width
end

-- Start line of the passing screen nearest `near`, or the densest one.
function M.region(lines, h, near, ts)
  local p = profile(lines, ts or vim.go.tabstop)
  local best, key
  for s = 1, p.count do
    local sc = score(p, s, h)
    if sc then
      local k = near and math.abs(s - near) or -sc
      if not key or k < key then best, key = s, k end
    end
  end
  return best
end

local function read(path)
  local stat = vim.uv.fs_stat(path)
  if not stat or stat.size > MAX_SIZE then return end
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and lines or nil
end

local PROSE = { [""] = true, text = true, markdown = true, help = true, gitcommit = true, rst = true, org = true, typst = true }

local function excluded(path)
  if vim.startswith(path, PROJECT .. "/") then return true end
  for _, dir in ipairs(exclude) do
    if vim.startswith(path, dir .. "/") then return true end
  end
end

local function provided(buf)
  return vim.startswith(vim.api.nvim_buf_get_name(buf), PROJECT .. "/")
end

local function opened(h, current)
  local prefix = vim.fn.getcwd() .. "/"
  local best, start, used
  for _, b in ipairs(vim.fn.getbufinfo({ buflisted = 1, bufloaded = 1 })) do
    local buf = b.bufnr
    if buf ~= current and vim.bo[buf].buftype == "" and not PROSE[vim.bo[buf].filetype]
      and vim.startswith(b.name, prefix) and not excluded(b.name) and b.lastused > (used or -1) then
      local s = M.region(vim.api.nvim_buf_get_lines(buf, 0, -1, false), h, nil, vim.bo[buf].tabstop)
      if s then best, start, used = buf, s, b.lastused end
    end
  end
  return best, start
end

local function tidy(keep)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if buf ~= keep and provided(buf) and vim.api.nvim_buf_is_loaded(buf) and not vim.bo[buf].modified
      and #vim.fn.win_findbuf(buf) == 0 then
      pcall(vim.api.nvim_buf_delete, buf, {})
    end
  end
end

local function nearby(current, h)
  local cwd, found, seen = vim.fn.getcwd(), {}, 0
  if cwd == HOME or vim.startswith(HOME, cwd .. "/") or cwd == "/" then return function() end end
  for name, kind in vim.fs.dir(cwd, {
    depth = opts.depth,
    skip = function(dir)
      local base = vim.fs.basename(dir)
      return not (base:match("^%.") or SKIP[base])
    end,
  }) do
    seen = seen + 1
    if seen > MAX_SCAN then break end
    local path = cwd .. "/" .. name
    if kind == "file" and name:match("%.go$") and path ~= current and not excluded(path) then
      local stat = vim.uv.fs_stat(path)
      if stat then table.insert(found, { path = path, mtime = stat.mtime.sec }) end
    end
  end
  table.sort(found, function(a, b) return a.mtime > b.mtime end)
  local reads = 0
  return function()
    while #found > 0 and reads < MAX_READS do
      reads = reads + 1
      local path = table.remove(found, 1).path
      local lines = read(path)
      local s = lines and M.region(lines, h)
      if s then return path, s end
    end
  end
end

local function project()
  local files = {}
  for name, kind in vim.fs.dir(BUNDLE, { depth = 10 }) do
    if kind == "file" then
      local dest = PROJECT .. "/" .. name
      if not vim.uv.fs_stat(dest) then
        vim.fn.mkdir(vim.fs.dirname(dest), "p")
        vim.uv.fs_copyfile(BUNDLE .. "/" .. name, dest)
      end
      if name:match("%.go$") then table.insert(files, dest) end
    end
  end
  return files
end

function M.files()
  return project()
end

local function sample(h)
  local passing = {}
  for _, path in ipairs(project()) do
    local lines = read(path)
    local s = lines and M.region(lines, h)
    if s then table.insert(passing, { path = path, start = s }) end
  end
  if #passing == 0 then return end
  local pick = passing[vim.uv.hrtime() % #passing + 1]
  return pick.path, pick.start
end

local function host()
  local cur = vim.api.nvim_get_current_win()
  local function usable(w)
    return vim.api.nvim_win_get_config(w).relative == "" and not vim.wo[w].winfixbuf and not vim.wo[w].previewwindow
      and vim.tbl_contains({ "", "acwrite" }, vim.bo[vim.api.nvim_win_get_buf(w)].buftype)
  end
  if vim.fn.getcmdwintype() ~= "" then return end
  if usable(cur) then return cur end
  local best, area = nil, 0
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local a = vim.api.nvim_win_get_width(w) * vim.api.nvim_win_get_height(w)
    if usable(w) and a > area then best, area = w, a end
  end
  return best
end

local function blank(buf)
  return vim.api.nvim_buf_get_name(buf) == "" and not vim.bo[buf].modified and vim.bo[buf].buftype == ""
    and vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
end

local function place(win, s, h)
  local buf = vim.api.nvim_win_get_buf(win)
  local lines = vim.api.nvim_buf_get_lines(buf, s - 1, s + h - 1, false)
  local mid = math.floor(h / 2)
  local row = mid
  for d = 0, mid do
    if (lines[mid + 1 + d] or ""):match("%S") then row = mid + d break end
    if (lines[mid + 1 - d] or ""):match("%S") then row = mid - d break end
  end
  local text = lines[row + 1] or ""
  vim.api.nvim_win_call(win, function()
    vim.fn.winrestview({ topline = s, lnum = s + row, col = #text:match("^%s*"), curswant = 0 })
  end)
end

function M.ensure()
  local win = host()
  if not win then return end
  vim.api.nvim_set_current_win(win)
  local info = vim.fn.getwininfo(win)[1]
  local h = info.height - info.winbar
  local old = vim.api.nvim_win_get_buf(win)
  local lines = vim.api.nvim_buf_get_lines(old, 0, -1, false)
  local ts = vim.bo[old].tabstop
  local mine = provided(old)
  local function stay()
    if score(profile(lines, ts), info.topline, h) then return true end
    local s = M.region(lines, h, info.topline, ts)
    if s then
      place(win, s, h)
      return true
    end
  end
  if not mine and stay() then return end
  local buf, s = opened(h, old)
  if not (buf and pcall(vim.api.nvim_win_set_buf, win, buf)) then
    s = nil
    for path, start in nearby(vim.api.nvim_buf_get_name(old), h) do
      if pcall(vim.cmd, "noswapfile edit " .. vim.fn.fnameescape(path)) then
        s = start
        break
      end
    end
  end
  if not s and mine and stay() then return tidy(old) end
  if not s then
    local path, start = sample(h)
    if not path or not pcall(vim.cmd, "noswapfile edit " .. vim.fn.fnameescape(path)) then return end
    s = start
  end
  if blank(old) and #vim.fn.win_findbuf(old) == 0 then pcall(vim.api.nvim_buf_delete, old, {}) end
  tidy(vim.api.nvim_win_get_buf(win))
  place(win, s, h)
end

function M.setup(o, skip)
  opts = vim.tbl_extend("force", opts, o or {})
  exclude = skip or {}
end

return M
