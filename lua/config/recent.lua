-- Merged local + remote recent files tracker & Telescope popup picker.
--
-- Persists opened `rustim-ssh://` files in `stdpath("state")/remote_recent.json`
-- (mode 0600, atomic O_EXCL + rename writes) and merges them with Neovim's
-- `v:oldfiles` in a single Telescope popup (`require("config.recent").pick()`).
--
-- Security:
--   * Local temporary mirrors (`rustim-remote/buf-*.tmp`) are filtered out.
--   * Remote URIs are strictly validated via `config.remote.parse_uri` on both
--     record and load (blocks SSH option injection, control chars, NUL bytes).
--   * Picker disables file previewing so hovering a remote entry NEVER triggers
--     an SSH connection.
local M = {}

local platform = require("config.platform")

local MAX_REMOTE = 50
local MODE_0600 = tonumber("600", 8)
local MODE_0700 = tonumber("700", 8)

local cache = nil
local cache_stamp = nil
local session_remote = {}
local tmp_seq = 0

local function file_stamp(path)
  local st = vim.uv.fs_lstat(path)
  if not st or st.type ~= "file" then return "missing" end
  local m = st.mtime or {}
  return string.format("%s:%s:%s:%s", tostring(st.ino or 0), tostring(st.size or 0), tostring(m.sec or 0), tostring(m.nsec or 0))
end

---@return string
function M.db_path()
  return vim.fn.stdpath("state") .. "/remote_recent.json"
end

local function has_ctrl(s)
  return type(s) == "string" and s:find("[%z\1-\31\127]") ~= nil
end

local function normalize_remote_uri(uri_or_spec)
  local remote = require("config.remote")
  local spec, err
  if type(uri_or_spec) == "string" then
    spec, err = remote.parse_uri(uri_or_spec)
  elseif type(uri_or_spec) == "table" then
    spec = {
      user = (uri_or_spec.user ~= nil and uri_or_spec.user ~= "") and uri_or_spec.user or nil,
      host = uri_or_spec.host,
      port = uri_or_spec.port ~= nil and tonumber(uri_or_spec.port) or nil,
      path = uri_or_spec.path,
    }
    local ok, verr = remote.validate_spec(spec)
    if not ok then spec, err = nil, verr end
  else
    return nil, nil, "remote target must be a URI string or spec table"
  end

  if not spec then
    return nil, nil, err or "invalid remote URI"
  end
  if type(spec.path) ~= "string" or spec.path == "" then
    return nil, nil, "missing remote path"
  end
  if spec.host:find(":", 1, true) and not spec.host:match("^%[[^%]]+%]$") then
    return nil, nil, "remote host must not contain ':' outside IPv6 brackets"
  end
  if has_ctrl(spec.host) or (spec.user and has_ctrl(spec.user)) or has_ctrl(spec.path) then
    return nil, nil, "remote URI must not contain control characters"
  end
  return remote.format_uri(spec), spec, nil
end

local function atomic_write_0600(path, data)
  local dir = vim.fn.fnamemodify(path, ":h")
  vim.fn.mkdir(dir, "p", MODE_0700)

  local tmp
  local fd, err
  for _ = 1, 16 do
    tmp_seq = tmp_seq + 1
    tmp = string.format("%s.tmp.%d.%d.%d", path, vim.fn.getpid(), vim.uv.hrtime(), tmp_seq)
    fd, err = vim.uv.fs_open(tmp, "wx", MODE_0600)
    if fd then break end
  end
  if not fd then
    return false, "failed to create temp file: " .. tostring(err)
  end

  local ok_w, werr = vim.uv.fs_write(fd, data, 0)
  vim.uv.fs_close(fd)
  if not ok_w then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "failed to write temp file: " .. tostring(werr)
  end

  pcall(vim.uv.fs_chmod, tmp, MODE_0600)
  local ok_r, rerr = vim.uv.fs_rename(tmp, path)
  if not ok_r then
    pcall(vim.uv.fs_unlink, tmp)
    return false, "failed to rename temp file: " .. tostring(rerr)
  end
  return true, nil
end

