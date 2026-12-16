-- Which lazy-lock.json lazy.nvim reads and writes.
--
-- The repo's lazy-lock.json pins rustim's own plugins and is committed. Your
-- extra plugins (lua/user/plugins/) must not end up in it, or a `git commit`
-- would push your personal setup. So once lua/user/plugins/ exists, lazy.nvim
-- uses lua/user/lazy-lock.json (ignored by git) instead.
--
-- That file must still pin rustim's plugins, or lazy.nvim would install
-- whatever their upstream has today. So on every start the repo's entries are
-- copied into it, and they win over older entries there: a `git pull` that
-- moves a pin moves it for you too. Entries only in your file (your plugins)
-- are kept.
local M = {}

local function read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  local ok, data = pcall(vim.json.decode, text)
  if ok and type(data) == "table" then return data end
  return nil
end

-- One entry per line, sorted by name, like lazy.nvim writes it, so the file
-- stays readable and diffs stay small.
local function write(path, data)
  local names = vim.tbl_keys(data)
  table.sort(names)
  local lines = { "{" }
  for i, name in ipairs(names) do
    lines[#lines + 1] = string.format("  %s: %s%s", vim.json.encode(name), vim.json.encode(data[name]),
      i < #names and "," or "")
  end
  lines[#lines + 1] = "}"
  return vim.fn.writefile(lines, path) == 0
end

--- The lockfile lazy.nvim should use.
--- @param repo_lock string the repo's lazy-lock.json
--- @param user_dir string the lua/user folder
--- @return string
function M.resolve(repo_lock, user_dir)
  if not vim.uv.fs_stat(user_dir .. "/plugins") then return repo_lock end
  local user_lock = user_dir .. "/lazy-lock.json"
  local merged = read(user_lock) or {}
  for name, entry in pairs(read(repo_lock) or {}) do
    merged[name] = entry
  end
  -- If we cannot write it (read-only checkout?), fall back to the repo file
  -- rather than to no pins at all.
  local ok, written = pcall(write, user_lock, merged)
  if not (ok and written) then return repo_lock end
  return user_lock
end

return M
