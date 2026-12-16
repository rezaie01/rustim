-- `rustfmt` is a rustup proxy: it runs whatever toolchain the repo's
-- rust-toolchain.toml names, including `path = "..."` to a binary in the repo.
-- Format-on-save would therefore execute code from untrusted repos. rustup looks
-- for that file from the process cwd upwards, so the cwd has to be the trusted
-- file's own folder: conform's default is Neovim's cwd, which may be elsewhere.
local trust = require("config.trust")

return {
  "stevearc/conform.nvim",
  event = "BufWritePre",
  opts = {
    formatters_by_ft = {
      lua = { "stylua" },
      rust = function(bufnr) -- from rustup
        if trust.buf_trusted(bufnr) then return { "rustfmt" } end
        vim.notify_once("rustfmt NOT run: path outside trusted roots — use :Trust or :TrustFile", vim.log.levels.WARN)
        return {}
      end,
      toml = { "taplo" },
    },
    formatters = {
      rustfmt = {
        cwd = function(_, ctx)
          local target = ctx.filename and (vim.uv.fs_realpath(ctx.filename) or ctx.filename)
          return target and vim.fs.dirname(target) or ctx.dirname
        end,
      },
    },
    format_on_save = { timeout_ms = 1000, lsp_format = "fallback" },
  },
}
