-- Debugging. nvim-dap can auto-load .vscode/launch.json, which may define
-- arbitrary programs/preLaunch commands => only allowed in trusted cwd.
local trust = require("config.trust")

-- F5 without a session: buffers with rust-analyzer offer cargo targets (built on
-- demand), unless a trusted launch.json says otherwise.
local function start_or_continue()
  local dap = require("dap")
  if not dap.session() and not trust.cwd_trusted() and not trust.buf_trusted(0) then
    vim.notify("Debugging blocked: path outside trusted roots — use :Trust first", vim.log.levels.WARN)
    return
  end
  local launch_json = trust.cwd_trusted() and vim.uv.fs_stat(vim.uv.cwd() .. "/.vscode/launch.json")
  if not dap.session() and not launch_json
    and #vim.lsp.get_clients({ bufnr = 0, name = "rust-analyzer" }) > 0 then
    vim.cmd.RustLsp("debuggables")
  else
    dap.continue()
  end
end

local function ask(prompt, fn)
  vim.ui.input({ prompt = prompt }, function(text)
    if text and text ~= "" then fn(text) end
  end)
end

return {
  "mfussenegger/nvim-dap",
  dependencies = {
    { "rcarriga/nvim-dap-ui", dependencies = { "nvim-neotest/nvim-nio" }, opts = {} },
    { "theHamsta/nvim-dap-virtual-text", opts = {} },
  },
  keys = {
    { "<F5>", start_or_continue, desc = "Debug: start / continue" },
    { "<F10>", function() require("dap").step_over() end, desc = "Debug: step over" },
    { "<F11>", function() require("dap").step_into() end, desc = "Debug: step into" },
    { "<F12>", function() require("dap").step_out() end, desc = "Debug: step out" },
    -- Same actions without function keys: F11 is fullscreen in Konsole, GNOME Terminal and
    -- Windows Terminal; macOS sends media keys for F10-F12 unless fn is held.
    { "<leader>ds", start_or_continue, desc = "Debug: start / continue (F5)" },
    { "<leader>dn", function() require("dap").step_over() end, desc = "Debug: step over (F10)" },
    { "<leader>di", function() require("dap").step_into() end, desc = "Debug: step into (F11)" },
    { "<leader>do", function() require("dap").step_out() end, desc = "Debug: step out (F12)" },
    { "<leader>db", function() require("dap").toggle_breakpoint() end, desc = "Toggle breakpoint" },
    { "<leader>dB", function()
      ask("Break if: ", function(c) require("dap").set_breakpoint(c) end)
    end, desc = "Conditional breakpoint" },
    { "<leader>dL", function()
      ask("Log ({expr} is evaluated): ", function(m) require("dap").set_breakpoint(nil, nil, m) end)
    end, desc = "Logpoint" },
    { "<leader>dc", function() require("dap").run_to_cursor() end, desc = "Run to cursor" },
    { "<leader>dr", function() require("dap").restart() end, desc = "Restart session" },
    { "<leader>dt", function() require("dap").terminate() end, desc = "Terminate session" },
    { "<leader>da", function()
      require("dap").run({
        name = "Attach", type = "codelldb", request = "attach", pid = require("dap.utils").pick_process,
      })
    end, desc = "Attach to process" },
    { "<leader>de", function() require("dapui").eval() end, mode = { "n", "x" }, desc = "Evaluate expression" },
    { "<leader>du", function() require("dapui").toggle() end, desc = "Toggle DAP UI" },
  },
  config = function()
    local dap, dapui = require("dap"), require("dapui")

    -- Gate the launch.json provider behind the trust check.
    local providers = dap.providers and dap.providers.configs
    local key = "dap.launch.json"
    if providers and providers[key] then
      local orig = providers[key]
      providers[key] = function(bufnr)
        if trust.cwd_trusted() then return orig(bufnr) end
        vim.notify_once("Ignoring .vscode/launch.json: cwd outside trusted roots", vim.log.levels.WARN)
        return {}
      end
    end

    -- rustaceanvim registers codelldb only once it has debugged something; attach and
    -- launch.json need it before that. "lldb" is what VS Code calls codelldb in launch.json.
    local lldb = require("config.platform").codelldb() -- .so / .dylib / .dll per OS
    if lldb then
      dap.adapters.codelldb = require("rustaceanvim.config").get_codelldb_adapter(lldb.adapter, lldb.lib)
      dap.adapters.lldb = dap.adapters.codelldb
    end

    dap.listeners.after.event_initialized.dapui = function() dapui.open() end
    dap.listeners.before.event_terminated.dapui = function() dapui.close() end
    dap.listeners.before.event_exited.dapui = function() dapui.close() end
  end,
}
