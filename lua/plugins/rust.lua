-- rust-analyzer runs build.rs and proc-macros => only attach inside trusted roots.
local trust = require("config.trust")
local helpers = require("config.rust_helpers")
local library = require("config.rust_library")

local function run_cargo_audit_tool(subcmd, label)
  if not trust.cwd_trusted() then
    vim.notify(label .. " blocked: cwd outside trusted roots — use :Trust first", vim.log.levels.WARN)
    return
  end
  if vim.fn.executable("cargo") ~= 1 then
    vim.notify("cargo not found in PATH", vim.log.levels.ERROR)
    return
  end
  vim.notify("Running " .. label .. "...")
  vim.system(vim.list_extend({ "cargo" }, subcmd), { cwd = vim.uv.cwd(), text = true }, vim.schedule_wrap(function(res)
    local out = ((res.stdout or "") .. "\n" .. (res.stderr or "")):gsub("^%s+", ""):gsub("%s+$", "")
    local lines = out ~= "" and vim.split(out, "\n", { plain = true }) or { label .. ": clean (no output)" }
    local items = {}
    for _, l in ipairs(lines) do
      items[#items + 1] = { text = l }
    end
    vim.fn.setqflist({}, " ", { title = label, items = items })
    vim.cmd("copen")
  end))
end

local function expand_macro_formatted()
  local name = vim.api.nvim_buf_get_name(0)
  local cwd = vim.fs.dirname(vim.uv.fs_realpath(name) or name)
  -- rustaceanvim opens a scratch buffer with filetype "rust" when the answer arrives,
  -- however long that takes, and fills it in the same tick.
  local group = vim.api.nvim_create_augroup("user_expand_macro", { clear = true })
  local id
  id = vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "rust",
    callback = function(ev)
      if vim.bo[ev.buf].buftype ~= "nofile" then return end
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(ev.buf) then return end
        local lines = vim.api.nvim_buf_get_lines(ev.buf, 0, -1, false)
        if not (lines[2] and lines[2]:match("^// Recursive expansion")) then return end
        pcall(vim.api.nvim_del_autocmd, id)
        local formatted, ok = helpers.format_rust_lines(lines, cwd)
        if ok then
          local was_mod = vim.bo[ev.buf].modifiable
          vim.bo[ev.buf].modifiable = true
          vim.api.nvim_buf_set_lines(ev.buf, 0, -1, false, formatted)
          vim.bo[ev.buf].modifiable = was_mod
        end
      end)
    end,
  })
  vim.defer_fn(function() pcall(vim.api.nvim_del_autocmd, id) end, 10000)
  vim.cmd.RustLsp("expandMacro")
end

--- The "N implementations" lens. rust-analyzer sends the locations along, but
--- rustaceanvim ignores them and asks about the cursor position instead.
local function show_references(command, ctx)
  local client = vim.lsp.get_client_by_id(ctx.client_id)
  local locations = command.arguments and command.arguments[3] or {}
  if not client or #locations == 0 then return end
  if #locations == 1 then
    vim.lsp.util.show_document(locations[1], client.offset_encoding, { focus = true })
    return
  end
  vim.fn.setqflist({}, " ", {
    title = command.title,
    items = vim.lsp.util.locations_to_items(locations, client.offset_encoding),
  })
  vim.cmd("botright copen")
end

