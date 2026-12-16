-- Full-coverage Neovim 0.12/0.13 highlight engine.
-- Covers core UI, diffs, Vim syntax, Treesitter, LSP diagnostics & virtual_lines,
-- Rust semantic tokens & modifiers, and every plugin in this configuration.
local M = {}

-- xterm-256 fallback so every theme looks the same (approximately) on terminals
-- without truecolor: TERM=linux, macOS Terminal < 26, tmux without RGB, old PuTTY.
local cube = { 0, 95, 135, 175, 215, 255 }
local function nearest_cube(v)
  local best, bi = math.huge, 0
  for i, c in ipairs(cube) do
    local d = math.abs(c - v)
    if d < best then best, bi = d, i - 1 end
  end
  return bi
end

--- Nearest xterm-256 index (16..255) for "#rrggbb"; nil for anything else.
---@param hex string|nil
---@return integer|nil
function M.hex_to_256(hex)
  if type(hex) ~= "string" then return nil end
  local r, g, b = hex:match("^#(%x%x)(%x%x)(%x%x)$")
  if not r then return nil end
  r, g, b = tonumber(r, 16), tonumber(g, 16), tonumber(b, 16)
  local ri, gi, bi = nearest_cube(r), nearest_cube(g), nearest_cube(b)
  local cr, cg, cb = cube[ri + 1], cube[gi + 1], cube[bi + 1]
  local cube_idx, cube_d = 16 + 36 * ri + 6 * gi + bi, (cr - r) ^ 2 + (cg - g) ^ 2 + (cb - b) ^ 2
  local avg = (r + g + b) / 3
  local gi2 = avg > 238 and 23 or math.max(0, math.floor((avg - 3) / 10 + 0.5))
  local gv = 8 + 10 * gi2
  local gray_d = (gv - r) ^ 2 + (gv - g) ^ 2 + (gv - b) ^ 2
  return gray_d < cube_d and (232 + gi2) or cube_idx
end

--- Add ctermfg/ctermbg derived from fg/bg unless already given.
function M.with_cterm(opts)
  if opts.link then return opts end
  if opts.ctermfg == nil then opts.ctermfg = M.hex_to_256(opts.fg) end
  if opts.ctermbg == nil then opts.ctermbg = M.hex_to_256(opts.bg) end
  return opts
end

