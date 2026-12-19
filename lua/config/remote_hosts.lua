-- Saved remote SSH connections for rustim.
--
-- Remembers validated `[user@]host[:port]` connections (plus last visited
-- remote path/directory) across sessions in `stdpath("state")/remote_hosts.json`
-- with strict mode 0600 and atomic O_EXCL + rename writes.
--
-- Profiles (inspired by Tabby's saved SSH connections): an entry may also carry
--   name          short alias; `rustim-ssh://<name>/path` and `:RemoteBrowse <name>` use it
--   identity_file private key for `-i` (plus `IdentitiesOnly=yes`)
--   jump          ProxyJump chain `[user@]host[:port][,...]`
--   auth          "auto" (default) | "key" (never ask for a password) | "password"
--   keyring       true: password kept in the OS keyring (`secret-tool`), never here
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

local AUTH_MODES = { auto = true, key = true, password = true }

--- Validate a profile alias: letters, digits, `.`, `_`, `-`; must not look like
--- an option or a `user@host:port` target.
function M.valid_name(name)
  return type(name) == "string" and #name >= 1 and #name <= 64
    and name:match("^[%w][%w%._%-]*$") ~= nil
end

--- Validate a ProxyJump chain: comma-separated `[user@]host[:port]`, each hop
--- passing `validate_spec` (no option injection, no control chars).
---@return string|nil normalized, string|nil err
function M.normalize_jump(jump)
  if jump == nil or jump == "" then return nil, nil end
  if type(jump) ~= "string" or #jump > 512 or has_ctrl(jump) then
    return nil, "invalid jump host"
  end
  local remote = require("config.remote")
  local hops = {}
  for hop in (jump .. ","):gmatch("([^,]*),") do
    hop = vim.trim(hop)
    local spec, err = remote.parse_host(hop)
    if not spec then return nil, "invalid jump host '" .. hop .. "': " .. tostring(err) end
    hops[#hops + 1] = (spec.user and (spec.user .. "@") or "") .. spec.host .. (spec.port and (":" .. spec.port) or "")
  end
  return table.concat(hops, ","), nil
end

--- Validate an identity file path (absolute or `~/`), no control characters,
--- never starting with `-`.
function M.normalize_identity(path)
  if path == nil or path == "" then return nil, nil end
  if type(path) ~= "string" or #path > 1024 or has_ctrl(path) then
    return nil, "invalid identity file"
  end
  if not (path:sub(1, 1) == "/" or path:sub(1, 2) == "~/") then
    return nil, "identity file must be an absolute path or start with ~/"
  end
  return path, nil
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

  local name = nil
  if raw.name ~= nil and raw.name ~= "" then
    if not M.valid_name(raw.name) then return nil, "invalid profile name (letters, digits, . _ -)" end
    name = raw.name
  end
  local identity_file, ierr = M.normalize_identity(raw.identity_file)
  if ierr then return nil, ierr end
  local jump, jerr = M.normalize_jump(raw.jump)
  if jerr then return nil, jerr end
  local auth = raw.auth
  if auth ~= nil and not AUTH_MODES[auth] then return nil, "auth must be auto, key or password" end
  if auth == "auto" then auth = nil end
  local keyring = nil
  if raw.keyring == true or raw.keyring == false then keyring = raw.keyring end

  -- Strict field whitelist: never persist passwords or arbitrary extra keys.
  return {
    user = user,
    host = host,
    port = port,
    last_path = last_path,
    last_dir = last_dir,
    updated_at = math.floor(updated_at),
    name = name,
    identity_file = identity_file,
    jump = jump,
    auth = auth,
    keyring = keyring,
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

  local seen, names = {}, {}
  for _, item in ipairs(data) do
    local norm = normalize_entry(item)
    if norm then
      local k = conn_key(norm)
      if norm.name and names[norm.name] then norm.name = nil end
      if not seen[k] and #cache < MAX_HOSTS then
        seen[k] = true
        if norm.name then names[norm.name] = true end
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
  return M.format_addr(entry)
end

--- `[user@]host[:port]` without the alias.
function M.format_addr(entry)
  return (entry.user and (entry.user .. "@") or "")
    .. entry.host
    .. (entry.port and (":" .. tostring(entry.port)) or "")
end

--- Label for lists: `name (user@host:port)` for profiles, else the address.
function M.label(entry)
  if entry.name then
    return entry.name .. "  (" .. M.format_addr(entry) .. ")"
  end
  return M.format_addr(entry)
end

local PROFILE_FIELDS = { "name", "identity_file", "jump", "auth", "keyring" }

--- Find the saved profile a spec refers to: an exact `user@host:port` match,
--- or the alias (`spec.host == name` with no user/port given).
---@param spec table
---@return table|nil
function M.profile_for(spec)
  if type(spec) ~= "table" or type(spec.host) ~= "string" then return nil end
  local key = conn_key({
    user = (spec.user ~= nil and spec.user ~= "") and spec.user or nil,
    host = spec.host,
    port = spec.port ~= nil and tonumber(spec.port) or nil,
  })
  local list = load()
  for _, e in ipairs(list) do
    if conn_key(e) == key then return vim.deepcopy(e) end
  end
  if spec.user == nil and spec.port == nil then
    for _, e in ipairs(list) do
      if e.name == spec.host then return vim.deepcopy(e) end
    end
  end
  return nil
end

--- Resolve a spec through its profile: returns the effective connection
--- `{ user, host, port, path, identity_file, jump, auth, keyring, name }`.
---@param spec table
---@return table
function M.resolve(spec)
  local p = M.profile_for(spec)
  if not p then return spec end
  local out = vim.deepcopy(spec)
  if spec.host == p.name and spec.user == nil and spec.port == nil then
    out.user, out.host, out.port = p.user, p.host, p.port
  end
  for _, f in ipairs(PROFILE_FIELDS) do out[f] = p[f] end
  return out
end

--- Create or update a profile. `old` (optional) is the entry being edited, so a
--- changed address replaces it instead of adding a second entry.
---@param profile table
---@param old table|nil
---@return table|nil, string|nil
function M.save_profile(profile, old)
  local entry, err = normalize_entry(vim.tbl_extend("force", {}, profile, { updated_at = os.time() }))
  if not entry then return nil, err end
  local list = load()
  local key = conn_key(entry)
  local old_key = old and conn_key({ user = old.user, host = old.host, port = old.port }) or nil
  if entry.name then
    for _, e in ipairs(list) do
      local k = conn_key(e)
      if e.name == entry.name and k ~= key and k ~= old_key then
        return nil, "profile name '" .. entry.name .. "' is already used by " .. M.format_addr(e)
      end
    end
  end
  local next_list = { entry }
  for _, e in ipairs(list) do
    local k = conn_key(e)
    if k == key or k == old_key then
      if not entry.last_path then entry.last_path = e.last_path end
      if not old and not entry.last_dir then entry.last_dir = e.last_dir end
    elseif #next_list < MAX_HOSTS then
      next_list[#next_list + 1] = e
    end
  end
  cache = next_list
  local ok, serr = save()
  if not ok then return nil, serr end
  return vim.deepcopy(entry), nil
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

  -- An alias (`rustim-ssh://<name>/...`) updates its profile, never a new entry.
  local prof = M.profile_for(spec)
  if prof and spec.host == prof.name and spec.user == nil and spec.port == nil then
    spec = vim.tbl_extend("force", {}, spec, { user = prof.user, host = prof.host, port = prof.port })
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
    for _, f in ipairs(PROFILE_FIELDS) do entry[f] = prev[f] end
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
  local prof = M.profile_for(spec)
  if prof then spec = prof end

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
