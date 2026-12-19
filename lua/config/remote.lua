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
--     gen = int,            -- bumped on every read/write/reload (drops stale async checks)
--     last_check = ms|nil,  -- last external-change check (throttle)
--     checking = bool|nil,  -- async check in flight
--     warned = string|nil,  -- remote state already reported (warn once per version)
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
  if host:find(":", 1, true) and not host:match("^%[[^%]]+%]$") then
    return false, "remote host must not contain ':' outside IPv6 brackets"
  end
  if (host:find("[", 1, true) or host:find("]", 1, true)) and not host:match("^%[[0-9A-Fa-f:.]+%]$") then
    return false, "remote host brackets are only valid for IPv6 literals"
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

--- Effective connection for a spec: applies a saved profile (alias, identity
--- file, jump host, auth mode) from `config.remote_hosts`.
local function effective_spec(spec)
  local ok, hosts = pcall(require, "config.remote_hosts")
  if not ok then return spec end
  local ok2, eff = pcall(hosts.resolve, spec)
  if not ok2 or type(eff) ~= "table" then return spec end
  if not M.validate_spec(eff) then return spec end
  return eff
end
M._effective_spec = effective_spec

--- Build the SSH argv up to and including `-- [user@]host`.
---   opts.tty      `-t` instead of `-T`
---   opts.master   "yes": start a ControlMaster (login), else "auto"
---   opts.extra    extra args inserted before `--` (e.g. `{ "-N" }`, `{ "-O", "check" }`)
local function ssh_prefix_args(spec, opts)
  opts = opts or {}
  spec = effective_spec(spec)
  local args = { M.ssh_bin() }
  if opts.tty then
    args[#args + 1] = "-t"
  else
    args[#args + 1] = "-T"
  end
  if opts.control ~= false and not vim.g.rustim_ssh_no_control then
    args[#args + 1] = "-o"
    args[#args + 1] = "ControlMaster=" .. (opts.master or "auto")
    args[#args + 1] = "-o"
    args[#args + 1] = "ControlPath=" .. M.control_dir() .. "/%C"
    args[#args + 1] = "-o"
    args[#args + 1] = "ControlPersist=10m"
  end
  if opts.batch then
    args[#args + 1] = "-o"
    args[#args + 1] = "BatchMode=yes"
  end
  if opts.connect_timeout then
    args[#args + 1] = "-o"
    args[#args + 1] = "ConnectTimeout=" .. tostring(math.floor(tonumber(opts.connect_timeout) or 5))
  end
  if spec.identity_file then
    -- `-i` takes the next argv element as its value, so a path can never be
    -- parsed as an option; the path itself is validated in remote_hosts.
    local idf = spec.identity_file
    if idf:sub(1, 2) == "~/" and vim.env.HOME then idf = vim.env.HOME .. idf:sub(2) end
    args[#args + 1] = "-i"
    args[#args + 1] = idf
    args[#args + 1] = "-o"
    args[#args + 1] = "IdentitiesOnly=yes"
  end
  if spec.jump then
    args[#args + 1] = "-J"
    args[#args + 1] = spec.jump
  end
  if spec.auth == "key" then
    args[#args + 1] = "-o"
    args[#args + 1] = "PasswordAuthentication=no"
    args[#args + 1] = "-o"
    args[#args + 1] = "KbdInteractiveAuthentication=no"
  elseif spec.auth == "password" then
    args[#args + 1] = "-o"
    args[#args + 1] = "PreferredAuthentications=keyboard-interactive,password"
    args[#args + 1] = "-o"
    args[#args + 1] = "PubkeyAuthentication=no"
  end
  if spec.port then
    args[#args + 1] = "-p"
    args[#args + 1] = tostring(spec.port)
  end
  for _, a in ipairs(opts.extra or {}) do
    args[#args + 1] = a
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
---
--- With `on_exit` the call is asynchronous: it returns nothing and later calls
--- `on_exit(result)` from a libuv callback (use `vim.schedule` for API calls).
local function run_remote_script(spec, script, payload, opts, on_exit)
  opts = opts or {}
  -- Never let ssh prompt on Neovim's own terminal (it would garble the UI and
  -- hang): every scripted call is BatchMode. When authentication needs a
  -- human (password, OTP, unknown host key, key passphrase), the sync path
  -- runs one interactive ControlMaster login (`M.login`) and retries.
  if opts.batch == nil then
    opts = vim.tbl_extend("force", {}, opts, { batch = true })
  end
  local ok, err = M.validate_spec(spec)
  if not ok then
    local r = { code = -1, stdout = "", stderr = err }
    if on_exit then on_exit(r) return end
    return r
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
  local function shape(res)
    return {
      code = res.code or -1,
      stdout = res.stdout or "",
      stderr = res.stderr or "",
    }
  end
  if on_exit then
    local ok_spawn, spawn_err = pcall(vim.system, cmd, { stdin = stdin_data, text = false }, function(res)
      on_exit(shape(res))
    end)
    if not ok_spawn then
      on_exit({ code = -1, stdout = "", stderr = tostring(spawn_err) })
    end
    return
  end
  local res = shape(vim.system(cmd, { stdin = stdin_data, text = false }):wait())
  if res.code == 255 and not opts.no_login and M._needs_login(res.stderr) then
    local logged_in = M.login(spec)
    if logged_in then
      res = shape(vim.system(cmd, { stdin = stdin_data, text = false }):wait())
    end
  end
  return res
end

--------------------------------------------------------------------------------
-- 3b. Interactive login (password / OTP / host key / key passphrase)
--------------------------------------------------------------------------------
-- Scripted calls are BatchMode. When a host needs a human to authenticate,
-- `M.login` starts ONE ControlMaster (`ssh -N -o ControlMaster=yes`) on a
-- private PTY and relays ssh's own prompts through `inputsecret()` / `input()`.
-- Every later call reuses that master socket (0700 dir), so:
--   * the password goes from your keyboard to ssh's tty only: never argv,
--     environment, disk, or the JSON host list;
--   * it is not kept after the prompt is answered (the master stays logged in
--     for ControlPersist=10m idle, like `rustim ssh`);
--   * an opt-in profile flag stores it in the OS keyring (`secret-tool`,
--     secret passed on stdin) instead of asking every time.

local function host_cache_key(spec)
  return string.format("%s@%s:%s", spec.user or "", spec.host or "", tostring(spec.port or ""))
end

local AUTH_FAIL_PATTERNS = {
  "permission denied %(",
  "permission denied, please try again",
  "host key verification failed",
  "no more authentication methods",
  "too many authentication failures",
  "authentication failed",
}

--- Does an ssh error mean "a human has to authenticate"?
---@param stderr string|nil
---@return boolean
function M._needs_login(stderr)
  local s = (stderr or ""):lower()
  for _, pat in ipairs(AUTH_FAIL_PATTERNS) do
    if s:find(pat) then return true end
  end
  return false
end

--- Can we ask the user something right now? (Overridable in tests.)
function M._can_prompt()
  return #vim.api.nvim_list_uis() > 0
end

--- Ask the user (overridable in tests). Returns nil when cancelled.
---@param prompt string
---@param secret boolean
---@return string|nil
function M._ask(prompt, secret)
  local ok, ans = pcall(secret and vim.fn.inputsecret or vim.fn.input, prompt)
  if not ok or type(ans) ~= "string" then return nil end
  if secret and ans == "" then return nil end
  return ans
end

local function keyring_bin()
  local b = vim.g.rustim_secret_tool or "secret-tool"
  if type(b) ~= "string" or b == "" or vim.fn.executable(b) ~= 1 then return nil end
  return b
end

local function keyring_attrs(eff)
  return { "service", "rustim-ssh", "target", host_cache_key(eff) }
end

--- OS keyring helpers (`secret-tool`, libsecret). Secrets go over stdin/stdout,
--- never argv. All return nil/false when no keyring tool is available.
M.keyring = {}

function M.keyring.available()
  return keyring_bin() ~= nil
end

function M.keyring.lookup(eff)
  local bin = keyring_bin()
  if not bin then return nil end
  local cmd = { bin, "lookup" }
  vim.list_extend(cmd, keyring_attrs(eff))
  local ok, res = pcall(function() return vim.system(cmd, { text = true }):wait() end)
  if not ok or res.code ~= 0 or not res.stdout or res.stdout == "" then return nil end
  return (res.stdout:gsub("\r?\n$", ""))
end

function M.keyring.store(eff, secret)
  local bin = keyring_bin()
  if not bin then return false end
  local cmd = { bin, "store", "--label=rustim ssh " .. host_cache_key(eff) }
  vim.list_extend(cmd, keyring_attrs(eff))
  local ok, res = pcall(function() return vim.system(cmd, { stdin = secret, text = true }):wait() end)
  return ok and res.code == 0
end

function M.keyring.clear(eff)
  local bin = keyring_bin()
  if not bin then return false end
  local cmd = { bin, "clear" }
  vim.list_extend(cmd, keyring_attrs(eff))
  local ok, res = pcall(function() return vim.system(cmd, { text = true }):wait() end)
  return ok and res.code == 0
end

--- Is a ControlMaster for this connection up?
---@param spec table
---@return boolean
function M.master_alive(spec)
  if vim.g.rustim_ssh_no_control then return false end
  local cmd = ssh_prefix_args(spec, { batch = true, extra = { "-O", "check" } })
  local ok, res = pcall(function() return vim.system(cmd, { text = true }):wait(5000) end)
  return ok and res.code == 0
end

--- Close the ControlMaster for a connection (`:RemoteDisconnect`).
---@param spec table
---@return boolean
function M.disconnect(spec)
  local cmd = ssh_prefix_args(spec, { batch = true, extra = { "-O", "exit" } })
  local ok, res = pcall(function() return vim.system(cmd, { text = true }):wait(5000) end)
  return ok and res.code == 0
end

local function strip_term(s)
  return (s:gsub("\27%[[%d;?]*[%a]", ""):gsub("\r", ""))
end

--- If `pending` (unanswered ssh tty output) ends in a prompt, return it.
local function pending_prompt(pending)
  local clean = strip_term(pending)
  if clean:match("[:?]%s*$") and not clean:match("\n%s*$") then
    return vim.trim(clean)
  end
  return nil
end

local function is_secret_prompt(prompt)
  local last = (prompt:match("([^\n]*)$") or prompt):lower()
  for _, w in ipairs({ "password", "passphrase", "pin", "code", "otp", "token", "verification" }) do
    if last:find(w, 1, true) then return true end
  end
  return false
end

local login_busy = {}

--- Log in interactively and leave a ControlMaster running for this connection.
--- Returns true when the master is up.
---@param spec table
---@param opts table|nil `{ timeout_ms?: integer }`
---@return boolean
function M.login(spec, opts)
  opts = opts or {}
  if vim.g.rustim_ssh_no_control then
    vim.notify("rustim remote: interactive login needs SSH ControlMaster (vim.g.rustim_ssh_no_control is set)", vim.log.levels.ERROR)
    return false
  end
  if not M._can_prompt() then return false end
  local eff = effective_spec(spec)
  local key = host_cache_key(eff)
  if login_busy[key] then return false end
  if M.master_alive(spec) then return true end
  login_busy[key] = true

  local args = ssh_prefix_args(spec, { master = "yes", extra = { "-N" } })
  local out, consumed, exited = "", 0, false
  local ok_job, job = pcall(vim.fn.jobstart, args, {
    pty = true,
    on_stdout = function(_, data) out = out .. table.concat(data, "\n") end,
    on_exit = function() exited = true end,
  })
  if not ok_job or type(job) ~= "number" or job <= 0 then
    login_busy[key] = nil
    vim.notify("rustim remote: could not start ssh: " .. tostring(job), vim.log.levels.ERROR)
    return false
  end

  local label = (eff.user and (eff.user .. "@") or "") .. eff.host
  vim.notify("rustim remote: logging in to " .. label .. " ...")
  local deadline = vim.uv.now() + (opts.timeout_ms or 120000)
  local used_keyring, typed = false, nil
  local result, cancelled = false, false
  while vim.uv.now() < deadline do
    vim.wait(300, function()
      return exited or pending_prompt(out:sub(consumed + 1)) ~= nil
    end, 20)
    local prompt = pending_prompt(out:sub(consumed + 1))
    if prompt then
      consumed = #out
      local secret = is_secret_prompt(prompt)
      local answer
      if secret and eff.keyring and not used_keyring and prompt:lower():find("password", 1, true) then
        used_keyring = true
        answer = M.keyring.lookup(eff)
      end
      if not answer then
        answer = M._ask(prompt .. " ", secret)
        -- Only a password is worth keeping: never a one-time code or key passphrase.
        local last = (prompt:match("([^\n]*)$") or prompt):lower()
        if answer and secret and last:find("password", 1, true) then typed = answer end
      end
      if not answer then
        cancelled = true
        break
      end
      vim.fn.chansend(job, answer .. "\r")
      answer = nil
    elseif exited then
      result = M.master_alive(spec)
      break
    elseif M.master_alive(spec) then
      result = true
      break
    end
  end
  if not result then
    pcall(vim.fn.jobstop, job)
  end
  login_busy[key] = nil

  if not result then
    local tail = vim.trim(strip_term(out:sub(consumed + 1)))
    vim.notify("rustim remote: login to " .. label .. (cancelled and " cancelled" or " failed")
      .. (tail ~= "" and (": " .. tail) or ""), vim.log.levels.ERROR)
    return false
  end

  if typed and M.keyring.available() then
    local hosts = require("config.remote_hosts")
    local keep = eff.keyring
    if keep == nil then
      local ans = M._ask("Save this password in the system keyring (secret-tool) for " .. label .. "? [y/N] ", false)
      keep = ans ~= nil and vim.trim(ans):lower():sub(1, 1) == "y"
      local prof = hosts.profile_for(eff) or { user = eff.user, host = eff.host, port = eff.port }
      prof.keyring = keep
      pcall(hosts.save_profile, prof, prof)
    end
    if keep then
      M.keyring.store(eff, typed)
    end
  end
  typed = nil
  vim.notify("rustim remote: connected to " .. label)
  return true
end

--------------------------------------------------------------------------------
-- 4. Remote read, write, elevation (sudo / su / root-login), and dir listing
--------------------------------------------------------------------------------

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
  local rerr = res.stderr or ""
  if res.code ~= 0 and (rerr:lower():find("sorry") or not rerr:find("RUSTIM_ROOT=", 1, true)) then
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
    'printf "%s\\n" ' .. M.sh_quote(commit_body) .. ' > "$sdir/commit.sh"',
    exec_line,
  }, "\n")

  local commit = run_remote_script(spec, commit_script, pw .. "\n", opts)
  if commit.code ~= 0 then
    local msg = (commit.stderr or ""):gsub("%s+$", "")
    if msg:lower():find("sorry") or (commit.code ~= 50 and not msg:find("RUSTIM_ERR=", 1, true)) then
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
--- Returns `{ ok = true, dir = resolved_dir, entries = { { name, is_dir, is_link }, ... } }`.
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
    '  if [ -L "$f" ]; then',
    '    if [ -d "$f" ]; then printf "l%s\\0" "$f"; else printf "L%s\\0" "$f"; fi',
    '  elif [ -d "$f" ]; then',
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
      -- l / L: symbolic link to a folder / to anything else (or dangling)
      if kind == "D" or kind == "l" then
        dirs[#dirs + 1] = { name = name, is_dir = true, is_link = kind == "l" }
      elseif kind == "F" or kind == "L" then
        files[#files + 1] = { name = name, is_dir = false, is_link = kind == "L" }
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

--- Replace the buffer's text with a remote read result (`res.data`).
--- Loads via a private 0600 mirror and `read ++edit` so Neovim detects
--- fileformat (LF/CRLF), encoding, BOM and a missing trailing EOL exactly as for
--- local files; NUL bytes switch to `++bin`. The replacement is one ordinary
--- change, so on a reload `u` brings the previous buffer text back.
---@return boolean ok
local function load_into_buffer(bufnr, res)
  if not res.exists then
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {})
    return true
  end
  local mirror = new_mirror_path()
  local ok_m, merr = write_private_file(mirror, res.data)
  if not ok_m then
    vim.notify("rustim remote: failed to create local mirror: " .. tostring(merr), vim.log.levels.ERROR)
    return false
  end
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
      vim.bo[bufnr].eol = not has_noeol
      if has_noeol then
        vim.bo[bufnr].fixeol = false
      end
    end)
  end)
  pcall(vim.uv.fs_unlink, mirror)
  if not ok_read then
    vim.notify("rustim remote: failed to load mirror: " .. tostring(read_err), vim.log.levels.ERROR)
    return false
  end
  return true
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

  if not load_into_buffer(bufnr, res) then
    return
  end
  if not res.exists then
    vim.notify("rustim remote: [New File] " .. spec.host .. ":" .. spec.path, vim.log.levels.INFO)
  end

  local prev = buf_meta[bufnr]
  buf_meta[bufnr] = {
    spec = spec,
    exists = res.exists,
    cksum = res.cksum,
    route = route,
    root_confirmed = false,
    gen = ((prev and prev.gen) or 0) + 1,
    last_check = vim.uv.now(),
  }
  vim.b[bufnr].rustim_remote_changed = nil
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

  if res and not res.ok and res.conflict and not force then
    vim.b[bufnr].rustim_remote_changed = vim.b[bufnr].rustim_remote_changed or "changed"
    -- Like Vim's "file has been changed since reading it" (W11), but with the
    -- remote-aware ways out. Only asked when a UI can answer.
    if #vim.api.nvim_list_uis() > 0 then
      local choice = vim.fn.confirm(
        string.format("%s changed on %s since you read it.", spec.path, spec.host),
        "&Diff\n&Overwrite\n&Cancel",
        1
      )
      if choice == 1 then
        vim.schedule(function() M.diff(bufnr) end)
        return
      elseif choice == 2 then
        wopts.force = true
        if route == "user" or route == "root-login" then
          res = M.write_remote(spec, data, wopts)
        else
          res = M.write_remote_elevated(spec, data, route, wopts)
        end
      else
        vim.notify("rustim remote: write cancelled; remote file unchanged", vim.log.levels.WARN)
        return
      end
    end
  end

  if not res or not res.ok then
    local msg = res and res.err or "unknown error"
    if res and res.conflict then
      msg = "remote file changed since it was read. :RemoteDiff compares, :w! keeps yours, :RemoteReload! takes theirs"
    end
    vim.notify("rustim remote write failed: " .. msg, vim.log.levels.ERROR)
    return
  end

  buf_meta[bufnr] = {
    spec = spec,
    exists = true,
    cksum = res.cksum,
    route = route,
    root_confirmed = meta.root_confirmed,
    gen = (meta.gen or 0) + 1,
    last_check = vim.uv.now(),
  }
  vim.b[bufnr].rustim_remote_changed = nil
  vim.bo[bufnr].modified = false
  pcall(function() require("config.remote_hosts").record(spec) end)
  pcall(function() require("config.recent").record_remote(spec) end)
  local suffix = route == "user" and "" or (" [" .. route .. "]")
  vim.notify(string.format("rustim remote%s: wrote %s:%s (%d bytes)", suffix, spec.host, spec.path, #data))
end

--------------------------------------------------------------------------------
-- 5b. External changes: someone else edits the remote file while it is open
--------------------------------------------------------------------------------
-- Model (same as Neovim's own `autoread` / W11 / W12 for local files, adapted
-- to a network round trip):
--   * The buffer remembers the remote `cksum` it was read/written at.
--   * A cheap check (remote `cksum`, no file transfer) runs asynchronously on
--     BufEnter / FocusGained / CursorHold (throttled, BatchMode=yes so it can
--     never prompt) and on `:RemoteCheck`.
--   * Remote changed + buffer unmodified + 'autoread' -> reload silently-ish.
--   * Remote changed + local edits -> never touch the text; flag the buffer
--     (`b:rustim_remote_changed`) and warn once per remote version.
--   * `:w` stays guarded by the cksum compare-and-swap in `write_remote`;
--     `:RemoteDiff` shows theirs side by side, `:RemoteReload!` takes theirs
--     (yours stays one `u` away), `:w!` keeps yours.

local function check_interval_ms()
  local v = vim.g.rustim_remote_check_interval
  if v == nil then return 5000 end
  v = tonumber(v) or 0
  return v > 0 and math.floor(v * 1000) or 0
end

--- Remote stat script: prints `RUSTIM_STAT=OK <crc> <bytes>|NEW|DIR|UNREADABLE`.
local function build_stat_body(qtarget)
  return table.concat({
    "target=" .. qtarget,
    'case "$target" in',
    '  */*) dir=${target%/*}; [ -z "$dir" ] && dir=/ ;;',
    '  *) dir=. ;;',
    "esac",
    'if [ -d "$target" ]; then printf "RUSTIM_STAT=DIR\\n"; exit 0; fi',
    'if [ ! -e "$target" ] && [ ! -L "$target" ]; then',
    '  if [ -d "$dir" ] && [ ! -x "$dir" ]; then printf "RUSTIM_STAT=UNREADABLE\\n"; exit 0; fi',
    '  printf "RUSTIM_STAT=NEW\\n"; exit 0',
    "fi",
    'meta=$(cksum < "$target" 2>/dev/null) || { printf "RUSTIM_STAT=UNREADABLE\\n"; exit 0; }',
    'set -- $meta',
    'printf "RUSTIM_STAT=OK %s %s\\n" "$1" "$2"',
  }, "\n")
end

local function parse_stat(res)
  if res.code ~= 0 then
    local msg = (res.stderr or ""):gsub("%s+$", "")
    return { ok = false, err = msg ~= "" and msg or ("ssh exited with code " .. tostring(res.code)) }
  end
  local out = res.stdout or ""
  local crc, bytes = out:match("RUSTIM_STAT=OK (%d+) (%d+)")
  if crc then return { ok = true, exists = true, cksum = crc .. " " .. bytes } end
  if out:find("RUSTIM_STAT=NEW", 1, true) then return { ok = true, exists = false } end
  if out:find("RUSTIM_STAT=DIR", 1, true) then return { ok = false, err = "remote path is now a directory" } end
  return { ok = false, err = "remote file is not readable" }
end

--- Read the remote file through the route the buffer was opened with.
---@param ropts table|nil passed to the ssh layer (e.g. background: no prompts, short timeout)
local function read_via_route(spec, route, ropts)
  if route == "sudo" or route == "su" then
    return M.read_remote_elevated(spec, route, ropts)
  end
  return M.read_remote(spec, ropts)
end

-- ssh options for anything triggered in the background: never prompt, never log in, never hang.
local BACKGROUND_SSH = { batch = true, connect_timeout = 5, no_login = true }

--- Classify a stat result against what the buffer was based on.
---@return string|nil state  nil = unchanged, else "changed"|"deleted"|"created"
local function classify(meta, st)
  if meta.exists then
    if not st.exists then return "deleted" end
    if st.cksum ~= meta.cksum then return "changed" end
    return nil
  end
  if st.exists then return "created" end
  return nil
end

local STATE_TEXT = {
  changed = "changed on the remote host",
  deleted = "was deleted on the remote host",
  created = "was created on the remote host",
}

--- Reload a remote buffer from the remote host. Refuses when the buffer has
--- local changes unless `opts.force` (`:RemoteReload!`). The replacement is a
--- normal undoable change.
---@param bufnr integer|nil
---@param opts table|nil `{ force?: boolean, quiet?: boolean, auto?: boolean }`
---@return boolean
function M.reload(bufnr, opts)
  opts = opts or {}
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local meta = buf_meta[bufnr]
  if not meta then
    vim.notify("RemoteReload: not a loaded rustim-ssh:// buffer", vim.log.levels.ERROR)
    return false
  end
  if vim.bo[bufnr].modified and not opts.force then
    vim.notify("RemoteReload: buffer has unsaved changes (use :RemoteReload! to take the remote version; `u` brings yours back)", vim.log.levels.ERROR)
    return false
  end
  if opts.auto and (meta.route == "sudo" or meta.route == "su") then
    return false
  end
  local res = read_via_route(meta.spec, meta.route, opts.auto and BACKGROUND_SSH or nil)
  if not res.ok then
    vim.notify("RemoteReload failed: " .. tostring(res.err), opts.auto and vim.log.levels.WARN or vim.log.levels.ERROR)
    return false
  end
  if not res.exists then
    vim.notify("RemoteReload: remote file no longer exists; buffer kept (:w recreates it)", vim.log.levels.WARN)
    vim.b[bufnr].rustim_remote_changed = "deleted"
    return false
  end

  -- Keep every window's view on this buffer where it was.
  local views = {}
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    views[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  end
  if not load_into_buffer(bufnr, res) then
    return false
  end
  for win, view in pairs(views) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_call, win, function() vim.fn.winrestview(view) end)
    end
  end

  meta.exists = true
  meta.cksum = res.cksum
  meta.gen = (meta.gen or 0) + 1
  meta.warned = nil
  meta.last_check = vim.uv.now()
  vim.b[bufnr].rustim_remote_changed = nil
  vim.bo[bufnr].modified = false
  if not opts.quiet then
    vim.notify(string.format("rustim remote: reloaded %s:%s", meta.spec.host, meta.spec.path))
  end
  return true
end

local function apply_check(bufnr, gen, st, opts)
  local meta = buf_meta[bufnr]
  if not meta or meta.gen ~= gen or not vim.api.nvim_buf_is_valid(bufnr) then
    return -- buffer was wiped, rewritten or reloaded meanwhile: result is stale
  end
  if not st.ok then
    if not opts.auto then
      vim.notify("RemoteCheck: " .. tostring(st.err), vim.log.levels.WARN)
    end
    return
  end
  local state = classify(meta, st)
  if not state then
    vim.b[bufnr].rustim_remote_changed = nil
    meta.warned = nil
    if not opts.auto then
      vim.notify(string.format("rustim remote: %s is up to date", meta.spec.path))
    end
    return
  end

  local autoreload = vim.g.rustim_remote_autoreload
  if autoreload == nil then autoreload = vim.o.autoread end
  if state ~= "deleted" and not vim.bo[bufnr].modified and autoreload then
    if M.reload(bufnr, { quiet = true, auto = opts.auto }) then
      vim.notify(string.format("rustim remote: %s %s; reloaded", meta.spec.path, STATE_TEXT[state]), vim.log.levels.WARN)
    end
    return
  end

  vim.b[bufnr].rustim_remote_changed = state
  local version = state .. ":" .. tostring(st.cksum)
  if opts.auto and meta.warned == version then return end
  meta.warned = version
  local hint = state == "deleted"
    and ":w recreates it"
    or (vim.bo[bufnr].modified
      and ":RemoteDiff compares, :RemoteReload! takes theirs, :w! keeps yours"
      or ":RemoteReload loads it")
  vim.notify(string.format("rustim remote: %s %s. %s", meta.spec.path, STATE_TEXT[state], hint), vim.log.levels.WARN)
end

--- Check whether the remote file behind a buffer changed since it was read or
--- written. Explicit checks (`:RemoteCheck`) run synchronously and may use the
--- elevation route; automatic ones (`opts.auto`) are asynchronous, throttled,
--- BatchMode (never prompt) and skip sudo/su buffers.
---@param bufnr integer|nil
---@param opts table|nil `{ auto?: boolean, force?: boolean }`
function M.check(bufnr, opts)
  opts = opts or {}
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local meta = buf_meta[bufnr]
  if not meta then
    if not opts.auto then
      vim.notify("RemoteCheck: not a loaded rustim-ssh:// buffer", vim.log.levels.ERROR)
    end
    return
  end
  local gen = meta.gen
  local qtarget = M.sh_quote(meta.spec.path)

  if not opts.auto then
    if meta.route == "sudo" or meta.route == "su" then
      local res = M.read_remote_elevated(meta.spec, meta.route)
      local st = res.ok and { ok = true, exists = res.exists, cksum = res.cksum } or { ok = false, err = res.err }
      apply_check(bufnr, gen, st, opts)
    else
      local res = run_remote_script(meta.spec, build_stat_body(qtarget), nil, nil)
      apply_check(bufnr, gen, parse_stat(res), opts)
    end
    meta.last_check = vim.uv.now()
    return
  end

  if meta.route == "sudo" or meta.route == "su" or meta.checking then return end
  local interval = check_interval_ms()
  if interval == 0 and not opts.force then return end
  local now = vim.uv.now()
  if not opts.force and meta.last_check and (now - meta.last_check) < interval then return end
  meta.last_check = now
  meta.checking = true
  run_remote_script(meta.spec, build_stat_body(qtarget), nil, BACKGROUND_SSH, function(res)
    vim.schedule(function()
      local m = buf_meta[bufnr]
      if m then m.checking = false end
      apply_check(bufnr, gen, parse_stat(res), opts)
    end)
  end)
end

--- Show the current remote version in a read-only scratch split, diffed
--- against the buffer. `do` pulls remote hunks into your buffer; closing the
--- split ends the diff. The scratch buffer is never a `rustim-ssh://` buffer,
--- so it can never be written back by accident.
---@param bufnr integer|nil
function M.diff(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local meta = buf_meta[bufnr]
  if not meta then
    vim.notify("RemoteDiff: not a loaded rustim-ssh:// buffer", vim.log.levels.ERROR)
    return
  end
  local res = read_via_route(meta.spec, meta.route)
  if not res.ok then
    vim.notify("RemoteDiff failed: " .. tostring(res.err), vim.log.levels.ERROR)
    return
  end
  local text = res.exists and res.data or ""
  local lines = vim.split(text, "\n", { plain = true })
  if #lines > 1 and lines[#lines] == "" then table.remove(lines) end
  if vim.bo[bufnr].fileformat == "dos" then
    for i, l in ipairs(lines) do lines[i] = l:gsub("\r$", "") end
  end

  local src_win = vim.fn.bufwinid(bufnr)
  if src_win == -1 then
    vim.api.nvim_set_current_buf(bufnr)
    src_win = vim.api.nvim_get_current_win()
  end

  local scratch = vim.api.nvim_create_buf(false, true)
  vim.bo[scratch].bufhidden = "wipe"
  vim.bo[scratch].swapfile = false
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
  vim.bo[scratch].modifiable = false
  vim.bo[scratch].readonly = true
  vim.b[scratch].rustim_remote_uri = M.format_uri(meta.spec)
  pcall(vim.api.nvim_buf_set_name, scratch, string.format("rustim-remote-diff://%d/%s", scratch, vim.fn.fnamemodify(meta.spec.path, ":t")))
  local ft = vim.bo[bufnr].filetype
  if ft ~= "" then vim.bo[scratch].filetype = ft end

  vim.api.nvim_set_current_win(src_win)
  vim.cmd("diffthis")
  vim.cmd("rightbelow vertical sbuffer " .. scratch)
  vim.cmd("diffthis")
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = scratch,
    once = true,
    callback = function()
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(src_win) then
          pcall(vim.api.nvim_win_call, src_win, function() vim.cmd("diffoff") end)
        end
      end)
    end,
  })
  local state = classify(meta, { exists = res.exists, cksum = res.cksum })
  vim.b[bufnr].rustim_remote_changed = state
  if not state then
    vim.notify("RemoteDiff: remote is unchanged since you read it (diff shows your unsaved edits)")
  end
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
local function default_browse_dir(spec)
  local ok, hosts = pcall(require, "config.remote_hosts")
  if ok then
    local prof = hosts.profile_for(spec)
    if prof and type(prof.last_dir) == "string" and prof.last_dir ~= "" then
      return prof.last_dir
    end
  end
  return "."
end

local function parse_browse_target(input)
  if type(input) ~= "string" or input == "" then
    return nil, "empty remote target"
  end
  if vim.startswith(input, SCHEME) then
    return M.parse_uri(input)
  end
  if input:match("^[^:]+:%d+$") or input:match("^%[[^%]]+%]:%d+$") then
    local spec, err = M.parse_host(input)
    if spec then spec.path = default_browse_dir(spec) end
    return spec, err
  end
  if input:find(":", 1, true) and not input:match("^%[[^%]]+%]$") then
    return M.parse_uri(input)
  end
  local spec, err = M.parse_host(input)
  if spec then spec.path = default_browse_dir(spec) end
  return spec, err
end

--------------------------------------------------------------------------------
-- Remote file and folder operations (New file / New folder / Delete)
--------------------------------------------------------------------------------
-- Every path reaches the remote shell only through `M.sh_quote` inside the
-- script that `run_remote_script` sends on stdin (never in ssh argv), and every
-- command gets `--` or an absolute path, so names like `-rf`, `$(x)`, `*` or
-- quotes stay literal. The remote side repeats the client's refusals.

-- Refuse empty, relative, "/", "." / ".." parts and a trailing "/" (rm -r on
-- "link/" would walk into the link target).
local REMOTE_PATH_GUARD = table.concat({
  'case "$t" in',
  "  /*) ;;",
  '  *) printf "RUSTIM_ERR=REFUSED not an absolute path\\n" >&2; exit 32 ;;',
  "esac",
  'case "$t" in',
  '  /|*/|*/.|*/..|*/./*|*/../*) printf "RUSTIM_ERR=REFUSED %s\\n" "$t" >&2; exit 32 ;;',
  "esac",
}, "\n")

local function remote_err(res, fallback)
  local msg = (res.stderr or ""):gsub("%s+$", "")
  msg = msg:gsub("RUSTIM_ERR=%u+%s*", "")
  if msg == "" then msg = fallback .. " (exit " .. tostring(res.code) .. ")" end
  return msg
end

--- Kind of a remote path: "link", "folder" or "file", plus the number of items
--- inside a folder (links inside are counted, never followed).
---@param spec table remote spec, `spec.path` absolute
---@return { ok: boolean, kind?: string, items?: integer, err?: string }
function M.remote_probe(spec)
  local script = table.concat({
    "t=" .. M.sh_quote(spec.path or ""),
    REMOTE_PATH_GUARD,
    'if [ -L "$t" ]; then echo L',
    'elif [ -d "$t" ]; then n=$(find "$t" 2>/dev/null | wc -l); echo "D $n"',
    'elif [ -e "$t" ]; then echo F',
    'else printf "RUSTIM_ERR=MISSING no such file or folder\\n" >&2; exit 33; fi',
  }, "\n")
  local res = run_remote_script(spec, script, nil)
  if res.code ~= 0 then return { ok = false, err = remote_err(res, "probe failed") } end
  local out = vim.trim(res.stdout or "")
  local k, n = out:match("^(%u)%s*(%d*)")
  if k == "L" then return { ok = true, kind = "link", items = 0 } end
  if k == "F" then return { ok = true, kind = "file", items = 0 } end
  if k == "D" then return { ok = true, kind = "folder", items = math.max(0, (tonumber(n) or 1) - 1) } end
  return { ok = false, err = "unexpected probe answer: " .. out }
end

--- Delete one remote path, but only if it is still the kind the user confirmed.
--- A link is removed as a link; a folder with `rm -rf` (which never follows links inside).
---@param spec table remote spec, `spec.path` absolute
---@param kind "link"|"file"|"folder"
---@return { ok: boolean, err?: string }
function M.remote_delete(spec, kind)
  local want = ({ link = "L", file = "F", folder = "D" })[kind]
  if not want then return { ok = false, err = "unknown kind" } end
  local script = table.concat({
    "t=" .. M.sh_quote(spec.path or ""),
    "want=" .. want,
    REMOTE_PATH_GUARD,
    'h=$(cd -- "$HOME" 2>/dev/null && pwd -P)',
    'if [ -L "$t" ]; then k=L; elif [ -d "$t" ]; then k=D; elif [ -e "$t" ]; then k=F; else k=; fi',
    '[ -n "$k" ] || { printf "RUSTIM_ERR=MISSING no such file or folder\\n" >&2; exit 33; }',
    '[ "$k" = "$want" ] || { printf "RUSTIM_ERR=CHANGED it changed since you confirmed; nothing deleted\\n" >&2; exit 36; }',
    'if [ "$k" = D ]; then',
    '  p=$(cd -P -- "$t" 2>/dev/null && pwd -P) || exit 37',
    '  case "$h/" in "$p"/*) printf "RUSTIM_ERR=REFUSED that folder holds your home folder\\n" >&2; exit 32 ;; esac',
    '  [ "$p" != / ] || exit 32',
    '  rm -rf -- "$t"',
    "else",
    '  rm -f -- "$t"',
    "fi",
  }, "\n")
  local res = run_remote_script(spec, script, nil)
  if res.code ~= 0 then return { ok = false, err = remote_err(res, "delete failed") } end
  return { ok = true }
end

--- Create a remote file or folder `name` (nested parts allowed) inside folder `dir_spec.path`.
--- A file is never overwritten; a name ending in "/" always makes a folder.
---@param dir_spec table
---@param name string
---@param is_folder boolean
---@return { ok: boolean, path?: string, existed?: boolean, err?: string }
function M.remote_create(dir_spec, name, is_folder)
  -- Like the local File Browser's New file: a trailing "/" means a folder.
  if type(name) == "string" and vim.trim(name):sub(-1) == "/" then is_folder = true end
  local clean, verr = require("config.fsops").validate_name(name)
  if not clean then return { ok = false, err = verr } end
  local dir = dir_spec.path or ""
  local full = (dir == "/" and "" or dir) .. "/" .. clean
  local lines = {
    "t=" .. M.sh_quote(full),
    REMOTE_PATH_GUARD,
  }
  if is_folder then
    vim.list_extend(lines, {
      'if [ -d "$t" ]; then echo EXISTS; exit 0; fi',
      'if [ -e "$t" ] || [ -L "$t" ]; then printf "RUSTIM_ERR=EXISTS a file with that name exists\\n" >&2; exit 34; fi',
      'mkdir -p -- "$t" || exit 35',
    })
  else
    vim.list_extend(lines, {
      'if [ -e "$t" ] || [ -L "$t" ]; then printf "RUSTIM_ERR=EXISTS already exists\\n" >&2; exit 34; fi',
      'mkdir -p -- "$(dirname -- "$t")" || exit 35',
      '( set -C; : > "$t" ) || exit 35',
    })
  end
  local res = run_remote_script(vim.tbl_extend("force", {}, dir_spec, { path = full }), table.concat(lines, "\n"), nil)
  if res.code ~= 0 then return { ok = false, err = remote_err(res, "create failed") } end
  return { ok = true, path = full, existed = vim.trim(res.stdout or "") == "EXISTS" }
end

--- Entries for a listed remote folder: "../" first, then folders, then files.
---@param res table result of `M.list_dir`
---@return table[]
function M._browse_items(res)
  local items = {}
  if res.dir ~= "/" then
    items[#items + 1] = { label = "../", is_dir = true, is_parent = true, path = vim.fs.dirname(res.dir) }
  end
  for _, e in ipairs(res.entries) do
    local full = (res.dir == "/" and "" or res.dir) .. "/" .. e.name
    local label = e.name .. (e.is_link and "@" or "") .. (e.is_dir and "/" or "")
    items[#items + 1] = { label = label, name = e.name, is_dir = e.is_dir, is_link = e.is_link, path = full }
  end
  return items
end

local function record_dir(spec, dir)
  pcall(function()
    require("config.remote_hosts").record({
      user = spec.user,
      host = spec.host,
      port = spec.port,
      path = dir,
    }, { is_dir = true })
  end)
end

--- Plain `vim.ui.select` folder browser (no UI / no Telescope).
local function browse_select(spec, res)
  vim.ui.select(M._browse_items(res), {
    prompt = string.format("Remote %s:%s", spec.host, res.dir),
    format_item = function(item) return item.label end,
  }, function(choice)
    if not choice then return end
    local next_spec = { user = spec.user, host = spec.host, port = spec.port, path = choice.path }
    if choice.is_dir then
      M.browse(next_spec)
    else
      vim.cmd("edit " .. vim.fn.fnameescape(M.format_uri(next_spec)))
    end
  end)
end

local function browse_title(spec, dir)
  return string.format("Remote %s:%s  (<C-/> keys)", spec.host, dir)
end

--- Telescope folder browser with New file / New folder / Delete.
local function browse_picker(spec, res)
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local fsops = require("config.fsops")
  local cur = { dir = res.dir, items = M._browse_items(res) }

  local function make_finder()
    return finders.new_table({
      results = cur.items,
      entry_maker = function(item)
        return { value = item, display = item.label, ordinal = item.label }
      end,
    })
  end
  local function at(path)
    return { user = spec.user, host = spec.host, port = spec.port, path = path }
  end

  pickers.new({}, {
    prompt_title = browse_title(spec, res.dir),
    finder = make_finder(),
    sorter = conf.generic_sorter({}),
    previewer = false,
    attach_mappings = function(prompt_bufnr, map)
      local function load(dir, select_name)
        local r = M.list_dir(at(dir))
        if not r.ok then
          vim.notify("rustim RemoteBrowse: " .. tostring(r.err), vim.log.levels.ERROR)
          return false
        end
        cur.dir, cur.items = r.dir, M._browse_items(r)
        record_dir(spec, r.dir)
        local picker = action_state.get_current_picker(prompt_bufnr)
        if not picker then return true end
        pcall(function() picker.prompt_border:change_title(browse_title(spec, r.dir)) end)
        picker:refresh(make_finder(), { reset_prompt = true })
        if select_name then
          vim.defer_fn(function()
            if not vim.api.nvim_buf_is_valid(prompt_bufnr) then return end
            local i = 0
            for e in picker.manager:iter() do
              i = i + 1
              if e.value and e.value.name == select_name then
                pcall(picker.set_selection, picker, picker:get_row(i))
                break
              end
            end
          end, 50)
        end
        return true
      end

      local function parent()
        if cur.dir ~= "/" then load(vim.fs.dirname(cur.dir)) end
      end

      actions.select_default:replace(function()
        local sel = action_state.get_selected_entry()
        if not sel or not sel.value then return end
        local item = sel.value
        if item.is_dir then
          load(item.path)
        else
          actions.close(prompt_bufnr)
          vim.cmd("edit " .. vim.fn.fnameescape(M.format_uri(at(item.path))))
        end
      end)

      local function create(is_folder)
        vim.ui.input({ prompt = is_folder and "New folder: " or "New file: " }, function(input)
          if input == nil then return end
          local r = M.remote_create(at(cur.dir), input, is_folder)
          if not r.ok then
            vim.notify("rustim RemoteBrowse: " .. tostring(r.err), vim.log.levels.ERROR)
            return
          end
          local first = r.path:sub(#((cur.dir == "/" and "" or cur.dir) .. "/") + 1):match("^[^/]+")
          vim.notify((r.existed and "Folder already exists: " or "Created: ") .. r.path)
          load(cur.dir, first)
        end)
      end

      local function delete()
        local sel = action_state.get_selected_entry()
        local item = sel and sel.value
        if not item then return end
        if item.is_parent or not item.name or item.path == "/" or item.path == cur.dir then
          vim.notify("Delete refused: '../' is the parent folder", vim.log.levels.WARN)
          return
        end
        local probe = M.remote_probe(at(item.path))
        if not probe.ok then
          vim.notify("rustim RemoteBrowse: " .. tostring(probe.err), vim.log.levels.ERROR)
          return
        end
        local question = fsops.confirm_text({ { name = item.name, kind = probe.kind, items = probe.items } })
        vim.ui.input({ prompt = question }, function(answer)
          if not fsops.is_yes(answer) then
            vim.notify("Nothing deleted")
            return
          end
          local r = M.remote_delete(at(item.path), probe.kind)
          if not r.ok then
            vim.notify("rustim RemoteBrowse: " .. tostring(r.err), vim.log.levels.ERROR)
            return
          end
          vim.notify("Deleted: " .. item.path)
          load(cur.dir)
        end)
      end

      map("i", "<C-g>", parent)
      map("n", "g", parent)
      map("i", "<A-c>", function() create(false) end)
      map("n", "c", function() create(false) end)
      map("i", "<A-n>", function() create(true) end)
      map("n", "n", function() create(true) end)
      map("i", "<A-d>", delete)
      map("n", "d", delete)
      local ok, help = pcall(require, "config.popup_help")
      if ok then help.attach(prompt_bufnr, map, M.popup_keys.remote_dir) end
      return true
    end,
  }):find()
end

--- Interactive remote folder browser: a Telescope popup with New file /
--- New folder / Delete, or `vim.ui.select` without a UI or Telescope.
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
  record_dir(spec, res.dir)

  if #vim.api.nvim_list_uis() > 0 and pcall(require, "telescope.pickers") then
    return browse_picker(spec, res)
  end
  return browse_select(spec, res)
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
    local label = hosts.label(h)
    local suffix = h.last_dir and ("  " .. h.last_dir) or ""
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
    local label = hosts.label(h) .. (h.last_dir and ("  " .. h.last_dir) or "")
    items[#items + 1] = {
      kind = "host",
      spec = h,
      display = "[host] " .. label,
      ordinal = (h.name or "") .. " " .. hosts.format_host(h) .. " " .. (h.last_dir or ""),
    }
  end
  return items
end

--- Key help for the remote popups (shown by `config.popup_help`).
M.popup_keys = {
  remote_edit = {
    title = "Remote Edit",
    auto = true,
    entries = {
      { key = "<CR>",  desc = "Open file / pick host", group = "Action", primary = true },
      { key = "<C-l>", desc = "Prefill in prompt",     group = "Action", primary = true },
      { key = "<C-s>", desc = "Shell on host",         group = "Host",   primary = true },
      { key = "<C-e>", desc = "Edit host profile",     group = "Host",   primary = true },
      { key = "<C-n>", desc = "New host profile",      group = "Host" },
      { key = "<C-d>", desc = "Remove entry",          group = "Manage", primary = true },
    },
  },
  remote_dir = {
    title = "Remote Folder",
    auto = true,
    entries = {
      { key = "<CR>",  desc = "Open / enter",  group = "Navigate", primary = true },
      { key = "<C-g>", desc = "Parent folder", group = "Navigate", primary = true },
      { key = "<A-c>", desc = "New file",      group = "Files",    primary = true },
      { key = "<A-n>", desc = "New folder",    group = "Files",    primary = true },
      { key = "<A-d>", desc = "Delete",        group = "Files",    primary = true },
      { key = "g",     desc = "Parent folder", group = "Navigate", mode = "n" },
      { key = "c",     desc = "New file",      group = "Files",    mode = "n" },
      { key = "n",     desc = "New folder",    group = "Files",    mode = "n" },
      { key = "d",     desc = "Delete",        group = "Files",    mode = "n" },
    },
  },
  remote_browse = {
    title = "Remote Browse",
    auto = true,
    entries = {
      { key = "<CR>",  desc = "Browse remote dir",     group = "Action", primary = true },
      { key = "<C-l>", desc = "Prefill host",          group = "Action", primary = true },
      { key = "<C-s>", desc = "Shell on host",         group = "Host",   primary = true },
      { key = "<C-e>", desc = "Edit host profile",     group = "Host",   primary = true },
      { key = "<C-n>", desc = "New host profile",      group = "Host" },
      { key = "<C-d>", desc = "Remove host",           group = "Manage", primary = true },
    },
  },
}

--- Host actions shared by the Remote Edit / Remote Browse popups.
function M._map_host_actions(prompt_bufnr, map, keys_name)
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local function selected_host()
    local sel = action_state.get_selected_entry()
    local v = sel and sel.value
    if not v or not v.spec then return nil end
    return v.spec
  end
  map({ "i", "n" }, "<C-s>", function()
    local spec = selected_host()
    if not spec then return end
    actions.close(prompt_bufnr)
    local hosts = require("config.remote_hosts")
    M.open_shell(spec.name or hosts.format_addr(spec))
  end)
  map({ "i", "n" }, "<C-e>", function()
    local spec = selected_host()
    if not spec then return end
    actions.close(prompt_bufnr)
    local prof = require("config.remote_hosts").profile_for(spec) or spec
    vim.schedule(function() M.edit_profile(prof) end)
  end)
  map({ "i", "n" }, "<C-n>", function()
    actions.close(prompt_bufnr)
    vim.schedule(function() M.edit_profile(nil) end)
  end)
  local ok, help = pcall(require, "config.popup_help")
  if ok and M.popup_keys[keys_name] then
    help.attach(prompt_bufnr, map, M.popup_keys[keys_name])
  end
end

--- Create or edit a saved SSH profile with a short series of prompts
--- (`:RemoteProfile`, `<C-e>` / `<C-n>` in the remote popups). Blank answers
--- keep a field empty; `<Esc>` cancels without saving.
---@param existing table|nil
---@param on_done fun(entry: table|nil)|nil
function M.edit_profile(existing, on_done)
  local hosts = require("config.remote_hosts")
  existing = existing and vim.deepcopy(existing) or nil
  local cur = existing or {}
  local prof = {}
  local function finish(entry)
    if on_done then on_done(entry) end
  end
  local steps
  local function ask(i)
    local st = steps[i]
    if not st then
      if existing and existing.keyring == true and prof.keyring ~= true then
        M.keyring.clear(effective_spec(existing))
      end
      local entry, err = hosts.save_profile(prof, existing)
      if not entry then
        vim.notify("RemoteProfile: " .. tostring(err), vim.log.levels.ERROR)
        return finish(nil)
      end
      vim.notify("RemoteProfile: saved " .. hosts.label(entry))
      return finish(entry)
    end
    vim.ui.input({ prompt = st.prompt, default = st.default or "" }, function(ans)
      if ans == nil then
        vim.notify("RemoteProfile: cancelled", vim.log.levels.WARN)
        return finish(nil)
      end
      local err = st.apply(vim.trim(ans))
      if err then
        vim.notify("RemoteProfile: " .. err, vim.log.levels.ERROR)
        return ask(i)
      end
      ask(i + 1)
    end)
  end
  steps = {
    {
      prompt = "SSH address [user@]host[:port]: ",
      default = cur.host and hosts.format_addr(cur) or "",
      apply = function(v)
        local spec, err = M.parse_host(v)
        if not spec then return err or "invalid address" end
        prof.user, prof.host, prof.port = spec.user, spec.host, spec.port
      end,
    },
    {
      prompt = "Name / alias (blank: none): ",
      default = cur.name,
      apply = function(v)
        if v ~= "" and not hosts.valid_name(v) then return "name: letters, digits, . _ - only" end
        prof.name = v ~= "" and v or nil
      end,
    },
    {
      prompt = "Auth: auto, key or password: ",
      default = cur.auth or "auto",
      apply = function(v)
        v = v == "" and "auto" or v:lower()
        if v ~= "auto" and v ~= "key" and v ~= "password" then return "auth must be auto, key or password" end
        prof.auth = v ~= "auto" and v or nil
      end,
    },
    {
      prompt = "Identity file (blank: ssh default / agent): ",
      default = cur.identity_file,
      apply = function(v)
        local path, err = hosts.normalize_identity(v)
        if err then return err end
        prof.identity_file = path
      end,
    },
    {
      prompt = "Jump host [user@]host[:port][,...] (blank: none): ",
      default = cur.jump,
      apply = function(v)
        local jump, err = hosts.normalize_jump(v)
        if err then return err end
        prof.jump = jump
      end,
    },
    {
      prompt = "Start directory (blank: home): ",
      default = cur.last_dir,
      apply = function(v)
        if v:find("[%z\1-\31\127]") then return "control characters are not allowed" end
        prof.last_dir = v ~= "" and v or nil
      end,
    },
  }
  if M.keyring.available() then
    steps[#steps + 1] = {
      prompt = "Keep password in system keyring: yes, no or ask: ",
      default = cur.keyring == true and "yes" or (cur.keyring == false and "no" or "ask"),
      apply = function(v)
        v = v:lower()
        if v == "yes" or v == "y" then prof.keyring = true
        elseif v == "no" or v == "n" then prof.keyring = false
        elseif v == "ask" or v == "" then prof.keyring = nil
        else return "answer yes, no or ask" end
      end,
    }
  end
  ask(1)
end

--- Open the Telescope popup for Remote Edit (`<leader>Re` / `:RemoteEdit`).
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
    prompt_title = "Remote Edit  user@host:/path  (<C-/> keys)",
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
      M._map_host_actions(prompt_bufnr, map, "remote_edit")
      return true
    end,
  }):find()
end

--- Open the Telescope popup for Remote Browse (`<leader>Rb` / `:RemoteBrowse`).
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
    prompt_title = "Remote Browse  user@host[:/dir]  (<C-/> keys)",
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
      M._map_host_actions(prompt_bufnr, map, "remote_browse")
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

  -- Notice edits made on the remote host (async, throttled, never prompts).
  vim.api.nvim_create_autocmd({ "BufEnter", "FocusGained", "CursorHold" }, {
    group = aug,
    callback = function(ev)
      local bufnr = ev.event == "FocusGained" and vim.api.nvim_get_current_buf() or ev.buf
      if buf_meta[bufnr] then
        M.check(bufnr, { auto = true })
      end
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
    local prev = buf_meta[bufnr] or {}
    buf_meta[bufnr] = {
      spec = spec,
      exists = true,
      cksum = res.cksum,
      route = prev.route or "user",
      root_confirmed = prev.root_confirmed,
      gen = (prev.gen or 0) + 1,
    }
    vim.b[bufnr].rustim_remote_changed = nil
    vim.bo[bufnr].modified = false
    vim.notify(string.format("rustim remote (sudo): wrote %s:%s (%d bytes)", spec.host, spec.path, #data))
  end, { bang = true, desc = "Write current remote buffer via remote sudo -S (:RemoteForget clears cached password)" })

  local function host_arg_or_current(arg, cmd)
    arg = vim.trim(arg or "")
    if arg ~= "" then
      local spec, err = M.parse_host(arg)
      if not spec then vim.notify(cmd .. ": " .. tostring(err), vim.log.levels.ERROR) end
      return spec
    end
    local meta = buf_meta[vim.api.nvim_get_current_buf()]
    if meta then return meta.spec end
    vim.notify(cmd .. ": give [user@]host[:port] or a profile name", vim.log.levels.ERROR)
    return nil
  end

  vim.api.nvim_create_user_command("RemoteConnect", function(o)
    local spec = host_arg_or_current(o.args, "RemoteConnect")
    if not spec then return end
    if M.master_alive(spec) then
      vim.notify("rustim remote: already connected")
      return
    end
    -- A key/agent login needs no prompt; otherwise log in interactively.
    local res = run_remote_script(spec, "true", nil, { no_login = true })
    if res.code == 0 then
      vim.notify("rustim remote: connected")
    elseif not M.login(spec) and not M._needs_login(res.stderr) then
      vim.notify("RemoteConnect: " .. vim.trim(res.stderr or ""), vim.log.levels.ERROR)
    end
  end, { nargs = "?", desc = "Log in to an SSH host (password/OTP prompts) and keep the connection" })

  vim.api.nvim_create_user_command("RemoteDisconnect", function(o)
    local spec = host_arg_or_current(o.args, "RemoteDisconnect")
    if not spec then return end
    if M.disconnect(spec) then
      vim.notify("rustim remote: disconnected")
    else
      vim.notify("rustim remote: no open connection", vim.log.levels.WARN)
    end
  end, { nargs = "?", desc = "Close the shared SSH connection to a host" })

  vim.api.nvim_create_user_command("RemoteProfile", function(o)
    local arg = vim.trim(o.args or "")
    local hosts = require("config.remote_hosts")
    local existing = nil
    if arg ~= "" then
      local spec, err = M.parse_host(arg)
      if not spec then
        vim.notify("RemoteProfile: " .. tostring(err), vim.log.levels.ERROR)
        return
      end
      existing = hosts.profile_for(spec) or spec
    end
    M.edit_profile(existing)
  end, { nargs = "?", desc = "Create or edit a saved SSH profile (alias, key, jump host, auth)" })

  vim.api.nvim_create_user_command("RemoteCheck", function()
    M.check(0)
  end, { desc = "Check whether the remote file changed since it was read" })

  vim.api.nvim_create_user_command("RemoteReload", function(o)
    M.reload(0, { force = o.bang })
  end, { bang = true, desc = "Reload the remote file (! discards local edits; `u` restores them)" })

  vim.api.nvim_create_user_command("RemoteDiff", function()
    M.diff(0)
  end, { desc = "Diff the buffer against the current remote file" })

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