---@param p table Palette definition
function M.apply(p)
  vim.cmd("hi clear")
  if vim.fn.exists("syntax_on") == 1 then
    vim.cmd("syntax reset")
  end

  vim.o.background = "dark"
  -- termguicolors is left to Nvim's auto-detection (see config/platform.lua);
  -- every group gets an xterm-256 fallback below.
  vim.g.colors_name = p.name

  -- 16-color terminal ANSI palette
  for i = 0, 15 do
    vim.g["terminal_color_" .. i] = p.term[i]
  end

  local hl = function(group, opts)
    vim.api.nvim_set_hl(0, group, M.with_cterm(opts))
  end

  local groups = {
    -- =========================================================================
    -- 1. Core Editor UI
    -- =========================================================================
    Normal = { fg = p.fg, bg = p.bg },
    NormalNC = { fg = p.fg, bg = p.bg },
    NormalSB = { fg = p.fg_dark, bg = p.bg_dark },
    NormalFloat = { fg = p.fg, bg = p.bg_popup },
    FloatBorder = { fg = p.border, bg = p.bg_popup },
    FloatTitle = { fg = p.border_focus, bg = p.bg_popup, bold = true },
    FloatFooter = { fg = p.fg_comment, bg = p.bg_popup },
    Cursor = { fg = p.bg, bg = p.fg },
    lCursor = { fg = p.bg, bg = p.fg },
    CursorIM = { fg = p.bg, bg = p.fg },
    TermCursor = { fg = p.bg, bg = p.border_focus },
    TermCursorNC = { fg = p.bg, bg = p.fg_gutter },
    CursorLine = { bg = p.bg_alt },
    CursorColumn = { bg = p.bg_alt },
    ColorColumn = { bg = p.bg_alt },
    LineNr = { fg = p.fg_gutter },
    LineNrAbove = { fg = p.fg_gutter },
    LineNrBelow = { fg = p.fg_gutter },
    CursorLineNr = { fg = p.orange, bold = true },
    CursorLineFold = { fg = p.fg_gutter, bg = p.bg_alt },
    CursorLineSign = { bg = p.bg_alt },
    SignColumn = { fg = p.fg_gutter, bg = p.bg },
    Folded = { fg = p.fg_dark, bg = p.bg_alt, italic = true },
    FoldColumn = { fg = p.fg_gutter, bg = p.bg },
    VertSplit = { fg = p.border },
    WinSeparator = { fg = p.border },
    StatusLine = { fg = p.fg_dark, bg = p.bg_dark },
    StatusLineNC = { fg = p.fg_gutter, bg = p.bg_dark },
    WinBar = { fg = p.fg_dark, bg = p.bg },
    WinBarNC = { fg = p.fg_gutter, bg = p.bg },
    TabLine = { fg = p.fg_comment, bg = p.bg_dark },
    TabLineFill = { bg = p.bg_dark },
    TabLineSel = { fg = p.fg, bg = p.bg_alt, bold = true },
    Pmenu = { fg = p.fg, bg = p.bg_popup },
    PmenuSel = { fg = p.fg, bg = p.bg_highlight, bold = true },
    PmenuSbar = { bg = p.bg_alt },
    PmenuThumb = { bg = p.border },
    PmenuKind = { fg = p.cyan, bg = p.bg_popup },
    PmenuKindSel = { fg = p.cyan, bg = p.bg_highlight, bold = true },
    PmenuExtra = { fg = p.fg_comment, bg = p.bg_popup },
    PmenuExtraSel = { fg = p.fg_dark, bg = p.bg_highlight },
    PmenuMatch = { fg = p.border_focus, bold = true },
    PmenuMatchSel = { fg = p.border_focus, bg = p.bg_highlight, bold = true },
    Visual = { bg = p.bg_highlight },
    VisualNOS = { bg = p.bg_highlight },
    Search = { fg = p.fg, bg = p.bg_search },
    IncSearch = { fg = p.bg_dark, bg = p.bg_incsearch, bold = true },
    CurSearch = { fg = p.bg_dark, bg = p.yellow, bold = true },
    Substitute = { fg = p.bg_dark, bg = p.red, bold = true },
    MatchParen = { fg = p.yellow, bg = p.bg_highlight, bold = true },
    EndOfBuffer = { fg = p.bg },
    NonText = { fg = p.fg_gutter },
    Whitespace = { fg = p.border },
    SpecialKey = { fg = p.fg_gutter },
    Conceal = { fg = p.fg_comment },
    Directory = { fg = p.blue, bold = true },
    Title = { fg = p.blue, bold = true },
    Question = { fg = p.cyan, bold = true },
    MoreMsg = { fg = p.green, bold = true },
    ModeMsg = { fg = p.fg_dark, bold = true },
    MsgArea = { fg = p.fg },
    MsgSeparator = { fg = p.border, bg = p.bg_dark },
    ErrorMsg = { fg = p.red, bold = true },
    WarningMsg = { fg = p.yellow, bold = true },
    QuickFixLine = { bg = p.bg_highlight, bold = true },
    WildMenu = { fg = p.bg_dark, bg = p.blue, bold = true },
    SpellBad = { sp = p.red, undercurl = true },
    SpellCap = { sp = p.yellow, undercurl = true },
    SpellLocal = { sp = p.cyan, undercurl = true },
    SpellRare = { sp = p.purple, undercurl = true },
    SnippetTabstop = { bg = p.bg_highlight },

    -- =========================================================================
    -- 2. Diffs
    -- =========================================================================
    DiffAdd = { bg = p.diff_add },
    DiffChange = { bg = p.diff_change },
    DiffDelete = { fg = p.red, bg = p.diff_delete },
    DiffText = { bg = p.diff_text, bold = true },
    Added = { fg = p.green },
    Changed = { fg = p.blue },
    Removed = { fg = p.red },

    -- =========================================================================
    -- 3. Standard Vim Syntax
    -- =========================================================================
    Comment = { fg = p.fg_comment, italic = true },
    Constant = { fg = p.orange },
    String = { fg = p.green },
    Character = { fg = p.teal },
    Number = { fg = p.orange },
    Boolean = { fg = p.orange, bold = true },
    Float = { fg = p.orange },
    Identifier = { fg = p.fg },
    Function = { fg = p.blue },
    Statement = { fg = p.magenta },
    Conditional = { fg = p.magenta },
    Repeat = { fg = p.magenta },
    Label = { fg = p.purple },
    Operator = { fg = p.cyan },
    Keyword = { fg = p.magenta, italic = true },
    Exception = { fg = p.red },
    PreProc = { fg = p.yellow },
    Include = { fg = p.magenta },
    Define = { fg = p.purple },
    Macro = { fg = p.yellow },
    PreCondit = { fg = p.yellow },
    Type = { fg = p.cyan },
    StorageClass = { fg = p.magenta },
    Structure = { fg = p.cyan },
    Typedef = { fg = p.cyan },
    Special = { fg = p.teal },
    SpecialChar = { fg = p.orange },
    Tag = { fg = p.red },
    Delimiter = { fg = p.fg_dark },
    SpecialComment = { fg = p.teal, italic = true },
    Debug = { fg = p.orange },
    Underlined = { underline = true },
    Ignore = { fg = p.fg_gutter },
    Error = { fg = p.red, bold = true },
    Todo = { fg = p.bg_dark, bg = p.yellow, bold = true },

    -- =========================================================================
    -- 4. Treesitter Captures
    -- =========================================================================
    ["@comment"] = { link = "Comment" },
    ["@comment.documentation"] = { fg = p.teal, italic = true },
    ["@comment.error"] = { fg = p.bg_dark, bg = p.red, bold = true },
    ["@comment.warning"] = { fg = p.bg_dark, bg = p.yellow, bold = true },
    ["@comment.todo"] = { fg = p.bg_dark, bg = p.orange, bold = true },
    ["@comment.note"] = { fg = p.bg_dark, bg = p.cyan, bold = true },

    ["@constant"] = { fg = p.orange },
    ["@constant.builtin"] = { fg = p.orange, bold = true },
    ["@constant.macro"] = { fg = p.yellow },

    ["@string"] = { fg = p.green },
    ["@string.documentation"] = { fg = p.teal },
    ["@string.escape"] = { fg = p.orange, bold = true },
    ["@string.regexp"] = { fg = p.yellow },
    ["@string.special"] = { fg = p.teal },
    ["@string.special.url"] = { fg = p.cyan, underline = true },
    ["@character"] = { fg = p.teal },
    ["@character.special"] = { fg = p.orange },
    ["@number"] = { fg = p.orange },
    ["@number.float"] = { fg = p.orange },
    ["@boolean"] = { fg = p.orange, bold = true },

    ["@variable"] = { fg = p.fg },
    ["@variable.builtin"] = { fg = p.red, italic = true },
    ["@variable.parameter"] = { fg = p.fg_dark, italic = true },
    ["@variable.member"] = { fg = p.teal },

    ["@function"] = { fg = p.blue },
    ["@function.builtin"] = { fg = p.blue, italic = true },
    ["@function.call"] = { fg = p.blue },
    ["@function.macro"] = { fg = p.yellow },
    ["@function.method"] = { fg = p.blue },
    ["@function.method.call"] = { fg = p.blue },
    ["@constructor"] = { fg = p.cyan },

    ["@keyword"] = { fg = p.magenta, italic = true },
    ["@keyword.function"] = { fg = p.magenta },
    ["@keyword.operator"] = { fg = p.magenta },
    ["@keyword.return"] = { fg = p.magenta, bold = true },
    ["@keyword.conditional"] = { fg = p.magenta },
    ["@keyword.repeat"] = { fg = p.magenta },
    ["@keyword.import"] = { fg = p.magenta },
    ["@keyword.exception"] = { fg = p.red, bold = true },
    ["@keyword.modifier"] = { fg = p.purple },
    ["@keyword.type"] = { fg = p.magenta },
    ["@keyword.coroutine"] = { fg = p.purple, italic = true },

    ["@operator"] = { fg = p.cyan },
    ["@punctuation.delimiter"] = { fg = p.fg_dark },
    ["@punctuation.bracket"] = { fg = p.fg_dark },
    ["@punctuation.special"] = { fg = p.orange },

    ["@type"] = { fg = p.cyan },
    ["@type.builtin"] = { fg = p.cyan, italic = true },
    ["@type.definition"] = { fg = p.cyan, bold = true },
    ["@attribute"] = { fg = p.yellow, italic = true },
    ["@attribute.builtin"] = { fg = p.yellow },
    ["@property"] = { fg = p.teal },
    ["@label"] = { fg = p.purple, italic = true },
    ["@module"] = { fg = p.purple },
    ["@tag"] = { fg = p.red },
    ["@tag.attribute"] = { fg = p.yellow },
    ["@tag.delimiter"] = { fg = p.fg_dark },

    ["@markup.heading.1"] = { fg = p.magenta, bold = true },
    ["@markup.heading.2"] = { fg = p.blue, bold = true },
    ["@markup.heading.3"] = { fg = p.cyan, bold = true },
    ["@markup.heading.4"] = { fg = p.green, bold = true },
    ["@markup.heading.5"] = { fg = p.yellow, bold = true },
    ["@markup.heading.6"] = { fg = p.purple, bold = true },
    ["@markup.raw"] = { fg = p.green, bg = p.bg_alt },
    ["@markup.raw.block"] = { fg = p.fg },
    ["@markup.link"] = { fg = p.cyan },
    ["@markup.link.label"] = { fg = p.blue, underline = true },
    ["@markup.link.url"] = { fg = p.teal, underline = true },
    ["@markup.list"] = { fg = p.orange },
    ["@markup.strong"] = { bold = true },
    ["@markup.italic"] = { italic = true },
    ["@markup.strikethrough"] = { strikethrough = true },
    ["@markup.quote"] = { fg = p.fg_dark, italic = true },
    ["@diff.plus"] = { link = "Added" },
    ["@diff.minus"] = { link = "Removed" },
    ["@diff.delta"] = { link = "Changed" },

    -- =========================================================================
    -- 5. LSP Diagnostics, Virtual Lines, Inlay Hints & References
    -- =========================================================================
    DiagnosticError = { fg = p.red },
    DiagnosticWarn = { fg = p.yellow },
    DiagnosticInfo = { fg = p.cyan },
    DiagnosticHint = { fg = p.teal },
    DiagnosticOk = { fg = p.green },
    DiagnosticVirtualTextError = { fg = p.red, bg = p.diag_error_bg },
    DiagnosticVirtualTextWarn = { fg = p.yellow, bg = p.diag_warn_bg },
    DiagnosticVirtualTextInfo = { fg = p.cyan, bg = p.diag_info_bg },
    DiagnosticVirtualTextHint = { fg = p.teal, bg = p.diag_hint_bg },
    DiagnosticVirtualTextOk = { fg = p.green, bg = p.diff_add },
    DiagnosticVirtualLinesError = { fg = p.red, bg = p.diag_error_bg },
    DiagnosticVirtualLinesWarn = { fg = p.yellow, bg = p.diag_warn_bg },
    DiagnosticVirtualLinesInfo = { fg = p.cyan, bg = p.diag_info_bg },
    DiagnosticVirtualLinesHint = { fg = p.teal, bg = p.diag_hint_bg },
    DiagnosticVirtualLinesOk = { fg = p.green, bg = p.diff_add },
    DiagnosticUnderlineError = { sp = p.red, undercurl = true },
    DiagnosticUnderlineWarn = { sp = p.yellow, undercurl = true },
    DiagnosticUnderlineInfo = { sp = p.cyan, undercurl = true },
    DiagnosticUnderlineHint = { sp = p.teal, undercurl = true },
    DiagnosticUnderlineOk = { sp = p.green, undercurl = true },
    DiagnosticFloatingError = { fg = p.red, bg = p.bg_popup },
    DiagnosticFloatingWarn = { fg = p.yellow, bg = p.bg_popup },
    DiagnosticFloatingInfo = { fg = p.cyan, bg = p.bg_popup },
    DiagnosticFloatingHint = { fg = p.teal, bg = p.bg_popup },
    DiagnosticFloatingOk = { fg = p.green, bg = p.bg_popup },
    DiagnosticSignError = { fg = p.red },
    DiagnosticSignWarn = { fg = p.yellow },
    DiagnosticSignInfo = { fg = p.cyan },
    DiagnosticSignHint = { fg = p.teal },
    DiagnosticSignOk = { fg = p.green },
    DiagnosticDeprecated = { strikethrough = true },
    DiagnosticUnnecessary = { fg = p.fg_comment, italic = true },

    LspReferenceText = { bg = p.hl_text },
    LspReferenceRead = { bg = p.hl_read },
    LspReferenceWrite = { bg = p.hl_write, underline = true },
    LspInlayHint = { fg = p.fg_inlay, bg = p.bg_alt, italic = true },
    LspCodeLens = { fg = p.fg_comment, italic = true },
    LspCodeLensSeparator = { fg = p.fg_gutter },
    LspSignatureActiveParameter = { fg = p.yellow, bg = p.bg_highlight, bold = true },

    -- =========================================================================
    -- 6. LSP Semantic Tokens (General + Rust-Specific Precision)
    -- =========================================================================
    ["@lsp.type.namespace"] = { fg = p.purple },
    ["@lsp.type.type"] = { fg = p.cyan },
    ["@lsp.type.class"] = { fg = p.cyan },
    ["@lsp.type.enum"] = { fg = p.cyan },
    ["@lsp.type.interface"] = { fg = p.yellow, italic = true }, -- Rust traits!
    ["@lsp.type.struct"] = { fg = p.cyan },
    ["@lsp.type.typeParameter"] = { fg = p.yellow },
    ["@lsp.type.parameter"] = { fg = p.fg_dark, italic = true },
    ["@lsp.type.variable"] = { fg = p.fg },
    ["@lsp.type.property"] = { fg = p.teal },
    ["@lsp.type.enumMember"] = { fg = p.orange },
    ["@lsp.type.function"] = { fg = p.blue },
    ["@lsp.type.method"] = { fg = p.blue },
    ["@lsp.type.macro"] = { fg = p.yellow },
    ["@lsp.type.decorator"] = { fg = p.yellow, italic = true },
    ["@lsp.type.lifetime"] = { fg = p.purple, italic = true },
    ["@lsp.type.builtinType"] = { fg = p.cyan, italic = true },
    ["@lsp.type.selfKeyword"] = { fg = p.red, italic = true },
    ["@lsp.type.selfTypeKeyword"] = { fg = p.cyan, bold = true },
    ["@lsp.type.formatSpecifier"] = { fg = p.orange, bold = true },
    ["@lsp.type.escapeSequence"] = { fg = p.orange, bold = true },
    ["@lsp.type.derive"] = { fg = p.yellow, italic = true },
    ["@lsp.type.deriveHelper"] = { fg = p.yellow },
    ["@lsp.type.constParameter"] = { fg = p.orange, bold = true },
    ["@lsp.type.unresolvedReference"] = { fg = p.red, undercurl = true },

    -- Semantic Modifiers (Rust mutable & unsafe stand out cleanly!)
    ["@lsp.mod.mutable"] = { underline = true, sp = p.orange },
    ["@lsp.mod.unsafe"] = { fg = p.red, bg = p.unsafe_bg, bold = true },
    ["@lsp.mod.deprecated"] = { strikethrough = true },
    ["@lsp.mod.constant"] = { fg = p.orange },
    ["@lsp.mod.attribute"] = { fg = p.yellow, italic = true },
    ["@lsp.mod.controlFlow"] = { fg = p.magenta, bold = true },
    ["@lsp.mod.async"] = { italic = true },
    ["@lsp.mod.crateRoot"] = { fg = p.purple, bold = true },

    -- Compound Rust Tokens
    ["@lsp.typemod.function.unsafe"] = { fg = p.red, bg = p.unsafe_bg, bold = true },
    ["@lsp.typemod.method.unsafe"] = { fg = p.red, bg = p.unsafe_bg, bold = true },
    ["@lsp.typemod.keyword.unsafe"] = { fg = p.red, bg = p.unsafe_bg, bold = true },
    ["@lsp.typemod.variable.mutable"] = { fg = p.fg, underline = true, sp = p.orange },
    ["@lsp.typemod.parameter.mutable"] = { fg = p.fg_dark, italic = true, underline = true, sp = p.orange },
    ["@lsp.typemod.selfKeyword.mutable"] = { fg = p.red, italic = true, underline = true, sp = p.orange },
    ["@lsp.typemod.variable.constant"] = { fg = p.orange },
    ["@lsp.typemod.function.defaultLibrary"] = { fg = p.blue, italic = true },
    ["@lsp.typemod.macro.defaultLibrary"] = { fg = p.yellow, bold = true },

    -- =========================================================================
    -- 7. Telescope
    -- =========================================================================
    TelescopeNormal = { fg = p.fg, bg = p.bg_popup },
    TelescopeBorder = { fg = p.border, bg = p.bg_popup },
    TelescopeTitle = { fg = p.border_focus, bg = p.bg_popup, bold = true },
    TelescopePromptNormal = { fg = p.fg, bg = p.bg_alt },
    TelescopePromptBorder = { fg = p.border_focus, bg = p.bg_alt },
    TelescopePromptTitle = { fg = p.bg_dark, bg = p.border_focus, bold = true },
    TelescopePromptPrefix = { fg = p.border_focus, bg = p.bg_alt, bold = true },
    TelescopePromptCounter = { fg = p.fg_comment, bg = p.bg_alt },
    TelescopeResultsNormal = { fg = p.fg_dark, bg = p.bg_popup },
    TelescopeResultsBorder = { fg = p.border, bg = p.bg_popup },
    TelescopeResultsTitle = { fg = p.fg_dark, bg = p.bg_popup, bold = true },
    TelescopePreviewNormal = { fg = p.fg, bg = p.bg_dark },
    TelescopePreviewBorder = { fg = p.border, bg = p.bg_dark },
    TelescopePreviewTitle = { fg = p.bg_dark, bg = p.green, bold = true },
    TelescopeSelection = { fg = p.fg, bg = p.bg_highlight, bold = true },
    TelescopeSelectionCaret = { fg = p.border_focus, bg = p.bg_highlight, bold = true },
    TelescopeMatching = { fg = p.orange, bold = true },

    -- =========================================================================
    -- 8. blink.cmp
    -- =========================================================================
    BlinkCmpMenu = { fg = p.fg, bg = p.bg_popup },
    BlinkCmpMenuBorder = { fg = p.border, bg = p.bg_popup },
    BlinkCmpMenuSelection = { fg = p.fg, bg = p.bg_highlight, bold = true },
    BlinkCmpScrollBarThumb = { bg = p.border_focus },
    BlinkCmpScrollBarGutter = { bg = p.bg_alt },
    BlinkCmpLabel = { fg = p.fg },
    BlinkCmpLabelDeprecated = { fg = p.fg_comment, strikethrough = true },
    BlinkCmpLabelMatch = { fg = p.border_focus, bold = true },
    BlinkCmpLabelDetail = { fg = p.fg_comment, italic = true },
    BlinkCmpLabelDescription = { fg = p.fg_comment },
    BlinkCmpKind = { fg = p.cyan },
    BlinkCmpKindFunction = { fg = p.blue },
    BlinkCmpKindMethod = { fg = p.blue },
    BlinkCmpKindStruct = { fg = p.cyan },
    BlinkCmpKindEnum = { fg = p.cyan },
    BlinkCmpKindEnumMember = { fg = p.orange },
    BlinkCmpKindInterface = { fg = p.yellow },
    BlinkCmpKindModule = { fg = p.purple },
    BlinkCmpKindVariable = { fg = p.fg },
    BlinkCmpKindField = { fg = p.teal },
    BlinkCmpKindProperty = { fg = p.teal },
    BlinkCmpKindKeyword = { fg = p.magenta },
    BlinkCmpKindSnippet = { fg = p.green },
    BlinkCmpKindConstant = { fg = p.orange },
    BlinkCmpKindMacro = { fg = p.yellow },
    BlinkCmpKindTypeParameter = { fg = p.yellow },
    BlinkCmpKindText = { fg = p.fg_dark },
    BlinkCmpDoc = { fg = p.fg, bg = p.bg_popup },
    BlinkCmpDocBorder = { fg = p.border, bg = p.bg_popup },
    BlinkCmpDocSeparator = { fg = p.border, bg = p.bg_popup },
    BlinkCmpSignatureHelp = { fg = p.fg, bg = p.bg_popup },
    BlinkCmpSignatureHelpBorder = { fg = p.border_focus, bg = p.bg_popup },
    BlinkCmpSignatureHelpActiveParameter = { fg = p.yellow, bg = p.bg_highlight, bold = true },
    BlinkCmpGhostText = { fg = p.fg_gutter, italic = true },

    -- =========================================================================
    -- 9. WhichKey
    -- =========================================================================
    WhichKey = { fg = p.border_focus, bold = true },
    WhichKeyNormal = { fg = p.fg, bg = p.bg_popup },
    WhichKeyBorder = { fg = p.border, bg = p.bg_popup },
    WhichKeyTitle = { fg = p.border_focus, bg = p.bg_popup, bold = true },
    WhichKeyGroup = { fg = p.purple, bold = true },
    WhichKeyDesc = { fg = p.fg },
    WhichKeySeparator = { fg = p.fg_gutter },
    WhichKeyValue = { fg = p.fg_comment },
    WhichKeyIcon = { fg = p.cyan },

    -- =========================================================================
    -- 10. GitSigns
    -- =========================================================================
    GitSignsAdd = { fg = p.green },
    GitSignsChange = { fg = p.blue },
    GitSignsDelete = { fg = p.red },
    GitSignsTopdelete = { fg = p.red },
    GitSignsChangedelete = { fg = p.orange },
    GitSignsUntracked = { fg = p.purple },
    GitSignsAddInline = { bg = p.diff_add },
    GitSignsChangeInline = { bg = p.diff_change },
    GitSignsDeleteInline = { bg = p.diff_delete },
    GitSignsCurrentLineBlame = { fg = p.fg_gutter, italic = true },

    -- =========================================================================
    -- 11. DAP, DAP-UI & DAP Virtual Text
    -- =========================================================================
    DapBreakpoint = { fg = p.red },
    DapBreakpointCondition = { fg = p.orange },
    DapLogPoint = { fg = p.cyan },
    DapStopped = { fg = p.yellow, bold = true },
    DapStoppedLine = { bg = p.diag_warn_bg },
    DapUIScope = { fg = p.cyan, bold = true },
    DapUIType = { fg = p.purple },
    DapUIValue = { fg = p.fg },
    DapUIModifiedValue = { fg = p.orange, bold = true },
    DapUIDecoration = { fg = p.border_focus },
    DapUIThread = { fg = p.green, bold = true },
    DapUIStoppedThread = { fg = p.yellow, bold = true },
    DapUISource = { fg = p.blue },
    DapUILineNumber = { fg = p.fg_gutter },
    DapUIFloatBorder = { fg = p.border_focus, bg = p.bg_popup },
    DapUIWatchesEmpty = { fg = p.fg_comment },
    DapUIWatchesValue = { fg = p.green },
    DapUIWatchesError = { fg = p.red },
    DapUIBreakpointsPath = { fg = p.cyan },
    DapUIBreakpointsInfo = { fg = p.green },
    DapUIBreakpointsCurrentLine = { fg = p.yellow, bold = true },
    DapUIStepOver = { fg = p.blue },
    DapUIStepInto = { fg = p.blue },
    DapUIStepBack = { fg = p.blue },
    DapUIStepOut = { fg = p.blue },
    DapUIStop = { fg = p.red },
    DapUIPlayPause = { fg = p.green },
    DapUIRestart = { fg = p.green },
    NvimDapVirtualText = { fg = p.fg_inlay, bg = p.bg_alt, italic = true },
    NvimDapVirtualTextChanged = { fg = p.orange, bg = p.bg_alt, bold = true },
    NvimDapVirtualTextError = { fg = p.red, bg = p.diag_error_bg },

    -- =========================================================================
    -- 12. Neotest
    -- =========================================================================
    NeotestPassed = { fg = p.green, bold = true },
    NeotestFailed = { fg = p.red, bold = true },
    NeotestRunning = { fg = p.yellow, bold = true },
    NeotestSkipped = { fg = p.fg_comment },
    NeotestFocused = { bold = true, underline = true },
    NeotestFile = { fg = p.blue },
    NeotestDir = { fg = p.cyan, bold = true },
    NeotestNamespace = { fg = p.purple },
    NeotestAdapterName = { fg = p.magenta, bold = true },
    NeotestIndent = { fg = p.border },
    NeotestExpandMarker = { fg = p.fg_gutter },
    NeotestMarked = { fg = p.orange, bold = true },
    NeotestTarget = { fg = p.red },
    NeotestUnknown = { fg = p.fg_comment },
    NeotestWatching = { fg = p.cyan },

    -- =========================================================================
    -- 13. crates.nvim
    -- =========================================================================
    CratesNvimLoading = { fg = p.fg_comment, italic = true },
    CratesNvimVersion = { fg = p.green },
    CratesNvimPreRelease = { fg = p.purple },
    CratesNvimYanked = { fg = p.red, strikethrough = true },
    CratesNvimNoMatch = { fg = p.red },
    CratesNvimUpgrade = { fg = p.yellow, bold = true },
    CratesNvimError = { fg = p.red },
    CratesNvimPopupTitle = { fg = p.border_focus, bold = true },
    CratesNvimPopupPillText = { fg = p.bg_dark, bg = p.cyan, bold = true },
    CratesNvimPopupPillBorder = { fg = p.cyan },
    CratesNvimPopupVersion = { fg = p.green },
    CratesNvimPopupPreRelease = { fg = p.purple },
    CratesNvimPopupYanked = { fg = p.red },
    CratesNvimPopupFeature = { fg = p.blue },
    CratesNvimPopupEnabled = { fg = p.green, bold = true },
    CratesNvimPopupTransitive = { fg = p.teal },
    CratesNvimPopupDependency = { fg = p.fg_dark },

    -- =========================================================================
    -- 14. mini.icons
    -- =========================================================================
    MiniIconsAzure = { fg = p.cyan },
    MiniIconsBlue = { fg = p.blue },
    MiniIconsCyan = { fg = p.teal },
    MiniIconsGreen = { fg = p.green },
    MiniIconsGrey = { fg = p.fg_dark },
    MiniIconsOrange = { fg = p.orange },
    MiniIconsPurple = { fg = p.purple },
    MiniIconsRed = { fg = p.red },
    MiniIconsYellow = { fg = p.yellow },

    -- =========================================================================
    -- 15. Lazy.nvim & Mason.nvim
    -- =========================================================================
    LazyNormal = { fg = p.fg, bg = p.bg_popup },
    LazyButton = { fg = p.fg_dark, bg = p.bg_alt },
    LazyButtonActive = { fg = p.bg_dark, bg = p.border_focus, bold = true },
    LazyH1 = { fg = p.bg_dark, bg = p.border_focus, bold = true },
    LazyH2 = { fg = p.blue, bold = true },
    LazyComment = { fg = p.fg_comment, italic = true },
    LazyCommit = { fg = p.green },
    LazySpecial = { fg = p.cyan },
    LazyProp = { fg = p.purple },
    LazyValue = { fg = p.green },
    LazyReasonPlugin = { fg = p.magenta },
    MasonNormal = { fg = p.fg, bg = p.bg_popup },
    MasonHeader = { fg = p.bg_dark, bg = p.border_focus, bold = true },
    MasonHighlight = { fg = p.cyan },
    MasonHighlightBlock = { fg = p.bg_dark, bg = p.green },
    MasonHighlightBlockBold = { fg = p.bg_dark, bg = p.green, bold = true },
    MasonMuted = { fg = p.fg_comment },
    MasonMutedBlock = { fg = p.fg_dark, bg = p.bg_alt },
  }

  for group, opts in pairs(groups) do
    hl(group, opts)
  end
