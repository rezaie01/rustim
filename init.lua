-- rustim: hardened Neovim distribution. Requires Nvim >= 0.12.3 (CVE-2026-11487); running 0.13.
vim.g.mapleader = " "
vim.g.maplocalleader = "\\"

-- Your own settings live in lua/user/ (ignored by git, so `git pull` never
-- touches them and nothing personal lands in the repo). Every file there is
-- optional; docs/user-example/ has commented templates. See USERGUIDE §13.
--   settings.lua  runs now, before rustim sets anything up: vim.g.* knobs
--                 such as vim.g.rustim_trusted_roots, or a different leader.
--   init.lua      runs last: override options, keys, autocommands.
--   plugins/*.lua extra lazy.nvim plugin specs, loaded with rustim's own.
local user_dir = vim.fn.stdpath("config") .. "/lua/user"
local function load_user(name)
  if not vim.uv.fs_stat(user_dir .. "/" .. name .. ".lua") then return end
  local ok, err = pcall(require, "user." .. name)
  if not ok then
    -- A mistake in your own file must not stop the editor from starting.
    vim.schedule(function()
      vim.notify("rustim: error in lua/user/" .. name .. ".lua:\n" .. tostring(err), vim.log.levels.ERROR)
    end)
  end
end
load_user("settings")

require("config.platform").setup() -- OS + terminal differences, before anything else
require("config.options")
require("config.keymaps")
require("config.autocmds")
require("config.trust").setup_commands()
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

local spec = { { import = "plugins" } }
if vim.uv.fs_stat(user_dir .. "/plugins") then
  table.insert(spec, { import = "user.plugins" })
end

require("lazy").setup({
  spec = spec,
  -- With your own plugins, lazy writes lua/user/lazy-lock.json, not the repo's.
  lockfile = require("config.lockfile").resolve(vim.fn.stdpath("config") .. "/lazy-lock.json", user_dir),
  rocks = { enabled = false },          -- no LuaRocks supply-chain surface
  checker = { enabled = false },        -- never auto-check upstream
  change_detection = { notify = false },
  install = { colorscheme = { "tokyonight", "habamax" } },
  performance = {
    rtp = { disabled_plugins = { "gzip", "tarPlugin", "tohtml", "tutor", "zipPlugin" } },
  },
})

load_user("init")