local function load()
  local p = M.db_path()
  local stamp = file_stamp(p)
  if cache and cache_stamp == stamp then return cache end
  cache = {}
  cache_stamp = stamp
  if stamp == "missing" then
    return cache
  end

  local fd = vim.uv.fs_open(p, "r", MODE_0600)
  if not fd then return cache end
  local stat = vim.uv.fs_fstat(fd)
  local size = stat and stat.size or 0
  local raw = size > 0 and vim.uv.fs_read(fd, size, 0) or ""
  vim.uv.fs_close(fd)

  local ok, data = pcall(vim.json.decode, raw)
  if not ok or type(data) ~= "table" then
    return cache
  end

  local seen = {}
  for _, item in ipairs(data) do
    local uri_raw = type(item) == "table" and item.uri or item
    local ts = type(item) == "table" and tonumber(item.updated_at) or os.time()
    local canonical = normalize_remote_uri(uri_raw)
    if canonical and not seen[canonical] and #cache < MAX_REMOTE then
      seen[canonical] = true
      cache[#cache + 1] = {
        uri = canonical,
        updated_at = math.floor(ts or os.time()),
      }
    end
  end
  return cache
end

local function save()
  local payload = vim.json.encode(cache or {})
  local ok, err = atomic_write_0600(M.db_path(), payload)
  if ok then
    cache_stamp = file_stamp(M.db_path())
  else
    vim.notify("rustim recent: " .. tostring(err), vim.log.levels.WARN)
  end
  return ok, err
end

--- Clear in-memory cache and reload from disk.
---@return table[]
function M.reload()
  cache = nil
  cache_stamp = nil
  session_remote = {}
  return M.list_remote()
end

