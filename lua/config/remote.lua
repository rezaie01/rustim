-- Remote SSH editing for rustim (zero remote editor dependencies).
--
-- Why this exists:
--   When you are working on a remote server, container, or minimal Linux box over
--   SSH, that machine often has no Neovim, no Vim, no Python, and no Rust. This
--   module lets you edit remote files using your *local* rustim instance while
--   requiring only POSIX `/bin/sh` and standard coreutils (`cat`, `dd`, `cksum`,
--   `rm`) on the remote host.
--
-- Two complementary workflows:
--   1. Local-initiated:
--        :RemoteEdit user@host:/etc/hosts      (or rustim-ssh://user@host//etc/hosts)
--        :RemoteBrowse user@host:/etc          (interactive remote directory picker)
--        bin/rustim-edit user@host:/etc/hosts  (from any local terminal)
--   2. Inside-SSH ("already SSHed in"):
--        bin/rustim-ssh user@host              (opens :RemoteShell in local rustim)
--      Inside that SSH session, running `redit file.conf` emits a nonce- and
--      hostname-authenticated OSC 1337 sequence (`TermRequest`) that opens the
--      file in a local split over the exact same SSH ControlMaster socket.
--
-- Security & reliability guarantees:
--   - Host/user/port are strictly validated and separated with `--` to prevent
--     SSH option injection (`-oProxyCommand=...`, CVE-2023-51385).
--   - Remote login shells (fish, csh, tcsh) NEVER parse user paths: the SSH
--     command argv is a constant bootstrap (`dd bs=1 count=NNN` + `eval`) that
--     reads the exact byte length of our POSIX `/bin/sh` script from stdin,
--     leaving fd 0 positioned at byte 0 of the raw file payload. This also
--     avoids `dash`/`busybox sh -s` stdio over-buffering bugs.
--   - Writes verify POSIX `cksum` + byte count on a noclobber (`set -C`) temp
--     file before committing via copy-over (`cat "$tmp" > "$target"`), preserving
--     file mode, owner, ACLs, hardlinks, and symlinks while refusing clobbers if
--     the remote file changed since read (override with `:w!`).
--   - Local temporary mirrors live in a `0700` directory with `0600` files, are
--     written with `noautocmd` (preventing conform/rustfmt from running), and are
--     unconditionally untrusted by `lua/config/trust.lua`.

local bit = require("bit")
local M = {}

local SCHEME = "rustim-ssh://"
local MAX_OSC_LEN = 4096
local OSC_RATE_WINDOW_MS = 2000
local OSC_RATE_MAX = 5
local PRIV_TTL_MS = 5 * 60 * 1000 -- 5 min in-memory password TTL (like sudo timestamp_timeout)

-- Per-buffer metadata for open remote buffers:
--   [bufnr] = {
--     spec = {...},
--     exists = bool,
--     cksum = "crc bytes"|nil,
--     route = "user"|"root-login"|"sudo"|"su",
--     root_confirmed = bool,
--   }
local buf_meta = {}

-- Host-scoped in-memory elevation password cache (NEVER written to disk or argv).
-- Cleared automatically after PRIV_TTL_MS or explicitly via `:RemoteForget`.
--   [host_key] = { pw = string, ts = ms }
local priv_cache = {}

-- Active `:RemoteShell` terminal buffers eligible to emit TermRequest OSCs:
--   [bufnr] = { spec = {...}, nonce = hex, remote_host = string|nil, remote_cwd = string|nil, req_times = {ms,...} }
local active_shells = {}

--------------------------------------------------------------------------------
-- 1. Pure-Lua POSIX `cksum` (IEEE 802.3 CRC-32, non-reflected, with length)
--------------------------------------------------------------------------------
-- Computing POSIX `cksum` directly in Lua means we can verify transfer integrity
-- on every remote host (POSIX mandates `cksum`) with zero extra local binaries.

local CKSUM_TABLE = {}
do
  local poly = 0x04C11DB7
  for i = 0, 255 do
    local c = bit.lshift(i, 24)
    for _ = 1, 8 do
      if bit.band(c, 0x80000000) ~= 0 then
        c = bit.bxor(bit.lshift(c, 1), poly)
      else
        c = bit.lshift(c, 1)
      end
    end
    CKSUM_TABLE[i] = c
  end
end

--- Compute the exact POSIX `cksum` ("<unsigned_crc> <byte_count>") of a byte string.
---@param data string
---@return string
function M.posix_cksum(data)
  local crc = 0
  local len = #data
  for i = 1, len do
    local b = string.byte(data, i)
    local idx = bit.band(bit.bxor(bit.rshift(crc, 24), b), 0xFF)
    crc = bit.bxor(bit.lshift(crc, 8), CKSUM_TABLE[idx])
  end
  -- POSIX cksum appends the byte length octets in little-endian order (omitting
  -- leading zero bytes; for len == 0, no length bytes are fed).
  local n = len
  while n > 0 do
    local b = bit.band(n, 0xFF)
    local idx = bit.band(bit.bxor(bit.rshift(crc, 24), b), 0xFF)
    crc = bit.bxor(bit.lshift(crc, 8), CKSUM_TABLE[idx])
    n = math.floor(n / 256)
  end
  crc = bit.bnot(crc)
  -- Convert signed 32-bit LuaJIT int to unsigned 32-bit decimal.
  if crc < 0 then crc = crc + 4294967296 end
  return string.format("%.0f %d", crc, len)
end

--------------------------------------------------------------------------------
-- 2. URI parsing, formatting, and strict validation
--------------------------------------------------------------------------------

--- Single-quote a string safely for POSIX `/bin/sh`.
--- Every `'` becomes `'\''`; all other bytes (spaces, `$()`, backticks, newlines,
--- UTF-8) are preserved literally by `/bin/sh`.
---@param s string
---@return string
function M.sh_quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

--- Validate a parsed remote spec `{ host, user?, port?, path }`.
--- Returns `true` on success, or `false, err_msg` on violation.
---@param spec table
---@return boolean, string|nil
function M.validate_spec(spec)
  if type(spec) ~= "table" then
    return false, "remote spec must be a table"
  end
  local host = spec.host
  if type(host) ~= "string" or host == "" then
    return false, "missing remote host"
  end
  if #host > 255 then
    return false, "remote host name is too long"
  end
  if host:sub(1, 1) == "-" then
    return false, "remote host must not start with '-' (SSH option injection blocked)"
  end
  if not host:match("^[A-Za-z0-9._:%[%]-]+$") then
    return false, "remote host contains disallowed characters: " .. host
  end
  if spec.user ~= nil and spec.user ~= "" then
    if type(spec.user) ~= "string" or #spec.user > 128
      or not spec.user:match("^[A-Za-z0-9._][A-Za-z0-9._-]*$") then
      return false, "invalid remote user name"
    end
  end
  if spec.port ~= nil then
    local p = tonumber(spec.port)
    if not p or p ~= math.floor(p) or p < 1 or p > 65535 then
      return false, "invalid SSH port (must be 1..65535)"
    end
  end
  if spec.path ~= nil then
    if type(spec.path) ~= "string" or spec.path == "" then
      return false, "missing remote path"
    end
    if spec.path:find("\0", 1, true) then
      return false, "remote path must not contain NUL bytes"
    end
  end
  return true, nil
end

--- Parse either a canonical URI (`rustim-ssh://[user@]host[:port]/path`) or
--- scp-style shorthand (`[user@]host:/path` or `[user@]host#port:/path`).
---
--- Path convention (matching netrw `scp://`):
---   rustim-ssh://box//etc/hosts  -> path = "/etc/hosts" (absolute)
---   rustim-ssh://box/notes.txt   -> path = "notes.txt"  (relative to remote $HOME)
---@param input string
---@return table|nil, string|nil
function M.parse_uri(input)
  if type(input) ~= "string" or input == "" then
    return nil, "empty remote target"
  end

  local authority, path
  if vim.startswith(input, SCHEME) then
    local rest = input:sub(#SCHEME + 1)
    local slash = rest:find("/", 1, true)
    if not slash then
      return nil, "URI missing path separator '/': " .. input
    end
    authority = rest:sub(1, slash - 1)
    path = rest:sub(slash + 1)
  else
    -- Shorthand: [user@]host:/path or [user@][::1]:port:/path or [user@]host#port:/path
    -- Split on the first `:` that is not inside `[...]` IPv6 brackets.
    local colon
    if input:find("%[") then
      local close_bracket = input:find("%]")
      if close_bracket then
        colon = input:find(":", close_bracket + 1, true)
      end
    end
    if not colon then
      colon = input:find(":", 1, true)
    end
    if not colon then
      return nil, "expected 'host:/path' or 'rustim-ssh://host//path': " .. input
    end
    authority = input:sub(1, colon - 1)
    path = input:sub(colon + 1)
    -- Support [user@]host:port:/path (and [user@][::1]:port:/path) shorthand
    local port_str, rest_path = path:match("^(%d+):(.+)$")
    if port_str and not authority:find("#", 1, true) then
      authority = authority .. ":" .. port_str
      path = rest_path
    end
    -- Support host#port:/path shorthand
    local hash_host, hash_port = authority:match("^(.-)#(%d+)$")
    if hash_host then
      authority = hash_host .. ":" .. hash_port
    end
  end

  local user, hostport = authority:match("^([^@]+)@(.+)$")
  if not hostport then
    hostport = authority
  end

  local host, port
  if hostport:sub(1, 1) == "[" then
    -- Bracketed IPv6 literal, optionally followed by :port
    local h, p = hostport:match("^(%[[^%]]+%]):(%d+)$")
    if h then
      host, port = h, tonumber(p)
    else
      host = hostport
    end
  else
    local h, p = hostport:match("^([^:]+):(%d+)$")
    if h then
      host, port = h, tonumber(p)
    else
      host = hostport
    end
  end

  local spec = {
    user = user,
    host = host,
    port = port,
    path = path,
  }
  local ok, err = M.validate_spec(spec)
  if not ok then
    return nil, err
  end
  return spec, nil
end

--- Parse a host-only target for `:RemoteShell` (`[user@]host[:port]`).
---@param input string
---@return table|nil, string|nil
function M.parse_host(input)
  if type(input) ~= "string" or input == "" then
    return nil, "empty remote host"
  end
  local spec, err = M.parse_uri(SCHEME .. input .. "/.")
  if not spec then return nil, err end
  spec.path = nil
  return spec, nil
end

--- Format a validated spec back into a canonical `rustim-ssh://` URI.
---@param spec table
---@return string
function M.format_uri(spec)
  local auth = (spec.user and (spec.user .. "@") or "")
    .. spec.host
    .. (spec.port and (":" .. tostring(spec.port)) or "")
  return SCHEME .. auth .. "/" .. (spec.path or "")
end

--------------------------------------------------------------------------------
-- 3. Local private directories & SSH invocation helpers
--------------------------------------------------------------------------------

local function ensure_private_dir(dir)
  vim.fn.mkdir(dir, "p", tonumber("700", 8))
  pcall(vim.uv.fs_chmod, dir, tonumber("700", 8))
  return dir
end

--- Private 0700 directory for temporary local mirrors of remote files.
function M.mirror_dir()
  local base = vim.fn.stdpath("run")
  if not base or base == "" then
    base = vim.fn.stdpath("state")
  end
  return ensure_private_dir(base .. "/rustim-remote")
end

local cached_control_dir = nil

--- Verify a directory is a real directory (not a symlink), owned by our UID,
--- and has mode 0700. Prevents `/tmp` pre-creation / symlink attacks.
local function ensure_owned_0700_dir(dir)
  local st = vim.uv.fs_lstat(dir)
  if not st then
    local ok = vim.uv.fs_mkdir(dir, tonumber("700", 8))
    if not ok then return false end
    st = vim.uv.fs_lstat(dir)
  end
  if not st or st.type ~= "directory" then return false end
  if vim.uv.getuid and st.uid and st.uid ~= vim.uv.getuid() then return false end
  pcall(vim.uv.fs_chmod, dir, tonumber("700", 8))
  st = vim.uv.fs_lstat(dir)
  if not st or st.type ~= "directory" then return false end
  if bit.band(st.mode or 0, tonumber("777", 8)) ~= tonumber("700", 8) then return false end
  return true
end

--- Private 0700 directory for SSH ControlMaster sockets.
--- OpenSSH limits `sun_path` to 104 bytes on macOS/BSD and appends a 17-byte
--- temp suffix to `%C` (40 hex chars) in `mux.c`, leaving at most 46 bytes for
--- the directory path. If `stdpath("run")/rustim-ssh` is too long, fall back to
--- a short, UID-owned 0700 directory under `/tmp`.
function M.control_dir()
  local base = vim.fn.stdpath("run")
  if not base or base == "" then
    base = vim.fn.stdpath("state")
  end
  local cand = base .. "/rustim-ssh"
  -- 46 + 1 ('/') + 40 (%C) + 17 (OpenSSH mux.c suffix) = 104 bytes
  if #cand <= 46 then
    return ensure_private_dir(cand)
  end
  if cached_control_dir and ensure_owned_0700_dir(cached_control_dir) then
    return cached_control_dir
  end
  local uid = vim.uv.getuid and tostring(vim.uv.getuid()) or tostring(vim.fn.getpid())
  local short_dir = "/tmp/rs-" .. uid
  if ensure_owned_0700_dir(short_dir) then
    cached_control_dir = short_dir
    return short_dir
  end
  -- If /tmp/rs-<uid> was pre-created by another user or wrong type, allocate a
  -- fresh private 0700 directory via mkdtemp (14 bytes).
  local mk = vim.uv.fs_mkdtemp("/tmp/rs-XXXXXX")
  if mk and ensure_owned_0700_dir(mk) then
    cached_control_dir = mk
    return mk
  end
  return ensure_private_dir(cand)
end

--- Resolve the SSH binary (overridable for tests via `vim.g.rustim_ssh` or `$RUSTIM_SSH`).
function M.ssh_bin()
  if type(vim.g.rustim_ssh) == "string" and vim.g.rustim_ssh ~= "" then
    return vim.g.rustim_ssh
  end
  if type(vim.env.RUSTIM_SSH) == "string" and vim.env.RUSTIM_SSH ~= "" then
    return vim.env.RUSTIM_SSH
  end
  return "ssh"
end

local function ssh_target(spec)
  return (spec.user and (spec.user .. "@") or "") .. spec.host
end

--- Build the SSH argv up to and including `-- [user@]host`.
local function ssh_prefix_args(spec, opts)
  opts = opts or {}
  local args = { M.ssh_bin() }
  if opts.tty then
    args[#args + 1] = "-t"
  else
    args[#args + 1] = "-T"
  end
  if opts.control ~= false and not vim.g.rustim_ssh_no_control then
    args[#args + 1] = "-o"
    args[#args + 1] = "ControlMaster=auto"
    args[#args + 1] = "-o"
    args[#args + 1] = "ControlPath=" .. M.control_dir() .. "/%C"
    args[#args + 1] = "-o"
    args[#args + 1] = "ControlPersist=10m"
  end
  if opts.batch then
    args[#args + 1] = "-o"
    args[#args + 1] = "BatchMode=yes"
  end
  if spec.port then
    args[#args + 1] = "-p"
    args[#args + 1] = tostring(spec.port)
  end
  args[#args + 1] = "--"
  args[#args + 1] = ssh_target(spec)
  return args
end

--- Execute a POSIX `/bin/sh` script on the remote host with optional raw payload
--- bytes appended directly after the script on stdin.
---
--- Why `dd bs=1 count=NNN`:
---   1. Zero user data appears in SSH argv (safe against fish/csh/tcsh login
---      shells and CVE-2023-51385 ProxyCommand `%h` injection).
---   2. `dd bs=1 count=NNN` reads *exactly* the script bytes from fd 0 without
---      over-reading into shell stdio buffers (a known hazard with `dash` and
---      `busybox sh -s`), leaving fd 0 at byte 0 of `payload`.
local function run_remote_script(spec, script, payload, opts)
  local ok, err = M.validate_spec(spec)
  if not ok then
    return { code = -1, stdout = "", stderr = err }
  end
  local script_bytes = script
  if script_bytes:sub(-1) ~= "\n" then
    script_bytes = script_bytes .. "\n"
  end
  local bootstrap = string.format(
    "exec /bin/sh -c 's=$(dd bs=1 count=%d 2>/dev/null); eval \"$s\"'",
    #script_bytes
  )
  local cmd = ssh_prefix_args(spec, opts)
  cmd[#cmd + 1] = bootstrap
  local stdin_data = payload and (script_bytes .. payload) or script_bytes
  local res = vim.system(cmd, { stdin = stdin_data, text = false }):wait()
  return {
    code = res.code or -1,
    stdout = res.stdout or "",
    stderr = res.stderr or "",
  }
end

--------------------------------------------------------------------------------
-- 4. Remote read, write, elevation (sudo / su / root-login), and dir listing
--------------------------------------------------------------------------------

local function host_cache_key(spec)
  return string.format("%s@%s:%s", spec.user or "", spec.host or "", tostring(spec.port or ""))
end

--- Clear all in-memory elevation passwords.
function M.forget_credentials()
  priv_cache = {}
end

local function get_priv_password(spec, route, opts)
  if opts and opts.password ~= nil then
    return opts.password
  end
  local key = host_cache_key(spec)
  local now = vim.uv.now()
  local cached = priv_cache[key]
  if cached and (now - cached.ts) < PRIV_TTL_MS then
    return cached.pw
  end
  local pw = vim.fn.inputsecret(string.format("Remote %s password for %s: ", route, spec.host))
  if not pw or pw == "" then
    return nil
  end
  priv_cache[key] = { pw = pw, ts = now }
  return pw
end

local function invalidate_priv_password(spec)
  priv_cache[host_cache_key(spec)] = nil
end

--- Detect which privilege-elevation tool exists on the remote host (`"sudo"`, `"su"`, or `nil`).
---@param spec table
---@param opts table|nil
---@return string|nil
function M.detect_elevate_route(spec, opts)
  local script = table.concat({
    'if command -v sudo >/dev/null 2>&1; then',
    '  printf "RUSTIM_ROUTE=sudo\\n"',
    'elif command -v su >/dev/null 2>&1; then',
    '  printf "RUSTIM_ROUTE=su\\n"',
    'else',
    '  printf "RUSTIM_ROUTE=none\\n"',
    'fi',
  }, "\n")
  local res = run_remote_script(spec, script, nil, opts)
  if res.code ~= 0 then return nil end
  local r = (res.stdout or ""):match("RUSTIM_ROUTE=(%a+)")
  if r == "sudo" or r == "su" then return r end
  return nil
end

--- Shared POSIX `/bin/sh` body for reading a remote file.
--- Checks parent directory searchability BEFORE `[ ! -e ]` so an existing file
--- inside an unsearchable directory (e.g. `/etc/sudoers.d` mode 750 root) is
--- NEVER misreported as `[New File]`.
local function build_read_body(qtarget)
  return table.concat({
    "target=" .. qtarget,
    'is_root=0',
    '[ "$(id -u 2>/dev/null)" = "0" ] && is_root=1',
    'printf "RUSTIM_ROOT=%s\\n" "$is_root" >&2',
    'case "$target" in',
    '  */*) dir=${target%/*}; [ -z "$dir" ] && dir=/ ;;',
    '  *) dir=. ;;',
    "esac",
    -- Check parent chain for unsearchable directories before testing `[ -e ]`.
    'p="$dir"',
    'while :; do',
    '  if [ -d "$p" ] && [ ! -x "$p" ]; then',
    '    printf "RUSTIM_META=UNREADABLE\\n" >&2',
    "    exit 22",
    "  fi",
    '  [ "$p" = "/" ] || [ "$p" = "." ] && break',
    '  case "$p" in',
    '    */*) up=${p%/*}; [ -z "$up" ] && up=/ ;;',
    '    *) up=. ;;',
    "  esac",
    '  [ "$up" = "$p" ] && break',
    '  p="$up"',
    "done",
    'if [ -d "$target" ]; then',
    '  printf "RUSTIM_META=DIR\\n" >&2',
    "  exit 21",
    "fi",
    'if [ ! -e "$target" ] && [ ! -L "$target" ]; then',
    '  printf "RUSTIM_META=NEW\\n" >&2',
    "  exit 0",
    "fi",
    'if [ ! -r "$target" ]; then',
    '  printf "RUSTIM_META=UNREADABLE\\n" >&2',
    "  exit 22",
    "fi",
    'meta=$(cksum < "$target" 2>/dev/null) || { printf "RUSTIM_META=ERR_CKSUM\\n" >&2; exit 23; }',
    'set -- $meta',
    'printf "RUSTIM_META=OK %s %s\\n" "$1" "$2" >&2',
    'exec cat -- "$target"',
  }, "\n")
end

local function parse_read_result(spec, res)
  local stderr = res.stderr or ""
  local is_root = stderr:find("RUSTIM_ROOT=1", 1, true) ~= nil
  if res.code == 21 or stderr:find("RUSTIM_META=DIR", 1, true) then
    return { ok = false, code = 21, is_dir = true, is_root = is_root, err = "Remote path is a directory: " .. spec.path }
  end
  if res.code == 22 or stderr:find("RUSTIM_META=UNREADABLE", 1, true) then
    return { ok = false, code = 22, eacces = true, is_root = is_root, err = "Permission denied reading remote path: " .. spec.path }
  end
  if res.code ~= 0 then
    local msg = stderr:gsub("%s+$", "")
    if msg == "" then msg = "ssh exited with code " .. tostring(res.code) end
    return { ok = false, code = res.code, is_root = is_root, err = msg }
  end
  if stderr:find("RUSTIM_META=NEW", 1, true) then
    return { ok = true, exists = false, data = "", cksum = nil, is_root = is_root }
  end
  local crc, bytes = stderr:match("RUSTIM_META=OK (%d+) (%d+)")
  if not crc then
    return { ok = false, code = -1, is_root = is_root, err = "missing RUSTIM_META header from remote read" }
  end
  local cksum = crc .. " " .. bytes
  local local_cksum = M.posix_cksum(res.stdout)
  if local_cksum ~= cksum then
    return {
      ok = false,
      code = 24,
      is_root = is_root,
      err = string.format("remote read integrity mismatch (expected %s, got %s)", cksum, local_cksum),
    }
  end
  return { ok = true, exists = true, data = res.stdout, cksum = cksum, is_root = is_root }
end

--- Read a remote file over SSH.
--- Returns `{ ok = true, exists = bool, data = string, cksum = string|nil, is_root = bool }`
--- or `{ ok = false, code = int, err = string, is_dir = bool|nil, eacces = bool|nil }`.
---@param spec table
---@param opts table|nil
---@return table
function M.read_remote(spec, opts)
  local script = build_read_body(M.sh_quote(spec.path))
  local res = run_remote_script(spec, script, nil, opts)
  return parse_read_result(spec, res)
end

--- Read a root-only remote file via `sudo -S` or `su root -c`.
--- Stages `read.sh` in a private 0700 dir so no user data enters argv, passes
--- the password only on stdin, and always removes the staging dir afterward.
---@param spec table
---@param route string  `"sudo"` or `"su"`
---@param opts table|nil
---@return table
function M.read_remote_elevated(spec, route, opts)
  opts = opts or {}
  local pw = get_priv_password(spec, route, opts)
  if not pw then
    return { ok = false, code = -1, err = route .. " password cancelled" }
  end
  local read_body = build_read_body(M.sh_quote(spec.path))
  local expected = M.posix_cksum(read_body)

  -- Step 1: stage read.sh in a private 0700 directory.
  local stage_script = table.concat({
    "expected=" .. M.sh_quote(expected),
    'old_umask=$(umask); umask 077',
    'i=0; sdir=""',
    'tmpbase=${TMPDIR:-/tmp}; tmpbase=${tmpbase%/}; [ -z "$tmpbase" ] && tmpbase=/',
    'while [ "$i" -lt 64 ]; do',
    '  cand="$tmpbase/.rustim.priv.$$.$i"',
    '  if mkdir "$cand" 2>/dev/null; then sdir=$cand; break; fi',
    '  i=$((i + 1))',
    "done",
    'umask "$old_umask"',
    '[ -n "$sdir" ] || { printf "RUSTIM_ERR=NO_TMP\\n" >&2; exit 46; }',
    'cat > "$sdir/read.sh" || { rm -rf -- "$sdir"; exit 41; }',
    'actual_raw=$(cksum < "$sdir/read.sh" 2>/dev/null) || { rm -rf -- "$sdir"; exit 42; }',
    'set -- $actual_raw; [ "$1 $2" = "$expected" ] || { rm -rf -- "$sdir"; exit 42; }',
    'printf "RUSTIM_STAGE=%s\\n" "$sdir" >&2',
  }, "\n")
  local stage = run_remote_script(spec, stage_script, read_body, opts)
  if stage.code ~= 0 then
    return { ok = false, code = stage.code, err = route .. " read stage failed: " .. (stage.stderr or "") }
  end
  local sdir = (stage.stderr or ""):match("RUSTIM_STAGE=([^\r\n]+)")
  if not sdir then
    return { ok = false, code = -1, err = "missing RUSTIM_STAGE path" }
  end

  -- Step 2: run read.sh via sudo -S or su root -c, passing ONLY password on stdin.
  local exec_line = route == "sudo"
    and 'sudo -S -p "" /bin/sh "$sdir/read.sh"'
    or  ('su root -c ' .. M.sh_quote('/bin/sh ' .. M.sh_quote(sdir .. '/read.sh')))
  local run_script = table.concat({
    "sdir=" .. M.sh_quote(sdir),
    'trap \'rm -rf -- "$sdir"\' EXIT HUP INT TERM',
    exec_line,
  }, "\n")
  local res = run_remote_script(spec, run_script, pw .. "\n", opts)
  if res.code ~= 0 and (res.stderr or ""):lower():find("sorry") then
    invalidate_priv_password(spec)
  end
  return parse_read_result(spec, res)
end

--- Write raw bytes to a remote file safely over SSH.
---
--- Options:
---   - `base_cksum` (string|nil): cksum recorded at read time (for conflict check)
---   - `existed_at_read` (boolean): whether the file existed when opened
---   - `force` (boolean): bypass conflict check (`:w!`)
---   - `chmod` (string|nil): optional octal mode (e.g. "755") applied after commit
---
--- Returns `{ ok = true, cksum = string }` or `{ ok = false, code = int, conflict = bool|nil, err = string }`.
---@param spec table
---@param data string
---@param opts table|nil
---@return table
function M.write_remote(spec, data, opts)
  opts = opts or {}
  local expected = M.posix_cksum(data)
  local qtarget = M.sh_quote(spec.path)
  local qexpected = M.sh_quote(expected)
  local qbase = M.sh_quote(opts.base_cksum or "")
  local existed = opts.existed_at_read and "1" or "0"
  local force = opts.force and "1" or "0"
  local chmod_line = ""
  if type(opts.chmod) == "string" and opts.chmod:match("^[0-7][0-7][0-7][0-7]?$") then
    chmod_line = 'chmod ' .. opts.chmod .. ' -- "$target" || exit 47'
  end

  local script = table.concat({
    "target=" .. qtarget,
    "expected=" .. qexpected,
    "base_cksum=" .. qbase,
    "existed=" .. existed,
    "force=" .. force,
    -- Resolve parent directory in pure POSIX sh (handles paths with newlines too).
    'case "$target" in',
    '  */*) dir=${target%/*}; [ -z "$dir" ] && dir=/ ;;',
    '  *) dir=. ;;',
    "esac",
    'if [ ! -d "$dir" ]; then',
    '  printf "RUSTIM_ERR=NO_PARENT\\n" >&2',
    "  exit 43",
    "fi",
    'if [ -d "$target" ]; then',
    '  printf "RUSTIM_ERR=IS_DIR\\n" >&2',
    "  exit 45",
    "fi",
    -- Create a private temp file using POSIX `set -C` (noclobber / O_EXCL),
    -- because `mktemp` is not guaranteed by POSIX. Fall back to ${TMPDIR:-/tmp}
    -- if the target directory is not writable (e.g., writable file in /etc).
    'tmp=""',
    'cleanup() { [ -n "$tmp" ] && rm -f -- "$tmp"; }',
    "trap cleanup EXIT HUP INT TERM",
    'make_tmp() {',
    '  d=${1%/}; [ -z "$d" ] && d=/',
    '  i=0',
    '  old_umask=$(umask)',
    '  umask 077',
    '  while [ "$i" -lt 64 ]; do',
    '    cand="$d/.rustim.tmp.$$.$i"',
    '    if (set -C; : > "$cand") 2>/dev/null; then',
    '      tmp=$cand',
    '      umask "$old_umask"',
    '      return 0',
    '    fi',
    '    i=$((i + 1))',
    '  done',
    '  umask "$old_umask"',
    '  return 1',
    '}',
    'if ! make_tmp "$dir"; then',
    '  if ! make_tmp "${TMPDIR:-/tmp}"; then',
    '    printf "RUSTIM_ERR=NO_TMP\\n" >&2',
    "    exit 46",
    "  fi",
    "fi",
    -- Stream the raw file payload from stdin into the temp file and verify
    -- POSIX cksum + byte count BEFORE touching the target.
    'cat > "$tmp" || { printf "RUSTIM_ERR=WRITE_TMP\\n" >&2; exit 41; }',
    'actual_raw=$(cksum < "$tmp" 2>/dev/null) || { printf "RUSTIM_ERR=CKSUM\\n" >&2; exit 42; }',
    'set -- $actual_raw',
    'actual="$1 $2"',
    'if [ "$actual" != "$expected" ]; then',
    '  printf "RUSTIM_ERR=CHECKSUM expected=%s actual=%s\\n" "$expected" "$actual" >&2',
    "  exit 42",
    "fi",
    -- Conflict detection (skipped only when `:w!` sets force=1).
    'if [ "$force" != "1" ]; then',
    '  if [ -e "$target" ]; then',
    '    if [ "$existed" != "1" ]; then',
    '      printf "RUSTIM_ERR=CONFLICT_CREATED\\n" >&2',
    "      exit 44",
    "    fi",
    '    cur_raw=$(cksum < "$target" 2>/dev/null) || { printf "RUSTIM_ERR=UNREADABLE\\n" >&2; exit 44; }',
    '    set -- $cur_raw',
    '    cur="$1 $2"',
    '    if [ "$cur" != "$base_cksum" ]; then',
    '      printf "RUSTIM_ERR=CONFLICT_CHANGED\\n" >&2',
    "      exit 44",
    "    fi",
    "  fi",
    "fi",
    -- Commit via copy-over: preserves mode, owner, ACLs, xattrs, hardlinks,
    -- and updates through symlinks cleanly (like Vim's backupcopy=yes).
    'if [ -e "$target" ] && [ ! -w "$target" ]; then',
    '  printf "RUSTIM_ERR=EACCES\\n" >&2',
    "  exit 49",
    "fi",
    'if [ ! -e "$target" ] && [ ! -w "$dir" ]; then',
    '  printf "RUSTIM_ERR=EACCES\\n" >&2',
    "  exit 49",
    "fi",
    'cat -- "$tmp" > "$target" || { printf "RUSTIM_ERR=COMMIT\\n" >&2; exit 48; }',
    chmod_line,
    'printf "RUSTIM_META=OK %s\\n" "$actual" >&2',
  }, "\n")

  local res = run_remote_script(spec, script, data, opts)
  local stderr = res.stderr or ""
  if res.code == 49 or stderr:find("RUSTIM_ERR=EACCES", 1, true) then
    return {
      ok = false,
      code = 49,
      eacces = true,
      err = "Permission denied writing remote file (use :RemoteWriteSudo to commit via sudo)",
    }
  end
  if res.code == 44 or stderr:find("RUSTIM_ERR=CONFLICT", 1, true) then
    return {
      ok = false,
      code = 44,
      conflict = true,
      err = "Remote file changed since it was read (use :w! to overwrite)",
    }
  end
  if res.code == 42 or stderr:find("RUSTIM_ERR=CHECKSUM", 1, true) then
    return {
      ok = false,
      code = 42,
      err = "Transfer verification failed (checksum mismatch); remote file left untouched",
    }
  end
  if res.code == 43 or stderr:find("RUSTIM_ERR=NO_PARENT", 1, true) then
    return {
      ok = false,
      code = 43,
      err = "Remote parent directory does not exist",
    }
  end
  if res.code ~= 0 then
    local msg = stderr:gsub("%s+$", "")
    if msg == "" then msg = "ssh write exited with code " .. tostring(res.code) end
    return { ok = false, code = res.code, err = msg }
  end
  return { ok = true, cksum = expected }
end

--- Unified elevated write via `sudo -S` or `su root -c` for root-owned remote
--- files (e.g. `/etc/*`). Zero remote software required.
--- Stages payload + `commit.sh` in a private 0700 dir (no user data in argv),
--- re-verifies cksum AND conflict check as root before copy-over commit, and
--- always cleans up the staging dir.
---@param spec table
---@param data string
---@param route string  `"sudo"` or `"su"`
---@param opts table|nil  `{ password?, base_cksum?, existed_at_read?, force? }`
---@return table
function M.write_remote_elevated(spec, data, route, opts)
  opts = opts or {}
  local pw = get_priv_password(spec, route, opts)
  if not pw then
    return { ok = false, code = -1, err = route .. " password cancelled" }
  end
  local expected = M.posix_cksum(data)
  local qtarget = M.sh_quote(spec.path)
  local qexpected = M.sh_quote(expected)
  local qbase = M.sh_quote(opts.base_cksum or "")
  local existed = opts.existed_at_read and "1" or "0"
  local force = opts.force and "1" or "0"

  -- Step 1: stage raw bytes into a private 0700 directory owned by the SSH user.
  local stage_script = table.concat({
    "expected=" .. qexpected,
    'old_umask=$(umask); umask 077',
    'i=0; sdir=""',
    'tmpbase=${TMPDIR:-/tmp}; tmpbase=${tmpbase%/}; [ -z "$tmpbase" ] && tmpbase=/',
    'while [ "$i" -lt 64 ]; do',
    '  cand="$tmpbase/.rustim.priv.$$.$i"',
    '  if mkdir "$cand" 2>/dev/null; then sdir=$cand; break; fi',
    '  i=$((i + 1))',
    "done",
    'umask "$old_umask"',
    '[ -n "$sdir" ] || { printf "RUSTIM_ERR=NO_TMP\\n" >&2; exit 46; }',
    'tmp="$sdir/payload"',
    'cat > "$tmp" || { rm -rf -- "$sdir"; printf "RUSTIM_ERR=WRITE_TMP\\n" >&2; exit 41; }',
    'actual_raw=$(cksum < "$tmp" 2>/dev/null) || { rm -rf -- "$sdir"; exit 42; }',
    'set -- $actual_raw; actual="$1 $2"',
    'if [ "$actual" != "$expected" ]; then rm -rf -- "$sdir"; printf "RUSTIM_ERR=CHECKSUM\\n" >&2; exit 42; fi',
    'printf "RUSTIM_STAGE=%s\\n" "$sdir" >&2',
  }, "\n")

  local stage = run_remote_script(spec, stage_script, data, opts)
  if stage.code ~= 0 then
    return { ok = false, code = stage.code, err = route .. " stage failed: " .. (stage.stderr or "") }
  end
  local sdir = (stage.stderr or ""):match("RUSTIM_STAGE=([^\r\n]+)")
  if not sdir then
    return { ok = false, code = -1, err = "missing RUSTIM_STAGE path" }
  end

  -- Step 2: write commit.sh inside sdir and run it under sudo -S or su root -c.
  local commit_body = table.concat({
    "tmp=" .. M.sh_quote(sdir .. "/payload"),
    "target=" .. qtarget,
    "expected=" .. qexpected,
    "base=" .. qbase,
    "existed=" .. existed,
    "force=" .. force,
    'case "$target" in',
    '  */*) dir=${target%/*}; [ -z "$dir" ] && dir=/ ;;',
    '  *) dir=. ;;',
    "esac",
    '[ -d "$dir" ] || { printf "RUSTIM_ERR=NO_PARENT\\n" >&2; exit 43; }',
    'actual_raw=$(cksum < "$tmp" 2>/dev/null) || exit 42',
    'set -- $actual_raw; [ "$1 $2" = "$expected" ] || exit 42',
    'if [ "$force" != "1" ]; then',
    '  if [ -e "$target" ]; then',
    '    [ "$existed" = "1" ] || { printf "RUSTIM_ERR=CONFLICT_CREATED\\n" >&2; exit 44; }',
    '    cur_raw=$(cksum < "$target" 2>/dev/null) || exit 44',
    '    set -- $cur_raw; [ "$1 $2" = "$base" ] || { printf "RUSTIM_ERR=CONFLICT_CHANGED\\n" >&2; exit 44; }',
    '  fi',
    'fi',
    'cat -- "$tmp" > "$target"',
  }, "\n")

  local exec_line = route == "sudo"
    and 'sudo -S -p "" /bin/sh "$sdir/commit.sh"'
    or  ('su root -c ' .. M.sh_quote('/bin/sh ' .. M.sh_quote(sdir .. '/commit.sh')))
  local commit_script = table.concat({
    "sdir=" .. M.sh_quote(sdir),
    'trap \'rm -rf -- "$sdir"\' EXIT HUP INT TERM',
    'command -v ' .. route .. ' >/dev/null 2>&1 || { printf "RUSTIM_ERR=NO_ELEV\\n" >&2; exit 50; }',
    "cat > \"$sdir/commit.sh\" <<'__RUSTIM_COMMIT__'",
    commit_body,
    "__RUSTIM_COMMIT__",
    exec_line,
  }, "\n")

  local commit = run_remote_script(spec, commit_script, pw .. "\n", opts)
  if commit.code ~= 0 then
    local msg = (commit.stderr or ""):gsub("%s+$", "")
    if msg:lower():find("sorry") then
      invalidate_priv_password(spec)
    end
    if commit.code == 44 or msg:find("RUSTIM_ERR=CONFLICT", 1, true) then
      return {
        ok = false,
        code = 44,
        conflict = true,
        err = "Remote file changed since it was read (use :w! to overwrite)",
      }
    end
    if commit.code == 43 or msg:find("RUSTIM_ERR=NO_PARENT", 1, true) then
      return { ok = false, code = 43, err = "Remote parent directory does not exist" }
    end
    if commit.code == 50 or msg:find("RUSTIM_ERR=NO_ELEV", 1, true) then
      msg = route .. " is not installed on remote host (connect as root via `rustim ssh root@" .. spec.host .. "`)"
    elseif msg == "" then
      msg = route .. " commit failed (exit " .. tostring(commit.code) .. ")"
    end
    return { ok = false, code = commit.code, err = msg }
  end
  return { ok = true, cksum = expected }
end

--- Convenience wrapper for direct sudo write callers/tests.
function M.write_remote_sudo(spec, data, opts)
  return M.write_remote_elevated(spec, data, "sudo", opts)
end

--- List entries in a remote directory using pure POSIX `/bin/sh`.
--- Returns `{ ok = true, dir = resolved_dir, entries = { { name, is_dir }, ... } }`.
---@param spec table
---@param opts table|nil
---@return table
function M.list_dir(spec, opts)
  local qdir = M.sh_quote(spec.path or ".")
  local script = table.concat({
    "dir=" .. qdir,
    'cd -- "$dir" 2>/dev/null || { printf "RUSTIM_ERR=NO_DIR\\n" >&2; exit 31; }',
    'pwd -P',
    'printf "\\0"',
    'for f in .* *; do',
    '  case "$f" in .|..) continue ;; esac',
    '  [ -e "$f" ] || [ -L "$f" ] || continue',
    '  if [ -d "$f" ]; then',
    '    printf "D%s\\0" "$f"',
    '  else',
    '    printf "F%s\\0" "$f"',
    '  fi',
    "done",
  }, "\n")

  local res = run_remote_script(spec, script, nil, opts)
  if res.code ~= 0 then
    local msg = (res.stderr or ""):gsub("%s+$", "")
    if msg == "" then msg = "failed to list remote directory" end
    return { ok = false, code = res.code, err = msg }
  end
  local parts = vim.split(res.stdout, "\0", { plain = true })
  local resolved_dir = (parts[1] or ""):gsub("\n$", "")
  local dirs, files = {}, {}
  for i = 2, #parts do
    local item = parts[i]
    if item ~= "" then
      local kind, name = item:sub(1, 1), item:sub(2)
      if kind == "D" then
        dirs[#dirs + 1] = { name = name, is_dir = true }
      elseif kind == "F" then
        files[#files + 1] = { name = name, is_dir = false }
      end
    end
  end
  table.sort(dirs, function(a, b) return a.name < b.name end)
  table.sort(files, function(a, b) return a.name < b.name end)
  local entries = {}
  for _, d in ipairs(dirs) do entries[#entries + 1] = d end
  for _, f in ipairs(files) do entries[#entries + 1] = f end
  return { ok = true, dir = resolved_dir, entries = entries }
end

--------------------------------------------------------------------------------
-- 5. Neovim buffer integration (BufReadCmd / BufWriteCmd with private mirror)
--------------------------------------------------------------------------------

local mirror_seq = 0
local function new_mirror_path()
  mirror_seq = mirror_seq + 1
  return string.format("%s/buf-%d-%d.tmp", M.mirror_dir(), vim.fn.getpid(), mirror_seq)
end

local function write_private_file(path, data)
  local fd, err = vim.uv.fs_open(path, "w", tonumber("600", 8))
  if not fd then return false, err end
  local ok_w, werr = vim.uv.fs_write(fd, data, 0)
  vim.uv.fs_close(fd)
  pcall(vim.uv.fs_chmod, path, tonumber("600", 8))
  if not ok_w then return false, werr end
  return true, nil
end

local function read_all_bytes(path)
  local fd, err = vim.uv.fs_open(path, "r", tonumber("600", 8))
  if not fd then return nil, err end
  local stat = vim.uv.fs_fstat(fd)
  local size = stat and stat.size or 0
  local data = size > 0 and vim.uv.fs_read(fd, size, 0) or ""
  vim.uv.fs_close(fd)
  return data, nil
end

local function ask_typed_yes(prompt)
  local ans = vim.fn.input(prompt)
  if type(ans) ~= "string" then return false end
  return vim.trim(ans):lower() == "yes"
end

local function on_buf_read(ev)
  local bufnr = ev.buf
  local uri = ev.match
  local spec, err = M.parse_uri(uri)
  if not spec then
    vim.notify("rustim remote: " .. err, vim.log.levels.ERROR)
    return
  end

  local route = "user"
  local res = M.read_remote(spec)
  if res.ok and res.is_root then
    route = "root-login"
  elseif not res.ok and res.eacces then
    -- File is unreadable or parent directory is unsearchable: offer elevation
    -- via sudo/su, NEVER silently open as an editable empty "[New File]".
    local elev = M.detect_elevate_route(spec)
    if elev and ask_typed_yes(string.format("Open %s on %s as root via %s? Type 'yes' to confirm: ", spec.path, spec.host, elev)) then
      res = M.read_remote_elevated(spec, elev)
      if res.ok then
        route = elev
      end
    else
      vim.bo[bufnr].buftype = "nofile"
      vim.bo[bufnr].readonly = true
      vim.bo[bufnr].modifiable = false
      vim.notify("rustim remote read blocked: " .. res.err, vim.log.levels.ERROR)
      return
    end
  end

  if not res.ok then
    if res.is_dir then
      vim.schedule(function() M.browse(spec) end)
      return
    end
    vim.bo[bufnr].buftype = "nofile"
    vim.bo[bufnr].readonly = true
    vim.bo[bufnr].modifiable = false
    vim.notify("rustim remote read failed: " .. res.err, vim.log.levels.ERROR)
    return
  end

  vim.bo[bufnr].buftype = "acwrite"
  vim.bo[bufnr].swapfile = false

  if res.exists then
    local mirror = new_mirror_path()
    local ok_m, merr = write_private_file(mirror, res.data)
    if not ok_m then
      vim.notify("rustim remote: failed to create local mirror: " .. tostring(merr), vim.log.levels.ERROR)
      return
    end
    -- Load via `read ++edit` so Neovim detects fileformat (LF/CRLF), encoding,
    -- BOM, and missing trailing EOL (`noeol`) byte-accurately. For files with
    -- NUL bytes, read with `++bin` and mark `binary=true` so raw bytes are
    -- preserved without UTF-8 conversion.
    local is_bin = res.data:find("\0", 1, true) ~= nil
    local has_noeol = #res.data > 0 and res.data:sub(-1) ~= "\n"
    local read_flags = is_bin and "++edit ++bin" or "++edit"
    local ok_read, read_err = pcall(function()
      vim.api.nvim_buf_call(bufnr, function()
        vim.bo[bufnr].modifiable = true
        if is_bin then vim.bo[bufnr].binary = true end
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {})
        vim.cmd("silent keepalt 0read " .. read_flags .. " " .. vim.fn.fnameescape(mirror))
        -- Remove the single trailing empty line left by `0read` on an empty buffer.
        if vim.api.nvim_buf_line_count(bufnr) > 1 then
          vim.cmd("silent $delete _")
        end
        if has_noeol then
          vim.bo[bufnr].eol = false
          vim.bo[bufnr].fixeol = false
        end
      end)
    end)
    pcall(vim.uv.fs_unlink, mirror)
    if not ok_read then
      vim.notify("rustim remote: failed to load mirror: " .. tostring(read_err), vim.log.levels.ERROR)
      return
    end
  else
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {})
    vim.notify("rustim remote: [New File] " .. spec.host .. ":" .. spec.path, vim.log.levels.INFO)
  end

  buf_meta[bufnr] = {
    spec = spec,
    exists = res.exists,
    cksum = res.cksum,
    route = route,
    root_confirmed = false,
  }
  vim.bo[bufnr].modified = false

  pcall(function() require("config.remote_hosts").record(spec) end)
  pcall(function() require("config.recent").record_remote(spec) end)

  -- Detect filetype for syntax highlighting without invoking untrusted LSPs
  -- (trust.is_trusted returns false for all `rustim-ssh://` URIs).
  local ft = vim.filetype.match({ buf = bufnr, filename = spec.path })
  if ft and ft ~= "" then
    vim.bo[bufnr].filetype = ft
  end
end

local function on_buf_write(ev)
  local bufnr = ev.buf
  local uri = ev.match
  local spec, err = M.parse_uri(uri)
  if not spec then
    vim.notify("rustim remote: " .. err, vim.log.levels.ERROR)
    return
  end

  local mirror = new_mirror_path()
  -- Pre-create with 0600 permissions before writing buffer contents.
  local ok_touch, terr = write_private_file(mirror, "")
  if not ok_touch then
    vim.notify("rustim remote: failed to prepare mirror: " .. tostring(terr), vim.log.levels.ERROR)
    return
  end

  -- `noautocmd` is CRITICAL here: a plain `:write` would fire BufWritePre and
  -- trigger conform/rustfmt inside the mirror directory!
  local ok_dump, dump_err = pcall(function()
    vim.api.nvim_buf_call(bufnr, function()
      vim.cmd("silent noautocmd keepalt write! " .. vim.fn.fnameescape(mirror))
    end)
  end)
  if not ok_dump then
    pcall(vim.uv.fs_unlink, mirror)
    vim.notify("rustim remote: failed to serialize buffer: " .. tostring(dump_err), vim.log.levels.ERROR)
    return
  end

  local data, rerr = read_all_bytes(mirror)
  pcall(vim.uv.fs_unlink, mirror)
  if not data then
    vim.notify("rustim remote: failed to read mirror: " .. tostring(rerr), vim.log.levels.ERROR)
    return
  end

  local meta = buf_meta[bufnr] or { route = "user", root_confirmed = false }
  local route = meta.route or "user"
  local force = vim.v.cmdbang == 1
  local wopts = {
    base_cksum = meta.cksum,
    existed_at_read = meta.exists == true,
    force = force,
  }

  local res
  if route == "user" then
    res = M.write_remote(spec, data, wopts)
    if not res.ok and res.eacces then
      local elev = M.detect_elevate_route(spec)
      if elev then
        route = elev
      end
    end
  end

  -- Deliberate typed confirmation once per buffer for ANY root write
  -- (root-login, sudo, or su) so the user always knows they are editing as root.
  if route ~= "user" then
    if not meta.root_confirmed then
      local prompt = string.format(
        "Write %s on %s as root (%s)? Type 'yes' to confirm: ",
        spec.path, spec.host, route
      )
      if not ask_typed_yes(prompt) then
        vim.notify("rustim remote: root write cancelled", vim.log.levels.WARN)
        return
      end
      meta.root_confirmed = true
    end
    if route == "root-login" then
      res = M.write_remote(spec, data, wopts)
    else
      res = M.write_remote_elevated(spec, data, route, wopts)
    end
  end

  if not res or not res.ok then
    vim.notify("rustim remote write failed: " .. (res and res.err or "unknown error"), vim.log.levels.ERROR)
    return
  end

  buf_meta[bufnr] = {
    spec = spec,
    exists = true,
    cksum = res.cksum,
    route = route,
    root_confirmed = meta.root_confirmed,
  }
  vim.bo[bufnr].modified = false
  pcall(function() require("config.remote_hosts").record(spec) end)
  pcall(function() require("config.recent").record_remote(spec) end)
  local suffix = route == "user" and "" or (" [" .. route .. "]")
  vim.notify(string.format("rustim remote%s: wrote %s:%s (%d bytes)", suffix, spec.host, spec.path, #data))
end

--------------------------------------------------------------------------------
-- 6. Inside-SSH workflow: `:RemoteShell`, `TermRequest` OSC 1337, `redit` helper
--------------------------------------------------------------------------------

local function random_hex(nbytes)
  local raw = vim.uv.random(nbytes)
  local out = {}
  for i = 1, #raw do
    out[i] = string.format("%02x", string.byte(raw, i))
  end
  return table.concat(out)
end

--- Pure POSIX `/bin/sh` script for `redit` on the remote host.
--- Depends ONLY on `printf`, `cd`, `pwd -P`, `uname -n`, and `basename`/`dirname`
--- (implemented via POSIX parameter expansion — zero external tools required!).
function M.redit_script()
  return table.concat({
    "#!/bin/sh",
    "# rustim remote edit trigger (zero remote editor dependencies).",
    "# Sends a nonce- and hostname-authenticated OSC 1337 sequence to local rustim.",
    'if [ -z "${RUSTIM_NONCE:-}" ]; then',
    '  printf "redit: RUSTIM_NONCE is not set (connect via rustim-ssh or :RemoteShell)\\n" >&2',
    "  exit 1",
    "fi",
    'if [ "$#" -lt 1 ]; then',
    '  printf "usage: redit <file> [...]\\n" >&2',
    "  exit 2",
    "fi",
    'host=$(uname -n)',
    'for arg in "$@"; do',
    '  case "$arg" in',
    '    /*) abs=$arg ;;',
    '    *)  abs="$(pwd -P)/$arg" ;;',
    "  esac",
    '  payload="${RUSTIM_NONCE};${host};${abs}"',
    '  if [ -n "${TMUX:-}" ]; then',
    '    printf "\\033Ptmux;\\033\\033]1337;RustimEdit=%s\\007\\033\\\\" "$payload"',
    "  else",
    '    printf "\\033]1337;RustimEdit=%s\\007" "$payload"',
    "  fi",
    "done",
  }, "\n") .. "\n"
end

--- One-line POSIX shell function users can paste into any remote shell without
--- installing any file on the remote machine.
function M.redit_oneliner()
  return 'redit() { h=$(uname -n); for a in "$@"; do case "$a" in /*) p=$a;; *) p="$(pwd -P)/$a";; esac; printf "\\033]1337;RustimEdit=%s;%s;%s\\007" "$RUSTIM_NONCE" "$h" "$p"; done; }'
end

--- Register a terminal buffer as an active remote shell (also used by tests).
---@param bufnr integer
---@param spec table
---@param nonce string
---@param remote_host string|nil
function M._register_shell(bufnr, spec, nonce, remote_host)
  active_shells[bufnr] = {
    spec = spec,
    nonce = nonce,
    remote_host = remote_host,
    req_times = {},
  }
end

--- Handle a `TermRequest` OSC sequence from a terminal buffer.
--- Returns `(handled, action_or_reason)` so both Neovim and tests can inspect it.
---@param bufnr integer
---@param seq string
---@param opts table|nil  `{ now_ms = number, open_fn = function(uri) }` for testing
---@return boolean, string
function M.handle_osc(bufnr, seq, opts)
  opts = opts or {}
  local shell = active_shells[bufnr]
  if not shell then
    return false, "unregistered_buffer"
  end
  if type(seq) ~= "string" or #seq > MAX_OSC_LEN then
    return false, "too_long"
  end

  -- 1. Handshake: capture the remote `uname -n` ONCE at connect time.
  -- Note: never put literal `\000` inside a LuaJIT `[...]` character class
  -- (throws 'malformed pattern'); check control chars separately using `%z`.
  local h_nonce, h_host = seq:match("^\27%]1337;RustimHello=([0-9a-f]+);(.+)$")
  if h_nonce then
    if h_nonce ~= shell.nonce then
      return false, "bad_nonce"
    end
    if h_host:find("[%z\1-\31\127]") then
      return false, "control_char"
    end
    if shell.remote_host ~= nil then
      return false, "already_bound"
    end
    shell.remote_host = h_host
    return true, "hello:" .. h_host
  end

  -- 2. Live remote cwd update: RustimCwd=<nonce>;<uname -n>;<cwd>
  local c_nonce, c_host, c_dir = seq:match("^\27%]1337;RustimCwd=([0-9a-f]+);([^;]+);(.+)$")
  if c_nonce then
    if c_nonce ~= shell.nonce then return false, "bad_nonce" end
    if not shell.remote_host or c_host ~= shell.remote_host then return false, "host_mismatch" end
    if c_host:find("[%z\1-\31\127]") or c_dir:find("[%z\1-\31\127]") then return false, "control_char" end
    shell.remote_cwd = c_dir
    return true, "cwd:" .. c_dir
  end

  -- 3. Edit request: RustimEdit=<nonce>;<uname -n>;<abs path>
  local nonce, rhost, rpath = seq:match("^\27%]1337;RustimEdit=([0-9a-f]+);([^;]+);(.+)$")
  if not nonce then
    return false, "not_rustim_osc"
  end
  if nonce ~= shell.nonce then
    return false, "bad_nonce"
  end
  if not shell.remote_host or rhost ~= shell.remote_host then
    return false, "host_mismatch"
  end
  -- Reject any ASCII control characters (0x00..0x1F, 0x7F) in host or path.
  if rhost:find("[%z\1-\31\127]") or rpath:find("[%z\1-\31\127]") then
    return false, "control_char"
  end

  -- Rate limit to prevent OSC floods from a noisy/hostile remote terminal.
  local now = opts.now_ms or vim.uv.now()
  local recent = {}
  for _, t in ipairs(shell.req_times) do
    if now - t < OSC_RATE_WINDOW_MS then
      recent[#recent + 1] = t
    end
  end
  if #recent >= OSC_RATE_MAX then
    shell.req_times = recent
    return false, "rate_limited"
  end
  recent[#recent + 1] = now
  shell.req_times = recent

  local target_spec = {
    user = shell.spec.user,
    host = shell.spec.host,
    port = shell.spec.port,
    path = rpath,
  }
  local ok, verr = M.validate_spec(target_spec)
  if not ok then
    return false, "invalid_spec:" .. tostring(verr)
  end
  local uri = M.format_uri(target_spec)
  if opts.open_fn then
    opts.open_fn(uri)
  else
    vim.schedule(function()
      vim.cmd("split " .. vim.fn.fnameescape(uri))
    end)
  end
  return true, "open:" .. uri
end

--- Build the zero-file remote shell bootstrap for `:RemoteShell`.
--- Injects `redit()` (and live `RustimCwd` tracking on bash) purely in memory
--- via `/dev/fd/3` (bash/sh/dash) or `-C` (fish), writing ZERO files to disk on
--- the remote machine. Falls back cleanly for shells that disallow fd rcfiles.
---@param nonce string
---@return string
function M._shell_bootstrap(nonce)
  -- Helper function body injected in memory (POSIX sh / bash).
  -- Running `redit` with no arguments opens the current remote directory.
  local fn_body = table.concat({
    'redit() {',
    '  _h=$(uname -n)',
    '  if [ "$#" -eq 0 ]; then set -- "."; fi',
    '  for _a in "$@"; do',
    '    case "$_a" in /*) _p=$_a;; *) _p="$(pwd -P)/$_a";; esac',
    '    _pl="${RUSTIM_NONCE};${_h};${_p}"',
    '    if [ -n "${TMUX:-}" ]; then',
    '      printf "\\033Ptmux;\\033\\033]1337;RustimEdit=%s\\007\\033\\\\" "$_pl"',
    '    else',
    '      printf "\\033]1337;RustimEdit=%s\\007" "$_pl"',
    '    fi',
    '  done',
    '}',
  }, "\n")

  local bash_rc = table.concat({
    -- Mimic bash login-shell startup order so ~/.bash_profile (e.g. Arch skel
    -- PATH/env) is preserved seamlessly, then close fd 3 so it does not leak.
    '[ -r /etc/profile ] && . /etc/profile',
    'if [ -r "$HOME/.bash_profile" ]; then',
    '  . "$HOME/.bash_profile"',
    'elif [ -r "$HOME/.bash_login" ]; then',
    '  . "$HOME/.bash_login"',
    'elif [ -r "$HOME/.profile" ]; then',
    '  . "$HOME/.profile"',
    'elif [ -r "$HOME/.bashrc" ]; then',
    '  . "$HOME/.bashrc"',
    'fi',
    fn_body,
    '__rustim_cwd() { printf "\\033]1337;RustimCwd=%s;%s;%s\\007" "$RUSTIM_NONCE" "$(uname -n)" "$(pwd -P)"; }',
    'PROMPT_COMMAND="__rustim_cwd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"',
    'exec 3<&-',
  }, "\n")

  local fish_init =
    'function redit; set -l h (uname -n); if test (count $argv) -eq 0; set argv "."; end; ' ..
    'for a in $argv; if string match -q "/*" -- $a; set p $a; else; set p (pwd -P)"/"$a; end; ' ..
    'printf "\\033]1337;RustimEdit=%s;%s;%s\\007" "$RUSTIM_NONCE" "$h" "$p"; end; end'

  local sh_rc = table.concat({
    fn_body,
    'exec 3<&-',
  }, "\n")

  local zsh_env = table.concat({
    'if [ -n "$RUSTIM_HAD_ZDOTDIR" ]; then ZDOTDIR=$RUSTIM_ORIG_ZDOTDIR; else unset ZDOTDIR; fi',
    '_rf=${ZDOTDIR:-$HOME}/.zshenv',
    'if [ -r "$_rf" ]; then . "$_rf"; fi',
    'if [ "${ZDOTDIR+1}" = 1 ]; then RUSTIM_ORIG_ZDOTDIR=$ZDOTDIR; RUSTIM_HAD_ZDOTDIR=1; else RUSTIM_ORIG_ZDOTDIR=; RUSTIM_HAD_ZDOTDIR=; fi',
    'ZDOTDIR=$RUSTIM_ZDOT',
    'unset _rf',
  }, "\n")

  local zsh_prof = table.concat({
    'if [ -n "$RUSTIM_HAD_ZDOTDIR" ]; then ZDOTDIR=$RUSTIM_ORIG_ZDOTDIR; else unset ZDOTDIR; fi',
    '_rf=${ZDOTDIR:-$HOME}/.zprofile',
    'if [ -r "$_rf" ]; then . "$_rf"; fi',
    'if [ "${ZDOTDIR+1}" = 1 ]; then RUSTIM_ORIG_ZDOTDIR=$ZDOTDIR; RUSTIM_HAD_ZDOTDIR=1; else RUSTIM_ORIG_ZDOTDIR=; RUSTIM_HAD_ZDOTDIR=; fi',
    'ZDOTDIR=$RUSTIM_ZDOT',
    'unset _rf',
  }, "\n")

  local zsh_rc = table.concat({
    'if [ -n "$RUSTIM_HAD_ZDOTDIR" ]; then ZDOTDIR=$RUSTIM_ORIG_ZDOTDIR; else unset ZDOTDIR; fi',
    '[ -n "$RUSTIM_ZDOT" ] && rm -rf -- "$RUSTIM_ZDOT"',
    'unset RUSTIM_ZDOT RUSTIM_ORIG_ZDOTDIR RUSTIM_HAD_ZDOTDIR',
    '_rf=${ZDOTDIR:-$HOME}/.zshrc',
    'if [ -r "$_rf" ]; then . "$_rf"; fi',
    'unset _rf',
    fn_body,
    '__rustim_cwd() { printf "\\033]1337;RustimCwd=%s;%s;%s\\007" "$RUSTIM_NONCE" "$(uname -n)" "$(pwd -P)"; }',
    'precmd_functions+=(__rustim_cwd)',
  }, "\n")

  local script = table.concat({
    'RUSTIM_NONCE=' .. M.sh_quote(nonce),
    'export RUSTIM_NONCE',
    'printf "\\033]1337;RustimHello=%s;%s\\007" "$RUSTIM_NONCE" "$(uname -n)"',
    'printf "\\033]1337;RustimCwd=%s;%s;%s\\007" "$RUSTIM_NONCE" "$(uname -n)" "$(pwd -P)"',
    'sh_bin="${SHELL:-/bin/sh}"',
    'sh_name="${sh_bin##*/}"',
    'case "$sh_name" in',
    '  bash)',
    '    if ( [ -r /dev/fd/3 ] ) 3</dev/null 2>/dev/null || [ -d /proc/self/fd ]; then',
    '      exec "$sh_bin" --rcfile /dev/fd/3 -i 3<<\'__RUSTIM_RC__\'',
    bash_rc,
    '__RUSTIM_RC__',
    '    fi',
    '    exec "$sh_bin" -l ;;',
    '  zsh)',
    '    _tb=${TMPDIR:-/tmp}; _tb=${_tb%/}; [ -z "$_tb" ] && _tb=/',
    '    _ou=$(umask); umask 077',
    '    _i=0; _zd=""',
    '    while [ "$_i" -lt 64 ]; do',
    '      _c="$_tb/.rustim.zdot.$$.$_i"',
    '      if mkdir "$_c" 2>/dev/null; then _zd=$_c; break; fi',
    '      _i=$((_i + 1))',
    '    done',
    '    umask "$_ou"',
    '    if [ -n "$_zd" ]; then',
    '      RUSTIM_ZDOT=$_zd',
    '      RUSTIM_ORIG_ZDOTDIR=${ZDOTDIR-}',
    '      RUSTIM_HAD_ZDOTDIR=${ZDOTDIR+1}',
    '      export RUSTIM_ZDOT RUSTIM_ORIG_ZDOTDIR RUSTIM_HAD_ZDOTDIR',
    '      cat > "$_zd/.zshenv" <<\'__RUSTIM_ZENV__\'',
    zsh_env,
    '__RUSTIM_ZENV__',
    '      cat > "$_zd/.zprofile" <<\'__RUSTIM_ZPROF__\'',
    zsh_prof,
    '__RUSTIM_ZPROF__',
    '      cat > "$_zd/.zshrc" <<\'__RUSTIM_ZRC__\'',
    zsh_rc,
    '__RUSTIM_ZRC__',
    '      if [ -t 0 ]; then ZDOTDIR="$_zd" exec "$sh_bin" -l -i; else ZDOTDIR="$_zd" exec "$sh_bin" -l -i +Z; fi',
    '    fi',
    '    exec "$sh_bin" -l ;;',
    '  fish)',
    '    exec "$sh_bin" -C ' .. M.sh_quote(fish_init) .. ' ;;',
    '  sh|dash|ash)',
    '    if ( [ -r /dev/fd/3 ] ) 3</dev/null 2>/dev/null || [ -d /proc/self/fd ]; then',
    '      ENV=/dev/fd/3 exec "$sh_bin" -i 3<<\'__RUSTIM_RC__\'',
    sh_rc,
    '__RUSTIM_RC__',
    '    fi',
    '    exec "$sh_bin" -l ;;',
    '  *)',
    '    exec "$sh_bin" -l ;;',
    'esac',
  }, "\n")
  return script
end

--- Encode an arbitrary script as a single-line `printf %b` octal string
--- containing only `[A-Za-z0-9\\]`, so even csh/tcsh/fish login shells pass it
--- verbatim to `/bin/sh -c` without newline or quote errors.
local function encode_printf_octal(s)
  return (s:gsub("([^A-Za-z0-9])", function(c)
    return string.format("\\0%03o", string.byte(c))
  end))
end

--- Open an interactive SSH session inside a Neovim `:terminal` buffer over the
--- shared ControlMaster socket, armed with a random `RUSTIM_NONCE` and zero-file
--- in-memory `redit` injection.
---@param host_arg string
function M.open_shell(host_arg)
  local spec, err = M.parse_host(host_arg)
  if not spec then
    vim.notify("rustim RemoteShell: " .. err, vim.log.levels.ERROR)
    return
  end
  pcall(function() require("config.remote_hosts").record(spec) end)
  local nonce = random_hex(16)
  local script = M._shell_bootstrap(nonce)
  -- Single-line, alphanumeric+backslash-only bootstrap safe across sh/bash/zsh/fish/csh/tcsh.
  local encoded = encode_printf_octal(script)
  local remote_cmd = "exec /bin/sh -c 'eval \"$(printf %b " .. encoded .. ")\"'"
  local cmd = ssh_prefix_args(spec, { tty = true })
  cmd[#cmd + 1] = remote_cmd

  vim.cmd("enew")
  local bufnr = vim.api.nvim_get_current_buf()
  vim.b[bufnr].rustim_remote_shell = true
  M._register_shell(bufnr, spec, nonce, nil)
  vim.fn.termopen(cmd, {
    on_exit = function()
      active_shells[bufnr] = nil
    end,
  })
  vim.cmd("startinsert")
end

--- Parse a browse target (`user@host`, `user@host:port`, `user@host:/dir`,
--- `user@host#port:/dir`, or `rustim-ssh://...`).
---@param input string
---@return table|nil, string|nil
local function parse_browse_target(input)
  if type(input) ~= "string" or input == "" then
    return nil, "empty remote target"
  end
  if vim.startswith(input, SCHEME) then
    return M.parse_uri(input)
  end
  if input:match("^[^:]+:%d+$") or input:match("^%[[^%]]+%]:%d+$") then
    local spec, err = M.parse_host(input)
    if spec then spec.path = "." end
    return spec, err
  end
  if input:find(":", 1, true) and not input:match("^%[[^%]]+%]$") then
    return M.parse_uri(input)
  end
  local spec, err = M.parse_host(input)
  if spec then spec.path = "." end
  return spec, err
end

--- Interactive remote directory picker using `vim.ui.select`.
---@param spec_or_str table|string
function M.browse(spec_or_str)
  local spec, err
  if type(spec_or_str) == "string" then
    spec, err = parse_browse_target(spec_or_str)
  else
    spec = spec_or_str
  end
  if not spec then
    vim.notify("rustim RemoteBrowse: " .. tostring(err), vim.log.levels.ERROR)
    return
  end

  local res = M.list_dir(spec)
  if not res.ok then
    vim.notify("rustim RemoteBrowse: " .. res.err, vim.log.levels.ERROR)
    return
  end

  pcall(function()
    require("config.remote_hosts").record({
      user = spec.user,
      host = spec.host,
      port = spec.port,
      path = res.dir,
    }, { is_dir = true })
  end)

  local items = {}
  if res.dir ~= "/" then
    items[#items + 1] = { label = "../", is_dir = true, path = vim.fs.dirname(res.dir) }
  end
  for _, e in ipairs(res.entries) do
    local full = (res.dir == "/" and "" or res.dir) .. "/" .. e.name
    items[#items + 1] = {
      label = e.is_dir and (e.name .. "/") or e.name,
      is_dir = e.is_dir,
      path = full,
    }
  end

  vim.ui.select(items, {
    prompt = string.format("Remote %s:%s", spec.host, res.dir),
    format_item = function(item) return item.label end,
  }, function(choice)
    if not choice then return end
    local next_spec = {
      user = spec.user,
      host = spec.host,
      port = spec.port,
      path = choice.path,
    }
    if choice.is_dir then
      M.browse(next_spec)
    else
      vim.cmd("edit " .. vim.fn.fnameescape(M.format_uri(next_spec)))
    end
  end)
end

--- Install the pure-sh `redit` helper to `~/.local/bin/redit` on the remote host
--- using our own verified write path.
---@param host_arg string|nil
function M.install_helper(host_arg)
  local spec, err
  if host_arg and host_arg ~= "" then
    spec, err = M.parse_host(host_arg)
  else
    local shell = active_shells[vim.api.nvim_get_current_buf()]
    if shell then
      spec = { user = shell.spec.user, host = shell.spec.host, port = shell.spec.port }
    else
      err = "pass a host (:RemoteInstallHelper user@host) or run from a :RemoteShell buffer"
    end
  end
  if not spec then
    vim.notify("rustim RemoteInstallHelper: " .. tostring(err), vim.log.levels.ERROR)
    return
  end

  -- Ensure ~/.local/bin exists on the remote host before writing.
  local mk = run_remote_script(spec, 'mkdir -p "$HOME/.local/bin"', nil)
  if mk.code ~= 0 then
    vim.notify("rustim RemoteInstallHelper: failed to create ~/.local/bin: " .. mk.stderr, vim.log.levels.ERROR)
    return
  end

  spec.path = ".local/bin/redit"
  local res = M.write_remote(spec, M.redit_script(), { force = true, chmod = "755" })
  if not res.ok then
    vim.notify("rustim RemoteInstallHelper: " .. res.err, vim.log.levels.ERROR)
    return
  end
  vim.notify("rustim: installed ~/.local/bin/redit on " .. spec.host .. " (ensure ~/.local/bin is in PATH)")
end

--------------------------------------------------------------------------------
-- 6b. Telescope popup pickers for RemoteEdit / RemoteBrowse
--------------------------------------------------------------------------------

local function prefill_prefix(spec, include_last_dir)
  local hosts = require("config.remote_hosts")
  if include_last_dir and spec.last_dir and spec.last_dir ~= "" then
    local dir = spec.last_dir:gsub("/+$", "")
    return hosts.format_target(spec, (dir == "" and "/" or (dir .. "/")))
  end
  local auth = (spec.user and (spec.user .. "@") or "")
    .. spec.host
    .. (spec.port and ("#" .. tostring(spec.port)) or "")
  return auth .. ":"
end

--- Pure input resolver for the Remote Edit popup.
---@param line string|nil
---@param selected table|nil
---@return table
function M._resolve_edit_input(line, selected)
  local trimmed = vim.trim(line or "")
  if trimmed ~= "" then
    local spec = M.parse_uri(trimmed)
    if spec then
      return { action = "open", uri = M.format_uri(spec), spec = spec }
    end
  end
  if selected then
    if selected.kind == "file" and selected.uri then
      return { action = "open", uri = selected.uri, spec = selected.spec }
    elseif selected.kind == "host" and selected.spec then
      return { action = "prefill", text = prefill_prefix(selected.spec, true) }
    end
  end
  if trimmed ~= "" then
    local _, err = M.parse_uri(trimmed)
    return { action = "error", err = err or "expected 'user@host:/path'" }
  end
  return { action = "noop" }
end

--- Pure input resolver for the Remote Browse popup.
---@param line string|nil
---@param selected table|nil
---@return table
function M._resolve_browse_input(line, selected)
  local trimmed = vim.trim(line or "")
  local explicit_target = trimmed ~= "" and (
    vim.startswith(trimmed, SCHEME)
    or trimmed:find("@", 1, true) ~= nil
    or trimmed:find(":", 1, true) ~= nil
  )
  if trimmed ~= "" and (explicit_target or not selected) then
    local spec, err = parse_browse_target(trimmed)
    if not spec then
      return { action = "error", err = err or "expected 'user@host[:/dir]'" }
    end
    -- If user typed a host without an explicit path and it matches the selected
    -- saved connection, reuse its last_dir when available.
    if selected and selected.spec and spec.path == "." and not trimmed:find(":/", 1, true)
      and selected.spec.host == spec.host
      and (selected.spec.user or "") == (spec.user or "")
      and (selected.spec.port or 0) == (spec.port or 0)
      and selected.spec.last_dir then
      spec.path = selected.spec.last_dir
    end
    return { action = "browse", spec = spec }
  end
  if selected and selected.spec then
    local s = {
      user = selected.spec.user,
      host = selected.spec.host,
      port = selected.spec.port,
      path = selected.spec.last_dir or ".",
    }
    return { action = "browse", spec = s }
  end
  return { action = "noop" }
end

--- Build entries for the Remote Edit popup (recent remote files + saved hosts).
---@return table[]
function M._edit_popup_entries()
  local hosts = require("config.remote_hosts")
  local recent = require("config.recent")
  local items = {}
  for _, e in ipairs(recent.list_remote()) do
    items[#items + 1] = {
      kind = "file",
      uri = e.uri,
      spec = e.spec,
      display = "[file] " .. e.label,
      ordinal = "file " .. e.label .. " " .. e.uri,
    }
  end
  for _, h in ipairs(hosts.list()) do
    local label = hosts.format_host(h)
    local suffix = h.last_dir and ("  (" .. h.last_dir .. ")") or ""
    items[#items + 1] = {
      kind = "host",
      spec = h,
      display = "[host] " .. label .. suffix,
      ordinal = "host " .. label .. " " .. (h.last_dir or ""),
    }
  end
  return items
end

--- Build entries for the Remote Browse popup (saved hosts).
---@return table[]
function M._browse_popup_entries()
  local hosts = require("config.remote_hosts")
  local items = {}
  for _, h in ipairs(hosts.list()) do
    local label = hosts.format_target(h, h.last_dir)
    items[#items + 1] = {
      kind = "host",
      spec = h,
      display = "[host] " .. label,
      ordinal = hosts.format_host(h) .. " " .. (h.last_dir or ""),
    }
  end
  return items
end

--- Open the Telescope popup for Remote Edit (`<leader>re` / `:RemoteEdit`).
function M.pick_edit()
  local ok_pickers, pickers = pcall(require, "telescope.pickers")
  if not ok_pickers then
    vim.ui.input({ prompt = "Remote edit (user@host:/path): " }, function(input)
      if input and input ~= "" then
        vim.cmd("RemoteEdit " .. vim.fn.fnameescape(input))
      end
    end)
    return
  end

  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local hosts = require("config.remote_hosts")
  local recent = require("config.recent")

  local function make_finder()
    return finders.new_table({
      results = M._edit_popup_entries(),
      entry_maker = function(e)
        return { value = e, display = e.display, ordinal = e.ordinal }
      end,
    })
  end

  pickers.new({}, {
    prompt_title = "Remote Edit  (user@host:/path | <CR> open | <C-l> prefill | <C-d> remove)",
    finder = make_finder(),
    sorter = conf.generic_sorter({}),
    previewer = false,
    attach_mappings = function(prompt_bufnr, map)
      actions.select_default:replace(function()
        local line = action_state.get_current_line()
        local sel = action_state.get_selected_entry()
        local res = M._resolve_edit_input(line, sel and sel.value or nil)
        if res.action == "open" then
          actions.close(prompt_bufnr)
          vim.cmd("edit " .. vim.fn.fnameescape(res.uri))
        elseif res.action == "prefill" then
          local picker = action_state.get_current_picker(prompt_bufnr)
          picker:reset_prompt(res.text)
        elseif res.action == "error" then
          vim.notify("RemoteEdit: " .. tostring(res.err), vim.log.levels.ERROR)
        end
      end)

      map({ "i", "n" }, "<C-l>", function()
        local sel = action_state.get_selected_entry()
        if not sel or not sel.value then return end
        local picker = action_state.get_current_picker(prompt_bufnr)
        if sel.value.kind == "file" then
          picker:reset_prompt(hosts.format_target(sel.value.spec, sel.value.spec.path))
        elseif sel.value.kind == "host" then
          picker:reset_prompt(prefill_prefix(sel.value.spec, true))
        end
      end)

      map({ "i", "n" }, "<C-d>", function()
        local sel = action_state.get_selected_entry()
        if not sel or not sel.value then return end
        if sel.value.kind == "file" then
          recent.remove_remote(sel.value.uri)
        elseif sel.value.kind == "host" then
          hosts.remove(sel.value.spec)
        end
        local picker = action_state.get_current_picker(prompt_bufnr)
        picker:refresh(make_finder(), { reset_prompt = false })
      end)
      return true
    end,
  }):find()
end

--- Open the Telescope popup for Remote Browse (`<leader>rb` / `:RemoteBrowse`).
function M.pick_browse()
  local ok_pickers, pickers = pcall(require, "telescope.pickers")
  if not ok_pickers then
    vim.ui.input({ prompt = "Remote browse (user@host[:/dir]): " }, function(input)
      if input and input ~= "" then
        vim.cmd("RemoteBrowse " .. vim.fn.fnameescape(input))
      end
    end)
    return
  end

  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local hosts = require("config.remote_hosts")

  local function make_finder()
    return finders.new_table({
      results = M._browse_popup_entries(),
      entry_maker = function(e)
        return { value = e, display = e.display, ordinal = e.ordinal }
      end,
    })
  end

  pickers.new({}, {
    prompt_title = "Remote Browse  (user@host[:/dir] | <CR> browse | <C-l> prefill | <C-d> remove)",
    finder = make_finder(),
    sorter = conf.generic_sorter({}),
    previewer = false,
    attach_mappings = function(prompt_bufnr, map)
      actions.select_default:replace(function()
        local line = action_state.get_current_line()
        local sel = action_state.get_selected_entry()
        local res = M._resolve_browse_input(line, sel and sel.value or nil)
        if res.action == "browse" then
          actions.close(prompt_bufnr)
          M.browse(res.spec)
        elseif res.action == "error" then
          vim.notify("RemoteBrowse: " .. tostring(res.err), vim.log.levels.ERROR)
        end
      end)

      map({ "i", "n" }, "<C-l>", function()
        local sel = action_state.get_selected_entry()
        if not sel or not sel.value or not sel.value.spec then return end
        local picker = action_state.get_current_picker(prompt_bufnr)
        picker:reset_prompt(prefill_prefix(sel.value.spec, true))
      end)

      map({ "i", "n" }, "<C-d>", function()
        local sel = action_state.get_selected_entry()
        if not sel or not sel.value or not sel.value.spec then return end
        hosts.remove(sel.value.spec)
        local picker = action_state.get_current_picker(prompt_bufnr)
        picker:refresh(make_finder(), { reset_prompt = false })
      end)
      return true
    end,
  }):find()
end

--------------------------------------------------------------------------------
-- 7. Setup: autocmds & user commands
--------------------------------------------------------------------------------

local initialized = false
function M.setup()
  if initialized then return end
  initialized = true

  local aug = vim.api.nvim_create_augroup("rustim_remote_ssh", { clear = true })

  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = aug,
    pattern = SCHEME .. "*",
    callback = on_buf_read,
  })

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = aug,
    pattern = SCHEME .. "*",
    callback = on_buf_write,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = aug,
    callback = function(ev)
      buf_meta[ev.buf] = nil
      active_shells[ev.buf] = nil
    end,
  })

  vim.api.nvim_create_autocmd("TermRequest", {
    group = aug,
    callback = function(ev)
      if ev.data and ev.data.sequence then
        M.handle_osc(ev.buf, ev.data.sequence)
      end
    end,
  })

  vim.api.nvim_create_user_command("RemoteEdit", function(o)
    local arg = vim.trim(o.args or "")
    if arg == "" then
      M.pick_edit()
      return
    end
    local spec, err = M.parse_uri(arg)
    -- If user passed a plain relative/absolute path without a host while inside
    -- (or with a single active) :RemoteShell, resolve it against that shell's
    -- host and live remote_cwd!
    if not spec and not arg:find(":", 1, true) and not vim.startswith(arg, SCHEME) then
      local shell = active_shells[vim.api.nvim_get_current_buf()]
      if not shell then
        local keys = vim.tbl_keys(active_shells)
        if #keys == 1 then shell = active_shells[keys[1]] end
      end
      if shell then
        local rpath = arg
        if rpath:sub(1, 1) ~= "/" and shell.remote_cwd then
          rpath = shell.remote_cwd:gsub("/+$", "") .. "/" .. rpath
        end
        spec = {
          user = shell.spec.user,
          host = shell.spec.host,
          port = shell.spec.port,
          path = rpath,
        }
        local ok, verr = M.validate_spec(spec)
        if not ok then spec, err = nil, verr end
      end
    end
    if not spec then
      vim.notify("RemoteEdit: " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    vim.cmd("edit " .. vim.fn.fnameescape(M.format_uri(spec)))
  end, { nargs = "?", desc = "Edit a remote file over SSH (popup when no arg)" })

  vim.api.nvim_create_user_command("RemoteWriteSudo", function(o)
    local bufnr = vim.api.nvim_get_current_buf()
    local uri = vim.api.nvim_buf_get_name(bufnr)
    local spec, err = M.parse_uri(uri)
    if not spec then
      vim.notify("RemoteWriteSudo: current buffer is not a rustim-ssh:// buffer (" .. tostring(err) .. ")", vim.log.levels.ERROR)
      return
    end
    local mirror = new_mirror_path()
    local ok_t, terr = write_private_file(mirror, "")
    if not ok_t then
      vim.notify("RemoteWriteSudo: mirror error: " .. tostring(terr), vim.log.levels.ERROR)
      return
    end
    local ok_d, derr = pcall(function()
      vim.api.nvim_buf_call(bufnr, function()
        vim.cmd("silent noautocmd keepalt write! " .. vim.fn.fnameescape(mirror))
      end)
    end)
    if not ok_d then
      pcall(vim.uv.fs_unlink, mirror)
      vim.notify("RemoteWriteSudo: serialize error: " .. tostring(derr), vim.log.levels.ERROR)
      return
    end
    local data, rerr = read_all_bytes(mirror)
    pcall(vim.uv.fs_unlink, mirror)
    if not data then
      vim.notify("RemoteWriteSudo: read mirror error: " .. tostring(rerr), vim.log.levels.ERROR)
      return
    end
    local meta = buf_meta[bufnr] or {}
    local res = M.write_remote_sudo(spec, data, {
      base_cksum = meta.cksum,
      existed_at_read = meta.exists == true,
      force = o.bang,
    })
    if not res.ok then
      vim.notify("RemoteWriteSudo failed: " .. res.err, vim.log.levels.ERROR)
      return
    end
    buf_meta[bufnr] = { spec = spec, exists = true, cksum = res.cksum }
    vim.bo[bufnr].modified = false
    vim.notify(string.format("rustim remote (sudo): wrote %s:%s (%d bytes)", spec.host, spec.path, #data))
  end, { bang = true, desc = "Write current remote buffer via remote sudo -S (password never cached)" })

  vim.api.nvim_create_user_command("RemoteBrowse", function(o)
    local arg = vim.trim(o.args or "")
    if arg == "" then
      M.pick_browse()
      return
    end
    M.browse(arg)
  end, { nargs = "?", desc = "Browse and open files on a remote SSH host (popup when no arg)" })

  vim.api.nvim_create_user_command("RemoteHosts", function()
    M.pick_browse()
  end, { desc = "Pick or remove saved remote SSH connections" })

  vim.api.nvim_create_user_command("RemoteHostRemove", function(o)
    local hosts = require("config.remote_hosts")
    if hosts.remove(vim.trim(o.args or "")) then
      vim.notify("Removed saved remote host: " .. o.args)
    else
      vim.notify("Remote host not found: " .. o.args, vim.log.levels.WARN)
    end
  end, { nargs = 1, desc = "Remove a saved remote SSH connection" })

  vim.api.nvim_create_user_command("RemoteShell", function(o)
    M.open_shell(o.args)
  end, { nargs = 1, desc = "Open an SSH shell in rustim armed for `redit`" })

  vim.api.nvim_create_user_command("RemoteInstallHelper", function(o)
    M.install_helper(o.args)
  end, { nargs = "?", desc = "Install pure-sh ~/.local/bin/redit on a remote SSH host" })

  vim.api.nvim_create_user_command("RemoteForget", function()
    M.forget_credentials()
    vim.notify("rustim remote: cleared cached elevation passwords")
  end, { desc = "Clear in-memory remote elevation passwords" })

  vim.api.nvim_create_user_command("RemoteHelperSnippet", function()
    local line = M.redit_oneliner()
    pcall(vim.fn.setreg, "+", line)
    vim.notify("Paste in your remote shell (also copied to + register):\n" .. line)
  end, { desc = "Show one-line `redit` shell function (zero files on remote)" })
end

return M