local function switch_cargo_features(bufnr)
  local cargo_toml = vim.fs.find("Cargo.toml", {
    path = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":h"),
    upward = true,
  })[1]
  if not cargo_toml then
    vim.notify("No Cargo.toml found for current buffer", vim.log.levels.WARN)
    return
  end
  local f = io.open(cargo_toml, "r")
  if not f then return end
  local text = f:read("*a")
  f:close()
  local features = helpers.parse_cargo_features(text)
  local choices = { "[all features]", "[default features]" }
  vim.list_extend(choices, features)

  vim.ui.select(choices, { prompt = "rust-analyzer Cargo features:" }, function(choice)
    if not choice then return end
    local clients = vim.lsp.get_clients({ bufnr = bufnr, name = "rust-analyzer" })
    if #clients == 0 then
      vim.notify("rust-analyzer is not attached", vim.log.levels.WARN)
      return
    end
    for _, client in ipairs(clients) do
      client.config.settings = client.config.settings or {}
      client.config.settings["rust-analyzer"] = client.config.settings["rust-analyzer"] or {}
      client.config.settings["rust-analyzer"].cargo = client.config.settings["rust-analyzer"].cargo or {}
      client.config.settings["rust-analyzer"].cargo.features = choice == "[all features]" and "all"
        or choice == "[default features]" and {}
        or { choice }
      client:notify("workspace/didChangeConfiguration", { settings = client.config.settings })
    end
    pcall(vim.cmd.RustLsp, "reloadWorkspace")
    vim.notify("rust-analyzer features -> " .. choice)
  end)
end

