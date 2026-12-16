-- Single source of truth for "trusted" code locations.
-- Outside trusted locations: no rust-analyzer, no .vscode/launch.json for DAP.
--
-- Sources of trust:
--   1. Static roots below (+ env NVIM_TRUSTED_ROOTS="/a:/b"). Set
--      vim.g.rustim_trusted_roots in lua/user/settings.lua to replace the
--      defaults with your own folders.
--   2. Persistent list managed with commands, stored in
--      stdpath("state")/trusted.json (mode 0600):
--        :Trust [dir]      trust a directory (default: cwd) and everything below it
--        :TrustFile [file] trust a single file (default: current buffer)
--        :Untrust [path]   remove (default: current file, else cwd)
--        :TrustList        show all trusted locations
local M = {}
local platform = require("config.platform")

M.default_roots = { "~/dev", "~/projects", "~/work" }

-- Your list replaces the defaults (it does not add to them), so you can also
-- trust fewer folders. Anything that is not a list of strings is ignored, and
-- the defaults stay.
local function configured_roots()
  local list = vim.g.rustim_trusted_roots
  if type(list) ~= "table" then return M.default_roots end
  for _, r in ipairs(list) do
    if type(r) ~= "string" then
      vim.schedule(function()
        vim.notify("rustim: vim.g.rustim_trusted_roots must be a list of strings; using the defaults", vim.log.levels.WARN)
      end)
      return M.default_roots
    end
  end
  return list
end

-- Same rule as :Trust: never your whole home folder or a filesystem root,
-- because that would trust every repository you ever clone.
local function add_root(root)
  local p = vim.fn.expand(root)
  local canon = platform.canon(vim.uv.fs_realpath(p) or p)
  local home = platform.canon(vim.uv.fs_realpath(vim.fn.expand("~")) or vim.fn.expand("~"))
  if canon == nil or canon == home or platform.is_fs_root(canon) then
    vim.schedule(function()
      vim.notify("rustim: refusing trusted root " .. p .. " (home folder or filesystem root)", vim.log.levels.WARN)
    end)
    return
  end
  table.insert(M.roots, p)
end

M.roots = {}
for _, root in ipairs(configured_roots()) do
  add_root(root)
end
-- ":"-separated on Linux/macOS, ";"-separated on Windows (drive letters contain ":").
for _, root in ipairs(platform.split_path_list(vim.env.NVIM_TRUSTED_ROOTS)) do
  add_root(root)
end

local function db_path()
  return vim.fn.stdpath("state") .. "/trusted.json"
end

