-- xo: two tools that draw inside the current window instead of opening their
-- own UI, so they stay inline with the code being edited.
--
--   ai    Assistant chat. Answers show in a small panel on the window's bottom
--         (or top) edge, written in the host file's comment style (ui.Panel).
--         The question is typed straight onto the cursor line (ai.lua); the
--         backend is a separate daemon process (daemon.lua).
--   code  Inline exercise workspace. The exercise's solution file opens as an
--         editable float spliced into the host buffer under the cursor line,
--         and its statement shows in the bottom panel. Exercises come from, and
--         are run/submitted against, the judge (code.lua).
--
-- Dependencies are declared in M.setup with vim.pack (plenary, nui and the
-- judge client); telescope must be installed for the code mode picker.
--
-- Files
--   init.lua     toggle, mode switching, per-mode keymaps, global option restore
--   ui.lua       shared helpers and Panel (wrapped text in a non-focusable float)
--   ai.lua       ai mode client: socket, prompt, answer history, personas
--   daemon.lua   standalone `nvim -l` process driving the assistant CLI
--   code.lua     code mode: judge client, solution float layout, picker, results
--   host.lua     host selection: on launch, make the window show dense code
--   curated.lua  ordered exercise ids for the curated picker list (<leader>n)
--   project/     sample Go project copied to ~/.xo as the host of last resort
--   prompts/     persona prompts and extra tool lists (gitignored, personal)
--
-- State outside the repo (<slug> is the judge's exercise id, e.g. "two-sum")
--   ~/.scratch.xo/<slug with _>.<ext>  solution files (code opts.dir / opts.lang)
--   stdpath("cache")/xo/<slug>.json    cached statement, examples, saved cases, alias
--   stdpath("cache")/xo/last           last opened exercise
--   stdpath("cache")/xo/judge/         judge library working dir (unused by xo)
--   stdpath("cache")/leetcode/         judge library login cookie and exercise list
--   stdpath("state")/xo/sessions.json  assistant session id per persona, current persona
--   stdpath("state")/xo.log            daemon log
--   ~/.xo/relay/                       working copy of project/
--
-- Keys: <leader>x toggles xo; turning it off restores every option and keymap
-- it touched and cancels pending judge runs. Everything else in KEYS exists
-- only while xo is on; shadowed global maps are saved and restored (mapset).
--
-- Development notes
--   * Test headless with this config, with XDG_CACHE_HOME, XDG_STATE_HOME and
--     XDG_RUNTIME_DIR pointed at scratch dirs and `-i NONE`, so tests never touch
--     the real cache (exercise files, login cookie), state (sessions.json, log)
--     or shada. API-driven cursor moves don't fire CursorMoved headless: call
--     require("xo").render() after changes and set vim.o.lines/columns.
--   * ai tests: also set XO_BACKEND=echo so no assistant is started; kill only
--     the daemon you spawned (check /proc/<pid>/environ).
--   * code tests: setup({ code = { dir = <tmp> }, host = { filled = 0, width = 0,
--     block_filled = 0, indent = 999 } }) keeps host selection from switching
--     files. To stay offline, stub the judge's request module (the library's
--     api.utils, see request() in code.lua) as well as its exercise-list cache:
--     the first request is always a sign-in check, and a "signed out" answer
--     makes the library delete the stored cookie. Never call run/submit.
--   * Every window option set on the host window is saved on mount and restored
--     on unmount (code.lua); keep that symmetry when adding one.
local M = {}
local ui = require("xo.ui")
local ai = require("xo.ai")
local code = require("xo.code")
local host = require("xo.host")

local MODES = { ai = ai, code = code }
local CURSORS = {
  ai = "n:hor20-XoAi,i-ci:ver25-XoAi",
  code = "n:block-XoCode,i-ci:ver25-XoCode",
}

local st = {
  active = false,
  mode = "ai",
  bound = {},
  shadow = nil,
  guicursor = nil,
  statusline = nil,
}
local group = vim.api.nvim_create_augroup("xo", { clear = true })

local function scroll(n)
  return function() MODES[st.mode].scroll(n) end
end

local KEYS = {
  common = {
    ["<leader>m"] = { function() M.switch() end, "xo: Switch Mode" },
    ["<C-j>"] = { scroll(1), "xo: Scroll Down" },
    ["<C-k>"] = { scroll(-1), "xo: Scroll Up" },
  },
  ai = {
    ["<leader>n"] = { ai.prompt, "xo: Ask" },
    ["<leader>r"] = { ai.reset, "xo: New Conversation" },
    ["<C-h>"] = { ai.older, "xo: Older Answer" },
    ["<C-l>"] = { ai.newer, "xo: Newer Answer" },
  },
  code = {
    ["<leader>n"] = { function() code.pick("curated") end, "xo: n list" },
    ["<leader>l"] = { function() code.pick() end, "xo: l list" },
    ["<leader>r"] = { function() code.run(false) end, "xo: Run" },
    ["<leader>s"] = { function() code.run(true) end, "xo: Submit" },
  },
}

