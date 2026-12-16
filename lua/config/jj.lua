-- Native Jujutsu (jj) VCS integration (pure Lua, cross-platform, trust-gated).
-- Security: .jj/repo/config.toml can define aliases, fix tools, pagers, and diff formatters.
-- Therefore NO jj / lazyjj / jjui subprocess is ever spawned outside trusted roots.
local trust = require("config.trust")

local M = {}

local status_cache = {} -- [root] = { text = string, pending = boolean }

--- Locate the nearest enclosing Jujutsu repository root (without spawning jj).
---@param path? string
---@return string|nil
function M.find_root(path)
  local start = path
  if not start or start == "" then
    local bufname = vim.api.nvim_buf_get_name(0)
    if bufname ~= "" then
      start = vim.fn.fnamemodify(bufname, ":p:h")
    else
      start = vim.uv.cwd()
    end
  else
    local st = vim.uv.fs_stat(start)
    if st and st.type == "file" then
      start = vim.fn.fnamemodify(start, ":p:h")
    end
  end
  if not start or start == "" then return nil end
  local found = vim.fs.find(".jj", { path = start, upward = true, type = "directory" })[1]
  if not found then return nil end
  return vim.fn.fnamemodify(found, ":h")
end

--- Return (root, err) if inside a trusted jj repo and `jj` is installed.
---@param path? string
---@return string|nil, string|nil
function M.trusted_root(path)
  local root = M.find_root(path)
  if not root then
    return nil, "Not inside a Jujutsu (.jj) repository"
  end
  if not trust.is_trusted(root) then
    return nil, "jj blocked: repository outside trusted roots — use :Trust first"
  end
  return root, nil
end

