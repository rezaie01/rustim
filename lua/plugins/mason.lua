-- Mason only for tools NOT available via rustup. rust-analyzer comes from rustup.
local ensure = { "codelldb", "taplo", "stylua", "lua-language-server" }

return {
  "mason-org/mason.nvim",
  cmd = "Mason",
  event = "VeryLazy",
  opts = {},
  config = function(_, opts)
    require("mason").setup(opts)
    local registry = require("mason-registry")
    registry.refresh(function()
      for _, name in ipairs(ensure) do
        local ok, pkg = pcall(registry.get_package, name)
        if ok and not pkg:is_installed() then pkg:install() end
      end
    end)
  end,
}