local function unbind()
  for lhs, saved in pairs(st.bound) do
    pcall(vim.keymap.del, "n", lhs)
    if saved then vim.fn.mapset(saved) end
  end
  st.bound = {}
end

local function bind(mode)
  unbind()
  for _, keys in ipairs({ KEYS.common, KEYS[mode] }) do
    for lhs, key in pairs(keys) do
      st.bound[lhs] = ui.global_map(lhs)
      vim.keymap.set("n", lhs, key[1], { desc = key[2] })
    end
  end
end

local function colors()
  local function fg(name, fallback)
    return vim.api.nvim_get_hl(0, { name = name, link = false }).fg or fallback
  end
  local text = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg or 0x000000
  vim.api.nvim_set_hl(0, "XoAi", { bg = fg("DiagnosticHint", 0x61afef), fg = text })
  vim.api.nvim_set_hl(0, "XoCode", { bg = fg("DiagnosticOk", 0x98c379), fg = text })
end

local function enter(mode)
  st.mode = mode
  vim.o.guicursor = (st.guicursor ~= "" and st.guicursor .. "," or "") .. CURSORS[mode]
  vim.go.statusline = mode == "ai" and st.statusline .. "%( %{v:lua.require'xo.ai'.label()}%)" or st.statusline
  bind(mode)
  MODES[mode].show()
end

function M.render()
  if st.active then MODES[st.mode].render() end
end

function M.on(mode)
  mode = mode or st.mode
  if st.active then
    if mode == st.mode then return MODES[mode].show() end
    MODES[st.mode].hide()
    return enter(mode)
  end
  local ok, err = pcall(host.ensure)
  if not ok then vim.notify("xo: " .. err, vim.log.levels.WARN) end
  st.active = true
  ai.live(true)
  st.shadow = vim.g.neovide_floating_shadow
  vim.g.neovide_floating_shadow = false
  st.guicursor = vim.o.guicursor
  st.statusline = vim.go.statusline
  colors()
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = colors })
  vim.api.nvim_create_autocmd({
    "WinEnter", "BufWinEnter", "WinResized", "VimResized", "WinScrolled",
    "CursorMoved", "CursorMovedI", "TextChanged", "TextChangedI",
  }, {
    group = group, callback = function() vim.schedule(M.render) end,
  })
  enter(mode)
end

function M.off()
  if not st.active then return end
  st.active = false
  ai.live(false)
  vim.api.nvim_clear_autocmds({ group = group })
  ai.hide()
  code.hide()
  code.cancel()
  unbind()
  vim.g.neovide_floating_shadow = st.shadow
  vim.o.guicursor = st.guicursor
  vim.go.statusline = st.statusline
  vim.api.nvim_echo({ { "" } }, false, {})
end

function M.toggle()
  if st.active then M.off() else M.on() end
end

function M.switch()
  M.on(st.mode == "ai" and "code" or "ai")
end

function M.setup(o)
  o = o or {}
  local ok, err = pcall(vim.pack.add, {
    { src = "https://github.com/nvim-lua/plenary.nvim" },
    { src = "https://github.com/MunifTanjim/nui.nvim" },
    { src = "https://github.com/kawre/leetcode.nvim" },
  }, { confirm = false })
  if not ok then vim.notify("xo: dependencies unavailable, code mode disabled (" .. tostring(err) .. ")", vim.log.levels.WARN) end
  code.setup(o.code)
  host.setup(o.host, { code.dir() })
  vim.keymap.set("n", "<leader>x", M.toggle, { desc = "xo: Toggle" })
  vim.api.nvim_create_user_command("Xo", function(c)
    if c.args == "" then return M.toggle() end
    if not MODES[c.args] then return vim.notify("xo: no such mode: " .. c.args, vim.log.levels.ERROR) end
    M.on(c.args)
  end, {
    nargs = "?",
    desc = "Toggle xo, or switch to ai or code mode",
    complete = function(lead)
      return vim.tbl_filter(function(n) return vim.startswith(n, lead) end, vim.tbl_keys(MODES))
    end,
  })
  vim.api.nvim_create_user_command("Ai", function(c)
    M.on("ai")
    if c.args == "" then ai.prompt() else ai.ask(c.args) end
  end, { nargs = "*", desc = "Open the ai prompt, or ask with arguments" })
  vim.api.nvim_create_user_command("AiReset", ai.reset, { desc = "Start a new conversation" })
  vim.api.nvim_create_user_command("AiPersona", function(c)
    ai.persona(c.args ~= "" and c.args or nil)
  end, {
    nargs = "?",
    desc = "Switch the ai persona, or show the current one",
    complete = function(lead)
      return vim.tbl_filter(function(n) return vim.startswith(n, lead) end, ai.personas())
    end,
  })
  vim.api.nvim_create_user_command("XoClearCases", code.clear_cases, { desc = "Forget cases saved from failed submits" })
  vim.api.nvim_create_user_command("XoSignIn", code.sign_in, { desc = "Store a new judge session cookie" })
end

return M