--- Record a remote file URI at the top of the remote recent-files list.
---@param uri_or_spec string|table
---@return string|nil, string|nil
function M.record_remote(uri_or_spec)
  local canonical, _, err = normalize_remote_uri(uri_or_spec)
  if not canonical then
    return nil, err
  end

  local list = load()
  local next_list = { { uri = canonical, updated_at = os.time() } }
  for _, item in ipairs(list) do
    if item.uri ~= canonical and #next_list < MAX_REMOTE then
      next_list[#next_list + 1] = item
    end
  end
  cache = next_list
  -- Track in-session opens so they rank ahead of stale v:oldfiles until ShaDa flushes.
  local next_sess = { canonical }
  for _, u in ipairs(session_remote) do
    if u ~= canonical then next_sess[#next_sess + 1] = u end
  end
  session_remote = next_sess
  save()
  return canonical, nil
end

--- Remove a remote file URI from the remote recent-files list.
---@param uri_or_spec string|table
---@return boolean
function M.remove_remote(uri_or_spec)
  local canonical = normalize_remote_uri(uri_or_spec)
  if not canonical then return false end

  local list = load()
  local next_list, removed = {}, false
  for _, item in ipairs(list) do
    if item.uri == canonical then
      removed = true
    else
      next_list[#next_list + 1] = item
    end
  end
  if removed then
    cache = next_list
    save()
  end
  return removed
end

local function format_remote_short(spec)
  local hosts = require("config.remote_hosts")
  return hosts.format_target(spec, spec.path)
end

local function is_mirror_path(path)
  for _, kind in ipairs({ "run", "state" }) do
    local base = vim.fn.stdpath(kind)
    if base and base ~= "" then
      local mdir = vim.uv.fs_realpath(base .. "/rustim-remote")
      if mdir then
        mdir = platform.canon(mdir)
        if path == mdir or vim.startswith(path, mdir .. "/") then
          return true
        end
      end
    end
  end
  return false
end

local function short_local_path(p)
  local home = vim.uv.os_homedir()
  if home then
    local rh = platform.canon(vim.uv.fs_realpath(home) or home)
    if rh and (p == rh or vim.startswith(p, rh .. "/")) then
      return "~" .. p:sub(#rh + 1)
    end
  end
  return p
end

--- Return persisted remote recent file entries, newest first.
---@return table[]
function M.list_remote()
  local out = {}
  for _, item in ipairs(load()) do
    local canonical, spec = normalize_remote_uri(item.uri)
    if canonical and spec then
      local short = format_remote_short(spec)
      out[#out + 1] = {
        kind = "remote",
        uri = canonical,
        spec = spec,
        label = short,
        display = "[remote] " .. short,
        ordinal = "remote " .. short .. " " .. canonical,
        updated_at = item.updated_at,
      }
    end
  end
  return out
end

--- Return merged recent files (remote + local `v:oldfiles`), deduplicated.
--- Order: in-session remote opens first, then `v:oldfiles` in its native
--- recency order (interleaving local and `rustim-ssh://` entries), then any
--- remaining persisted remote entries from `remote_recent.json` as fallback.
---@param opts? { oldfiles?: string[] }
---@return table[]
function M.list(opts)
  opts = opts or {}
  local out = {}
  local seen_remote = {}
  local seen_local = {}

  local persisted = M.list_remote()
  local by_uri = {}
  for _, entry in ipairs(persisted) do
    by_uri[entry.uri] = entry
  end

  -- 1. Remote files opened in the current session (newest first)
  for _, uri in ipairs(session_remote) do
    local entry = by_uri[uri]
    if entry and not seen_remote[uri] then
      seen_remote[uri] = true
      out[#out + 1] = entry
    end
  end

  -- 2. Native v:oldfiles order (interleaves local and rustim-ssh:// entries)
  local oldfiles = opts.oldfiles or vim.v.oldfiles or {}
  for _, raw in ipairs(oldfiles) do
    if type(raw) == "string" and raw ~= "" then
      if vim.startswith(raw, "rustim-ssh://") then
        local canonical, spec = normalize_remote_uri(raw)
        if canonical and spec and not seen_remote[canonical] then
          seen_remote[canonical] = true
          local short = format_remote_short(spec)
          out[#out + 1] = {
            kind = "remote",
            uri = canonical,
            spec = spec,
            label = short,
            display = "[remote] " .. short,
            ordinal = "remote " .. short .. " " .. canonical,
          }
        end
      elseif not raw:match("^[%a][%w+.-]*://") then
        local p = raw
        if p:sub(1, 2) == "~/" or p == "~" then
          local home = vim.uv.os_homedir()
          if home then
            p = home .. p:sub(2)
          end
        end
        local expanded = vim.fn.fnamemodify(p, ":p")
        local rp = vim.uv.fs_realpath(expanded)
        if rp then
          local canon = platform.canon(rp)
          if canon and not seen_local[canon] and not is_mirror_path(canon) then
            local st = vim.uv.fs_stat(rp)
            if st and st.type == "file" then
              seen_local[canon] = true
              local short = short_local_path(canon)
              out[#out + 1] = {
                kind = "local",
                path = rp,
                label = short,
                display = "[local]  " .. short,
                ordinal = "local " .. short .. " " .. rp,
              }
            end
          end
        end
      end
    end
  end

  -- 3. Remaining persisted remote entries not present in v:oldfiles
  for _, entry in ipairs(persisted) do
    if not seen_remote[entry.uri] then
      seen_remote[entry.uri] = true
      out[#out + 1] = entry
    end
  end

  return out
end

--- Open a recent-file entry returned by `M.list()`.
---@param entry table
---@return boolean
function M.open_entry(entry)
  if type(entry) ~= "table" then return false end
  if entry.kind == "remote" then
    local canonical, _, err = normalize_remote_uri(entry.uri)
    if not canonical then
      vim.notify("rustim recent: invalid remote URI: " .. tostring(err), vim.log.levels.ERROR)
      return false
    end
    vim.cmd("edit " .. vim.fn.fnameescape(canonical))
    return true
  elseif entry.kind == "local" and type(entry.path) == "string" and entry.path ~= "" then
    vim.cmd("edit " .. vim.fn.fnameescape(entry.path))
    return true
  end
  return false
end

--- Open the merged local + remote recent-files Telescope popup.
---@param opts? { oldfiles?: string[] }
function M.pick(opts)
  local items = M.list(opts)
  if #items == 0 then
    vim.notify("No recent files yet.", vim.log.levels.INFO)
    return
  end

  local ok_pickers, pickers = pcall(require, "telescope.pickers")
  if not ok_pickers then
    vim.ui.select(items, {
      prompt = "Recent Files:",
      format_item = function(e) return e.display end,
    }, function(choice)
      if choice then M.open_entry(choice) end
    end)
    return
  end

  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local function make_finder()
    return finders.new_table({
      results = M.list(opts),
      entry_maker = function(e)
        return {
          value = e,
          display = e.display,
          ordinal = e.ordinal,
        }
      end,
    })
  end

  pickers.new({}, {
    prompt_title = "Recent Files  (<C-/> keys)",
    finder = make_finder(),
    sorter = conf.generic_sorter({}),
    previewer = false,
    attach_mappings = function(prompt_bufnr, map)
      actions.select_default:replace(function()
        local sel = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        if sel and sel.value then
          M.open_entry(sel.value)
        end
      end)
      map({ "i", "n" }, "<C-d>", function()
        local sel = action_state.get_selected_entry()
        if not sel or not sel.value or sel.value.kind ~= "remote" then return end
        M.remove_remote(sel.value.uri)
        local picker = action_state.get_current_picker(prompt_bufnr)
        picker:refresh(make_finder(), { reset_prompt = false })
      end)
      require("config.popup_help").attach(prompt_bufnr, map, "recent")
      return true
    end,
  }):find()
end

function M.setup()
  vim.api.nvim_create_user_command("RecentFiles", function()
    M.pick()
  end, { desc = "Open merged local + remote recent files popup" })
end

return M
