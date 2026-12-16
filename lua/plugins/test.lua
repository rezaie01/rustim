-- Trust-gated test runner (neotest + rustaceanvim adapter).
-- Running cargo tests executes build.rs and test binaries => strictly gated by config.trust.
local trust = require("config.trust")

local function guarded(fn)
  return function()
    -- A named buffer must itself be trusted: a trusted cwd is not enough, or tests of a
    -- dependency opened via gd (~/.cargo/registry) could run. run_gate re-checks cargo's cwd.
    local named = vim.api.nvim_buf_get_name(0) ~= ""
    if (named and not trust.buf_trusted(0)) or (not named and not trust.cwd_trusted()) then
      vim.notify("neotest blocked: path outside trusted roots — use :Trust first", vim.log.levels.WARN)
      return
    end
    fn(require("neotest"))
  end
end

return {
  "nvim-neotest/neotest",
  dependencies = {
    "nvim-neotest/nvim-nio",
    "nvim-lua/plenary.nvim",
    "nvim-treesitter/nvim-treesitter",
  },
  keys = {
    { "<leader>tn", guarded(function(nt) nt.run.run() end), desc = "Test nearest" },
    { "<leader>tf", guarded(function(nt) nt.run.run(vim.fn.expand("%")) end), desc = "Test file" },
    { "<leader>td", guarded(function(nt) nt.run.run({ strategy = "dap" }) end), desc = "Debug nearest test" },
    { "<leader>ts", guarded(function(nt) nt.summary.toggle() end), desc = "Test summary" },
    { "<leader>to", guarded(function(nt) nt.output.open({ enter = true, auto_close = true }) end), desc = "Test output" },
    { "<leader>tl", guarded(function(nt) nt.run.run_last() end), desc = "Run last test again" },
    { "<leader>tS", guarded(function(nt) nt.run.stop() end), desc = "Stop tests" },
    { "]t", guarded(function(nt) nt.jump.next({ status = "failed" }) end), desc = "Next failed test" },
    { "[t", guarded(function(nt) nt.jump.prev({ status = "failed" }) end), desc = "Previous failed test" },
  },
  config = function()
    local adapters = {}
    local ok, rust_adapter = pcall(require, "rustaceanvim.neotest")
    if ok then adapters[#adapters + 1] = require("config.run_gate").neotest_adapter(rust_adapter) end
    require("neotest").setup({ adapters = adapters })
  end,
}
