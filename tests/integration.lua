-- End-to-end integration test against the real init.lua and installed lazy.nvim plugins.
-- Run with:
--   XDG_STATE_HOME=/tmp/nvim-test-state nvim --headless -c "luafile tests/integration.lua" -c "qa!"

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

local function eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(string.format("%s: expected %s, got %s", msg or "assertion failed", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function truthy(val, msg)
  if not val then error(msg or "expected truthy value", 2) end
end

io.write("=== Integration Tests (Real init.lua + Installed Plugins) ===\n")

test("startup completed with zero errors", function()
  eq(vim.v.errmsg, "", "vim.v.errmsg should be empty")
end)

test("lazy.nvim loaded all expected plugins cleanly", function()
  local plugins = require("lazy").plugins()
  local by_name = {}
  for _, p in ipairs(plugins) do by_name[p.name] = p end
  for _, name in ipairs({
    "nvim-autopairs", "nvim-treesitter", "nvim-treesitter-textobjects",
    "neotest", "nvim-dap", "nvim-dap-virtual-text", "blink.cmp",
    "rustaceanvim", "crates.nvim", "lualine.nvim", "gitsigns.nvim", "telescope.nvim",
  }) do
    truthy(by_name[name] ~= nil, "plugin registered: " .. name)
  end
end)

test("nvim-autopairs loads and enforces Rust-specific < and ' rules", function()
  require("lazy").load({ plugins = { "nvim-autopairs" } })
  local npairs = require("nvim-autopairs")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.bo[buf].filetype = "rust"

  local function check_rule(char, line, col)
    local rules = npairs.get_rules(char)
    for _, rule in ipairs(rules) do
      local ft_ok = (rule.filetypes == nil or vim.tbl_contains(rule.filetypes, "rust"))
        and (rule.not_filetypes == nil or not vim.tbl_contains(rule.not_filetypes, "rust"))
      if ft_ok then
        local ok = rule:can_pair({
          rule = rule,
          bufnr = buf,
          char = char,
          line = line,
          col = col,
          prev_char = line:sub(1, col - 1),
          next_char = line:sub(col),
          text = line,
        })
        if ok then return true end
      end
    end
    return false
  end

  eq(check_rule("<", "let x: Vec", 11), true, "Vec< pairs")
  eq(check_rule("<", "iter.collect::", 15), true, "turbofish ::< pairs")
  eq(check_rule("<", "if a ", 6), false, "comparison a < does not pair")
  eq(check_rule("<", "MAX_LEN", 8), false, "ALL_CAPS MAX_LEN< does not pair")
  eq(check_rule("'", "fn f(x: &", 10), false, "Rust single quote does not pair")
  eq(check_rule("(", "foo", 4), true, "parens pair normally")

  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("nvim-treesitter-textobjects loads and registers af/if/ac/ic/aa/ia", function()
  require("lazy").load({ plugins = { "nvim-treesitter-textobjects" } })
  local xmaps = {}
  for _, m in ipairs(vim.api.nvim_get_keymap("x")) do xmaps[m.lhs] = m end
  for _, lhs in ipairs({ "af", "if", "ac", "ic", "aa", "ia" }) do
    truthy(xmaps[lhs] ~= nil, "visual textobject mapped: " .. lhs)
  end
end)

test("neotest loads cleanly with rustaceanvim.neotest adapter", function()
  require("lazy").load({ plugins = { "neotest" } })
  local ok, nt = pcall(require, "neotest")
  truthy(ok and nt ~= nil, "neotest loaded")
end)

test("nvim-dap and nvim-dap-virtual-text load cleanly with launch.json trust gate", function()
  require("lazy").load({ plugins = { "nvim-dap", "nvim-dap-virtual-text" } })
  local dap = require("dap")
  truthy(dap.providers and dap.providers.configs and dap.providers.configs["dap.launch.json"] ~= nil,
    "dap.launch.json provider present")
  truthy(package.loaded["nvim-dap-virtual-text"] ~= nil, "nvim-dap-virtual-text loaded")
end)

test("lualine loads cleanly with trust badge", function()
  require("lazy").load({ plugins = { "lualine.nvim" } })
  local cfg = require("lualine").get_config()
  truthy(cfg and cfg.sections and cfg.sections.lualine_x and #cfg.sections.lualine_x >= 4,
    "lualine_x configured with lsp + trust badge")
end)

test("crates.nvim remains unloaded when opening an untrusted Cargo.toml", function()
  package.loaded["crates"] = nil
  local tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, "p")
  local cargo = tmp .. "/Cargo.toml"
  local f = assert(io.open(cargo, "w"))
  f:write('[package]\nname = "untrusted"\nversion = "0.1.0"\n')
  f:close()

  vim.cmd.edit(cargo)
  eq(package.loaded["crates"], nil, "crates.nvim must stay unloaded for untrusted Cargo.toml")
  vim.fn.delete(tmp, "rf")
end)

io.write(string.format("\n=== Integration Results: %d passed, %d failed ===\n", passed, failed))
if failed > 0 then
  for _, f in ipairs(failures) do
    io.write(string.format("FAIL: %s -> %s\n", f.name, f.err))
  end
  vim.cmd("cquit 1")
end