local function real(p)
  if p == nil or p == "" then return nil end
  p = vim.fn.fnamemodify(vim.fn.expand(p), ":p")
  -- resolve symlinks so ~/dev/link -> /tmp/evil is NOT trusted
  -- canon(): forward slashes, no trailing slash, lower-case on Windows
  local rp = vim.uv.fs_realpath(p)
  if rp then return platform.canon(rp) end
  -- Path does not exist yet (e.g. unsaved new file under macOS /tmp -> /private/tmp).
  -- Resolve the nearest existing ancestor, but refuse dangling symlinks so a symlink
  -- planted inside a trusted dir can never pull an untrusted target into trust.
  local cur = platform.canon(p)
  if not cur then return nil end
  local tail = {}
  while cur do
    local lst = vim.uv.fs_lstat(cur)
    if lst and lst.type == "link" then return nil end
    local crp = vim.uv.fs_realpath(cur)
    if crp then
      local base = platform.canon(crp)
      for i = #tail, 1, -1 do
        base = (base == "/" and "" or base) .. "/" .. tail[i]
      end
      return platform.canon(base)
    end
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then break end
    tail[#tail + 1] = vim.fs.basename(cur)
    cur = parent
  end
  return platform.canon(p)
end

-- { dirs = { [path]=true }, files = { [path]=true } }
local db
local function load()
  if db then return db end
  db = { dirs = {}, files = {} }
  local f = io.open(db_path(), "r")
  if f then
    local ok, data = pcall(vim.json.decode, f:read("*a"))
    f:close()
    if ok and type(data) == "table" then
      db.dirs = type(data.dirs) == "table" and data.dirs or {}
      db.files = type(data.files) == "table" and data.files or {}
    end
  end
  return db
end

function M.reload()
  db = nil
  return load()
end

local function save()
  local p = db_path()
  vim.fn.mkdir(vim.fn.fnamemodify(p, ":h"), "p")
  local f = assert(io.open(p, "w"))
  f:write(vim.json.encode(db))
  f:close()
  vim.uv.fs_chmod(p, tonumber("600", 8))
end

local function under(path, root)
  if path == root then return true end
  return vim.startswith(path, root:sub(-1) == "/" and root or (root .. "/"))
end

---@param path string|nil
function M.is_trusted(path)
  if path == nil or path == "" then return false end
  -- Virtual URI schemes (e.g., rustim-ssh://, scp://, oil://) are never local
  -- trusted roots, even if their path component resembles a trusted local dir.
  if path:match("^[%a][%w+.-]*://") then return false end
  path = real(path)
  if not path then return false end
  -- Temporary local mirrors created for remote SSH editing must never be trusted,
  -- even if a user trusted TMPDIR, stdpath("run"), or stdpath("state").
  for _, kind in ipairs({ "run", "state" }) do
    local base = vim.fn.stdpath(kind)
    if base and base ~= "" then
      local mdir = real(base .. "/rustim-remote")
      if mdir and under(path, mdir) then return false end
    end
  end
  local d = load()
  if d.files[path] then return true end
  for root in pairs(d.dirs) do
    if under(path, root) then return true end
  end
  for _, root in ipairs(M.roots) do
    local r = real(root)
    if r and under(path, r) then return true end
  end
  return false
end

--- Was this exact file trusted with :TrustFile? (Not via a trusted folder.)
---@param path string|nil
---@return boolean
function M.file_explicitly_trusted(path)
  path = real(path)
  return path ~= nil and load().files[path] == true
end

function M.buf_trusted(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr or 0)
  if not M.is_trusted(name) then return false end
  -- A symlink to a trusted file can sit in an untrusted repo. Tools start in the
  -- folder of the link and obey its rust-toolchain.toml, so that folder counts too.
  local dir = real(vim.fs.dirname(name))
  return dir == vim.fs.dirname(real(name)) or M.is_trusted(dir)
end

function M.cwd_trusted()
  return M.is_trusted(vim.uv.cwd())
end

-- Heuristic preflight scan for common Rust/IDE code-execution hooks.
-- Note: this is a heuristic warning and does NOT inspect transitive deps in Cargo.lock.
---@param target string
---@return string[]
function M.preflight_scan(target)
  local p = real(target)
  if not p then return {} end
  local stat = vim.uv.fs_stat(p)
  local root = (stat and stat.type == "file") and vim.fn.fnamemodify(p, ":h") or p
  local findings, seen = {}, {}
  local function note(msg)
    if not seen[msg] then
      seen[msg] = true
      findings[#findings + 1] = msg
    end
  end

  local function read_text(filepath)
    local f = io.open(filepath, "r")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    return content
  end

  local function inspect_crate_dir(dir, prefix)
    if vim.uv.fs_stat(dir .. "/build.rs") then
      note(prefix .. "build.rs (custom build script)")
    end
    local cargo = read_text(dir .. "/Cargo.toml")
    if cargo then
      if cargo:match("proc%-macro%s*=%s*true") then
        note(prefix .. "Cargo.toml defines proc-macro = true")
      end
      if cargo:match("%[build%-dependencies%]") then
        note(prefix .. "Cargo.toml has [build-dependencies]")
      end
      if cargo:match("\n%s*build%s*=%s*[\"']") or cargo:match("^%s*build%s*=%s*[\"']") then
        note(prefix .. "Cargo.toml specifies custom build script")
      end
    end
  end

  inspect_crate_dir(root, "")
  for _, cfg in ipairs({ ".cargo/config.toml", ".cargo/config" }) do
    if vim.uv.fs_stat(root .. "/" .. cfg) then note(cfg .. " (may set rustc-wrapper/runner)") end
  end
  for _, tc in ipairs({ "rust-toolchain.toml", "rust-toolchain" }) do
    if vim.uv.fs_stat(root .. "/" .. tc) then note(tc .. " (overrides toolchain)") end
  end
  if vim.uv.fs_stat(root .. "/.vscode/launch.json") then
    note(".vscode/launch.json (debug launch configs)")
  end
  if vim.uv.fs_stat(root .. "/rust-analyzer.toml") then
    note("rust-analyzer.toml (may override the check command)")
  end
  -- Cargo and rustup also read these from every parent directory.
  local cargo_home = real(vim.env.CARGO_HOME or "~/.cargo")
  for dir in vim.fs.parents(root) do
    for _, cfg in ipairs({ ".cargo/config.toml", ".cargo/config", "rust-toolchain.toml", "rust-toolchain" }) do
      local file = vim.fs.joinpath(dir, cfg)
      if vim.fs.dirname(file) ~= cargo_home and vim.uv.fs_stat(file) then
        note(file .. " (inherited from a parent directory)")
      end
    end
  end

  -- Check 1-level workspace member subdirectories (e.g. crates/*, packages/*, or direct subdirs)
  local scan_dirs = { root }
  for _, sub in ipairs({ "crates", "packages", "libs" }) do
    local s = vim.uv.fs_stat(root .. "/" .. sub)
    if s and s.type == "directory" then scan_dirs[#scan_dirs + 1] = root .. "/" .. sub end
  end
  for _, base in ipairs(scan_dirs) do
    local handle = vim.uv.fs_scandir(base)
    if handle then
      while true do
        local name, t = vim.uv.fs_scandir_next(handle)
        if not name then break end
        if t == "directory" and name ~= ".git" and name ~= "target" and name ~= "node_modules" then
          local rel = (base == root and name or (vim.fn.fnamemodify(base, ":t") .. "/" .. name)) .. "/"
          inspect_crate_dir(base .. "/" .. name, rel)
        end
      end
    end
  end

  return findings
end

-- After untrusting, actively detach/stop rust-analyzer on buffers that are
-- no longer trusted, and terminate DAP if cwd is no longer trusted.
function M.teardown_untrusted()
  local stopped = 0
  local is_library = require("config.rust_library").is_library
  for _, client in ipairs(vim.lsp.get_clients({ name = "rust-analyzer" })) do
    local attached = client.attached_buffers and vim.tbl_keys(client.attached_buffers)
      or vim.lsp.get_buffers_by_client_id(client.id) -- deprecated in 0.13
    local any_trusted = false
    for _, b in ipairs(attached) do
      if M.buf_trusted(b) then
        any_trusted = true
      elseif not is_library(vim.api.nvim_buf_get_name(b)) then -- those go down with the client
        pcall(vim.lsp.buf_detach_client, b, client.id)
      end
    end
    if not any_trusted then
      pcall(function() client:stop() end)
      stopped = stopped + 1
    end
  end
  -- crates.nvim: forget untrusted manifests one by one. crates.hide()/show() act on
  -- every cached buffer, and show() would query crates.io for the untrusted ones again.
  if package.loaded["crates"] then
    for _, client in ipairs(vim.lsp.get_clients({ name = "crates.nvim" })) do
      local any_trusted = false
      for _, b in ipairs(client.attached_buffers and vim.tbl_keys(client.attached_buffers) or {}) do
        if M.buf_trusted(b) then any_trusted = true else pcall(vim.lsp.buf_detach_client, b, client.id) end
      end
      if not any_trusted then
        pcall(function() client:stop() end)
        stopped = stopped + 1
      end
    end
    local ok_state, state = pcall(require, "crates.state")
    for _, b in ipairs(ok_state and vim.tbl_keys(state.buf_cache) or {}) do
      if not M.buf_trusted(b) then
        state.buf_cache[b] = nil
        pcall(function() require("crates.ui").clear(b) end)
        pcall(vim.api.nvim_del_augroup_by_name, "user_crates_buf_" .. b)
      end
    end
  end
  if not M.cwd_trusted() and package.loaded["dap"] then
    local ok, dap = pcall(require, "dap")
    if ok and dap.session() then
      pcall(dap.terminate)
    end
  end
  return stopped
end

-- After trusting, start rust-analyzer and crates.nvim in already-open buffers.
local function reattach()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.bo[b].filetype == "rust" and M.buf_trusted(b)
      and #vim.lsp.get_clients({ bufnr = b, name = "rust-analyzer" }) == 0 then
      vim.api.nvim_buf_call(b, function() pcall(vim.cmd, "RustAnalyzer start") end)
    end
    -- Same for crates.nvim: rerun its own trust-gated start for manifests without a client.
    if vim.api.nvim_buf_is_loaded(b) and vim.fs.basename(vim.api.nvim_buf_get_name(b)) == "Cargo.toml"
      and M.buf_trusted(b) and #vim.lsp.get_clients({ bufnr = b, name = "crates.nvim" }) == 0 then
      vim.api.nvim_buf_call(b, function()
        pcall(vim.api.nvim_exec_autocmds, "BufReadPost", { group = "user_crates_trust_gate", buffer = b })
      end)
    end
  end
end

local function add(kind, path)
  path = real(path)
  if not path then return vim.notify("Trust: no path", vim.log.levels.ERROR) end
  local stat = vim.uv.fs_stat(path)
  if kind == "dirs" and not (stat and stat.type == "directory") then
    return vim.notify("Trust: not a directory: " .. path, vim.log.levels.ERROR)
  end
  if kind == "files" and not (stat and stat.type == "file") then
    return vim.notify("Trust: not a file: " .. path, vim.log.levels.ERROR)
  end
  if path == real("~") or platform.is_fs_root(path) then
    return vim.notify("Trust: refusing to trust " .. path .. " wholesale", vim.log.levels.ERROR)
  end
  local findings = M.preflight_scan(path)
  local scan_note = #findings > 0
    and ("\n\nHeuristic preflight findings (Cargo.lock transitive deps not scanned):\n  - " .. table.concat(findings, "\n  - "))
    or "\n\nHeuristic preflight: no top-level hooks found (Cargo.lock transitive deps not scanned)."
  local msg = ("Trust %s?\n%s\n\nrust-analyzer will run build.rs / proc-macros%s.%s"):format(
    kind == "dirs" and "directory (recursively)" or "file", path,
    kind == "files" and " of the crate containing this file" or " here",
    scan_note)
  if vim.fn.confirm(msg, "&Yes\n&No", 2) ~= 1 then return end
  load()[kind][path] = true
  save()
  vim.notify("Trusted: " .. path)
  reattach()
end

function M.setup_commands()
  local cmd = vim.api.nvim_create_user_command
  cmd("Trust", function(o) add("dirs", o.args ~= "" and o.args or vim.uv.cwd()) end,
    { nargs = "?", complete = "dir", desc = "Trust directory (default: cwd)" })
  cmd("TrustFile", function(o) add("files", o.args ~= "" and o.args or vim.api.nvim_buf_get_name(0)) end,
    { nargs = "?", complete = "file", desc = "Trust file (default: current buffer)" })
  cmd("Untrust", function(o)
    local d = load()
    local cands = o.args ~= "" and { o.args } or { vim.api.nvim_buf_get_name(0), vim.uv.cwd() }
    for _, c in ipairs(cands) do
      local p = real(c)
      if p and (d.files[p] or d.dirs[p]) then
        d.files[p], d.dirs[p] = nil, nil
        save()
        local stopped = M.teardown_untrusted()
        local extra = stopped > 0 and (" (stopped " .. stopped .. " LSP client(s))")
          or (M.is_trusted(p) and " (note: path is still covered by a parent dir or static root)" or "")
        vim.notify("Untrusted: " .. p .. extra)
        return
      end
    end
    vim.notify("Untrust: no explicit entry for that path (may be covered by a parent dir or static root)",
      vim.log.levels.WARN)
  end, { nargs = "?", complete = "file", desc = "Remove trust entry" })
  cmd("TrustList", function()
    local d, lines = load(), { "Static roots:" }
    for _, r in ipairs(M.roots) do lines[#lines + 1] = "  " .. r end
    lines[#lines + 1] = "Trusted dirs:"
    for p in pairs(d.dirs) do lines[#lines + 1] = "  " .. p end
    lines[#lines + 1] = "Trusted files:"
    for p in pairs(d.files) do lines[#lines + 1] = "  " .. p end
    vim.notify(table.concat(lines, "\n"))
  end, { desc = "List trusted locations" })
end

return M
