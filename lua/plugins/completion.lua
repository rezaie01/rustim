-- blink.cmp: fuzzy matcher. Never downloads prebuilt binaries from inside Neovim.
-- If the installer or release bundle placed a SHA-256-verified library in vendor/,
-- copy it into target/release; otherwise compile from source with local cargo.
local platform = require("config.platform")

local function blink_lib_name()
  if platform.is_win then return "blink_cmp_fuzzy.dll" end
  if platform.is_mac then return "libblink_cmp_fuzzy.dylib" end
  return "libblink_cmp_fuzzy.so"
end

local function find_vendor_blink_lib()
  local lib = blink_lib_name()
  local roots = {}
  if vim.env.RUSTIM_VENDOR and vim.env.RUSTIM_VENDOR ~= "" then
    roots[#roots + 1] = vim.env.RUSTIM_VENDOR
  end
  local xdg_data = (vim.env.XDG_DATA_HOME and vim.env.XDG_DATA_HOME ~= "")
    and vim.env.XDG_DATA_HOME or ((vim.uv.os_homedir() or "") .. "/.local/share")
  roots[#roots + 1] = xdg_data .. "/rustim/vendor"
  roots[#roots + 1] = vim.fn.stdpath("data") .. "/vendor"

  for _, root in ipairs(roots) do
    -- Primary layout created by install.sh --prebuilt: $VENDOR/lib/libblink_cmp_fuzzy.<ext>
    local direct_lib = root .. "/lib/" .. lib
    if vim.uv.fs_stat(direct_lib) then return direct_lib end
    -- Fallback: versioned folder $VENDOR/blink.cmp-<ver>/libblink_cmp_fuzzy.<ext>
    local fd = vim.uv.fs_scandir(root)
    if fd then
      while true do
        local name = vim.uv.fs_scandir_next(fd)
        if not name then break end
        if name:match("^blink%.cmp%-") then
          local cand = root .. "/" .. name .. "/" .. lib
          if vim.uv.fs_stat(cand) then return cand end
        end
      end
    end
  end
  return nil
end

local function build_blink(plugin)
  local vendor_lib = find_vendor_blink_lib()
  if vendor_lib then
    local target_dir = plugin.dir .. "/target/release"
    vim.fn.mkdir(target_dir, "p")
    local dst = target_dir .. "/" .. blink_lib_name()
    assert(vim.uv.fs_copyfile(vendor_lib, dst), "failed to copy verified blink.cmp library")
    return
  end
  if vim.fn.executable("cargo") == 1 then
    local res = vim.system({ "cargo", "build", "--release" }, { cwd = plugin.dir, text = true }):wait()
    if res.code ~= 0 then
      error("blink.cmp cargo build failed:\n" .. (res.stderr or ""))
    end
  end
  -- Neither vendor lib nor cargo present: prefer_rust_with_warning falls back to Lua.
end

return {
  "saghen/blink.cmp",
  version = "1.*",
  build = build_blink,
  event = { "InsertEnter", "CmdlineEnter" }, -- cmdline keys work from the first ':'
  opts = {
    -- <Tab> accepts in insert mode; cmdline: <Up>/<Down> move, <Tab>/<Right>
    -- accept, <Left> back to the parent folder. See lua/config/completion_keys.lua.
    keymap = require("config.completion_keys").insert,
    cmdline = { keymap = require("config.completion_keys").cmdline },
    -- No Nerd Font: short text kinds instead of PUA glyphs (blink's defaults are all Nerd Font).
    appearance = vim.g.have_nerd_font == false and {
      kind_icons = {
        Text = "txt", Method = "fn", Function = "fn", Constructor = "new", Field = "fld", Variable = "var",
        Property = "prop", Class = "cls", Interface = "if", Struct = "st", Module = "mod", Unit = "unit",
        Value = "val", Enum = "enum", EnumMember = "emem", Keyword = "kw", Constant = "const",
        Snippet = "snip", Color = "col", File = "file", Reference = "ref", Folder = "dir", Event = "ev",
        Operator = "op", TypeParameter = "T",
      },
    } or nil,
    completion = { documentation = { auto_show = true } },
    signature = { enabled = true },
    sources = { default = { "lsp", "path", "buffer" } },
    fuzzy = {
      implementation = "prefer_rust_with_warning",
      prebuilt_binaries = { download = false },
    },
  },
}
