-- Saved remote SSH connections for rustim.
--
-- Remembers validated `[user@]host[:port]` connections (plus last visited
-- remote path/directory) across sessions in `stdpath("state")/remote_hosts.json`
-- with strict mode 0600 and atomic O_EXCL + rename writes.
--
-- Security:
--   * Passwords, tokens, and any other secret fields are NEVER stored.
--   * Every entry is validated via `config.remote.validate_spec` on both write
--     and load (blocks SSH option injection like `-oProxyCommand=...`, NUL
--     bytes, control characters, and `user:pass@host` credentials).
local M = {}

local MAX_HOSTS = 50
local MODE_0600 = tonumber("600", 8)
local MODE_0700 = tonumber("700", 8)

local cache = nil
local cache_stamp = nil
local tmp_seq = 0

local function file_stamp(path)
  local st = vim.uv.fs_lstat(path)
  if not st or st.type ~= "file" then return "missing" end
  local m = st.mtime or {}
  return string.format("%s:%s:%s:%s", tostring(st.ino or 0), tostring(st.size or 0), tostring(m.sec or 0), tostring(m.nsec or 0))
end

---@return string
function M.db_path()
  return vim.fn.stdpath("state") .. "/remote_hosts.json"
end

local function has_ctrl(s)
  return type(s) == "string" and s:find("[%z\1-\31\127]") ~= nil
end

local function conn_key(e)
  return string.format("%s@%s:%s", e.user or "", e.host or "", tostring(e.port or ""))
end

local function remote_dir_of(path)
  if type(path) ~= "string" or path == "" then return nil end
  local clean = path:gsub("/+$", "")
  if clean == "" then return "/" end
  local dir = clean:match("^(.+)/[^/]+$")
  if dir then return dir end
  if clean:sub(1, 1) == "/" then return "/" end
  return "."
end

