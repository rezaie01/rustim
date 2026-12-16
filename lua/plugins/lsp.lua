-- Non-Rust language servers via the native vim.lsp API (Nvim 0.11+).
-- These do not execute project code.
return {
  "neovim/nvim-lspconfig", -- provides default server configs only
  event = { "BufReadPre", "BufNewFile" },
  dependencies = { "mason-org/mason.nvim" },
  config = function()
    vim.lsp.config("lua_ls", {
      settings = {
        Lua = {
          runtime = { version = "LuaJIT" },
          workspace = { checkThirdParty = false, library = { vim.env.VIMRUNTIME } },
          telemetry = { enable = false },
        },
      },
    })
    vim.lsp.enable({ "lua_ls", "taplo" })
  end,
}
