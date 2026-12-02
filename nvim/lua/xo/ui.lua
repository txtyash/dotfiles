-- Shared pieces for both modes. Panel is a non-focusable float that shows
-- wrapped text on a window edge, prefixed with the host line's comment leader
-- (style_of) so it reads like a comment block of the file underneath. stripe
-- keeps the user's cursorcolumn continuous through such floats.
local M = {}

local PROSE = {
  [""] = true, text = true, markdown = true, gitcommit = true, typst = true, asciidoc = true,
  rst = true, org = true, mail = true, tex = true, plaintex = true, help = true,
}

function M.cut_width(s, width)
  local n = width
  local cut = vim.fn.strcharpart(s, 0, n, 1)
  while n > 1 and vim.fn.strdisplaywidth(cut) > width do
    n = n - 1
    cut = vim.fn.strcharpart(s, 0, n, 1)
  end
  return cut
end

function M.wrap(text, width)
  local out = {}
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    repeat
      local cut = line
      if vim.fn.strdisplaywidth(line) > width then
        cut = M.cut_width(line, width)
        local sp = cut:match(".*()%s")
        if sp and sp > 1 then cut = cut:sub(1, sp - 1) end
      end
      table.insert(out, cut)
      line = (line:sub(#cut + 1):gsub("^%s", "", 1))
    until line == ""
  end
  return out
end

function M.text_area(win)
  local info = vim.fn.getwininfo(win)[1]
  return info.textoff, info.width - info.textoff, info.height, info.winbar
end

function M.style_of(win, lnum)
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

-- Draw win's cursorcolumn inside the float `out`.
function M.stripe(out, win)
  local c = vim.wo[win].cursorcolumn
    and vim.api.nvim_win_call(win, vim.fn.wincol) - 1 - vim.fn.getwininfo(win)[1].textoff or -1
  vim.wo[out.win].cursorcolumn = c >= 0 and c < vim.api.nvim_win_get_width(out.win)
  if not vim.wo[out.win].cursorcolumn then return end
  local first = vim.api.nvim_buf_get_lines(out.buf, 0, 1, false)[1] or ""
  local pad = c + 1 - vim.fn.strdisplaywidth(first)
  if pad > 0 then vim.api.nvim_buf_set_lines(out.buf, 0, 1, false, { first .. string.rep(" ", pad) }) end
  vim.api.nvim_win_set_cursor(out.win, { 1, math.max(0, vim.fn.virtcol2col(out.win, 1, c + 1) - 1) })
end

function M.global_map(lhs)
  local raw = vim.keycode(lhs)
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
    if vim.keycode(m.lhs) == raw then return m end
  end
  return false
end

local Panel = {}
Panel.__index = Panel

function M.panel()
  return setmetatable({ top = 0, size = 0, lines = {} }, Panel)
end

function Panel:close()
  if self.out and vim.api.nvim_win_is_valid(self.out.win) then
    vim.api.nvim_win_close(self.out.win, true)
  end
  self.out, self.shown = nil, nil
end

function Panel:scroll(n)
  self.top = math.max(0, math.min(self.top + n, #self.lines - self.size))
end

-- place(ctx) returns "top", "bottom" or nil, plus the lowest row allowed.
function Panel:draw(win, text, size, place, cursorwin)
  if self.out and not vim.api.nvim_win_is_valid(self.out.win) then self.out = nil end
  local col, width, height, winbar = M.text_area(win)
  size = math.min(size, height)
  if text == "" or width < 1 or size < 1 then return self:close() end
  self.size = size
  local first, last, cur = unpack(vim.api.nvim_win_call(win, function()
    return { vim.fn.line("w0"), vim.fn.line("w$"), vim.fn.winline() }
  end))
  local used = vim.api.nvim_win_text_height(win, { start_row = first - 1, end_row = last - 1 }).all
  local bottom = math.min(used, height - size)
  local where, floor = place({
    bottom = bottom,
    covers = function(r) return cur - 1 >= r and cur - 1 < r + size end,
  })
  if not where then return self:close() end
  local at_top = where == "top"
  local d = M.style_of(win, at_top and first or last)
  if width - vim.fn.strdisplaywidth(d.lead .. d.tail) < 1 then d = { lead = "", tail = "", hl = "Normal" } end
  local avail = width - vim.fn.strdisplaywidth(d.lead .. d.tail)
  local key = avail .. "\0" .. text
  if self.key ~= key then self.key, self.lines = key, M.wrap(text, avail) end
  self.top = math.max(0, math.min(self.top, #self.lines - size))
  local page = vim.list_slice(self.lines, self.top + 1, self.top + size)
  local row = at_top and 0 or math.min(math.max(used, floor or 0), height - #page)
  local cfg = {
    relative = "win", win = win, row = winbar + row, col = col, width = width, height = #page,
    focusable = false, style = "minimal", border = "none", zindex = 10,
  }
  local shown = table.concat({ win, cfg.row, col, width, d.hl, d.lead, d.tail, unpack(page) }, "\0")
  if self.out and self.shown == shown then return M.stripe(self.out, cursorwin or win) end
  self.shown = shown
  if not self.out then
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    self.out = { buf = buf, win = vim.api.nvim_open_win(buf, false, cfg) }
  else
    vim.api.nvim_win_set_config(self.out.win, cfg)
  end
  vim.wo[self.out.win].winhighlight = "Normal:" .. d.hl .. ",NormalFloat:" .. d.hl
  vim.api.nvim_buf_set_lines(self.out.buf, 0, -1, false, vim.tbl_map(function(l)
    return d.lead .. l .. d.tail
  end, page))
  M.stripe(self.out, cursorwin or win)
end

return M
