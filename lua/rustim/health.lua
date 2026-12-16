-- `:checkhealth rustim`
-- Security note: never executes `cargo`, `rustc`, or `rust-analyzer` in cwd,
-- because a repo's `rust-toolchain.toml` can trigger toolchain downloads or
-- execute untrusted binaries. Checks use `executable()` / `exepath()` / `fs_stat()` only.
local M = {}

function M.check()
  local h = vim.health
  local identity = require("config.identity")
  local platform = require("config.platform")
  local trust = require("config.trust")

  h.start("rustim")

  -- 1. Identity & engine version
  local ver = identity.version()
  if ver == "unknown" then
    h.warn("rustim version: unknown (VERSION file missing at " .. identity.config_root() .. "/VERSION)")
  else
    h.ok("rustim " .. ver)
  end

  local v = vim.version()
  local nv = identity.nvim_version()
  if vim.version.ge(v, { 0, 12, 3 }) then
    h.ok("Based on NVIM " .. nv .. " (>= 0.12.3)")
  else
    h.error("Based on NVIM " .. nv .. " (rustim requires Neovim >= 0.12.3 for CVE-2026-11487)")
  end

  h.info("Config root: " .. identity.config_root())
  h.info("NVIM_APPNAME: " .. (vim.env.NVIM_APPNAME or "(unset -> nvim)"))

  -- 2. Platform & terminal capabilities
  local os_name = platform.is_mac and "macOS" or (platform.is_win and "Windows" or "Linux")
  h.info("Platform: " .. os_name .. (platform.is_ssh and " (SSH)" or "") .. (platform.in_tmux and " (tmux)" or ""))
  h.info("Nerd Font: " .. tostring(vim.g.have_nerd_font ~= false) .. ", border: " .. platform.border())

  -- 3. Trust state
  local cwd_ok = trust.cwd_trusted()
  h.info("Current directory trusted: " .. (cwd_ok and "yes" or "no") .. " (configured roots: " .. #trust.roots .. ")")

  -- 4. External tools (path/stat checks only — never execute in untrusted cwd)
  local function check_bin(name, required)
    local p = vim.fn.exepath(name)
    if p ~= "" then
      h.ok(name .. ": " .. p)
    elseif required then
      h.error(name .. ": not found in PATH")
    else
      h.warn(name .. ": not found in PATH (optional)")
    end
  end

  check_bin("cargo", false)
  local ra = platform.cargo_bin("rust-analyzer")
  if vim.uv.fs_stat(ra) then
    h.ok("rust-analyzer (rustup proxy): " .. ra)
  else
    local ra_path = vim.fn.exepath("rust-analyzer")
    if ra_path ~= "" then
      h.warn("rust-analyzer found on PATH (" .. ra_path .. "), but rustim prefers " .. ra)
    else
      h.warn("rust-analyzer: not found at " .. ra)
    end
  end
  local lldb = platform.codelldb()
  if lldb then
    h.ok("codelldb: " .. lldb.adapter)
  else
    h.info("codelldb: not installed (optional, for DAP debugging)")
  end
  check_bin("rg", false)
  check_bin("tree-sitter", false)
end

return M
