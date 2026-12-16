-- Pure-Lua, zero-plugin start screen for rustim.
-- Shown on UIEnter only when launched interactively with no file/session/stdin.
local M = {}

local identity = require("config.identity")
local platform = require("config.platform")

local read_stdin = false

-- CLI flags that mean the user did NOT ask for an empty start screen.
local function has_disqualifying_argv(argv)
  argv = argv or vim.v.argv or {}
  for i = 2, #argv do
    local a = argv[i]
    if a == "--" then break end
    if a == "--headless" or a == "-d" or a == "-S" or a == "-l"
      or a == "-e" or a == "-E" or a == "-es" or a == "-Es" or a == "-" then
      return true
    end
    -- Short flag cluster containing -d (diff) or -S (session), e.g. -Rd
    if a:sub(1, 1) == "-" and a:sub(2, 2) ~= "-" and #a > 1 then
      local flags = a:sub(2)
      if flags:find("d", 1, true) or flags:find("S", 1, true) then
        return true
      end
    end
  end
  return false
end

--- Decide whether the start screen should open automatically right now.
---@param opts? { argv?: string[], uis?: table[], stdin?: boolean }
---@return boolean
function M.should_open(opts)
  opts = opts or {}
  if opts.stdin ~= nil and opts.stdin then return false end
  if read_stdin then return false end
  if has_disqualifying_argv(opts.argv) then return false end

  local uis = opts.uis or vim.api.nvim_list_uis()
  if #uis == 0 then return false end

  if vim.fn.argc() > 0 then return false end
  if vim.wo.diff then return false end
  if #vim.api.nvim_list_wins() > 1 then return false end

  -- If more than one listed buffer exists (e.g. -S session or -c split/edit), skip.
  local listed = 0
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].buflisted then
      listed = listed + 1
      if listed > 1 then return false end
    end
  end

  local buf = vim.api.nvim_get_current_buf()
  if vim.api.nvim_buf_get_name(buf) ~= "" then return false end
  if vim.b[buf].rustim_remote_uri ~= nil then return false end
  if vim.bo[buf].buftype ~= "" then return false end
  if vim.bo[buf].filetype ~= "" then return false end
  if vim.bo[buf].modified then return false end
  if vim.api.nvim_buf_line_count(buf) > 1 then return false end
  local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
  if first ~= "" then return false end

  return true
end

local BANNER = {
  " ____  _   _ ____ _____ ___ __  __ ",
  "|  _ \\| | | / ___|_   _|_ _|  \\/  |",
  "| |_) | | | \\___ \\ | |  | || |\\/| |",
  "|  _ <| |_| |___) || |  | || |  | |",
  "|_| \\_\\\\___/|____/ |_| |___|_|  |_|",
}

