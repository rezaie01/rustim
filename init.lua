-- rustim: hardened Neovim distribution. Requires Nvim >= 0.12.3 (CVE-2026-11487); running 0.13.
vim.g.mapleader = " "
vim.g.maplocalleader = "\\"

require("config.platform").setup() -- OS + terminal differences, before anything else
require("config.options")
require("config.keymaps")
require("config.autocmds")
require("config.identity").setup()
require("config.startscreen").setup()
require("config.trust").setup_commands()
require("config.projects").setup()
require("config.recent").setup()
require("config.jj").setup()
require("config.rust_library").setup()
require("config.ui_select").setup()
require("config.remote").setup()

-- Bootstrap lazy.nvim (stable tag, not HEAD)
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not vim.uv.fs_stat(lazypath) then
  local out = vim.fn.system({
    "git", "clone", "--filter=blob:none", "--branch=stable",
    "https://github.com/folke/lazy.nvim.git", lazypath,
  })
  if vim.v.shell_error ~= 0 then
    vim.api.nvim_echo({ { "Failed to clone lazy.nvim:\n" .. out, "ErrorMsg" } }, true, {})
    return
  end
end
vim.opt.rtp:prepend(lazypath)

-- After an upgrade, restore plugins to the shipped lazy-lock.json instead of
-- letting the missing-plugin install rewrite it with old commits (lock_sync.lua).
local lock_sync = require("config.lock_sync")
local restore_needed = lock_sync.before_setup(
  vim.fn.stdpath("config") .. "/lazy-lock.json", vim.fn.stdpath("data") .. "/lazy")

require("lazy").setup({
  spec = { { import = "plugins" } },
  rocks = { enabled = false },          -- no LuaRocks supply-chain surface
  checker = { enabled = false },        -- never auto-check upstream
  change_detection = { notify = false },
  install = { missing = not restore_needed, colorscheme = { "tokyonight", "habamax" } },
  performance = {
    rtp = { disabled_plugins = { "gzip", "tarPlugin", "tohtml", "tutor", "zipPlugin" } },
  },
})
lock_sync.after_setup()
