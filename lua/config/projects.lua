-- Recent project manager + Telescope popup picker.
--
-- Automatically records local project roots (Cargo.toml, .git, .jj) as you open
-- files or switch directories, storing a bounded LRU list in
-- stdpath("state")/projects.json (mode 0600).
--
-- Security:
--   * Remote buffers (rustim-ssh://, scp://, rustim-remote mirrors) are never
--     recorded.
--   * Selecting or opening a project changes Neovim's cwd and opens the popup file browser,
--     but NEVER auto-trusts an untrusted repository. The picker shows each
--     project's live [TRUSTED] / [untrusted] status from config.trust.
--
-- Commands:
--   :Projects            open the Telescope popup picker
--   :ProjectOpen [dir]   open a folder as project (no arg: browse from home)
--   :ProjectAdd [dir]    add a folder (default: cwd) to the project list
--   :ProjectRemove [dir] remove a folder (default: cwd) from the project list
local M = {}

local platform = require("config.platform")
local MAX_PROJECTS = 50

local function db_path()
  return vim.fn.stdpath("state") .. "/projects.json"
end

local function is_remote_path(path)
  if path:match("^[%a][%w+.-]*://") then return true end
  for _, kind in ipairs({ "run", "state" }) do
    local base = vim.fn.stdpath(kind)
    if base and base ~= "" then
      local mdir = vim.uv.fs_realpath(base .. "/rustim-remote")
      if mdir then
        mdir = platform.canon(mdir)
        if path == mdir or vim.startswith(path, mdir .. "/") then return true end
      end
    end
  end
  return false
end

local function is_excluded_root(canon_dir)
  if not canon_dir or platform.is_fs_root(canon_dir) then return true end
  local home = vim.uv.os_homedir()
  if home then
    local rh = platform.canon(vim.uv.fs_realpath(home) or home)
    if canon_dir == rh then return true end
  end
  for _, tmp in ipairs({ "/tmp", "/private/tmp", vim.env.TMPDIR }) do
    if tmp and tmp ~= "" then
      local rt = platform.canon(vim.uv.fs_realpath(tmp) or tmp)
      if rt and (canon_dir == rt or vim.startswith(canon_dir, rt .. "/")) then
        return true
      end
    end
  end
  return false
end

local function real_dir(p)
  if p == nil or p == "" then return nil end
  if is_remote_path(p) then return nil end
  -- Only a leading ~ is expanded: expand() would glob [..] and $VARS in
  -- literal folder names (foo[1] -> foo1).
  if p == "~" or p:sub(1, 2) == "~/" then
    local home = vim.uv.os_homedir()
    if not home then return nil end
    p = home .. p:sub(2)
  end
  local expanded = vim.fs.normalize(vim.fs.abspath and vim.fs.abspath(p) or vim.fn.fnamemodify(p, ":p"))
  local rp = vim.uv.fs_realpath(expanded)
  if not rp then return nil end
  local st = vim.uv.fs_stat(rp)
  if not st then return nil end
  if st.type ~= "directory" then
    rp = vim.fs.dirname(rp)
    if not rp then return nil end
  end
  local canon = platform.canon(rp)
  if not canon or is_remote_path(canon) then return nil end
  return canon
end

local function cargo_has_workspace(cargo_toml)
  local f = io.open(cargo_toml, "r")
  if not f then return false end
  local content = f:read(65536) or ""
  f:close()
  return content:match("\n?%[workspace%]") ~= nil
end

--- Walk upward from `path` (file or directory) to find its project root:
--- outermost Cargo workspace if present, otherwise nearest .git, .jj, or Cargo.toml.
---@param path string|nil
---@return string|nil
function M.detect_root(path)
  local dir = real_dir(path)
  if not dir or is_excluded_root(dir) then return nil end

  local nearest_marker, workspace_root
  local cur = dir
  while cur and not is_excluded_root(cur) do
    local cargo = cur .. "/Cargo.toml"
    if vim.uv.fs_stat(cargo) then
      if not nearest_marker then nearest_marker = cur end
      if cargo_has_workspace(cargo) then workspace_root = cur end
    end
    if not nearest_marker and (vim.uv.fs_stat(cur .. "/.git") or vim.uv.fs_stat(cur .. "/.jj")) then
      nearest_marker = cur
    end
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then break end
    cur = parent
  end

  return workspace_root or nearest_marker
end

local cache, cache_stamp
-- Another rustim instance may have written the file: reload when its mtime/size
-- changed, so an add/remove here never drops entries written there.
local function file_stamp()
  local st = vim.uv.fs_stat(db_path())
  if not st then return "none" end
  return string.format("%d.%d:%d", st.mtime.sec, st.mtime.nsec, st.size)
end

local function load()
  local stamp = file_stamp()
  if cache and stamp == cache_stamp then return cache end
  cache_stamp = stamp
  cache = {}
  local f = io.open(db_path(), "r")
  if f then
    local ok, data = pcall(vim.json.decode, f:read("*a"))
    f:close()
    if ok and type(data) == "table" then
      local seen = {}
      for _, entry in ipairs(data) do
        if type(entry) == "string" and entry ~= "" and not seen[entry] then
          seen[entry] = true
          cache[#cache + 1] = entry
        end
      end
    end
  end
  return cache
end

function M.reload()
  cache = nil
  return load()
end

local function save()
  local p = db_path()
  vim.fn.mkdir(vim.fn.fnamemodify(p, ":h"), "p")
  local tmp = p .. ".tmp." .. tostring(vim.fn.getpid())
  local f = assert(io.open(tmp, "w"))
  f:write(vim.json.encode(cache))
  f:close()
  vim.uv.fs_chmod(tmp, tonumber("600", 8))
  assert(vim.uv.fs_rename(tmp, p))
  cache_stamp = file_stamp()
end

--- Record a directory at the top of the recent-projects list.
---@param dir string|nil
---@param opts { allow_tmp?: boolean }|nil
---@return string|nil canonical path recorded, or nil if ignored
function M.add(dir, opts)
  local canon = real_dir(dir)
  if not canon then return nil end
  if platform.is_fs_root(canon) then return nil end
  if not (opts and opts.allow_tmp) and is_excluded_root(canon) then return nil end

  local list = load()
  if list[1] == canon then return canon end
  local next_list = { canon }
  for _, p in ipairs(list) do
    if p ~= canon and #next_list < MAX_PROJECTS then
      next_list[#next_list + 1] = p
    end
  end
  cache = next_list
  save()
  return canon
end

--- Remove a directory from the recent-projects list.
---@param dir string|nil
---@return boolean true if removed
function M.remove(dir)
  local target = real_dir(dir) or platform.canon(dir)
  if not target then return false end
  local list = load()
  local next_list, removed = {}, false
  for _, p in ipairs(list) do
    if p == target then
      removed = true
    else
      next_list[#next_list + 1] = p
    end
  end
  if removed then
    cache = next_list
    save()
  end
  return removed
end

--- Return existing project directories, newest first.
---@return string[]
function M.list()
  local out = {}
  for _, p in ipairs(load()) do
    local st = vim.uv.fs_stat(p)
    if st and st.type == "directory" then
      out[#out + 1] = p
    end
  end
  return out
end

local function short_path(p)
  local home = vim.uv.os_homedir()
  if home then
    local rh = platform.canon(vim.uv.fs_realpath(home) or home)
    if rh and (p == rh or vim.startswith(p, rh .. "/")) then
      return "~" .. p:sub(#rh + 1)
    end
  end
  return p
end

--- Resolve a path the user typed, relative to `base`: absolute, `~`, or relative.
--- Returns the canonical existing directory, or nil.
---@param base string|nil
---@param typed string|nil
---@return string|nil
function M.resolve_typed(base, typed)
  if typed == nil then return nil end
  typed = vim.trim(typed)
  if typed == "" then return nil end
  local p
  if typed == "~" or typed:sub(1, 2) == "~/" then
    local home = vim.uv.os_homedir()
    if not home then return nil end
    p = home .. typed:sub(2)
  elseif typed:sub(1, 1) == "/" or (platform.is_win and typed:match("^%a:[/\\]")) then
    p = typed
  else
    p = (base or vim.fn.getcwd()) .. "/" .. typed
  end
  if p:match("^[%a][%w+.-]*://") then return nil end
  local rp = vim.uv.fs_realpath(p)
  if not rp then return nil end
  local st = vim.uv.fs_stat(rp)
  if not st or st.type ~= "directory" then return nil end
  return platform.canon(rp)
end

--- Change Neovim's cwd without any filename expansion (%, #, spaces are literal).
---@param dir string
---@return boolean
function M.chdir(dir)
  local ok, prev = pcall(vim.fn.chdir, dir)
  if not ok or prev == "" then
    vim.notify("Cannot change directory to " .. dir, vim.log.levels.ERROR)
    return false
  end
  return true
end

local function trust_hint(dir)
  local ok, trust = pcall(require, "config.trust")
  if ok and trust.is_trusted(dir) then return "[TRUSTED]" end
  return "[untrusted]  (:Trust to enable LSP/build tools here)"
end

local browse -- forward declaration

--- Make `dir` the current project: cd, record it, then show it.
--- Never grants trust.
---@param dir string
---@param mode? "browser"|"find_files"|"live_grep"|"none"
function M.open_project(dir, mode)
  local canon = real_dir(dir)
  if not canon then
    vim.notify("Not a local folder: " .. tostring(dir), vim.log.levels.WARN)
    return
  end
  if platform.is_fs_root(canon) then
    vim.notify("The filesystem root cannot be a project", vim.log.levels.WARN)
    return
  end
  if not M.chdir(canon) then return end
  M.add(canon, { allow_tmp = true })
  vim.notify("Project: " .. short_path(canon) .. "  " .. trust_hint(canon))
  if mode == "none" then return end
  local ok_t = pcall(require, "telescope")
  if not ok_t then return end
  if mode == "find_files" then
    require("telescope.builtin").find_files({ cwd = canon })
  elseif mode == "live_grep" then
    require("telescope.builtin").live_grep({ cwd = canon })
  else
    browse(canon)
  end
end
local open_project = M.open_project

M.BROWSER_TITLE = "Files  (<C-/> keys)"

--- The folder the browser acts on: selected folder, else the folder shown.
local function target_dir(prompt_bufnr)
  local action_state = require("telescope.actions.state")
  local picker = action_state.get_current_picker(prompt_bufnr)
  local entry = action_state.get_selected_entry()
  if entry and entry.Path and entry.Path:is_dir() then
    local p = entry.Path:absolute()
    -- the "../" entry (first by default) still means "the folder shown"
    if p ~= vim.fs.dirname(picker.finder.path) then return p end
  end
  return picker.finder.path
end

local function refresh_browser(prompt_bufnr, path)
  local action_state = require("telescope.actions.state")
  local fb_utils = require("telescope._extensions.file_browser.utils")
  local picker = action_state.get_current_picker(prompt_bufnr)
  picker.finder.path = path
  picker.finder.files = true
  fb_utils.redraw_border_title(picker)
  picker:refresh(picker.finder, {
    new_prefix = fb_utils.relative_path_prefix(picker.finder),
    reset_prompt = true,
    multi = picker._multi,
  })
end

local function browser_mappings(prompt_bufnr, map)
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local function cd_here()
    local dir = target_dir(prompt_bufnr)
    if M.chdir(dir) then
      local picker = action_state.get_current_picker(prompt_bufnr)
      picker.finder.cwd = dir
      refresh_browser(prompt_bufnr, dir)
      vim.notify("cwd: " .. short_path(platform.canon(dir) or dir))
    end
  end

  local function as_project()
    local dir = target_dir(prompt_bufnr)
    actions.close(prompt_bufnr)
    open_project(dir, "browser")
  end

  -- "/" navigates into the typed folder: relative, absolute ("/etc/") or "~/".
  local function path_sep()
    local picker = action_state.get_current_picker(prompt_bufnr)
    local typed = picker:_get_prompt()
    local dir = typed ~= "" and M.resolve_typed(picker.finder.path, typed) or nil
    if dir then
      refresh_browser(prompt_bufnr, dir)
    else
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("/", true, false, true), "tn", false)
    end
  end

  -- New folder: its own key, so nobody has to know that a trailing "/" in
  -- "New file" makes a folder.
  local function new_folder()
    local picker = action_state.get_current_picker(prompt_bufnr)
    local base = picker.finder.path
    require("config.fsops").new_local_folder(base, function(path)
      if not vim.api.nvim_buf_is_valid(prompt_bufnr) then return end
      refresh_browser(prompt_bufnr, base)
      local top = vim.fs.joinpath(base, (path:sub(#base + 2):match("^[^/]+")) or "")
      pcall(function()
        require("telescope._extensions.file_browser.utils").selection_callback(picker, top)
      end)
    end)
  end

  -- Delete replaces telescope-file-browser's remove: that one follows symlinked
  -- folders and empties the link target. This one deletes a link as a link,
  -- never walks into links, refuses the shown folder / cwd / home / root and
  -- always asks, saying how many items a folder holds.
  local function delete()
    local picker = action_state.get_current_picker(prompt_bufnr)
    local fb_utils = require("telescope._extensions.file_browser.utils")
    local paths = {}
    for _, p in ipairs(fb_utils.get_selected_files(prompt_bufnr, true) or {}) do
      -- Path:absolute() of a link keeps the link path (no realpath)
      paths[#paths + 1] = p:absolute()
    end
    if #paths == 0 then
      vim.notify("Delete: nothing selected", vim.log.levels.WARN)
      return
    end
    local base = picker.finder.path
    require("config.fsops").delete_local(paths, { base, vim.fn.getcwd() }, function()
      if not vim.api.nvim_buf_is_valid(prompt_bufnr) then return end
      refresh_browser(prompt_bufnr, base)
    end)
  end

  map("i", "<A-n>", new_folder)
  map("n", "n", new_folder)
  map("i", "<A-d>", delete)
  map("n", "d", delete)
  map("i", "<C-t>", cd_here)
  map("n", "t", cd_here)
  map("i", "<A-p>", as_project)
  map("n", "p", as_project)
  map("i", "/", path_sep)
  require("config.popup_help").attach(prompt_bufnr, map, "file_browser")
  return true
end

---@param dir string
---@param opts? { select_buffer?: boolean, cwd?: string }
browse = function(dir, opts)
  opts = opts or {}
  local ok_t, telescope = pcall(require, "telescope")
  if not ok_t then return end
  pcall(telescope.load_extension, "file_browser")
  local fb = telescope.extensions and telescope.extensions.file_browser
  if not fb then
    require("telescope.builtin").find_files({ cwd = dir })
    return
  end
  fb.file_browser({
    path = dir,
    cwd = opts.cwd or dir,
    select_buffer = opts.select_buffer or false,
    respect_gitignore = false,
    follow_symlinks = true, -- list linked folders (fd skips links otherwise)
    create_from_prompt = false, -- <CR> never creates a file; <A-c> does
    prompt_title = M.BROWSER_TITLE,
    attach_mappings = browser_mappings,
  })
end
M.browse = function(dir, opts) return browse(dir, opts) end

--- Popup file browser at the current file's folder (or cwd).
---@param at_cwd boolean
function M.file_browser(at_cwd)
  local dir = vim.fn.getcwd()
  local select_buf = false
  if not at_cwd then
    local bufname = vim.api.nvim_buf_get_name(0)
    if bufname ~= "" and not bufname:match("^[%a][%w+.-]*://") then
      local parent = vim.fn.fnamemodify(bufname, ":p:h")
      if vim.uv.fs_stat(parent) then
        dir = parent
        select_buf = true
      end
    end
  end
  browse(dir, { select_buffer = select_buf })
end

--- Browse from home (or `start`) to pick any folder as a new project.
---@param start? string
function M.open_folder(start)
  local dir = (start and real_dir(start)) or vim.uv.os_homedir() or vim.fn.getcwd()
  browse(dir)
  vim.schedule(function()
    vim.notify("Go to the folder, then <A-p> (normal mode: p) opens it as a project; <C-t> only changes cwd.")
  end)
end

--- Open the Telescope popup project picker (falls back to vim.ui.select if Telescope is unavailable).
function M.pick()
  local projects = M.list()
  if #projects == 0 then
    vim.notify("No recent projects yet: pick a folder to open as a project.", vim.log.levels.INFO)
    M.open_folder()
    return
  end

  local trust = require("config.trust")
  local ok_pickers, pickers = pcall(require, "telescope.pickers")
  if not ok_pickers then
    vim.ui.select(projects, {
      prompt = "Projects:",
      format_item = function(dir)
        local badge = trust.is_trusted(dir) and "[TRUSTED] " or "[untrusted] "
        return badge .. short_path(dir)
      end,
    }, function(choice)
      if choice then open_project(choice, "browser") end
    end)
    return
  end

  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local function make_finder()
    return finders.new_table({
      results = M.list(),
      entry_maker = function(dir)
        local badge = trust.is_trusted(dir) and "[TRUSTED]  " or "[untrusted]"
        local display = string.format("%s  %s", badge, short_path(dir))
        return {
          value = dir,
          display = display,
          ordinal = dir .. " " .. badge,
        }
      end,
    })
  end

  pickers.new({}, {
    prompt_title = "Projects  (<C-/> keys)",
    finder = make_finder(),
    sorter = conf.generic_sorter({}),
    attach_mappings = function(prompt_bufnr, map)
      local function pick_with(mode)
        return function()
          local sel = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if sel and sel.value then open_project(sel.value, mode) end
        end
      end

      actions.select_default:replace(function()
        local sel = action_state.get_selected_entry()
        local typed = vim.trim(action_state.get_current_line())
        -- A path-like prompt (~/x, /x, ./x) that names an existing folder wins
        -- over fuzzy matches; with no match at all, any existing folder does.
        local path_like = typed:match("^[~/.]") ~= nil
        if path_like or not sel then
          local dir = M.resolve_typed(vim.fn.getcwd(), typed)
          if dir then
            actions.close(prompt_bufnr)
            open_project(dir, "browser")
            return
          end
          if not sel then
            vim.notify("No project or folder matches: " .. typed, vim.log.levels.WARN)
            return
          end
        end
        pick_with("browser")()
      end)
      map({ "i", "n" }, "<C-o>", function()
        actions.close(prompt_bufnr)
        M.open_folder()
      end)
      map({ "i", "n" }, "<C-f>", pick_with("find_files"))
      map({ "i", "n" }, "<C-g>", pick_with("live_grep"))
      map({ "i", "n" }, "<C-e>", pick_with("browser"))
      map({ "i", "n" }, "<C-d>", function()
        local sel = action_state.get_selected_entry()
        if not sel or not sel.value then return end
        M.remove(sel.value)
        local picker = action_state.get_current_picker(prompt_bufnr)
        picker:refresh(make_finder(), { reset_prompt = false })
      end)
      require("config.popup_help").attach(prompt_bufnr, map, "projects")
      return true
    end,
  }):find()
end

function M.setup()
  local aug = vim.api.nvim_create_augroup("rustim_projects", { clear = true })
  vim.api.nvim_create_autocmd({ "BufEnter", "DirChanged" }, {
    group = aug,
    callback = function(ev)
      local path = ev.event == "DirChanged" and vim.fn.getcwd() or vim.api.nvim_buf_get_name(ev.buf)
      if path == "" then return end
      local root = M.detect_root(path)
      if root then M.add(root) end
    end,
  })

  vim.api.nvim_create_user_command("Projects", function()
    M.pick()
  end, { desc = "Open recent projects popup" })

  vim.api.nvim_create_user_command("ProjectOpen", function(opts)
    if opts.args == "" then
      M.open_folder()
    else
      local dir = M.resolve_typed(vim.fn.getcwd(), opts.args)
      if dir then
        open_project(dir, "browser")
      else
        vim.notify("Not a folder: " .. opts.args, vim.log.levels.WARN)
      end
    end
  end, { nargs = "?", complete = "dir", desc = "Open a folder as project (cd + add + browse)" })

  vim.api.nvim_create_user_command("ProjectAdd", function(opts)
    local target = opts.args ~= "" and opts.args or vim.fn.getcwd()
    local added = M.add(target, { allow_tmp = true })
    if added then
      vim.notify("Added project: " .. short_path(added))
    else
      vim.notify("Cannot add project: " .. target, vim.log.levels.WARN)
    end
  end, { nargs = "?", complete = "dir", desc = "Add a directory to recent projects" })

  vim.api.nvim_create_user_command("ProjectRemove", function(opts)
    local target = opts.args ~= "" and opts.args or vim.fn.getcwd()
    if M.remove(target) then
      vim.notify("Removed project: " .. target)
    else
      vim.notify("Project not in list: " .. target, vim.log.levels.WARN)
    end
  end, { nargs = "?", complete = "dir", desc = "Remove a directory from recent projects" })
end

return M
