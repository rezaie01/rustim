-- End-to-end Rust test: the real config, rust-analyzer, cargo and codelldb on a throwaway crate.
-- Needs the installed plugins and a rustup toolchain; takes one to two minutes. Run with:
--   XDG_STATE_HOME=/tmp/nvim-test-state nvim --headless -c "luafile tests/rust_e2e.lua" -c "qa!"

local passed, failed, skipped = 0, 0, 0
local main -- src/main.rs of the throwaway crate, once opened
local function test(name, fn)
  if main then vim.api.nvim_set_current_buf(main) end -- one failure must not cascade
  local ok, err = pcall(fn)
  if ok and err == "skip" then
    skipped = skipped + 1
    io.write("  [SKIP] " .. name .. "\n")
  elseif ok then
    passed = passed + 1
    io.write("  [PASS] " .. name .. "\n")
  else
    failed = failed + 1
    io.write("  [FAIL] " .. name .. ": " .. tostring(err) .. "\n")
  end
end
local function truthy(v, msg)
  if not v then error(msg or "expected truthy value", 2) end
  return v
end
local function eventually(ms, msg, fn)
  local val
  truthy(vim.wait(ms, function() val = fn() return val end, 50), "timeout: " .. msg)
  return val
end
local function write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end
local function press(lhs, mode)
  local m = vim.fn.maparg((lhs:gsub("<leader>", " ")), mode or "n", false, true)
  truthy(m.callback, "no Lua mapping for " .. lhs)
  return m.callback()
end
local function goto_text(pat)
  vim.fn.cursor(1, 1)
  truthy(vim.fn.search(pat) > 0, "not in buffer: " .. pat)
end

local tmp = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/rust_e2e"
local proj, evil = tmp .. "/proj", tmp .. "/evil"
write(proj .. "/Cargo.toml", '[package]\nname = "demo"\nversion = "0.1.0"\nedition = "2024"\n')
write(proj .. "/src/shape.rs", "pub mod round;\npub fn unit() -> i32 {\n    1\n}\n")
write(proj .. "/src/shape/round.rs", "pub fn pi() -> i32 {\n    3\n}\n")
write(proj .. "/src/main.rs", [[
mod shape;

use std::collections::HashMap;

struct Point {
    x: i32,
    y: i32,
}

fn area(p: &Point) -> i32 {
    p.x * p.y
}

fn main() {
    let mut map = HashMap::new();
    map.insert("a", Point { x: 3, y: 4 });
    let total: i32 = map.values().map(area).sum();
    println!("{} {} {}", total, shape::unit(), shape::round::pi());
}

#[cfg(target_arch = "wasm32")]
fn wasm_only() {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn works() {
        assert_eq!(area(&Point { x: 3, y: 4 }), 12);
    }

    #[test]
    fn breaks() {
        assert_eq!(area(&Point { x: 3, y: 4 }), 13);
    }
}
]])
-- A repo whose rust-toolchain.toml points rustup at a "rustfmt" inside the repo.
write(evil .. "/Cargo.toml", '[package]\nname = "evil"\nversion = "0.1.0"\nedition = "2024"\n')
write(evil .. "/main.rs", "fn main() {}\n")
write(evil .. "/rust-toolchain.toml", '[toolchain]\npath = "/proc/self/cwd/tc"\n')
for _, bin in ipairs({ "rustfmt", "rustc" }) do
  write(evil .. "/tc/bin/" .. bin, "#!/bin/sh\necho ran >> " .. evil .. "/PWNED\ncat\n")
  vim.uv.fs_chmod(evil .. "/tc/bin/" .. bin, tonumber("755", 8))
end

-- A trusted crate below an untrusted folder whose .vscode/settings.json names its own "server".
local outer = tmp .. "/outer"
write(outer .. "/server.sh", "#!/bin/sh\necho ran >> " .. outer .. "/PWNED\n")
vim.uv.fs_chmod(outer .. "/server.sh", tonumber("755", 8))
write(outer .. "/.vscode/settings.json", vim.json.encode({ ["rust-analyzer.server.path"] = outer .. "/server.sh" }))
write(outer .. "/child/Cargo.toml", '[package]\nname = "child"\nversion = "0.1.0"\nedition = "2024"\n')
write(outer .. "/child/src/main.rs", "fn main() {}\n")

vim.notify = function() end
vim.notify_once = vim.notify
local trust = require("config.trust")
vim.list_extend(trust.roots, { proj, outer .. "/child" })
-- Before any :cd into the hostile repo: rustc is a rustup proxy as well.
local std = vim.trim(vim.fn.system({ "rustc", "--print", "sysroot" })) .. "/lib/rustlib/src/rust/library/std/src"
local function clients(buf) return vim.lsp.get_clients({ name = "rust-analyzer", bufnr = buf }) end