--- Validate and normalize a connection entry, whitelisting only safe fields.
---@param raw table
---@return table|nil, string|nil
local function normalize_entry(raw)
  if type(raw) ~= "table" then
    return nil, "connection entry must be a table"
  end
  local remote = require("config.remote")

  local host = raw.host
  local user = (raw.user ~= nil and raw.user ~= "") and raw.user or nil
  local port = raw.port ~= nil and tonumber(raw.port) or nil
  if port ~= nil then
    if port ~= math.floor(port) or port < 1 or port > 65535 then
      return nil, "invalid SSH port"
    end
  end

  -- Reject unbracketed colons in host (prevents accidentally storing `user:pass`).
  if type(host) == "string" and host:find(":", 1, true) and not host:match("^%[[^%]]+%]$") then
    return nil, "remote host must not contain ':' outside IPv6 brackets"
  end

  local spec = { user = user, host = host, port = port }
  local ok, err = remote.validate_spec(spec)
  if not ok then
    return nil, err
  end
  if has_ctrl(host) or (user and has_ctrl(user)) then
    return nil, "remote host/user must not contain control characters"
  end

  local last_path = raw.last_path
  if type(last_path) ~= "string" or last_path == "" or has_ctrl(last_path) then
    last_path = nil
  end
  local last_dir = raw.last_dir
  if type(last_dir) ~= "string" or last_dir == "" or has_ctrl(last_dir) then
    last_dir = nil
  end
  local updated_at = tonumber(raw.updated_at) or os.time()

  -- Strict field whitelist: never persist passwords or arbitrary extra keys.
  return {
    user = user,
    host = host,
    port = port,
    last_path = last_path,
    last_dir = last_dir,
    updated_at = math.floor(updated_at),
  }, nil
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
    local norm = normalize_entry(item)
    if norm then
      local k = conn_key(norm)
      if not seen[k] and #cache < MAX_HOSTS then
        seen[k] = true
        cache[#cache + 1] = norm
      end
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
    vim.notify("rustim remote_hosts: " .. tostring(err), vim.log.levels.WARN)
  end
  return ok, err
end

--- Clear in-memory cache and reload from disk.
---@return table[]
function M.reload()
  cache = nil
  cache_stamp = nil
  return M.list()
end

--- Format a connection as `[user@]host[:port]`.
---@param entry table
---@return string
function M.format_host(entry)
  return (entry.user and (entry.user .. "@") or "")
    .. entry.host
    .. (entry.port and (":" .. tostring(entry.port)) or "")
end

--- Format a connection + optional path as shorthand `[user@]host[#port]:/path`
--- (matching `config.remote.parse_uri` shorthand).
---@param entry table
---@param path string|nil
---@return string
function M.format_target(entry, path)
  if not path or path == "" then
    return M.format_host(entry)
  end
  local auth = (entry.user and (entry.user .. "@") or "")
    .. entry.host
    .. (entry.port and ("#" .. tostring(entry.port)) or "")
  return auth .. ":" .. path
end

--- Record or update a remote connection at the top of the LRU list.
---@param spec table `{ user?, host, port?, path? }`
---@param opts? { is_dir?: boolean }
---@return table|nil, string|nil
function M.record(spec, opts)
  opts = opts or {}
  if type(spec) ~= "table" then
    return nil, "spec must be a table"
  end

  local raw_path = (type(spec.path) == "string" and spec.path ~= "" and not has_ctrl(spec.path))
    and spec.path or nil
  local last_dir = nil
  if raw_path then
    last_dir = opts.is_dir and raw_path or remote_dir_of(raw_path)
  end

  local entry, err = normalize_entry({
    user = spec.user,
    host = spec.host,
    port = spec.port,
    last_path = raw_path,
    last_dir = last_dir,
    updated_at = os.time(),
  })
  if not entry then
    return nil, err
  end

  local list = load()
  local key = conn_key(entry)
  local prev = nil
  local next_list = { entry }
  for _, existing in ipairs(list) do
    if conn_key(existing) == key then
      prev = existing
    elseif #next_list < MAX_HOSTS then
      next_list[#next_list + 1] = existing
    end
  end

  -- Preserve previous last_path / last_dir if this call didn't provide one (e.g. :RemoteShell).
  if prev then
    if not entry.last_path then entry.last_path = prev.last_path end
    if not entry.last_dir then entry.last_dir = prev.last_dir end
  end

  cache = next_list
  save()
  return vim.deepcopy(entry), nil
end

--- List saved remote connections, newest first.
---@return table[]
function M.list()
  local out = {}
  for _, e in ipairs(load()) do
    out[#out + 1] = vim.deepcopy(e)
  end
  return out
end

--- Remove a saved connection by spec table or `[user@]host[:port][:/path]` string.
---@param target table|string
---@return boolean
function M.remove(target)
  local spec
  if type(target) == "string" then
    local remote = require("config.remote")
    if target:find(":", 1, true) and not target:match("^%[[^%]]+%]$") then
      -- Could be host:port OR host:/path; try parse_host first if no `/` after `:`
      local after_colon = target:match(":(.*)$")
      if after_colon and after_colon:match("^%d+$") then
        spec = remote.parse_host(target)
      else
        spec = remote.parse_uri(target) or remote.parse_host(target)
      end
    else
      spec = remote.parse_host(target)
    end
  elseif type(target) == "table" then
    spec = target
  end
  if not spec or type(spec.host) ~= "string" then
    return false
  end

  local key = conn_key({
    user = (spec.user ~= nil and spec.user ~= "") and spec.user or nil,
    host = spec.host,
    port = spec.port ~= nil and tonumber(spec.port) or nil,
  })
  local list = load()
  local next_list, removed = {}, false
  for _, e in ipairs(list) do
    if conn_key(e) == key then
      removed = true
    else
      next_list[#next_list + 1] = e
    end
  end
  if removed then
    cache = next_list
    save()
  end
  return removed
end

return M
