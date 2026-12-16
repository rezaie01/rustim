-- Completion keys for blink.cmp, insert mode and the `:` / `/` cmdline.
--
-- Insert mode (preset "default" plus):
--   <Tab>      menu open: accept the selected item (the first one by default);
--              else jump to the next snippet field; else a normal <Tab>.
--   <Up>/<Down> move in the menu (blink default), <C-y> still accepts.
--   <Right>    accepts only after you moved in the menu with <Up>/<Down>
--              (else a normal cursor-right, e.g. over an auto-paired ")").
--
-- Cmdline (`:` and `/`):
--   <Tab>      menu open: accept; else open the menu.
--   <Up>/<Down> menu open: move between suggestions; else command history.
--   <Right>    menu or ghost text: accept; else cursor right.
--   <Left>     `:` cmdline, menu open and the word is a path: back to the
--              parent folder level (lua/config/ -> lua/); else cursor left.
--   A folder that is accepted (ends in "/") opens the menu again for its
--   contents, so <Tab>/<Right> walk down a path and <Left> walks back up.
local M = {}

--- Pure helper: the cmdline text before `col` with the last path component
--- of the last word removed. Returns new_line, new_cursor_col (1-based, as
--- setcmdline() takes it), or nil when the word is not a path or already at
--- its top ("/", "~/", "").
---@param line string
---@param col integer 1-based cursor column (getcmdpos())
---@return string|nil, integer|nil
function M.parent_edit(line, col)
  local before, after = line:sub(1, col - 1), line:sub(col)
  -- start of the last word: after the last space that is not backslash-escaped
  local start = 1
  local i = 1
  while i <= #before do
    local c = before:sub(i, i)
    if c == "\\" then
      i = i + 2
    else
      if c == " " then start = i + 1 end
      i = i + 1
    end
  end
  local word = before:sub(start)
  if not word:find("/", 1, true) then return nil end
  local trimmed = word:gsub("/$", "")
  if trimmed == "" or trimmed == "~" then return nil end -- "/" or "~/": top
  local parent = trimmed:match("^(.*/)[^/]*$") or ""
  local new_before = before:sub(1, start - 1) .. parent
  return new_before .. after, #new_before + 1
end

local function reshow_if_dir(cmp)
  return function()
    vim.schedule(function()
      local line = vim.fn.getcmdline()
      local col = vim.fn.getcmdpos()
      if line:sub(1, col - 1):match("/$") then cmp.show() end
    end)
  end
end

local function cmdline_accept(cmp)
  return cmp.select_and_accept({ callback = reshow_if_dir(cmp) })
end

-- Insert mode: did the user move in the currently open menu?
local navigated = false
local aug = vim.api.nvim_create_augroup("rustim_completion_keys", { clear = true })
vim.api.nvim_create_autocmd("User", {
  group = aug,
  pattern = { "BlinkCmpMenuOpen", "BlinkCmpMenuClose" },
  callback = function() navigated = false end,
})
vim.api.nvim_create_autocmd("InsertLeave", { group = aug, callback = function() navigated = false end })

local function nav(action)
  return function(cmp)
    if not cmp.is_menu_visible() then return end
    navigated = true
    return cmp[action]()
  end
end

M.insert = {
  preset = "default",
  ["<Up>"] = { nav("select_prev"), "fallback" },
  ["<Down>"] = { nav("select_next"), "fallback" },
  ["<Right>"] = {
    function(cmp)
      if navigated and cmp.is_menu_visible() then return cmp.select_and_accept() end
    end,
    "fallback",
  },
  ["<Tab>"] = {
    function(cmp)
      if cmp.is_menu_visible() then return cmp.select_and_accept() end
    end,
    "snippet_forward",
    "fallback",
  },
  ["<S-Tab>"] = { "snippet_backward", "fallback" },
}

M.cmdline = {
  preset = "none",
  ["<Tab>"] = {
    function(cmp)
      if cmp.is_menu_visible() then return cmdline_accept(cmp) end
      return cmp.show()
    end,
  },
  ["<S-Tab>"] = { "select_prev", "fallback" },
  ["<Up>"] = { "select_prev", "fallback" },
  ["<Down>"] = { "select_next", "fallback" },
  ["<C-p>"] = { "select_prev", "fallback" },
  ["<C-n>"] = { "select_next", "fallback" },
  ["<Right>"] = {
    function(cmp)
      if cmp.is_visible() then return cmdline_accept(cmp) end
    end,
    "fallback",
  },
  ["<Left>"] = {
    function(cmp)
      if not cmp.is_menu_visible() or vim.fn.getcmdtype() ~= ":" then return end
      local line, col = M.parent_edit(vim.fn.getcmdline(), vim.fn.getcmdpos())
      if not line then return end
      vim.fn.setcmdline(line, col)
      vim.schedule(function() cmp.show() end)
      return true
    end,
    "fallback",
  },
  ["<C-y>"] = { "select_and_accept", "fallback" },
  ["<C-e>"] = { "cancel", "fallback" },
  ["<C-space>"] = { "show", "fallback" },
}

return M