local function open_scratch(title, lines, ft)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  if ft and ft ~= "" then
    vim.bo[buf].filetype = ft
  end
  pcall(vim.api.nvim_buf_set_name, buf, title)
  vim.keymap.set("n", "q", "<cmd>close<CR>", { buffer = buf, silent = true, desc = "Close jj view" })

  vim.cmd("botright split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  local height = math.max(8, math.min(20, #lines + 2))
  pcall(vim.api.nvim_win_set_height, win, height)
  return buf, win
end

--- Reject -R / --repository overrides pointing outside trusted roots.
---@param args string[]
---@return string|nil err
local function check_repo_override(args)
  local i = 1
  while i <= #args do
    local a = args[i]
    local target
    if a == "-R" or a == "--repository" then
      target = args[i + 1]
      i = i + 2
    elseif vim.startswith(a, "--repository=") then
      target = a:sub(#"--repository=" + 1)
      i = i + 1
    elseif vim.startswith(a, "-R") and #a > 2 then
      target = a:sub(3)
      i = i + 1
    else
      i = i + 1
    end
    if target ~= nil then
      if target == "" or not trust.is_trusted(target) then
        return "jj blocked: -R/--repository target outside trusted roots"
      end
    end
  end
  return nil
end

--- Run a jj command asynchronously in a trusted repo and show output in a scratch split.
---@param args string[]
---@param opts? { title?: string, ft?: string, path?: string }
function M.run(args, opts)
  opts = opts or {}
  local root, err = M.trusted_root(opts.path)
  if not root then
    vim.notify(err, vim.log.levels.WARN)
    return false
  end
  local override_err = check_repo_override(args)
  if override_err then
    vim.notify(override_err, vim.log.levels.WARN)
    return false
  end
  if vim.fn.executable("jj") ~= 1 then
    vim.notify("jj not found in PATH (install Jujutsu to use :Jj* commands)", vim.log.levels.WARN)
    return false
  end

  local cmd = { "jj", "--no-pager", "--color=never" }
  vim.list_extend(cmd, args)

  vim.system(cmd, { cwd = root, text = true }, vim.schedule_wrap(function(res)
    local out = ((res.stdout or "") .. "\n" .. (res.stderr or "")):gsub("^%s+", ""):gsub("%s+$", "")
    local lines = out ~= "" and vim.split(out, "\n", { plain = true }) or { "(no output)" }
    open_scratch(opts.title or ("jj://" .. table.concat(args, " ")), lines, opts.ft)
  end))
  return true
end

function M.status()
  return M.run({ "status" }, { title = "jj://status" })
end

function M.log(revset)
  local args = { "log", "-n", "30" }
  if revset and revset ~= "" then
    args[#args + 1] = "-r"
    args[#args + 1] = revset
  end
  return M.run(args, { title = "jj://log" })
end

function M.diff(rev)
  local args = { "diff", "--git" }
  if rev and rev ~= "" then
    args[#args + 1] = "-r"
    args[#args + 1] = rev
  end
  return M.run(args, { title = "jj://diff", ft = "diff" })
end

--- Detect an installed jj TUI (lazyjj or jjui).
---@return string|nil
function M.detect_tui()
  for _, exe in ipairs({ "lazyjj", "jjui" }) do
    if vim.fn.executable(exe) == 1 then
      return exe
    end
  end
  return nil
end

--- Open lazyjj or jjui in a centered floating terminal (trusted repos only).
--- Falls back gracefully to :JjStatus if no TUI is installed.
function M.open_tui()
  local root, err = M.trusted_root()
  if not root then
    vim.notify(err, vim.log.levels.WARN)
    return false
  end
  local tui = M.detect_tui()
  if not tui then
    vim.notify("Neither lazyjj nor jjui found in PATH; opening :JjStatus instead", vim.log.levels.INFO)
    return M.status()
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"

  local width = math.max(40, math.floor(vim.o.columns * 0.9))
  local height = math.max(12, math.floor(vim.o.lines * 0.85))
  local col = math.floor((vim.o.columns - width) / 2)
  local row = math.floor((vim.o.lines - height) / 2)

  local border = vim.o.winborder
  if not border or border == "" then border = "single" end

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    col = col,
    row = row,
    style = "minimal",
    border = border,
    title = " " .. tui .. " ",
    title_pos = "center",
  })

  vim.fn.jobstart({ tui }, {
    term = true,
    cwd = root,
    on_exit = function()
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(win) then
          pcall(vim.api.nvim_win_close, win, true)
        end
        M.refresh_status(root)
      end)
    end,
  })
  vim.cmd("startinsert")
  return true
end

--- Refresh cached statusline info asynchronously (strictly trust-gated; --ignore-working-copy).
---@param root? string
function M.refresh_status(root)
  root = root or M.find_root()
  if not root then return end
  if not trust.is_trusted(root) then
    status_cache[root] = { text = "jj:untrusted", pending = false }
    return
  end
  if vim.fn.executable("jj") ~= 1 then
    status_cache[root] = { text = "jj", pending = false }
    return
  end
  local entry = status_cache[root]
  if entry and entry.pending then return end
  status_cache[root] = { text = entry and entry.text or "jj", pending = true }

  vim.system({
    "jj", "--no-pager", "--ignore-working-copy", "--color=never",
    "log", "-r", "@", "--no-graph", "-T",
    'change_id.shortest(8) ++ if(bookmarks, " " ++ bookmarks, "") ++ if(conflict, "!", "")',
  }, { cwd = root, text = true }, vim.schedule_wrap(function(res)
    local out = vim.trim(res.stdout or "")
    if res.code == 0 and out ~= "" then
      status_cache[root] = { text = "jj:" .. out, pending = false }
    else
      status_cache[root] = { text = "jj", pending = false }
    end
  end))
end

--- Statusline component (purely non-blocking; never spawns jj in untrusted repos).
---@return string
function M.statusline()
  local root = M.find_root()
  if not root then return "" end
  if not trust.is_trusted(root) then return "jj:untrusted" end
  local entry = status_cache[root]
  if not entry then
    M.refresh_status(root)
    return "jj"
  end
  return entry.text
end

function M.clear_cache()
  status_cache = {}
end

function M.setup()
  local cmd = vim.api.nvim_create_user_command
  cmd("JjStatus", function() M.status() end, { desc = "Show Jujutsu status" })
  cmd("JjLog", function(o) M.log(o.args) end, { nargs = "?", desc = "Show Jujutsu log" })
  cmd("JjDiff", function(o) M.diff(o.args) end, { nargs = "?", desc = "Show Jujutsu diff" })
  cmd("JjTui", function() M.open_tui() end, { desc = "Open lazyjj/jjui floating terminal" })
  cmd("Jj", function(o)
    local args = {}
    for tok in o.args:gmatch("%S+") do
      args[#args + 1] = tok
    end
    if #args == 0 then
      M.status()
    else
      M.run(args)
    end
  end, { nargs = "*", desc = "Run jj subcommand in trusted repo" })

  local map = vim.keymap.set
  map("n", "<leader>js", M.status, { desc = "jj status" })
  map("n", "<leader>jl", function() M.log() end, { desc = "jj log" })
  map("n", "<leader>jd", function() M.diff() end, { desc = "jj diff" })
  map("n", "<leader>jj", M.open_tui, { desc = "jj TUI (lazyjj/jjui)" })

  local aug = vim.api.nvim_create_augroup("user_jj_status", { clear = true })
  vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost", "FocusGained", "DirChanged" }, {
    group = aug,
    callback = function()
      local root = M.find_root()
      if root then M.refresh_status(root) end
    end,
  })
end

return M