local function build_lines(width, height)
  local sep_char = platform.border() == "single" and "-" or "─"
  local rule = string.rep(sep_char, 42)
  local content = {}
  for _, l in ipairs(BANNER) do content[#content + 1] = l end
  content[#content + 1] = ""
  content[#content + 1] = "rustim " .. identity.version() .. "  (based on NVIM " .. identity.nvim_version() .. ")"
  content[#content + 1] = rule
  content[#content + 1] = "  f   Find files          (<leader>ff)"
  content[#content + 1] = "  p   Switch project      (<leader>fp)"
  content[#content + 1] = "  d   Open folder         (<leader>fP)"
  content[#content + 1] = "  r   Recent files        (<leader>fo)"
  content[#content + 1] = "  e   New empty buffer    (or i/a/o)"
  content[#content + 1] = rule
  content[#content + 1] = "  v   :RustimVersion      version info"
  content[#content + 1] = "  c   :checkhealth rustim health check"
  content[#content + 1] = "  h   :help rustim        quick help"
  content[#content + 1] = "  q   :q                  quit"

  local top_pad = math.max(1, math.floor((height - #content) / 2) - 1)
  local lines = {}
  for _ = 1, top_pad do lines[#lines + 1] = "" end

  -- Center the whole block horizontally using the widest line so columns align.
  local max_w = 0
  for _, l in ipairs(content) do
    local w = vim.fn.strdisplaywidth(l)
    if w > max_w then max_w = w end
  end
  local left_pad = string.rep(" ", math.max(0, math.floor((width - max_w) / 2)))
  for _, l in ipairs(content) do
    lines[#lines + 1] = l == "" and "" or (left_pad .. l)
  end
  return lines, top_pad
end

--- Open the rustim start screen in the current window.
---@param opts? { force?: boolean }
---@return integer|nil bufnr
function M.open(opts)
  opts = opts or {}
  if not opts.force and not M.should_open() then return nil end

  local win = vim.api.nvim_get_current_win()
  local prev_buf = vim.api.nvim_get_current_buf()
  local replace_empty = (not opts.force)
    and vim.api.nvim_buf_get_name(prev_buf) == ""
    and not vim.bo[prev_buf].modified
    and vim.api.nvim_buf_line_count(prev_buf) == 1
    and (vim.api.nvim_buf_get_lines(prev_buf, 0, 1, false)[1] or "") == ""

  local buf = vim.api.nvim_create_buf(false, true)
  vim.b[buf].rustim_startscreen = true
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "rustim_start"

  local width = vim.api.nvim_win_get_width(win)
  local height = vim.api.nvim_win_get_height(win)
  local lines, top_pad = build_lines(width, height)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  -- Highlight banner and version line subtly using theme groups.
  local ns = vim.api.nvim_create_namespace("rustim_startscreen")
  for i = 0, #BANNER - 1 do
    vim.api.nvim_buf_set_extmark(buf, ns, top_pad + i, 0, {
      end_row = top_pad + i,
      end_col = #lines[top_pad + i + 1],
      hl_group = "Title",
    })
  end
  local ver_row = top_pad + #BANNER + 1
  if lines[ver_row + 1] then
    vim.api.nvim_buf_set_extmark(buf, ns, ver_row, 0, {
      end_row = ver_row,
      end_col = #lines[ver_row + 1],
      hl_group = "Comment",
    })
  end

  -- Save window-local UI options and restore them when leaving the start screen.
  local saved_wo = {
    number = vim.wo[win].number,
    relativenumber = vim.wo[win].relativenumber,
    cursorline = vim.wo[win].cursorline,
    signcolumn = vim.wo[win].signcolumn,
    list = vim.wo[win].list,
  }

  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].cursorline = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].list = false

  if replace_empty and vim.api.nvim_buf_is_valid(prev_buf) and prev_buf ~= buf then
    pcall(vim.api.nvim_buf_delete, prev_buf, { force = true })
  end

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    once = true,
    callback = function()
      if vim.api.nvim_win_is_valid(win) then
        for k, v in pairs(saved_wo) do
          pcall(function() vim.wo[win][k] = v end)
        end
      end
    end,
  })

  local function new_buffer(enter_insert)
    vim.cmd("enew")
    if enter_insert then vim.cmd("startinsert") end
  end

  local map = function(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, nowait = true, desc = desc })
  end
  map("e", function() new_buffer(false) end, "New empty buffer")
  map("i", function() new_buffer(true) end, "New buffer (insert)")
  map("a", function() new_buffer(true) end, "New buffer (insert)")
  map("o", function() new_buffer(true) end, "New buffer (insert)")
  map("O", function() new_buffer(true) end, "New buffer (insert)")
  map("f", function()
    if vim.fn.exists(":Telescope") == 2 then
      vim.cmd("Telescope find_files")
    else
      vim.notify("Telescope not loaded", vim.log.levels.WARN)
    end
  end, "Find files")
  map("p", function()
    local ok, projects = pcall(require, "config.projects")
    if ok then
      projects.pick()
    else
      vim.notify("project list not available", vim.log.levels.WARN)
    end
  end, "Switch project")
  map("d", function()
    local ok, projects = pcall(require, "config.projects")
    if ok then projects.open_folder() end
  end, "Open folder as project")
  map("r", function()
    local ok, recent = pcall(require, "config.recent")
    if ok then
      recent.pick()
    elseif vim.fn.exists(":Telescope") == 2 then
      vim.cmd("Telescope oldfiles")
    else
      vim.notify("Telescope not loaded", vim.log.levels.WARN)
    end
  end, "Recent files")
  map("v", "<cmd>RustimVersion<CR>", "Rustim version")
  map("c", "<cmd>checkhealth rustim<CR>", "Rustim health check")
  map("h", "<cmd>help rustim<CR>", "Rustim help")
  map("q", "<cmd>q<CR>", "Quit")

  return buf
end

function M.setup()
  local aug = vim.api.nvim_create_augroup("rustim_startscreen", { clear = true })
  vim.api.nvim_create_autocmd("StdinReadPre", {
    group = aug,
    callback = function() read_stdin = true end,
  })
  vim.api.nvim_create_autocmd("UIEnter", {
    group = aug,
    once = true,
    callback = function()
      vim.schedule(function()
        M.open()
      end)
    end,
  })
end

return M
