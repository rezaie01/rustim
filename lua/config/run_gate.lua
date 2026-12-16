-- One gate for every way rustaceanvim starts cargo or a debugger:
--   * CodeLens "Run" / "Debug", :RustLsp runnables / testables  -> tools.executor / test_executor
--   * :RustLsp debuggables, CodeLens "Debug", neotest dap strategy -> rustaceanvim.dap.start
--   * neotest (also the summary window, which bypasses our keymaps) -> adapter.build_spec
-- What matters is the folder cargo runs in: it obeys that folder's rust-toolchain.toml
-- and .cargo/config.toml. Library buffers (~/.cargo/registry, std sources) are attached
-- to a trusted rust-analyzer and show "Run" lenses, but their folder is never trusted.
local trust = require("config.trust")
local platform = require("config.platform")
local M = {}

--- May cargo run in `cwd` on behalf of `file`?
--- Yes if the folder is trusted. Otherwise only for a file trusted with :TrustFile,
--- and only in that file's own crate root (nearest Cargo.toml): that is what the
--- :TrustFile dialog asked about. Never a parent folder, never a filesystem root.
---@param cwd string|nil
---@param file string|nil
---@return boolean
function M.allowed_for_file(cwd, file)
  if type(cwd) ~= "string" or cwd == "" then return false end
  local root = platform.canon(vim.uv.fs_realpath(cwd) or cwd)
  if not root or platform.is_fs_root(root) then return false end
  if trust.is_trusted(root) then return true end
  if type(file) ~= "string" or file == "" or not trust.file_explicitly_trusted(file) then return false end
  local real_file = vim.uv.fs_realpath(file) or file
  local cargo = vim.fs.find("Cargo.toml", { path = vim.fs.dirname(real_file), upward = true })[1]
  local crate = cargo and platform.canon(vim.uv.fs_realpath(vim.fs.dirname(cargo)) or vim.fs.dirname(cargo))
  return crate ~= nil and crate == root
end

--- Same, for buffer `buf` (default: current buffer).
---@param cwd string|nil
---@param buf integer|nil
---@return boolean
function M.allowed(cwd, buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) or nil
  return M.allowed_for_file(cwd, name)
end

local function blocked(what, cwd)
  vim.notify(("%s blocked: %s is outside trusted roots — use :Trust first"):format(what, tostring(cwd)),
    vim.log.levels.WARN)
end

--- Wrap a rustaceanvim executor so it refuses untrusted working directories.
---@param inner { execute_command: fun(cmd: string, args: string[], cwd: string|nil, opts: table|nil) }
function M.executor(inner)
  return {
    execute_command = function(cmd, args, cwd, opts)
      if not M.allowed(cwd, opts and opts.bufnr) then return blocked("cargo " .. ((args or {})[1] or ""), cwd) end
      return inner.execute_command(cmd, args, cwd, opts)
    end,
  }
end

--- Gate rustaceanvim.dap.start (builds with cargo, then launches codelldb). Idempotent.
function M.install_dap_gate()
  local ok, rt_dap = pcall(require, "rustaceanvim.dap")
  if not ok or rt_dap._trust_gated then return end
  local orig = rt_dap.start
  rt_dap.start = function(args, verbose, callback, on_error)
    local cwd = args and args.workspaceRoot
    if not M.allowed(cwd) then
      blocked("Debug build", cwd)
      if type(on_error) == "function" then pcall(on_error, "blocked by trust gate") end
      return
    end
    return orig(args, verbose, callback, on_error)
  end
  rt_dap._trust_gated = true
end

--- A neotest adapter whose build_spec refuses untrusted working directories.
--- build_spec may return one spec or a list of specs: every cwd is checked.
function M.neotest_adapter(adapter)
  return setmetatable({
    build_spec = function(run_args)
      local spec = adapter.build_spec(run_args)
      if spec == nil then return nil end
      local pos = run_args and run_args.tree and run_args.tree:data()
      local file = pos and pos.path
      local specs = spec.command and { spec } or spec
      for _, s in ipairs(specs) do
        if not M.allowed_for_file(s.cwd or vim.uv.cwd(), file) then
          blocked("neotest", s.cwd or vim.uv.cwd())
          return nil
        end
      end
      return spec
    end,
  }, { __index = adapter })
end

return M
