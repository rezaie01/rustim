-- One place for every OS / terminal difference. Everything else asks this module
-- instead of hard-coding "/", ":", ".so", "~/.cargo/bin" or "make".
-- Pure Lua (no plugins), so it can be loaded first and unit-tested headless.
local M = {}

local has = function(f) return vim.fn.has(f) == 1 end

M.is_win = has("win32")
M.is_mac = has("mac") or has("macunix")
M.is_wsl = has("wsl")
M.is_linux = not M.is_win and not M.is_mac

-- Separator for lists of paths in env vars (PATH, NVIM_TRUSTED_ROOTS).
-- On Windows ":" is part of "C:\..." so it cannot be the separator.
M.list_sep = M.is_win and ";" or ":"

local function env(name)
  local v = vim.env[name]
  return (v ~= nil and v ~= "") and v or nil
end

--- Read a RUSTIM_* env var first, falling back to NVIM_* when unset/empty.
--- If both are set, RUSTIM_* wins.
---@param rustim_name string
---@param nvim_name string
---@return string|nil
function M.env_pref(rustim_name, nvim_name)
  return env(rustim_name) or env(nvim_name)
end

--- Split a path list from an env var using the OS list separator.
---@param value string|nil
---@return string[]
function M.split_path_list(value)
  local out = {}
  for part in (value or ""):gmatch("[^" .. M.list_sep .. "]+") do
    out[#out + 1] = part
  end
  return out
end

--- Canonical form for comparing paths: forward slashes, no trailing slash,
--- lower-case on Windows (NTFS is case-insensitive, so "C:\Dev" == "c:/dev").
--- Drive roots keep their slash ("c:/"), the POSIX root stays "/".
---@param p string|nil
---@return string|nil
function M.canon(p)
  if p == nil or p == "" then return nil end
  p = vim.fs.normalize(p, { win = M.is_win })
  if M.is_win then p = p:gsub("\\", "/"):lower() end
  if #p > 1 and not p:match("^%a:/$") then p = p:gsub("/+$", "") end
  return p
end

--- True for "/", "c:/", "//server/share"-style roots that must never be trusted wholesale.
---@param p string|nil canonical path
function M.is_fs_root(p)
  return p == "/" or (p ~= nil and (p:match("^%a:/?$") ~= nil or p:match("^//[^/]+/[^/]+/?$") ~= nil))
end

--- `name` plus ".exe" on Windows.
function M.exe(name)
  return M.is_win and (name .. ".exe") or name
end

--- Absolute path of a rustup/cargo-installed binary: $CARGO_HOME/bin, else ~/.cargo/bin.
--- Deliberately NOT a PATH lookup: rust-analyzer must be the rustup proxy, not a
--- binary that happens to sit earlier on PATH (or in Mason).
---@param name string
---@return string
function M.cargo_bin(name)
  local home = env("CARGO_HOME") or (vim.uv.os_homedir() .. "/.cargo")
  return M.canon(home) .. "/bin/" .. M.exe(name)
end

--- codelldb adapter + liblldb from a Mason install, per OS. nil if not installed.
---@param mason_root string|nil defaults to stdpath("data")/mason
---@return { adapter: string, lib: string }|nil
function M.codelldb(mason_root)
  local ext = (mason_root or (vim.fn.stdpath("data") .. "/mason")) .. "/packages/codelldb/extension/"
  local adapter = ext .. "adapter/" .. M.exe("codelldb")
  local lib
  if M.is_win then
    lib = ext .. "lldb/bin/liblldb.dll"
  elseif M.is_mac then
    lib = ext .. "lldb/lib/liblldb.dylib"
  else
    lib = ext .. "lldb/lib/liblldb.so"
  end
  if vim.uv.fs_stat(adapter) and vim.uv.fs_stat(lib) then
    return { adapter = adapter, lib = lib }
  end
  return nil
end

--- True if a usable C compiler is available. On macOS without Xcode Command Line
--- Tools, /usr/bin/{cc,clang,make} exist as xcrun shims that fail; check
--- `xcode-select -p` first so we do not trigger the GUI install dialog.
function M.has_c_compiler()
  if M.is_mac then
    local ok, res = pcall(function()
      return vim.system({ "xcode-select", "-p" }, { text = true }):wait(300)
    end)
    if not ok or res.code ~= 0 then return false end
  end
  return vim.fn.executable("cc") == 1 or vim.fn.executable("gcc") == 1 or vim.fn.executable("clang") == 1
end

--- Build command for telescope-fzf-native: make where available, cmake if present,
--- or nil when no build tool is installed (telescope.lua falls back to its Lua sorter).
function M.fzf_native_build()
  if not M.is_win and vim.fn.executable("make") == 1 and M.has_c_compiler() then
    return "make"
  end
  if vim.fn.executable("cmake") == 1 then
    return "cmake -S. -Bbuild -DCMAKE_BUILD_TYPE=Release && cmake --build build --config Release"
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- Terminal capabilities
-- ---------------------------------------------------------------------------

M.is_ssh = env("SSH_TTY") ~= nil or env("SSH_CONNECTION") ~= nil
M.in_tmux = env("TMUX") ~= nil

--- Explicit truecolor override from NVIM_TRUECOLOR=1/0, else nil
--- (nil = let Nvim 0.10+ auto-detect via COLORTERM / XTGETTCAP, which also
--- works through tmux and SSH). Setting 'termguicolors' ourselves would
--- disable that detection, so we only set it when the user asks.
---@return boolean|nil
function M.truecolor_override()
  local v = M.env_pref("RUSTIM_TRUECOLOR", "NVIM_TRUECOLOR")
  if v == nil then return nil end
  return v ~= "0" and v:lower() ~= "false"
end

--- True when a font family or file name is a Nerd Font ("JetBrainsMono Nerd Font",
--- "Symbols Nerd Font Mono", "HackNerdFont-Regular.ttf").
---@param name string
function M.is_nerd_font_name(name)
  local l = name:lower()
  if l:find("nerd ?font") or l:find("nerdfont") then return true end
  -- v3 short families: "JetBrainsMono NF", "Hack NFM", "MesloLGS NF" (case-sensitive whole word)
  return name:find("%f[%w]NF[MP]?%f[%W]") ~= nil
end

-- Font folders per OS for the file-name scan (macOS, Windows; Linux asks fontconfig).
local function font_dirs()
  local home = vim.uv.os_homedir() or ""
  if M.is_mac then return { home .. "/Library/Fonts", "/Library/Fonts" } end
  if M.is_win then
    local dirs = {}
    if env("LOCALAPPDATA") then dirs[#dirs + 1] = env("LOCALAPPDATA") .. "/Microsoft/Windows/Fonts" end
    dirs[#dirs + 1] = (env("WINDIR") or "C:/Windows") .. "/Fonts"
    return dirs
  end
  return {}
end

--- Is a Nerd Font installed on THIS machine? true/false when we can tell, nil when we cannot
--- (SSH: the font lives on the client; WSL: on the Windows side; no fontconfig; probe timed out).
--- Linux/BSD: `fc-list : family` (~10 ms), killed after 300 ms. macOS/Windows: font folder names.
---@return boolean|nil
function M.nerd_font_installed()
  if M.is_ssh or M.is_wsl then return nil end
  if M.is_mac or M.is_win then
    local dirs, readable = font_dirs(), false
    local function scan_dir(dir, depth)
      local fd = vim.uv.fs_scandir(dir)
      if not fd then return false end
      readable = true
      while true do
        local name, typ = vim.uv.fs_scandir_next(fd)
        if not name then break end
        if M.is_nerd_font_name(name) then return true end
        if depth > 0 and (typ == "directory" or typ == "link" or typ == nil) then
          local sub = dir .. "/" .. name
          local st = typ == "directory" and { type = "directory" } or vim.uv.fs_stat(sub)
          if st and st.type == "directory" and scan_dir(sub, depth - 1) then return true end
        end
      end
      return false
    end
    for _, dir in ipairs(dirs) do
      if scan_dir(dir, 1) then return true end
    end
    if readable then return false end
    return nil
  end
  if vim.fn.executable("fc-list") ~= 1 then return nil end
  local ok, res = pcall(function()
    return vim.system({ "fc-list", ":", "family" }, { text = true }):wait(300)
  end)
  if not ok or res.code ~= 0 or not res.stdout or res.stdout == "" then return nil end
  for line in res.stdout:gmatch("[^\n]+") do
    if M.is_nerd_font_name(line) then return true end
  end
  return false
end

--- Terminals that draw Nerd Font symbols from a built-in font, whatever font is installed
--- (kitty: https://sw.kovidgoyal.net/kitty/faq/#kitty-is-not-able-to-use-my-favorite-font).
--- Their env vars survive into tmux started from them.
local function terminal_bundles_nerd_symbols()
  return env("GHOSTTY_RESOURCES_DIR") ~= nil or env("WEZTERM_EXECUTABLE") ~= nil
    or env("KITTY_WINDOW_ID") ~= nil or env("TERM") == "xterm-kitty"
    or env("TERM_PROGRAM") == "ghostty" or env("TERM_PROGRAM") == "WezTerm"
end

--- Whether to use Nerd Font glyphs. NVIM_NERD_FONT=1/0 overrides. Otherwise: off on the
--- Linux VT, macOS Terminal and the Windows console host; on in terminals with built-in
--- symbols; else on only if a Nerd Font is installed, and on when that cannot be checked (SSH).
---@return boolean
function M.nerd_font()
  local v = M.env_pref("RUSTIM_NERD_FONT", "NVIM_NERD_FONT")
  if v ~= nil then return v ~= "0" and v:lower() ~= "false" end
  local term = env("TERM") or ""
  if term == "linux" or term:match("^vt%d") or term == "dumb" then return false end
  -- macOS Terminal.app: font is rarely switched to a Nerd Font, unlike iTerm2/kitty/WezTerm users.
  if env("TERM_PROGRAM") == "Apple_Terminal" then return false end
  -- Windows: Windows Terminal sets WT_SESSION; plain conhost does not.
  if M.is_win and not env("WT_SESSION") and not env("TERM_PROGRAM") then return false end
  if terminal_bundles_nerd_symbols() then return true end
  local installed = M.nerd_font_installed()
  if installed == nil then return true end
  return installed
end

--- Float border that renders everywhere: rounded corners need a full Unicode font;
--- the Linux VT font and non-UTF-8 locales only have the plain box-drawing set.
---@return string
function M.border()
  local term = env("TERM") or ""
  local loc = env("LC_ALL") or env("LC_CTYPE") or env("LANG") or ""
  if term == "linux" or term:match("^vt%d") or (loc ~= "" and not loc:lower():match("utf%-?8")) then
    return "single"
  end
  return "rounded"
end

--- Clipboard provider that works the same everywhere.
--- Local sessions keep Nvim's auto-detected provider (wl-copy, xclip, pbcopy,
--- win32yank, clip.exe on WSL). Over SSH, or with no provider at all, copy goes
--- through OSC 52 (the terminal sets the clipboard of the machine you sit at).
--- Paste over OSC 52 is not used: many terminals block or prompt for it, so
--- "+p" pastes what was last yanked in this Nvim instead.
---@return table|nil value for vim.g.clipboard, nil = keep Nvim's default
function M.clipboard()
  local mode = M.env_pref("RUSTIM_CLIPBOARD", "NVIM_CLIPBOARD") -- "osc52" | "system" to force
  if mode == "system" then return nil end
  -- Without SSH, Nvim >= 0.10 already falls back to OSC 52 when no local tool exists.
  -- Over SSH a local tool (xclip with a forwarded/stale DISPLAY) copies to the wrong machine.
  if mode ~= "osc52" and not M.is_ssh then return nil end
  local ok, osc52 = pcall(require, "vim.ui.clipboard.osc52")
  if not ok then return nil end
  local function paste()
    return { vim.fn.split(vim.fn.getreg(""), "\n"), vim.fn.getregtype("") }
  end
  return {
    name = "OSC 52 (copy) / unnamed (paste)",
    copy = { ["+"] = osc52.copy("+"), ["*"] = osc52.copy("*") },
    paste = { ["+"] = paste, ["*"] = paste },
  }
end

--- Windows shell: PowerShell 7 when present, with the settings from :h shell-powershell.
function M.setup_shell()
  if not M.is_win then return end
  local ps = vim.fn.executable("pwsh") == 1 and "pwsh" or (vim.fn.executable("powershell") == 1 and "powershell")
  if not ps then return end
  vim.o.shell = ps
  vim.o.shellcmdflag = "-NoLogo -NonInteractive -ExecutionPolicy RemoteSigned -Command "
    .. "[Console]::InputEncoding=[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new();"
    .. "$PSDefaultParameterValues['Out-File:Encoding']='utf8';$PSStyle.OutputRendering='plaintext';"
  vim.o.shellredir = '2>&1 | %%{ "$_" } | Out-File %s; exit $LastExitCode'
  vim.o.shellpipe = '2>&1 | %%{ "$_" } | Tee-Object %s; exit $LastExitCode'
  vim.o.shellquote = ""
  vim.o.shellxquote = ""
end

--- Apply terminal/OS settings. Called once from init.lua before plugins load.
function M.setup()
  local tc = M.truecolor_override()
  if tc ~= nil then vim.o.termguicolors = tc end
  vim.g.have_nerd_font = M.nerd_font()
  -- vim.g.clipboard must be set before the first clipboard access.
  local cb = M.clipboard()
  if cb then vim.g.clipboard = cb end
  M.setup_shell()
end

return M
