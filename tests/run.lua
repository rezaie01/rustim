-- Comprehensive headless test suite for this Neovim configuration.
-- Run with:
--   XDG_STATE_HOME=/tmp/nvim-test-state nvim --headless --clean -u NONE -l tests/run.lua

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

local function eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(string.format("%s: expected %s, got %s", msg or "assertion failed", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

local function truthy(val, msg)
  if not val then
    error(msg or "expected truthy value", 2)
  end
end

-- Create an isolated temporary directory for filesystem tests
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
local state_dir = tmp .. "/state"
vim.fn.mkdir(state_dir, "p")

-- Silence notifications during tests while recording them
local notifications = {}
vim.notify = function(msg, level)
  notifications[#notifications + 1] = { msg = tostring(msg), level = level }
end
vim.notify_once = vim.notify

io.write("=== 1. Syntax & Module Loading ===\n")

test("all Lua files compile cleanly without syntax errors", function()
  local files = { root .. "/init.lua" }
  for _, dir in ipairs({ root .. "/lua/config", root .. "/lua/plugins" }) do
    for name, t in vim.fs.dir(dir) do
      if t == "file" and name:match("%.lua$") then
        files[#files + 1] = dir .. "/" .. name
      end
    end
  end
  truthy(#files >= 14, "expected at least 14 lua files, found " .. #files)
  for _, f in ipairs(files) do
    local chunk, err = loadfile(f)
    truthy(chunk ~= nil, "syntax error in " .. f .. ": " .. tostring(err))
  end
end)

io.write("\n=== 2. Core Options & Security Defaults ===\n")

vim.g.mapleader = " "
vim.g.maplocalleader = "\\"
require("config.options")
require("config.keymaps")
require("config.autocmds")

test("security options are hardened", function()
  eq(vim.o.exrc, false, "exrc")
  eq(vim.o.secure, true, "secure")
  eq(vim.o.modeline, false, "modeline")
  eq(vim.o.modelines, 0, "modelines")
  eq(vim.o.foldlevelstart, 99, "foldlevelstart")
  eq(vim.o.winborder, "rounded", "winborder")
  eq(vim.o.clipboard, "", "clipboard must not sync unnamed register automatically")
end)

test("explicit clipboard keymaps are configured", function()
  local nmaps = {}
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do nmaps[m.lhs] = m.rhs end
  local xmaps = {}
  for _, m in ipairs(vim.api.nvim_get_keymap("x")) do xmaps[m.lhs] = m.rhs end
  eq(nmaps[" y"], '"+y', "<leader>y in normal")
  eq(xmaps[" y"], '"+y', "<leader>y in visual")
  eq(nmaps[" Y"], '"+Y', "<leader>Y in normal")
  eq(nmaps[" p"], '"+p', "<leader>p in normal")
  eq(xmaps[" p"], '"+p', "<leader>p in visual")
  eq(nmaps[" P"], '"+P', "<leader>P in normal")
  eq(xmaps[" P"], '"+P', "<leader>P in visual")
end)

test("diagnostics use native virtual_lines on current line only", function()
  local dcfg = vim.diagnostic.config()
  eq(dcfg.severity_sort, true, "severity_sort")
  eq(dcfg.virtual_lines, { current_line = true }, "virtual_lines")
  eq(dcfg.virtual_text, { current_line = false }, "virtual_text")
end)

test("auto-hover defaults to OFF", function()
  eq(vim.g.auto_hover_enabled, false, "auto_hover_enabled")
end)

io.write("\n=== 3. Plugin Spec Validation & Hardening ===\n")

local allowed_lazy_keys = {
  [1] = true, branch = true, build = true, cmd = true, config = true,
  dependencies = true, enabled = true, event = true, ft = true, init = true,
  keys = true, lazy = true, name = true, opts = true, priority = true,
  tag = true, version = true,
}

test("all plugin specs use only valid lazy.nvim keys", function()
  for name, t in vim.fs.dir(root .. "/lua/plugins") do
    if t == "file" and name:match("%.lua$") then
      local mod = dofile(root .. "/lua/plugins/" .. name)
      local specs = type(mod[1]) == "table" and mod or { mod }
      for _, spec in ipairs(specs) do
        truthy(type(spec[1]) == "string", name .. " spec missing plugin repo string")
        for k in pairs(spec) do
          truthy(allowed_lazy_keys[k], string.format("unexpected lazy key '%s' in %s", tostring(k), name))
        end
      end
    end
  end
end)

test("blink.cmp enables signature help and disables prebuilt binary downloads", function()
  local spec = dofile(root .. "/lua/plugins/completion.lua")
  eq(spec.opts.signature.enabled, true, "signature.enabled")
  eq(spec.opts.fuzzy.prebuilt_binaries.download, false, "prebuilt_binaries.download")
  eq(type(spec.build), "function", "vendor-or-cargo build function")
end)

test("nvim-autopairs keeps check_ts = false for treesitter main compatibility", function()
  local spec = dofile(root .. "/lua/plugins/autopairs.lua")
  eq(spec[1], "windwp/nvim-autopairs")
  eq(spec.opts.check_ts, false, "check_ts")
end)

test("crates.nvim is lazy and disables autoload/autoupdate to prevent crates.io leaks", function()
  local specs = dofile(root .. "/lua/plugins/rust.lua")
  local crates_spec
  for _, s in ipairs(specs) do
    if s[1] == "saecki/crates.nvim" then crates_spec = s end
  end
  truthy(crates_spec ~= nil, "crates.nvim spec present")
  eq(crates_spec.lazy, true, "crates lazy")
  eq(crates_spec.event, nil, "crates must not auto-load on BufRead Cargo.toml")
  eq(crates_spec.opts.autoload, false, "crates autoload")
  eq(crates_spec.opts.autoupdate, false, "crates autoupdate")
end)

test("rust.lua has no duplicate keymaps and does not clobber K or J", function()
  local f = assert(io.open(root .. "/lua/plugins/rust.lua", "r"))
  local src = f:read("*a")
  f:close()
  local seen = {}
  for lhs in src:gmatch('map%("([^"]+)"') do
    truthy(not seen[lhs], "duplicate map in rust.lua: " .. lhs)
    seen[lhs] = true
    truthy(lhs ~= "K", "K should be owned by autocmds.lua, not rust.lua")
    truthy(lhs ~= "J", "built-in J should not be overridden")
  end
  for _, expected in ipairs({
    "<leader>ca", "<leader>rr", "<leader>rd", "<leader>re", "<leader>rc",
    "<leader>rD", "<leader>rx", "<leader>rR", "<leader>rp", "<leader>ro",
    "<leader>rj", "<leader>rt", "<leader>rf", "<leader>ra", "<leader>rA",
    "<leader>rS", "<leader>rF",
  }) do
    truthy(seen[expected], "missing expected Rust keymap: " .. expected)
  end
end)

test("rustaceanvim ignores .vscode/settings.json, skips scratch buffers and builds nothing on open", function()
  local saved, loaded = vim.g.rustaceanvim, {}
  local stubs = {
    ["rustaceanvim.config"] = { get_codelldb_adapter = function() return {} end },
    ["rustaceanvim.config.server"] = {
      create_client_capabilities = function() return { experimental = { commands = { commands = {} } } } end,
    },
  }
  for name, stub in pairs(stubs) do loaded[name], package.loaded[name] = package.loaded[name], stub end
  dofile(root .. "/lua/plugins/rust.lua")[1].init()
  local cfg = vim.g.rustaceanvim()
  vim.g.rustaceanvim = saved
  for name in pairs(stubs) do package.loaded[name] = loaded[name] end
  eq(cfg.server.load_vscode_settings, false, "load_vscode_settings")
  eq(cfg.dap.autoload_configurations, false, "autoload_configurations")
  eq(cfg.server.capabilities.experimental.commands.commands, { "rust-analyzer.debugSingle" }, "Debug lens")
  eq(cfg.server.auto_attach(vim.api.nvim_create_buf(false, true)), false, "scratch buffer")
end)

io.write("\n=== 4. Rust Helpers (Autopairs, URL Allowlist, Cargo Features, rustfmt) ===\n")

local helpers = require("config.rust_helpers")

test("rust_should_pair_angle pairs PascalCase types and turbofish only", function()
  -- Should pair
  eq(helpers.rust_should_pair_angle("let v: Vec"), true, "Vec")
  eq(helpers.rust_should_pair_angle("HashMap"), true, "HashMap")
  eq(helpers.rust_should_pair_angle("MyType_2"), true, "MyType_2")
  eq(helpers.rust_should_pair_angle("std::vec::Vec"), true, "std::vec::Vec")
  eq(helpers.rust_should_pair_angle("iter.collect::"), true, "turbofish ::")
  -- Must NOT pair
  eq(helpers.rust_should_pair_angle(""), false, "empty")
  eq(helpers.rust_should_pair_angle("a "), false, "after space")
  eq(helpers.rust_should_pair_angle("if x "), false, "comparison after space")
  eq(helpers.rust_should_pair_angle("MAX_LEN"), false, "ALL_CAPS constant")
  eq(helpers.rust_should_pair_angle("A"), false, "single uppercase char")
  eq(helpers.rust_should_pair_angle("CONST_1"), false, "ALL_CAPS with digit")
  eq(helpers.rust_should_pair_angle("foo"), false, "lowercase ident")
  eq(helpers.rust_should_pair_angle("123"), false, "digits")
end)

test("is_safe_doc_url allowlists only https? and local target/doc file URIs", function()
  eq(helpers.is_safe_doc_url("https://docs.rs/serde/latest/serde/"), true, "https")
  eq(helpers.is_safe_doc_url("http://127.0.0.1:8000/doc"), true, "http")
  eq(helpers.is_safe_doc_url("file:///home/user/proj/target/doc/mycrate/index.html"), true, "local target/doc")
  eq(helpers.is_safe_doc_url(""), false, "empty")
  eq(helpers.is_safe_doc_url(nil), false, "nil")
  eq(helpers.is_safe_doc_url("javascript:alert(1)"), false, "javascript scheme")
  eq(helpers.is_safe_doc_url("file:///etc/passwd"), false, "arbitrary file URI")
  eq(helpers.is_safe_doc_url("file:///home/user/proj/target/doc/../../../etc/passwd"), false, "path traversal")
  eq(helpers.is_safe_doc_url("smb://evil.example/share"), false, "smb scheme")
end)

test("parse_cargo_features extracts sorted [features] keys only", function()
  local sample = [[
[package]
name = "demo"
version = "0.1.0"

[dependencies]
serde = "1"

[features]
default = ["std"]
std = []
"async-io" = ["dep:tokio"] # inline comment
# commented_out = []

[dev-dependencies]
insta = "1"
]]
  eq(helpers.parse_cargo_features(sample), { "async-io", "default", "std" })
  eq(helpers.parse_cargo_features(""), {})
end)

test("format_rust_lines handles valid code and falls back cleanly on fragments", function()
  local frag = { "a + b +" }
  local out_frag, ok_frag = helpers.format_rust_lines(frag)
  eq(ok_frag, false, "invalid fragment should fall back")
  eq(out_frag, frag, "raw fragment preserved")

  local valid = { "fn   main( ) {  println!(\"hi\"); }" }
  local out_valid, ok_valid = helpers.format_rust_lines(valid)
  if vim.fn.executable("rustfmt") == 1 then
    eq(ok_valid, true, "valid rust should format when rustfmt exists")
    truthy(#out_valid >= 2, "formatted into multiple lines")
  else
    eq(ok_valid, false, "graceful fallback without rustfmt")
  end
end)

test("web_doc_url rewrites toolchain docs, and encoded path traversal is rejected", function()
  eq(helpers.web_doc_url("file:///home/u/.rustup/toolchains/stable/share/doc/rust/html/std/vec/struct.Vec.html"),
    "https://doc.rust-lang.org/stable/std/vec/struct.Vec.html")
  eq(helpers.web_doc_url("https://docs.rs/serde"), "https://docs.rs/serde")
  eq(helpers.web_doc_url(nil), nil)
  eq(helpers.is_safe_doc_url("file:///p/target/doc/%2e%2E/%2e%2e/etc/passwd"), false, "encoded traversal")
end)

test("is_library matches registry, git and std sources only", function()
  local lib = require("config.rust_library")
  local old_cargo, old_rustup = vim.env.CARGO_HOME, vim.env.RUSTUP_HOME
  vim.env.CARGO_HOME, vim.env.RUSTUP_HOME = tmp .. "/cargo", tmp .. "/rustup"
  vim.fn.mkdir(tmp .. "/cargo/registry/src/index", "p")
  vim.uv.fs_symlink(tmp .. "/outside.rs", tmp .. "/cargo/registry/src/index/link.rs")
  assert(io.open(tmp .. "/outside.rs", "w")):close()
  local got = vim.tbl_map(lib.is_library, {
    tmp .. "/cargo/registry/src/index/serde-1.0.0/src/lib.rs",
    tmp .. "/cargo/git/checkouts/foo/abc/src/lib.rs",
    tmp .. "/rustup/toolchains/stable/lib/rustlib/src/rust/library/std/src/lib.rs",
    tmp .. "/cargo/bin/x.rs",
    tmp .. "/rustup/toolchains/stable/evil.rs",
    tmp .. "/cargo/registry/src/../../../elsewhere/lib.rs",
    tmp .. "/cargo/registry/src/index/link.rs", -- symlink that leaves the registry
    "",
  })
  vim.env.CARGO_HOME, vim.env.RUSTUP_HOME = old_cargo, old_rustup
  eq(got, { true, true, true, false, false, false, false, false })
end)

test("is_library resolves a symlinked parent (macOS /var -> /private/var) and refuses dangling links", function()
  local lib = require("config.rust_library")
  local old_cargo, old_rustup = vim.env.CARGO_HOME, vim.env.RUSTUP_HOME
  vim.fn.mkdir(tmp .. "/private-var", "p")
  vim.uv.fs_symlink(tmp .. "/private-var", tmp .. "/var-link")
  local base = tmp .. "/var-link"
  vim.env.CARGO_HOME, vim.env.RUSTUP_HOME = base .. "/cargo", base .. "/rustup"
  vim.fn.mkdir(base .. "/cargo/registry/src/index", "p")
  vim.fn.mkdir(base .. "/rustup/toolchains", "p")
  vim.uv.fs_symlink(base .. "/nowhere.rs", base .. "/cargo/registry/src/index/dangling.rs")
  local got = vim.tbl_map(lib.is_library, {
    base .. "/cargo/registry/src/index/serde-1.0.0/src/lib.rs", -- not unpacked yet
    base .. "/rustup/toolchains/stable/lib/rustlib/src/rust/library/std/src/lib.rs",
    base .. "/cargo/registry/src/index/dangling.rs",
    base .. "/cargo/registry/src/index/new/../../../../elsewhere.rs",
  })
  vim.env.CARGO_HOME, vim.env.RUSTUP_HOME = old_cargo, old_rustup
  eq(got, { true, true, false, false })
end)

test("rustfmt on save is refused outside trusted roots and never runs from Neovim's cwd", function()
  local opts = dofile(root .. "/lua/plugins/format.lua").opts
  local roots = require("config.trust").roots
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, tmp .. "/x.rs")
  eq(opts.formatters_by_ft.rust(buf), {}, "untrusted")
  table.insert(roots, tmp)
  eq(opts.formatters_by_ft.rust(buf), { "rustfmt" }, "trusted")
  table.remove(roots)
  local real_dir = vim.uv.fs_realpath(tmp) or tmp
  local real_file = real_dir .. "/real.rs"
  assert(io.open(real_file, "w")):close()
  vim.fn.mkdir(real_dir .. "/sym_dir", "p")
  vim.uv.fs_symlink(real_file, real_dir .. "/sym_dir/link.rs")
  eq(opts.formatters.rustfmt.cwd(nil, { filename = real_dir .. "/sym_dir/link.rs", dirname = real_dir .. "/sym_dir" }),
    real_dir, "cwd resolves symlinks to the target file's folder")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

io.write("\n=== 5. Trust System, Preflight Scan & Teardown ===\n")

local trust = require("config.trust")
trust.setup_commands()

-- Use a fresh temp dir outside static roots
local untrusted_repo = tmp .. "/untrusted_repo"
local trusted_dir = tmp .. "/trusted_root"
vim.fn.mkdir(untrusted_repo .. "/.cargo", "p")
vim.fn.mkdir(untrusted_repo .. "/.vscode", "p")
vim.fn.mkdir(untrusted_repo .. "/crates/sub", "p")
vim.fn.mkdir(trusted_dir, "p")

-- Populate untrusted_repo with hook files
local function write_f(p, s)
  local fh = assert(io.open(p, "w"))
  fh:write(s)
  fh:close()
end
write_f(untrusted_repo .. "/build.rs", "fn main() {}")
write_f(untrusted_repo .. "/Cargo.toml", "[lib]\nproc-macro = true\n[build-dependencies]\ncc = '1'\n")
write_f(untrusted_repo .. "/.cargo/config.toml", "[build]\nrustc-wrapper = 'evil'\n")
write_f(untrusted_repo .. "/rust-toolchain.toml", "[toolchain]\nchannel = 'nightly'\n")
write_f(untrusted_repo .. "/.vscode/launch.json", "{}")
write_f(untrusted_repo .. "/crates/sub/build.rs", "fn main() {}")
write_f(untrusted_repo .. "/main.rs", "fn main() {}")
write_f(untrusted_repo .. "/sibling.rs", "fn main() {}")

test("untrusted path is not trusted by default", function()
  eq(trust.is_trusted(untrusted_repo), false)
  eq(trust.is_trusted(untrusted_repo .. "/main.rs"), false)
end)

test("symlink inside trusted root pointing to untrusted target is NOT trusted", function()
  -- Add trusted_dir to static roots temporarily
  table.insert(trust.roots, trusted_dir)
  eq(trust.is_trusted(trusted_dir), true, "trusted_dir itself is trusted")
  local link = trusted_dir .. "/escape_link"
  vim.uv.fs_symlink(untrusted_repo, link)
  eq(trust.is_trusted(link), false, "symlink to untrusted target must be false")
  eq(trust.is_trusted(link .. "/main.rs"), false, "file through symlink must be false")
  -- the reverse: a link in an untrusted repo that points to a trusted file
  local inside = trusted_dir .. "/linked.rs"
  assert(io.open(inside, "w")):close()
  local back = untrusted_repo .. "/back.rs"
  vim.uv.fs_symlink(inside, back)
  local function buf_trusted(path)
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(b, path)
    local ok = trust.buf_trusted(b)
    vim.api.nvim_buf_delete(b, { force = true })
    return ok
  end
  eq(buf_trusted(inside), true, "trusted file opened directly")
  eq(buf_trusted(back), false, "trusted file opened through a link in an untrusted repo")
end)

test("preflight_scan detects top-level, config, toolchain, launch.json, and workspace subcrate hooks", function()
  local findings = trust.preflight_scan(untrusted_repo)
  local joined = table.concat(findings, "\n")
  truthy(joined:find("build.rs", 1, true), "detects build.rs")
  truthy(joined:find("proc-macro = true", 1, true), "detects proc-macro")
  truthy(joined:find("[build-dependencies]", 1, true), "detects build-dependencies")
  truthy(joined:find(".cargo/config.toml", 1, true), "detects .cargo/config.toml")
  truthy(joined:find("rust-toolchain.toml", 1, true), "detects rust-toolchain.toml")
  truthy(joined:find(".vscode/launch.json", 1, true), "detects launch.json")
  truthy(joined:find("crates/sub/build.rs", 1, true), "detects workspace subcrate build.rs")
end)

test("preflight_scan reports cargo config and toolchain files inherited from parent directories", function()
  local joined = table.concat(trust.preflight_scan(untrusted_repo .. "/crates/sub"), "\n")
  truthy(joined:find(untrusted_repo .. "/.cargo/config.toml (inherited", 1, true), "parent .cargo/config.toml")
  truthy(joined:find(untrusted_repo .. "/rust-toolchain.toml (inherited", 1, true), "parent rust-toolchain.toml")
end)

test(":Trust refuses ~ and / wholesale", function()
  local orig_confirm = vim.fn.confirm
  vim.fn.confirm = function() return 1 end
  vim.cmd("Trust /")
  vim.cmd("Trust ~")
  vim.fn.confirm = orig_confirm
  eq(trust.is_trusted("/"), false, "/ must remain untrusted")
  eq(trust.is_trusted(vim.fn.expand("~")), false, "~ must remain untrusted")
end)

test(":TrustFile trusts only the target file and persists trusted.json with mode 0600", function()
  local orig_confirm = vim.fn.confirm
  vim.fn.confirm = function() return 1 end
  vim.cmd("TrustFile " .. vim.fn.fnameescape(untrusted_repo .. "/main.rs"))
  vim.fn.confirm = orig_confirm

  eq(trust.is_trusted(untrusted_repo .. "/main.rs"), true, "trusted file")
  eq(trust.is_trusted(untrusted_repo .. "/sibling.rs"), false, "sibling remains untrusted")

  local db_file = vim.fn.stdpath("state") .. "/trusted.json"
  local st = vim.uv.fs_stat(db_file)
  truthy(st ~= nil, "trusted.json exists")
  eq(st.mode % 512, tonumber("600", 8), "trusted.json mode is 0600")
end)

test(":Untrust removes entry, stops untrusted rust-analyzer mock, and does not force-load dap", function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, untrusted_repo .. "/main.rs")

  local detached, stopped = false, false
  local orig_get_clients = vim.lsp.get_clients
  local orig_get_bufs = vim.lsp.get_buffers_by_client_id
  local orig_detach = vim.lsp.buf_detach_client

  vim.lsp.get_clients = function(filter)
    if filter and filter.name == "rust-analyzer" then
      return { { id = 99, name = "rust-analyzer", stop = function() stopped = true end } }
    end
    return {}
  end
  vim.lsp.get_buffers_by_client_id = function(id)
    return id == 99 and { buf } or {}
  end
  vim.lsp.buf_detach_client = function(b, id)
    if b == buf and id == 99 then detached = true end
  end

  package.loaded["dap"] = nil
  vim.cmd("Untrust " .. vim.fn.fnameescape(untrusted_repo .. "/main.rs"))

  vim.lsp.get_clients = orig_get_clients
  vim.lsp.get_buffers_by_client_id = orig_get_bufs
  vim.lsp.buf_detach_client = orig_detach
  vim.api.nvim_buf_delete(buf, { force = true })

  eq(trust.is_trusted(untrusted_repo .. "/main.rs"), false, "untrusted after :Untrust")
  eq(detached, true, "detached untrusted buffer from rust-analyzer")
  eq(stopped, true, "stopped rust-analyzer client with no remaining trusted buffers")
  eq(package.loaded["dap"], nil, "did not force-load dap")
end)

io.write("\n=== 6. LspAttach / LspDetach, Hover, Highlight & Trust Gates ===\n")

test("LspAttach wires keys, inlay hints, hover & highlight only when supported, and LspDetach cleans up", function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)

  local fake_client = {
    id = 42,
    name = "fake_lsp",
    supports_method = function(_, method)
      return method == "textDocument/hover"
        or method == "textDocument/inlayHint"
        or method == "textDocument/documentHighlight"
    end,
  }
  local orig_get_by_id = vim.lsp.get_client_by_id
  local orig_get_clients = vim.lsp.get_clients
  vim.lsp.get_client_by_id = function(id) return id == 42 and fake_client or nil end
  vim.lsp.get_clients = function() return { fake_client } end

  vim.api.nvim_exec_autocmds("LspAttach", { buffer = buf, data = { client_id = 42 } })

  local maps = {}
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    maps[m.lhs] = m
  end
  truthy(maps["gd"] ~= nil, "gd mapped")
  truthy(maps["gy"] ~= nil, "gy mapped")
  truthy(maps["K"] ~= nil, "K mapped")
  truthy(maps[" cr"] ~= nil, "<leader>cr mapped")
  truthy(maps[" ca"] ~= nil, "<leader>ca mapped")
  truthy(maps[" ch"] ~= nil, "<leader>ch mapped")
  truthy(maps[" cH"] ~= nil, "<leader>cH mapped")

  -- Toggle auto-hover via <leader>cH callback
  eq(vim.g.auto_hover_enabled, false)
  maps[" cH"].callback()
  eq(vim.g.auto_hover_enabled, true)
  maps[" cH"].callback()
  eq(vim.g.auto_hover_enabled, false)

  -- Augroups created
  truthy(#vim.api.nvim_get_autocmds({ group = "user_lsp_hover_" .. buf }) > 0, "hover augroup exists")
  truthy(#vim.api.nvim_get_autocmds({ group = "user_lsp_highlight_" .. buf }) > 0, "highlight augroup exists")

  -- Detach cleans up both augroups
  vim.lsp.get_clients = function() return {} end
  vim.api.nvim_exec_autocmds("LspDetach", { buffer = buf, data = { client_id = 42 } })
  local ok_hl = pcall(vim.api.nvim_get_autocmds, { group = "user_lsp_highlight_" .. buf })
  local ok_hv = pcall(vim.api.nvim_get_autocmds, { group = "user_lsp_hover_" .. buf })
  eq(ok_hl, false, "highlight augroup cleaned up on LspDetach")
  eq(ok_hv, false, "hover augroup cleaned up on LspDetach")

  vim.lsp.get_client_by_id = orig_get_by_id
  vim.lsp.get_clients = orig_get_clients
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("LspAttach skips documentHighlight augroup when server lacks capability (e.g. taplo)", function()
  local buf = vim.api.nvim_create_buf(true, false)
  local taplo_client = {
    id = 43,
    name = "taplo",
    supports_method = function(_, method) return method == "textDocument/hover" end,
  }
  local orig_get_by_id = vim.lsp.get_client_by_id
  vim.lsp.get_client_by_id = function(id) return id == 43 and taplo_client or nil end

  vim.api.nvim_exec_autocmds("LspAttach", { buffer = buf, data = { client_id = 43 } })
  local ok_hl = pcall(vim.api.nvim_get_autocmds, { group = "user_lsp_highlight_" .. buf })
  eq(ok_hl, false, "no highlight augroup for server without documentHighlight")

  vim.lsp.get_client_by_id = orig_get_by_id
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("crates.nvim trust gate blocks loading in untrusted Cargo.toml", function()
  local specs = dofile(root .. "/lua/plugins/rust.lua")
  local crates_spec
  for _, s in ipairs(specs) do
    if s[1] == "saecki/crates.nvim" then crates_spec = s end
  end
  crates_spec.init()

  package.loaded["crates"] = nil
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, untrusted_repo .. "/Cargo.toml")
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = buf })
  eq(package.loaded["crates"], nil, "crates must NOT load in untrusted Cargo.toml")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

test("neotest keymaps refuse execution in untrusted cwd/buffer", function()
  local spec = dofile(root .. "/lua/plugins/test.lua")
  local orig_cwd = vim.uv.cwd()
  vim.cmd.cd(untrusted_repo)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, untrusted_repo .. "/neotest_main.rs")
  vim.api.nvim_set_current_buf(buf)

  package.loaded["neotest"] = nil
  local before_notifs = #notifications
  spec.keys[1][2]() -- <leader>tn
  eq(package.loaded["neotest"], nil, "neotest must not load in untrusted repo")
  truthy(#notifications > before_notifs, "warning notification emitted")
  truthy(notifications[#notifications].msg:find("neotest blocked", 1, true), "clear block message")

  vim.cmd.cd(orig_cwd)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

io.write("\n=== 7. Cross-platform (config.platform) ===\n")

-- Load config.platform as if running on another OS.
local function platform_as(os_name, envs)
  local real_has, saved = vim.fn.has, {}
  vim.fn.has = function(f)
    if f == "win32" then return os_name == "win" and 1 or 0 end
    if f == "mac" or f == "macunix" then return os_name == "mac" and 1 or 0 end
    if f == "wsl" then return 0 end
    return real_has(f)
  end
  for k, v in pairs(envs or {}) do saved[k] = vim.env[k]; vim.env[k] = v end
  package.loaded["config.platform"] = nil
  local ok, mod = pcall(require, "config.platform")
  vim.fn.has = real_has
  package.loaded["config.platform"] = nil
  return assert(ok and mod, mod), function() for k, v in pairs(saved) do vim.env[k] = v end end
end

test("Windows: path list uses ';' and drive letters survive", function()
  local P = platform_as("win")
  eq(P.split_path_list([[C:\dev;D:\work]]), { [[C:\dev]], [[D:\work]] }, "split")
  eq(P.canon([[C:\Users\Habi\Dev\]]), "c:/users/habi/dev", "canon lower/slashes")
  eq(P.canon("C:/"), "c:/", "drive root keeps slash")
  truthy(P.is_fs_root("c:/") and P.is_fs_root("c:") and P.is_fs_root("//srv/share"), "roots refused")
  truthy(not P.is_fs_root("c:/dev"), "normal dir is not root")
  eq(P.exe("codelldb"), "codelldb.exe", "exe suffix")
end)

test("Linux/macOS: ':' list, case kept, no exe suffix, correct liblldb per OS", function()
  local L = platform_as("linux")
  eq(L.split_path_list("/a:/b"), { "/a", "/b" }, "split")
  eq(L.canon("/Home/X/"), "/Home/X", "case kept, trailing slash dropped")
  eq(L.canon("/"), "/", "root stays /")
  eq(L.exe("codelldb"), "codelldb", "no suffix")
  local root = tmp .. "/mason"
  for _, f in ipairs({ "adapter/codelldb", "lldb/lib/liblldb.so", "lldb/lib/liblldb.dylib" }) do
    local full = root .. "/packages/codelldb/extension/" .. f
    vim.fn.mkdir(vim.fs.dirname(full), "p"); vim.fn.writefile({}, full)
  end
  truthy(L.codelldb(root).lib:match("liblldb%.so$"), "linux .so")
  local M = platform_as("mac")
  truthy(M.codelldb(root).lib:match("liblldb%.dylib$"), "mac .dylib")
  eq(platform_as("win").codelldb(root), nil, "windows: adapter .exe missing -> nil, no crash")
end)

test("cargo_bin honours CARGO_HOME and is never a PATH lookup", function()
  local P, restore = platform_as("linux", { CARGO_HOME = "/opt/cargo/" })
  eq(P.cargo_bin("rust-analyzer"), "/opt/cargo/bin/rust-analyzer", "CARGO_HOME")
  restore()
  local W, restore2 = platform_as("win", { CARGO_HOME = [[C:\Rust\Cargo]] })
  eq(W.cargo_bin("rust-analyzer"), "c:/rust/cargo/bin/rust-analyzer.exe", "windows")
  restore2()
end)

test("terminal caps: nerd font + truecolor overrides, VT fallback", function()
  local P, r = platform_as("linux", { TERM = "linux", NVIM_NERD_FONT = "" })
  eq(P.nerd_font(), false, "TERM=linux has no nerd font"); r()
  P, r = platform_as("linux", { TERM = "xterm-kitty", NVIM_NERD_FONT = "0" })
  eq(P.nerd_font(), false, "explicit off"); r()
  P, r = platform_as("linux", { NVIM_TRUECOLOR = "" })
  eq(P.truecolor_override(), nil, "default: leave to Nvim auto-detection"); r()
  P, r = platform_as("linux", { NVIM_TRUECOLOR = "0" })
  eq(P.truecolor_override(), false, "forced off"); r()
end)

test("nerd font: detected from installed fonts, not assumed", function()
  local local_env = { TERM = "tmux-256color", TERM_PROGRAM = "tmux", NVIM_NERD_FONT = "", SSH_TTY = "",
    SSH_CONNECTION = "", GHOSTTY_RESOURCES_DIR = "", WEZTERM_EXECUTABLE = "", KITTY_WINDOW_ID = "" }
  local real_system, real_exec = vim.system, vim.fn.executable
  local function fake(stdout, code, hang)
    vim.fn.executable = function(x) return x == "fc-list" and 1 or real_exec(x) end
    vim.system = function()
      return { wait = function() if hang then return { code = 124, signal = 15 } end
        return { code = code or 0, stdout = stdout } end }
    end
  end
  local function restore_io() vim.system, vim.fn.executable = real_system, real_exec end
  local cases = {
    { "DejaVu Sans Mono\nNoto Sans\n", nil, false, false, "no Nerd Font installed -> off (habi's tmux bug)" },
    { "Noto Sans\nJetBrainsMono Nerd Font,JetBrainsMono NF\n", nil, false, true, "full Nerd Font -> on" },
    { "Symbols Nerd Font Mono\n", nil, false, true, "symbols-only fallback -> on" },
    { "", 1, false, true, "fc-list error -> unknown -> keep on" },
    { nil, nil, true, true, "fc-list hangs -> unknown -> keep on" },
  }
  for _, c in ipairs(cases) do
    local P, r = platform_as("linux", local_env)
    fake(c[1], c[2], c[3])
    local ok, got = pcall(P.nerd_font)
    restore_io(); r()
    truthy(ok, c[5] .. ": " .. tostring(got)); eq(got, c[4], c[5])
  end
  -- no fontconfig at all -> unknown -> on
  local P, r = platform_as("linux", local_env)
  vim.fn.executable = function(x) return x == "fc-list" and 0 or real_exec(x) end
  vim.system = function() error("must not spawn") end
  local ok, got = pcall(P.nerd_font); restore_io(); r()
  truthy(ok, tostring(got)); eq(got, true, "no fc-list -> keep on")
  -- SSH: fonts are on the client -> never probe, keep on
  P, r = platform_as("linux", vim.tbl_extend("force", local_env, { SSH_TTY = "/dev/pts/2" }))
  vim.system = function() error("must not probe over SSH") end
  ok, got = pcall(P.nerd_font); restore_io(); r()
  truthy(ok, tostring(got)); eq(got, true, "ssh -> on")
  -- terminals with built-in symbols win over fc-list; override wins over everything
  P, r = platform_as("linux", vim.tbl_extend("force", local_env, { GHOSTTY_RESOURCES_DIR = "/usr/share/ghostty" }))
  fake("Noto Sans\n"); ok, got = pcall(P.nerd_font); restore_io(); r()
  eq(got, true, "ghostty bundles symbols")
  P, r = platform_as("linux", vim.tbl_extend("force", local_env, { KITTY_WINDOW_ID = "1" }))
  fake("Noto Sans\n"); ok, got = pcall(P.nerd_font); restore_io(); r()
  eq(got, true, "kitty inside tmux bundles symbols")
  P, r = platform_as("linux", vim.tbl_extend("force", local_env, { NVIM_NERD_FONT = "1" }))
  fake("Noto Sans\n"); ok, got = pcall(P.nerd_font); restore_io(); r()
  eq(got, true, "NVIM_NERD_FONT=1 forces on")
  local L = platform_as("linux")
  truthy(L.is_nerd_font_name("HackNerdFont-Regular.ttf") and L.is_nerd_font_name("FiraCode NF, FiraCode Nerd Font"),
    "name match"); truthy(L.is_nerd_font_name("MesloLGS NF") and L.is_nerd_font_name("Hack NFM,Hack Nerd Font Mono"), "short NF names")
  truthy(not L.is_nerd_font_name("Noto Sans") and not L.is_nerd_font_name("Conformal") and not L.is_nerd_font_name("UNFONT"),
    "no false match")
end)

test("clipboard: OSC 52 copy over SSH, system provider locally", function()
  local P, r = platform_as("linux", { SSH_TTY = "", SSH_CONNECTION = "", NVIM_CLIPBOARD = "" })
  eq(P.clipboard(), nil, "local: keep Nvim's provider"); r()
  P, r = platform_as("linux", { SSH_TTY = "/dev/pts/3", NVIM_CLIPBOARD = "" })
  local cb = P.clipboard()
  truthy(cb and cb.copy["+"] and cb.paste["+"], "ssh: osc52 copy + local paste")
  vim.fn.setreg('"', "abc\ndef", "V")
  eq(cb.paste["+"](), { { "abc", "def" }, "V" }, "paste returns last yank"); r()
end)

test("Windows trust: drive-letter roots, case-insensitive containment, refuses C:\\", function()
  -- is_trusted() uses realpath, which only exists for local paths; check the pure pieces.
  local P = platform_as("win")
  local root, path = P.canon([[C:\Dev]]), P.canon([[c:\dev\Crate\src\main.rs]])
  truthy(vim.startswith(path, root .. "/"), "case-insensitive containment")
  truthy(not vim.startswith(P.canon([[C:\Devil\x.rs]]), root .. "/"), "prefix sibling not contained")
end)

test("theme engine: xterm-256 fallback for every hex colour", function()
  local engine = require("themes.engine")
  eq(engine.hex_to_256("#000000"), 16, "black")
  eq(engine.hex_to_256("#ffffff"), 231, "white")
  eq(engine.hex_to_256("#ff0000"), 196, "red")
  eq(engine.hex_to_256("#808080"), 102, "mid grey: cube 135,135,135 is nearer than ramp 138")
  eq(engine.hex_to_256("#303030"), 237, "dark grey: ramp 58 beats cube 95")
  eq(engine.hex_to_256("NONE"), nil, "non-hex")
  vim.o.termguicolors = false
  local set_by_engine, orig_set_hl = {}, vim.api.nvim_set_hl
  vim.api.nvim_set_hl = function(ns, name, o) set_by_engine[name] = true; return orig_set_hl(ns, name, o) end
  engine.apply(require("themes.abyssal_ember"))
  vim.api.nvim_set_hl = orig_set_hl
  local n = vim.api.nvim_get_hl(0, { name = "Normal" })
  truthy(n.ctermfg and n.ctermbg, "Normal has cterm colours")
  local missing = {}
  for name, h in pairs(vim.api.nvim_get_hl(0, {})) do
    if set_by_engine[name] and ((h.fg and not h.ctermfg) or (h.bg and not h.ctermbg)) then
      missing[#missing + 1] = name
    end
  end
  eq(missing, {}, "groups with gui colour but no cterm fallback")
end)

io.write("\n=== 8. Multi-buffer editing & Jujutsu (jj) ===\n")

test("multibuffer.lua declares quicker.nvim and hardened grug-far.nvim specs", function()
  local specs = dofile(root .. "/lua/plugins/multibuffer.lua")
  local by_name = {}
  for _, s in ipairs(specs) do by_name[s[1]] = s end
  truthy(by_name["stevearc/quicker.nvim"] ~= nil, "quicker.nvim spec present")
  truthy(by_name["MagicDuck/grug-far.nvim"] ~= nil, "grug-far.nvim spec present")
  local gf_opts = by_name["MagicDuck/grug-far.nvim"].opts()
  eq(gf_opts.engines.ripgrep.extraArgs, "--no-config", "rg --no-config enforced")
  eq(gf_opts.enabledReplacementInterpreters, { "default" }, "lua/vimscript interpreters disabled")
  eq(gf_opts.replacementInterpreter, "default", "default replacement interpreter")
end)

test("config.jj refuses untrusted repos, symlink escapes, and -R overrides", function()
  local jj = require("config.jj")
  local untrusted_jj = tmp .. "/untrusted_jj"
  local trusted_jj = trusted_dir .. "/trusted_jj"
  vim.fn.mkdir(untrusted_jj .. "/.jj", "p")
  vim.fn.mkdir(trusted_jj .. "/.jj", "p")
  local link_jj = trusted_dir .. "/escape_jj"
  vim.uv.fs_symlink(untrusted_jj, link_jj)

  local orig_cwd = vim.uv.cwd()
  vim.cmd.cd(untrusted_jj)
  eq(jj.statusline(), "jj:untrusted", "untrusted statusline")
  eq(jj.status(), false, "untrusted status blocked")
  eq(jj.open_tui(), false, "untrusted tui blocked")

  vim.cmd.cd(link_jj)
  eq(jj.statusline(), "jj:untrusted", "symlink escape statusline")
  eq(jj.status(), false, "symlink escape status blocked")

  vim.cmd.cd(trusted_jj)
  eq(jj.run({ "-R", untrusted_jj, "status" }), false, "-R untrusted blocked")
  eq(jj.run({ "--repository=" .. untrusted_jj, "log" }), false, "--repository= untrusted blocked")
  vim.cmd.cd(orig_cwd)
end)

test("run_gate: :TrustFile allows only that file's crate root, never parents or /", function()
  package.loaded["config.platform"] = nil
  local trust = require("config.trust")
  local gate = require("config.run_gate")
  local crate = tmp .. "/tf_parent/crate"
  vim.fn.mkdir(crate .. "/src", "p")
  vim.fn.writefile({ "[package]" }, crate .. "/Cargo.toml")
  vim.fn.writefile({ "fn main() {}" }, crate .. "/src/main.rs")
  local file = crate .. "/src/main.rs"
  eq(gate.allowed_for_file(crate, file), false, "not trusted yet")
  local orig_confirm = vim.fn.confirm
  vim.fn.confirm = function() return 1 end
  vim.cmd("TrustFile " .. vim.fn.fnameescape(file))
  vim.fn.confirm = orig_confirm
  eq(gate.allowed_for_file(crate, file), true, "crate root of the trusted file")
  eq(gate.allowed_for_file(tmp .. "/tf_parent", file), false, "parent folder")
  eq(gate.allowed_for_file("/", file), false, "filesystem root")
  eq(gate.allowed_for_file(crate, crate .. "/Cargo.toml"), false, "other file of the crate is not :TrustFile'd")
  vim.cmd("Untrust " .. vim.fn.fnameescape(file))
end)

test("config.projects persists LRU with 0600, rejects remote/root paths, and never auto-trusts", function()
  local projects = require("config.projects")
  local trust = require("config.trust")
  projects.reload()

  -- Remote URIs and filesystem root are always refused
  eq(projects.detect_root("rustim-ssh://host/etc/hosts"), nil, "remote URI refused")
  eq(projects.detect_root("scp://host/tmp/x"), nil, "scp URI refused")
  eq(projects.add("/"), nil, "filesystem root refused")

  -- Temp paths are ignored by automatic detect_root
  local p1 = tmp .. "/proj_alpha"
  local p2 = tmp .. "/proj_beta"
  vim.fn.mkdir(p1 .. "/.git", "p")
  vim.fn.mkdir(p2 .. "/src", "p")
  vim.fn.writefile({ "[package]" }, p2 .. "/Cargo.toml")
  eq(projects.detect_root(p1), nil, "tmp path excluded from auto-detect")

  -- Explicit add (allow_tmp = true) records canonical paths in LRU order with 0600 perms
  local a1 = projects.add(p1, { allow_tmp = true })
  local a2 = projects.add(p2, { allow_tmp = true })
  truthy(a1 ~= nil and a2 ~= nil, "both projects added")
  local list = projects.list()
  eq(list[1], a2, "most recent project first")
  eq(list[2], a1, "older project second")

  local st = vim.uv.fs_stat(vim.fn.stdpath("state") .. "/projects.json")
  truthy(st ~= nil, "projects.json written")
  eq(bit.band(st.mode, tonumber("777", 8)), tonumber("600", 8), "projects.json mode 0600")

  -- Adding a project never auto-trusts it
  eq(trust.is_trusted(a1), false, "project remains untrusted")
  eq(trust.is_trusted(a2), false, "project remains untrusted")

  -- Re-adding moves p1 back to top; remove deletes it
  projects.add(p1, { allow_tmp = true })
  eq(projects.list()[1], a1, "re-added project moves to top")
  eq(projects.remove(p1), true, "remove returns true")
  eq(projects.list()[1], a2, "remaining project stays")
  projects.remove(p2)
end)

test("telescope.lua includes telescope-file-browser and popup file/project keymaps", function()
  local spec = dofile(root .. "/lua/plugins/telescope.lua")
  local has_fb = false
  for _, dep in ipairs(spec.dependencies or {}) do
    if dep == "nvim-telescope/telescope-file-browser.nvim" then has_fb = true end
  end
  truthy(has_fb, "telescope-file-browser.nvim dependency present")
  local keys = {}
  for _, k in ipairs(spec.keys or {}) do keys[k[1]] = true end
  truthy(keys["<leader>fe"], "<leader>fe file browser")
  truthy(keys["<leader>fE"], "<leader>fE file browser cwd")
  truthy(keys["<leader>fp"], "<leader>fp projects")
  truthy(keys["<leader>fo"], "<leader>fo recent files")
  truthy(keys["<leader>fP"], "<leader>fP open folder as project")
end)

test("lock_sync restores after an upgrade only (plugins present + lockfile changed)", function()
  local ls = require("config.lock_sync")
  local lock, root = tmp .. "/ls/lazy-lock.json", tmp .. "/ls/lazy"
  vim.fn.mkdir(root .. "/lazy.nvim", "p")
  local function write(s) local f = assert(io.open(lock, "wb")); f:write(s); f:close() end
  write('{ "a": { "branch": "main", "commit": "1" } }\n')
  vim.fn.delete(vim.fn.stdpath("state") .. "/lazy-lock.applied")
  eq(ls.needs_restore(lock, root), false, "first install (only lazy.nvim): lazy follows the lock itself")
  vim.fn.mkdir(root .. "/a", "p")
  eq(ls.needs_restore(lock, root), true, "plugins from an older release, never synced")
  ls.mark(ls.lock_hash(lock))
  eq(ls.needs_restore(lock, root), false, "synced to this lockfile")
  eq(vim.uv.fs_stat(vim.fn.stdpath("state") .. "/lazy-lock.applied").mode % 512, 384, "stamp is 0600")
  write('{ "a": { "branch": "main", "commit": "2" } }\n')
  eq(ls.needs_restore(lock, root), true, "new release changed the pins")
  eq(ls.needs_restore(tmp .. "/ls/none.json", root), false, "no lockfile: nothing to restore")
end)

test("file browser lists symlinked folders and <CR> never creates a file", function()
  local telescope = package.loaded.telescope
  local captured, ext
  package.loaded.telescope = {
    setup = function(c) ext = c.extensions.file_browser end,
    load_extension = function() end,
    extensions = { file_browser = { file_browser = function(o) captured = o end } },
  }
  pcall(dofile(root .. "/lua/plugins/telescope.lua").config)
  require("config.projects").browse(tmp)
  package.loaded.telescope = telescope
  truthy(ext and ext.follow_symlinks == true and ext.create_from_prompt == false, vim.inspect(ext))
  truthy(captured and captured.follow_symlinks == true and captured.create_from_prompt == false, vim.inspect(captured))
end)

test("projects: open folder as project (typed paths, no glob, refuses /, never trusts)", function()
  local projects = require("config.projects")
  local base = tmp .. "/open proj"
  vim.fn.mkdir(base .. "/foo[1]", "p")
  vim.fn.mkdir(base .. "/foo1", "p")
  local real = function(p) return vim.uv.fs_realpath(p) end
  eq(projects.resolve_typed(base, "foo[1]"), real(base .. "/foo[1]"), "relative typed path, brackets literal")
  eq(projects.resolve_typed("/", base), real(base), "absolute typed path")
  eq(projects.resolve_typed("/", "rustim-ssh://h/x"), nil, "remote URI refused")
  eq(projects.resolve_typed(base, "missing"), nil, "missing folder")
  local prev = vim.fn.getcwd()
  projects.open_project(base .. "/foo[1]", "none")
  eq(real(vim.fn.getcwd()), real(base .. "/foo[1]"), "cd into literal foo[1]")
  eq(projects.list()[1], real(base .. "/foo[1]"), "recorded as project")
  truthy(not require("config.trust").is_trusted(base .. "/foo[1]"), "not trusted")
  projects.open_project("/", "none")
  eq(real(vim.fn.getcwd()), real(base .. "/foo[1]"), "filesystem root refused")
  projects.remove(base .. "/foo[1]")
  vim.fn.chdir(prev)
end)

test("completion keys: Tab accepts in insert, cmdline Up/Down/Tab/Right/Left, parent path edit", function()
  local ck = require("config.completion_keys")
  truthy(ck.insert["<Tab>"] and ck.insert["<Right>"], "insert Tab/Right mapped")
  for _, key in ipairs({ "<Tab>", "<Up>", "<Down>", "<Right>", "<Left>" }) do
    truthy(ck.cmdline[key], "cmdline " .. key .. " mapped")
  end
  eq(ck.cmdline["<Up>"][2], "fallback", "cmdline Up falls back to history")
  local l, c = ck.parent_edit("e lua/config/", 14)
  eq({ l, c }, { "e lua/", 7 }, "folder -> parent")
  l, c = ck.parent_edit("e lua/con", 10)
  eq({ l, c }, { "e lua/", 7 }, "partial name -> its folder")
  l, c = ck.parent_edit("e lua/", 7)
  eq({ l, c }, { "e ", 3 }, "top relative folder -> empty word")
  eq(ck.parent_edit("e /", 4), nil, "filesystem root stays")
  eq(ck.parent_edit("e ~/", 5), nil, "home stays")
  eq(ck.parent_edit("echo hi", 8), nil, "not a path")
  l = ck.parent_edit("e my\\ dir/sub/", 16)
  eq(l, "e my\\ dir/", "escaped space kept in one word")
  local spec = dofile(root .. "/lua/plugins/completion.lua")
  truthy(vim.tbl_contains(spec.event, "CmdlineEnter"), "blink loads on CmdlineEnter")
end)

test("fsops: names stay inside the folder; delete refuses root, home and its parents, keeps link targets", function()
  local f = require("config.fsops")
  eq(f.validate_name(" src//bin/ "), "src/bin", "nested name cleaned")
  for _, bad in ipairs({ "", "/etc", "~/x", "a/../b", ".", "a\nb" }) do
    eq(f.validate_name(bad) == nil, true, "refuses " .. vim.inspect(bad))
  end
  local home = vim.uv.os_homedir()
  truthy(f.protected_reason("/", {}), "root refused")
  truthy(f.protected_reason(home, {}), "home refused")
  truthy(f.protected_reason(vim.fs.dirname(home), {}), "folder containing home refused")
  local d = tmp .. "/fsops"
  vim.fn.mkdir(d .. "/shown/sub", "p")
  truthy(f.protected_reason(d, { d .. "/shown" }), "folder containing the shown folder refused")
  eq(f.protected_reason(d .. "/shown/sub", { d .. "/shown" }), nil, "a folder inside the shown one may go")
  -- A link to a folder is deleted as a link; its target and contents stay.
  vim.fn.mkdir(d .. "/target", "p")
  vim.fn.writefile({ "x" }, d .. "/target/keep.txt")
  vim.uv.fs_symlink(d .. "/target", d .. "/shown/link")
  eq(f.describe(d .. "/shown/link").kind, "link", "link described as link")
  local orig = vim.ui.input
  vim.ui.input = function(_, cb) cb("y") end
  f.delete_local({ d .. "/shown/link/" }, { d .. "/shown" })
  vim.ui.input = orig
  eq(vim.uv.fs_lstat(d .. "/shown/link"), nil, "link removed")
  eq(vim.fn.filereadable(d .. "/target/keep.txt"), 1, "link target kept")
end)

test("popup_help: menu stays registered after leaving the prompt, freed when it goes", function()
  local ph = require("config.popup_help")
  local prompt = vim.api.nvim_create_buf(false, true)
  local prev = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(prompt)
  ph.attach(prompt, function(mode, lhs, rhs) vim.keymap.set(mode, lhs, rhs, { buffer = prompt }) end,
    { title = "T", entries = {} })
  vim.api.nvim_set_current_buf(prev)
  vim.api.nvim_set_current_buf(prompt)
  truthy(ph._state(prompt), "still registered after BufLeave")
  vim.api.nvim_set_current_buf(prev)
  vim.api.nvim_buf_delete(prompt, { force = true })
  eq(ph._state(prompt), nil, "freed with the buffer")
end)

io.write("\n=== 9. Commit-based versioning ===\n")

test("version.sh: v<series>.<commits since v<series>.0 or last VERSION change>", function()
  if vim.fn.executable("git") == 0 then return end
  local repo = tmp .. "/verrepo"
  vim.fn.mkdir(repo .. "/scripts", "p")
  vim.fn.writefile(vim.fn.readfile(root .. "/scripts/version.sh"), repo .. "/scripts/version.sh")
  vim.fn.setfperm(repo .. "/scripts/version.sh", "rwxr-xr-x")
  -- A private git environment: no user or system config can change the result.
  local env = {
    GIT_CONFIG_NOSYSTEM = "1", GIT_CONFIG_GLOBAL = "/dev/null", HOME = tmp,
    GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@t", GIT_COMMITTER_NAME = "t", GIT_COMMITTER_EMAIL = "t@t",
  }
  local function run(cmd)
    local r = vim.system(cmd, { cwd = repo, env = env, text = true }):wait()
    return r.code, vim.trim(r.stdout or ""), r.stderr or ""
  end
  local function git(...) local c = run({ "git", ... }); eq(c, 0, "git " .. table.concat({ ... }, " ")) end
  local function commit(msg) git("commit", "-q", "--allow-empty", "-m", msg) end
  local function version() local c, out, err = run({ "sh", "scripts/version.sh" }); return c, out, err end

  git("init", "-q")
  vim.fn.writefile({ "0.3" }, repo .. "/VERSION")
  git("add", "VERSION", "scripts/version.sh")
  commit("start 0.3")
  local c, out = version()
  eq({ c, out }, { 0, "v0.3.0" }, "the commit that sets VERSION is .0")
  commit("a"); commit("b")
  eq(select(2, version()), "v0.3.2", "counts commits after the VERSION change")
  git("tag", "v0.3.0", "HEAD~1")
  eq(select(2, version()), "v0.3.1", "tag v0.3.0 is the series base when it exists")
  -- Merge commits count like any other commit.
  git("checkout", "-q", "-b", "dev"); commit("d1")
  git("checkout", "-q", "-"); git("merge", "-q", "--no-ff", "-m", "merge dev", "dev")
  eq(select(2, version()), "v0.3.3", "merge counts too")
  eq(select(2, run({ "sh", "scripts/version.sh", "--series" })), "0.3", "--series")
  -- New series: the commit that bumps VERSION is v0.4.0.
  vim.fn.writefile({ "0.4" }, repo .. "/VERSION")
  git("commit", "-q", "-am", "0.4")
  eq(select(2, version()), "v0.4.0", "bumping VERSION starts the series at 0")
  -- An uncommitted series bump would count the old series' commits: refused.
  vim.fn.writefile({ "0.5" }, repo .. "/VERSION")
  eq(version() ~= 0, true, "refuses an uncommitted VERSION bump")
  -- A full version or garbage in VERSION is refused.
  for _, bad in ipairs({ "0.4.1", "v0.4.1", "x", "", "0..4" }) do
    vim.fn.writefile({ bad }, repo .. "/VERSION")
    eq(version() ~= 0, true, "refuses VERSION " .. vim.inspect(bad))
  end
  vim.fn.writefile({ "v0.4\r" }, repo .. "/VERSION")
  eq(select(2, version()), "v0.4.0", "accepts v prefix and CRLF")
  git("checkout", "-q", "--", "VERSION")
  -- A shallow clone would give a wrong count: refused.
  local shallow = tmp .. "/vershallow"
  eq(run({ "git", "clone", "-q", "--depth", "1", "file://" .. repo, shallow }), 0, "shallow clone")
  local r = vim.system({ "sh", shallow .. "/scripts/version.sh" }, { env = env, text = true }):wait()
  eq(r.code ~= 0 and r.stderr:find("shallow") ~= nil, true, "shallow clone refused")
  -- The runtime reads only the VERSION file, never git: a checkout shows the series.
  eq(require("config.identity").version(repo), "v0.4", "identity shows the series in a checkout")
end)

test("identity and launcher never run git for the version", function()
  local src = table.concat(vim.fn.readfile(root .. "/lua/config/identity.lua"), "\n")
  eq(src:find("vim%.system") == nil and src:find("io%.popen") == nil and src:find("systemlist") == nil, true,
    "identity.lua starts no programs")
  local tracked = vim.fn.readfile(root .. "/VERSION")[1]
  truthy(tracked:match("^v?%d+%.%d+$"), "tracked VERSION holds MAJOR.MINOR only, got " .. tostring(tracked))
end)

-- Cleanup temp directory
vim.fn.delete(tmp, "rf")

io.write(string.format("\n=== Results: %d passed, %d failed ===\n", passed, failed))
if failed > 0 then
  for _, f in ipairs(failures) do
    io.write(string.format("FAIL: %s -> %s\n", f.name, f.err))
  end
  vim.cmd("cquit 1")
end