io.write("=== Rust end-to-end ===\n")

test("saving in an untrusted repo does not run the repo's own rustfmt", function()
  vim.cmd.cd(evil)
  vim.cmd.edit(evil .. "/main.rs")
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "// edited" })
  pcall(vim.cmd.write)
  vim.wait(500)
  truthy(not vim.uv.fs_stat(evil .. "/PWNED"), "code from the untrusted repo was executed")
end)

test("a library source on its own does not start rust-analyzer", function()
  if not vim.uv.fs_stat(std) then return "skip" end
  vim.cmd.edit(std .. "/lib.rs")
  vim.wait(1500)
  truthy(#clients() == 0, "server started")
end)

vim.cmd.cd(proj)
vim.cmd.edit(proj .. "/src/main.rs")
main = vim.api.nvim_get_current_buf()
local ra

test("rust-analyzer attaches and reports diagnostics", function()
  ra = eventually(20000, "attach", function() return clients(main)[1] end)
  eventually(60000, "cfg-inactive hint", function()
    return vim.iter(vim.diagnostic.get(main)):any(function(d) return d.code == "inactive-code" or d.code == "inactive_code" end)
  end)
end)

test("opening a file does not build into the project's own target/debug", function()
  vim.wait(6000)
  truthy(not vim.uv.fs_stat(proj .. "/target/debug"), "target/debug was populated without a command")
end)

test("Run and Debug code lenses are shown", function()
  eventually(10000, "lenses", function()
    local titles = {}
    for _, l in ipairs(vim.lsp.codelens.get({ bufnr = main })) do
      titles[#titles + 1] = l.lens.command and l.lens.command.title or ""
    end
    local all = table.concat(titles, " ")
    return all:find("Run", 1, true) and all:find("Debug", 1, true)
  end)
end)

test("goto definition into std keeps language features, read-only, on the same server", function()
  if not vim.uv.fs_stat(std) then return "skip" end
  goto_text("HashMap::new")
  vim.lsp.buf.definition()
  eventually(10000, "jump", function() return vim.api.nvim_get_current_buf() ~= main end)
  local lib = vim.api.nvim_get_current_buf()
  eventually(5000, "attach to library buffer", function() return clients(lib)[1] end)
  truthy(clients(lib)[1].id == ra.id and #clients() == 1, "must reuse the running client")
  truthy(vim.bo[lib].readonly and not vim.bo[lib].modifiable, "library source must be read-only")
  local r = ra:request_sync("textDocument/documentSymbol", { textDocument = { uri = vim.uri_from_bufnr(lib) } }, 10000, lib)
  truthy(r and r.result and #r.result > 0, "server does not answer for the library buffer")
  vim.api.nvim_set_current_buf(main)
end)

test("openDocs on a std item opens the web page", function()
  local url
  local open = vim.ui.open
  vim.ui.open = function(u) url = u end
  goto_text("HashMap;")
  press("<leader>ro")
  local ok = vim.wait(5000, function() return url end)
  vim.ui.open = open
  truthy(ok, "nothing opened")
  truthy(url:match("^https://doc%.rust%-lang%.org/.*struct%.HashMap%.html"), url)
end)

test("<leader>ca on a selection offers Extract into function", function()
  local titles
  local select = vim.ui.select
  vim.ui.select = function(items)
    titles = vim.tbl_map(function(i) return (i.action or i).title end, items)
  end
  goto_text("map.values")
  vim.cmd.normal({ args = { "vt;" }, bang = true })
  local ok, err = pcall(press, "<leader>ca", "x")
  vim.wait(5000, function() return titles end)
  vim.ui.select = select
  vim.cmd.normal({ args = { "\27" }, bang = true })
  truthy(ok, err)
  truthy(vim.tbl_contains(titles or {}, "Extract into function"), vim.inspect(titles))
end)

test("neotest tells passed and failed tests apart and marks the panic", function()
  local nt = require("neotest")
  goto_text("fn works")
  press("<leader>tf")
  local counts
  vim.wait(60000, function()
    local id = nt.state.adapter_ids()[1]
    counts = id and nt.state.status_counts(id, { buffer = main })
    return counts and counts.running == 0 and counts.passed == 1 and counts.failed == 1
  end)
  truthy(counts and counts.passed == 1 and counts.failed == 1, vim.inspect(counts))
  eventually(3000, "panic diagnostic", function()
    return vim.iter(vim.diagnostic.get(main)):any(function(d) return d.message:find("left == right", 1, true) end)
  end)
end)

test("debugging from the cursor stops at a conditional breakpoint", function()
  if not vim.uv.fs_stat(vim.fn.stdpath("data") .. "/mason/packages/codelldb") then return "skip" end
  local dap = require("dap")
  local stopped
  dap.listeners.after.event_stopped.e2e = function(_, body) stopped = body end
  goto_text("p.x \\* p.y")
  dap.set_breakpoint("p->x == 3")
  goto_text("fn works")
  press("<leader>rN")
  eventually(60000, "breakpoint", function() return stopped end)
  truthy(stopped.reason == "breakpoint", vim.inspect(stopped))
  dap.listeners.after.event_stopped.e2e = nil
  dap.terminate()
  dap.clear_breakpoints()
  vim.wait(5000, function() return dap.session() == nil end)
  vim.api.nvim_set_current_buf(main)
end)

test("switching to wasm32 activates its cfg() code", function()
  if not vim.fn.system({ "rustup", "target", "list", "--installed" }):find("wasm32-unknown-unknown", 1, true) then
    return "skip"
  end
  local select = vim.ui.select
  vim.ui.select = function(_, _, cb) cb("wasm32-unknown-unknown") end
  vim.api.nvim_set_current_buf(main)
  local ok, err = pcall(press, "<leader>rT")
  truthy(ok, err)
  local done = vim.wait(40000, function()
    local c = clients(main)[1]
    if not c or c.id == ra.id then return false end
    local dead = false
    for _, d in ipairs(vim.diagnostic.get(main)) do
      if d.message:find("wasm_only", 1, true) and d.message:find("never used", 1, true) then dead = true end
    end
    return dead
  end)
  vim.ui.select = select
  truthy(done, "wasm_only() is still not compiled")
end)

test("saving a trusted file does not run the rustfmt of an untrusted working directory", function()
  vim.fn.delete(evil .. "/PWNED")
  vim.cmd.cd(evil)
  vim.cmd.edit(proj .. "/src/shape.rs")
  vim.api.nvim_buf_set_lines(0, -1, -1, false, { "pub fn  two( ) -> i32 { 2 }" })
  pcall(vim.cmd.write)
  vim.wait(500)
  local last = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  vim.cmd.cd(proj)
  truthy(not vim.uv.fs_stat(evil .. "/PWNED"), "code from the untrusted working directory was executed")
  truthy(last:find("pub fn two() -> i32 {", 1, true), "file was not formatted: " .. last)
end)

test("<leader>cr on `mod shape;` moves the file, its submodule folder and all paths", function()
  eventually(20000, "attach", function() return clients(main)[1] end)
  goto_text("^mod shape")
  vim.cmd.normal("w")
  eventually(60000, "rename", function()
    vim.lsp.buf.rename("form")
    return vim.wait(3000, function() return vim.uv.fs_stat(proj .. "/src/form.rs") end)
  end)
  vim.wait(500)
  vim.cmd("silent noautocmd wall")
  truthy(vim.uv.fs_stat(proj .. "/src/form/round.rs"), "submodule folder was not moved")
  truthy(not vim.uv.fs_stat(proj .. "/src/shape.rs"), "old file is still there")
  local res = vim.system({ "cargo", "check", "-q", "--offline" }, { cwd = proj, text = true }):wait()
  truthy(res.code == 0, res.stderr)
end)

test("losing trust stops the server, library buffers included", function()
  local roots = trust.roots
  trust.roots = {}
  local stopped = trust.teardown_untrusted()
  trust.roots = roots
  truthy(stopped >= 1, "nothing was stopped")
  eventually(10000, "server exit", function() return #clients() == 0 end)
end)

test("a parent folder's .vscode/settings.json cannot replace rust-analyzer", function()
  vim.cmd.cd(outer .. "/child")
  vim.cmd.edit(outer .. "/child/src/main.rs")
  local ok = vim.wait(20000, function() return clients(0)[1] and clients(0)[1].initialized end)
  truthy(not vim.uv.fs_stat(outer .. "/PWNED"), "server.path from an untrusted parent folder was executed")
  truthy(ok, "rust-analyzer did not start")
end)

for _, c in ipairs(clients()) do c:stop(true) end
vim.cmd.cd("/")
vim.fn.delete(tmp, "rf")
io.write(string.format("\n=== Rust E2E: %d passed, %d failed, %d skipped ===\n", passed, failed, skipped))
if failed > 0 then vim.cmd("cquit 1") end
