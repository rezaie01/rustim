-- Pure-Lua helpers for Rust ergonomics, safety checks, and autopairs rules.
local M = {}

--- Decide whether typing `<` in Rust should auto-insert `>`.
--- True for PascalCase types (`Vec<`, `HashMap<`, `MyType_2<`) and turbofish (`::<`).
--- False for whitespace, comparisons (`a < b`), and ALL_CAPS constants (`MAX_LEN<10`).
---@param line_before_cursor string
---@return boolean
function M.rust_should_pair_angle(line_before_cursor)
  if type(line_before_cursor) ~= "string" then return false end
  if line_before_cursor:match("::$") then return true end
  local ident = line_before_cursor:match("([%w_]+)$")
  if not ident then return false end
  return ident:match("^%u[%w_]*%l[%w_]*$") ~= nil
end

--- Allowlist URLs opened by `:RustLsp openDocs` so untrusted/transitive crate
--- metadata cannot invoke arbitrary URI handlers via xdg-open.
---@param url string|nil
---@return boolean
function M.is_safe_doc_url(url)
  if type(url) ~= "string" or url == "" then return false end
  if url:match("^https?://") then return true end
  -- `%2e%2e` is `..` to a browser
  if url:match("^file://.*/target/doc/") and not url:lower():gsub("%%2e", "."):find("..", 1, true) then
    return true
  end
  return false
end

--- rust-analyzer links std items to the docs of the local toolchain
--- (`file://.../share/doc/rust/html/std/...`), which the allowlist rejects.
--- Point those at the same page on doc.rust-lang.org instead of widening it.
---@param url string|nil
---@return string|nil
function M.web_doc_url(url)
  local page = type(url) == "string" and url:match("^file://.*/share/doc/rust/html/(.+)$")
  return page and ("https://doc.rust-lang.org/stable/" .. page) or url
end

--- Parse `[features]` keys from a Cargo.toml string.
---@param toml_text string
---@return string[]
function M.parse_cargo_features(toml_text)
  local features, in_section = {}, false
  if type(toml_text) ~= "string" then return features end
  for line in toml_text:gmatch("[^\r\n]+") do
    local stripped = line:gsub("#.*$", ""):match("^%s*(.-)%s*$")
    if stripped ~= "" then
      local section = stripped:match("^%[(.+)%]$")
      if section then
        in_section = (section:match("^%s*(.-)%s*$") == "features")
      elseif in_section then
        local key = stripped:match('^"?([%w_%-]+)"?%s*=')
        if key then
          table.insert(features, key)
        end
      end
    end
  end
  table.sort(features)
  return features
end

--- Format a Rust code snippet with local `rustfmt`, falling back to raw text
--- when `rustfmt` is unavailable or fails on partial macro fragments.
---@param lines string[]
---@param cwd string|nil directory whose rust-toolchain file rustup may honour
---@return string[], boolean formatted
function M.format_rust_lines(lines, cwd)
  local raw = table.concat(lines, "\n")
  if vim.fn.executable("rustfmt") ~= 1 then
    return lines, false
  end
  local res = vim.system({ "rustfmt", "--edition", "2021" }, { stdin = raw, text = true, cwd = cwd }):wait()
  if res.code == 0 and res.stdout and res.stdout ~= "" then
    return vim.split(res.stdout:gsub("\n$", ""), "\n", { plain = true }), true
  end
  return lines, false
end

return M
