-- blink.cmp: fuzzy matcher built from source with local cargo; never download prebuilt binaries.
return {
  "saghen/blink.cmp",
  version = "1.*",
  build = "cargo build --release",
  event = "InsertEnter",
  opts = {
    keymap = { preset = "default" },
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