-- Analyze for another target (wasm, embedded, Windows): cfg()s and std follow it.
local function switch_target(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  local dir = vim.fs.dirname(vim.uv.fs_realpath(name) or name)
  vim.system({ "rustup", "target", "list", "--installed" }, { text = true, cwd = dir }, vim.schedule_wrap(function(res)
    local targets = vim.split(vim.trim(res.stdout or ""), "\n", { trimempty = true })
    if res.code ~= 0 or #targets == 0 then
      vim.notify("rustup target list failed: " .. vim.trim(res.stderr or ""), vim.log.levels.ERROR)
      return
    end
    vim.ui.select(targets, { prompt = "rust-analyzer target:" }, function(choice)
      if choice and vim.api.nvim_buf_is_valid(bufnr) then
        vim.api.nvim_buf_call(bufnr, function() vim.cmd.RustAnalyzer({ "target", choice }) end)
      end
    end)
  end))
end

return {
  {
    "mrcjkb/rustaceanvim",
    version = "^9",
    lazy = false, -- plugin is already lazy by filetype
    init = function()
      vim.g.rustaceanvim = function()
        local gate = require("config.run_gate")
        -- Resolved at call time: requiring rustaceanvim modules while its config is being
        -- evaluated would recurse.
        local function lazy(name)
          return { execute_command = function(...) return require("rustaceanvim.executors")[name].execute_command(...) end }
        end
        local cfg = {
          tools = {
            open_url = function(url)
              url = helpers.web_doc_url(url)
              if helpers.is_safe_doc_url(url) then
                vim.ui.open(url)
              else
                vim.notify("Blocked unsafe doc URL: " .. tostring(url), vim.log.levels.WARN)
              end
            end,
            -- Every run (CodeLens, runnables, testables) passes the trust gate on cargo's cwd.
            -- Test runs use neotest when it is loaded (same choice rustaceanvim makes), and
            -- cargo-nextest automatically when installed (rustaceanvim: tools.enable_nextest).
            executor = gate.executor(lazy("termopen")),
            crate_test_executor = gate.executor(lazy("termopen")),
            test_executor = gate.executor({
              execute_command = function(...)
                local name = package.loaded["rustaceanvim.neotest"] and "neotest" or "termopen"
                return lazy(name).execute_command(...)
              end,
            }),
          },
          server = {
            cmd = { require("config.platform").cargo_bin("rust-analyzer") }, -- rustup proxy, not Mason
            -- rustaceanvim 6 and 7 search .vscode/settings.json upwards, past the trusted root, and
            -- run the `rust-analyzer.server.path` found there. Removed upstream in 8; this covers
            -- the time until `:Lazy restore`. Project settings belong in rust-analyzer.toml.
            load_vscode_settings = false,
            auto_attach = function(bufnr)
              -- Scratch buffers (macro expansion, MIR) are not files: nothing to start or warn about.
              if vim.bo[bufnr].buftype ~= "" or vim.api.nvim_buf_get_name(bufnr) == "" then return false end
              local ok = trust.buf_trusted(bufnr)
              -- Library sources never start a server; config.rust_library attaches a running one.
              if not ok and not library.is_library(vim.api.nvim_buf_get_name(bufnr)) then
                vim.notify_once("rust-analyzer NOT started: path outside trusted roots — use :Trust or :TrustFile",
                  vim.log.levels.WARN)
              end
              return ok
            end,
            capabilities = (function()
              local caps = require("rustaceanvim.config.server").create_client_capabilities()
              -- rustaceanvim offers the Debug lens only if nvim-dap is already loaded; it is lazy here.
              local cmds = caps.experimental.commands.commands
              if not vim.tbl_contains(cmds, "rust-analyzer.debugSingle") then
                cmds[#cmds + 1] = "rust-analyzer.debugSingle"
              end
              return caps
            end)(),
            on_attach = function(client, bufnr)
              require("config.run_gate").install_dap_gate() -- debuggables / CodeLens Debug
              local map = function(lhs, rhs, desc)
                vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc })
              end
              client.commands["rust-analyzer.showReferences"] = show_references
              vim.lsp.on_type_formatting.enable(true, { client_id = client.id }) -- `let x | f()` + `=` adds the `;`
              vim.keymap.set("x", "K", function() vim.cmd.RustLsp({ "hover", "range" }) end,
                { buffer = bufnr, desc = "Type of selection" })
              map("<leader>rn", function() vim.cmd.RustLsp("run") end, "Run at cursor")
              map("<leader>rN", function() vim.cmd.RustLsp("debug") end, "Debug at cursor")
              map("<leader>rl", function() vim.cmd("RustLsp! run") end, "Run last again")
              map("<leader>rL", function() vim.cmd("RustLsp! debug") end, "Debug last again")
              map("<leader>ru", function() vim.cmd.RustLsp("relatedTests") end, "Tests using this item")
              map("<leader>rv", function()
                vim.ui.select({ "hir", "mir" }, { prompt = "View function as:" }, function(ir)
                  if ir then vim.cmd.RustLsp({ "view", ir }) end
                end)
              end, "View HIR / MIR")
              map("<leader>rP", function() vim.cmd.RustLsp("rebuildProcMacros") end, "Rebuild proc macros")
              map("<leader>rT", function() switch_target(bufnr) end, "Switch target triple")
              map("<A-j>", function() vim.cmd.RustLsp({ "moveItem", "down" }) end, "Move item down")
              map("<A-k>", function() vim.cmd.RustLsp({ "moveItem", "up" }) end, "Move item up")
              -- Alt is not Meta in macOS Terminal/iTerm2 by default: same actions without Alt.
              map("<leader>rm", function() vim.cmd.RustLsp({ "moveItem", "down" }) end, "Move item down")
              map("<leader>rM", function() vim.cmd.RustLsp({ "moveItem", "up" }) end, "Move item up")
              -- Note: `K` is handled in lua/config/autocmds.lua (DAP-aware + RustLsp hover actions).
              map("<leader>ca", function() vim.cmd.RustLsp("codeAction") end, "Rust code action")
              map("<leader>rr", function() vim.cmd.RustLsp("runnables") end, "Runnables")
              map("<leader>rd", function() vim.cmd.RustLsp("debuggables") end, "Debuggables")
              map("<leader>re", expand_macro_formatted, "Expand macro (formatted)")
              map("<leader>rc", function() vim.cmd.RustLsp("openCargo") end, "Open Cargo.toml")
              map("<leader>rD", function() vim.cmd.RustLsp({ "renderDiagnostic", "current" }) end, "Render diagnostic")
              map("<leader>rx", function() vim.cmd.RustLsp({ "explainError", "current" }) end, "Explain error")
              map("<leader>rR", function() vim.cmd.RustLsp("relatedDiagnostics") end, "Related diagnostics")
              map("<leader>rp", function() vim.cmd.RustLsp("parentModule") end, "Parent module")
              map("<leader>ro", function() vim.cmd.RustLsp("openDocs") end, "Open docs.rs")
              map("<leader>rj", function() vim.cmd.RustLsp("joinLines") end, "Rust join lines")
              map("<leader>rt", function() vim.cmd.RustLsp("testables") end, "Testables")
              map("<leader>rf", function() vim.cmd.RustLsp("flyCheck") end, "Flycheck (clippy)")
              map("<leader>ra", function() run_cargo_audit_tool({ "audit" }, "cargo audit") end, "Cargo audit")
              map("<leader>rA", function() run_cargo_audit_tool({ "deny", "check" }, "cargo deny") end, "Cargo deny")
              map("<leader>rS", function()
                vim.ui.input({ prompt = "Rust SSR ($a ==>> $b): " }, function(query)
                  if query and query ~= "" then vim.cmd.RustLsp({ "ssr", query }) end
                end)
              end, "Structural search & replace")
              map("<leader>rF", function() switch_cargo_features(bufnr) end, "Switch Cargo features")
            end,
            default_settings = {
              ["rust-analyzer"] = {
                -- CodeLens: "Run | Debug" (on by default) plus VS Code-style reference counts
                -- (off by default in rust-analyzer). Method counts cost the most on big
                -- workspaces: toggle all lenses per buffer with <leader>cL.
                lens = {
                  references = {
                    adt = { enable = true },
                    trait = { enable = true },
                    enumVariant = { enable = true },
                    method = { enable = true },
                  },
                },
                cargo = {
                  features = "all",
                  buildScripts = { enable = true },
                  targetDir = true, -- target/rust-analyzer: checks never block `cargo run`
                },
                completion = { fullFunctionSignatures = { enable = true } },
                procMacro = { enable = true },
                -- Default is `--nocapture`: parallel tests then print into each other's result lines
                -- and neotest shows some passed or failed tests as skipped.
                runnables = { extraTestBinaryArgs = {} },
                check = { command = "clippy" },
                hover = {
                  actions = { enable = true },
                  documentation = { keywords = { enable = true } },
                },
                inlayHints = {
                  lifetimeElisionHints = { enable = "skip_trivial" },
                  closingBraceHints = { enable = true },
                  chainingHints = { enable = true },
                },
              },
            },
          },
        }
        -- Otherwise rustaceanvim builds every bin and test target as soon as a Rust file opens.
        cfg.dap = { autoload_configurations = false }
        -- codelldb from Mason, if installed
        local lldb = require("config.platform").codelldb() -- .so / .dylib / .dll per OS
        if lldb then
          cfg.dap.adapter = require("rustaceanvim.config").get_codelldb_adapter(lldb.adapter, lldb.lib)
        end
        return cfg
      end
    end,
  },
  {
    -- Trust-gated crates.nvim: never loads or queries crates.io in untrusted repos.
    "saecki/crates.nvim",
    lazy = true,
    tag = "stable",
    opts = {
      autoload = false,
      autoupdate = false,
      lsp = { enabled = true, actions = true, completion = true, hover = true },
    },
    init = function()
      local aug = vim.api.nvim_create_augroup("user_crates_trust_gate", { clear = true })
      vim.api.nvim_create_autocmd("BufReadPost", {
        group = aug,
        pattern = "Cargo.toml",
        callback = function(ev)
          if not trust.buf_trusted(ev.buf) then
            vim.notify_once("crates.nvim NOT started: Cargo.toml outside trusted roots — use :Trust or :TrustFile",
              vim.log.levels.WARN)
            return
          end
          local ok, crates = pcall(require, "crates")
          if not ok then return end
          pcall(function() require("crates.lsp").start_server() end)
          pcall(crates.update, ev.buf)
          -- Buffer-local update only for trusted Cargo.toml buffers (autoupdate stays false globally)
          local buf_aug = vim.api.nvim_create_augroup("user_crates_buf_" .. ev.buf, { clear = true })
          vim.api.nvim_create_autocmd({ "BufWritePost", "TextChanged" }, {
            group = buf_aug,
            buffer = ev.buf,
            callback = function()
              if trust.buf_trusted(ev.buf) then pcall(crates.update, ev.buf) end
            end,
          })
        end,
      })
    end,
  },
}
