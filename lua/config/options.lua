local o = vim.o

-- Security
o.exrc = false        -- no project-local .nvim.lua / .exrc
o.secure = true
o.modeline = false    -- no in-file option parsing
o.modelines = 0

-- UI
o.number = true
o.relativenumber = true
o.signcolumn = "yes"
o.cursorline = true
-- termguicolors: NOT set here. Nvim auto-detects truecolor (COLORTERM / XTGETTCAP, also via
-- tmux and SSH); forcing it breaks TERM=linux and 256-colour terminals. Override: NVIM_TRUECOLOR=1/0.
o.scrolloff = 8
o.splitright = true
o.splitbelow = true
o.wrap = false
o.showmode = false
o.winborder = require("config.platform").border() -- "single" on Linux VT / non-UTF-8 locale
o.title = true
o.titlestring = "%{v:lua.require('config.identity').title()}"
vim.opt.shortmess:append("I") -- suppress built-in Neovim intro; startscreen.lua shows rustim's

-- Editing
o.expandtab = true
o.shiftwidth = 4
o.tabstop = 4
o.smartindent = true
o.ignorecase = true
o.smartcase = true
o.undofile = true
o.updatetime = 250
o.timeoutlen = 400
o.clipboard = "" -- keep y/d/c/x internal; use <leader>y / <leader>p for system clipboard
o.mouse = "a"
o.foldlevelstart = 99
