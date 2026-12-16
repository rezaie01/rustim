-- Rigorous theme quality, highlight coverage, and WCAG 2.1 contrast test suite.
-- Run with:
--   XDG_STATE_HOME=/tmp/nvim-test-state nvim --headless --clean -u NONE -l tests/themes.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)

local passed, failed = 0, 0
local failures = {}

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    io.write(string.format("  [PASS] %s\n", name))
  else
    failed = failed + 1
    failures[#failures + 1] = { name = name, err = tostring(err) }
    io.write(string.format("  [FAIL] %s: %s\n", name, tostring(err)))
  end
end

local function truthy(val, msg)
  if not val then error(msg or "expected truthy value", 2) end
end

local function is_hex(s)
  return type(s) == "string" and s:match("^#%x%x%x%x%x%x$") ~= nil
end

-- WCAG 2.1 relative luminance & contrast ratio
local function hex_to_lum(hex)
  local r = tonumber(hex:sub(2, 3), 16) / 255
  local g = tonumber(hex:sub(4, 5), 16) / 255
  local b = tonumber(hex:sub(6, 7), 16) / 255
  local function lin(c)
    return c <= 0.03928 and (c / 12.92) or (((c + 0.055) / 1.055) ^ 2.4)
  end
  return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
end

local function contrast(hex1, hex2)
  local l1, l2 = hex_to_lum(hex1), hex_to_lum(hex2)
  if l1 < l2 then l1, l2 = l2, l1 end
  return (l1 + 0.05) / (l2 + 0.05)
end

local themes = {
  { name = "abyssal-ember", mod = "themes.abyssal_ember" },
  { name = "veridian-noir", mod = "themes.veridian_noir" },
  { name = "solaris-velvet", mod = "themes.solaris_velvet" },
}

local required_groups = {
  -- Core UI
  "Normal", "NormalFloat", "FloatBorder", "FloatTitle", "CursorLine", "CursorLineNr",
  "LineNr", "SignColumn", "Folded", "WinSeparator", "StatusLine", "Pmenu", "PmenuSel",
  "Visual", "Search", "IncSearch", "CurSearch", "MatchParen", "DiffAdd", "DiffChange", "DiffDelete", "DiffText",
  -- Syntax & Treesitter
  "Comment", "String", "Keyword", "Function", "Type", "Macro",
  "@comment.documentation", "@function.macro", "@keyword.return", "@type.builtin",
  "@attribute", "@label", "@module", "@markup.heading.1",
  -- Diagnostics & Virtual Lines (Nvim 0.13)
  "DiagnosticError", "DiagnosticWarn", "DiagnosticInfo", "DiagnosticHint",
  "DiagnosticVirtualTextError", "DiagnosticVirtualLinesError", "DiagnosticVirtualLinesWarn",
  "DiagnosticUnderlineError", "LspInlayHint", "LspReferenceRead", "LspReferenceWrite",
  -- Rust LSP Semantic Tokens & Modifiers
  "@lsp.type.interface", "@lsp.type.lifetime", "@lsp.type.macro", "@lsp.type.selfKeyword",
  "@lsp.type.formatSpecifier", "@lsp.mod.mutable", "@lsp.mod.unsafe",
  "@lsp.typemod.function.unsafe", "@lsp.typemod.variable.mutable",
  -- Plugins
  "TelescopeNormal", "TelescopePromptBorder", "TelescopeSelection", "TelescopeMatching",
  "BlinkCmpMenu", "BlinkCmpMenuSelection", "BlinkCmpSignatureHelpActiveParameter",
  "WhichKey", "WhichKeyGroup", "WhichKeyBorder",
  "GitSignsAdd", "GitSignsChange", "GitSignsDelete",
  "DapBreakpoint", "DapStoppedLine", "DapUIScope", "NvimDapVirtualText",
  "NeotestPassed", "NeotestFailed", "NeotestRunning",
  "CratesNvimVersion", "CratesNvimUpgrade", "CratesNvimYanked",
  "MiniIconsAzure", "MiniIconsGreen", "MiniIconsOrange",
  "LazyButtonActive", "MasonHeader",
}

for _, t in ipairs(themes) do
  io.write(string.format("\n=== Theme: %s ===\n", t.name))
  local p = require(t.mod)

  test(t.name .. ": all palette & 16 terminal colors are valid hex", function()
    for k, v in pairs(p) do
      if k ~= "name" and k ~= "term" then
        truthy(is_hex(v), string.format("invalid hex for %s: %s", k, tostring(v)))
      end
    end
    for i = 0, 15 do
      truthy(is_hex(p.term[i]), string.format("invalid term[%d]: %s", i, tostring(p.term[i])))
    end
  end)

  test(t.name .. ": WCAG 2.1 contrast ratios pass AAA (fg) and AA+ (accents)", function()
    local fg_ratio = contrast(p.fg, p.bg)
    truthy(fg_ratio >= 10.0, string.format("fg/bg contrast too low: %.2f", fg_ratio))
    local fgd_ratio = contrast(p.fg_dark, p.bg)
    truthy(fgd_ratio >= 6.0, string.format("fg_dark/bg contrast too low: %.2f", fgd_ratio))
    local cmt_ratio = contrast(p.fg_comment, p.bg)
    truthy(cmt_ratio >= 3.5, string.format("fg_comment/bg contrast too low: %.2f", cmt_ratio))

    for _, accent in ipairs({ "red", "orange", "yellow", "green", "cyan", "blue", "purple", "magenta", "teal" }) do
      local r_bg = contrast(p[accent], p.bg)
      truthy(r_bg >= 5.5, string.format("%s/bg contrast %.2f < 5.5", accent, r_bg))
      local r_pop = contrast(p[accent], p.bg_popup)
      truthy(r_pop >= 4.5, string.format("%s/bg_popup contrast %.2f < 4.5", accent, r_pop))
    end
  end)

  test(t.name .. ": :colorscheme applies cleanly and defines all required highlight groups", function()
    vim.cmd.colorscheme(t.name)
    truthy(vim.g.colors_name == t.name, "colors_name mismatch")
    truthy(vim.o.background == "dark", "background should be dark")
    for i = 0, 15 do
      truthy(is_hex(vim.g["terminal_color_" .. i]), "terminal_color_" .. i .. " missing")
    end
    for _, grp in ipairs(required_groups) do
      local def = vim.api.nvim_get_hl(0, { name = grp, link = false })
      truthy(next(def) ~= nil, "missing or empty highlight group: " .. grp)
    end
  end)

  test(t.name .. ": lualine theme module loads with all 7 modes", function()
    local ll = require("lualine.themes." .. t.name)
    for _, mode in ipairs({ "normal", "insert", "visual", "replace", "command", "terminal", "inactive" }) do
      truthy(ll[mode] and ll[mode].a and ll[mode].b and ll[mode].c, "missing lualine mode: " .. mode)
    end
  end)
end

io.write(string.format("\n=== Theme Results: %d passed, %d failed ===\n", passed, failed))
if failed > 0 then
  for _, f in ipairs(failures) do
    io.write(string.format("FAIL: %s -> %s\n", f.name, f.err))
  end
  vim.cmd("cquit 1")
end