end

--- Build a matching lualine theme table from any palette.
---@param p table
---@return table
function M.lualine(p)
  local base_b = { fg = p.fg, bg = p.bg_highlight }
  local base_c = { fg = p.fg_dark, bg = p.bg_dark }
  return {
    normal = {
      a = { fg = p.bg_dark, bg = p.border_focus, gui = "bold" },
      b = base_b,
      c = base_c,
    },
    insert = {
      a = { fg = p.bg_dark, bg = p.green, gui = "bold" },
      b = base_b,
      c = base_c,
    },
    visual = {
      a = { fg = p.bg_dark, bg = p.purple, gui = "bold" },
      b = base_b,
      c = base_c,
    },
    replace = {
      a = { fg = p.bg_dark, bg = p.red, gui = "bold" },
      b = base_b,
      c = base_c,
    },
    command = {
      a = { fg = p.bg_dark, bg = p.orange, gui = "bold" },
      b = base_b,
      c = base_c,
    },
    terminal = {
      a = { fg = p.bg_dark, bg = p.teal, gui = "bold" },
      b = base_b,
      c = base_c,
    },
    inactive = {
      a = { fg = p.fg_comment, bg = p.bg_dark },
      b = { fg = p.fg_comment, bg = p.bg_dark },
      c = { fg = p.fg_gutter, bg = p.bg_dark },
    },
  }
end

return M
