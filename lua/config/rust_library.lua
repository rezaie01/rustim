-- Language features inside dependency and standard-library sources.
--
-- `gd` on `HashMap::new` lands in ~/.rustup/..., outside every trusted root, so
-- the trust gate keeps rust-analyzer off and the jump is a dead end. Trusting
-- ~/.cargo or ~/.rustup would fix that at the price of the gate: opening a
-- crate there on its own would then run its build.rs.
--
-- Instead, library buffers are *attached* to a rust-analyzer that is already
-- running for a trusted project. Nothing in here can start a server, and the
-- buffers are read-only. Without a running trusted client nothing happens.
local trust = require("config.trust")
local M = {}

local function real(p)
  -- canon(): forward slashes + lower-case on Windows, so prefix checks work on every OS
  return require("config.platform").canon(vim.uv.fs_realpath(p) or p)
end

--- Is `path` (symlinks resolved) part of a registry crate, git dependency or
--- the standard-library sources?
---@param path string|nil
---@return boolean
function M.is_library(path)
  if type(path) ~= "string" or path == "" then return false end
  path = real(path)
  local cargo = real(vim.env.CARGO_HOME or (vim.uv.os_homedir() .. "/.cargo"))
  local rustup = real(vim.env.RUSTUP_HOME or (vim.uv.os_homedir() .. "/.rustup"))
  for _, dir in ipairs({ cargo .. "/registry/src/", cargo .. "/git/checkouts/" }) do
    if vim.startswith(path, dir) then return true end
  end
  local toolchains = rustup .. "/toolchains/"
  return vim.startswith(path, toolchains)
    and path:sub(#toolchains + 1):match("^[^/]+/lib/rustlib/src/") ~= nil
end

---@param client vim.lsp.Client
local function serves_trusted_buffer(client)
  for b in pairs(client.attached_buffers) do
    if vim.api.nvim_buf_is_valid(b) and trust.buf_trusted(b) then return true end
  end
  return false
end

--- The client to reuse: the one of the buffer we jumped from, else the newest.
---@return vim.lsp.Client|nil
local function find_client()
  local alt = vim.fn.bufnr("#")
  local best
  for _, c in ipairs(vim.lsp.get_clients({ name = "rust-analyzer" })) do
    if not c:is_stopped() and serves_trusted_buffer(c) then
      if alt > 0 and c.attached_buffers[alt] then return c end
      if not best or c.id > best.id then best = c end
    end
  end
  return best
end

---@param buf integer
---@return boolean attached
function M.attach(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if vim.bo[buf].buftype ~= "" or not M.is_library(name) or trust.is_trusted(name) then return false end
  vim.bo[buf].readonly = true
  vim.bo[buf].modifiable = false
  vim.diagnostic.enable(false, { bufnr = buf }) -- nothing to fix in here
  local client = find_client()
  return client ~= nil and vim.lsp.buf_attach_client(buf, client.id)
end

function M.setup()
  vim.api.nvim_create_autocmd("FileType", {
    group = vim.api.nvim_create_augroup("user_rust_library", { clear = true }),
    pattern = "rust",
    callback = function(ev)
      -- Scheduled: by then the jump is complete, so `#` is the originating buffer.
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(ev.buf) then M.attach(ev.buf) end
      end)
    end,
  })
end

return M
