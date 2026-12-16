-- lua/user/settings.lua: runs first, before rustim sets anything up.
-- Copy this folder to lua/user/ in your checkout and edit it. lua/user/ is
-- ignored by git, so your settings survive `git pull` and never get pushed.
--
--   cp -R docs/user-example lua/user

-- Folders whose Rust code you trust (rust-analyzer, cargo, debugger run there).
-- Replaces the defaults ~/dev, ~/projects, ~/work. Keep it short: everything
-- below these folders is trusted, including what you clone there later.
-- vim.g.rustim_trusted_roots = { "~/code", "~/work" }

-- A different leader key (rustim's default is Space).
-- vim.g.mapleader = ","
