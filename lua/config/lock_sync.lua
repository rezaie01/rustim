-- Keep installed plugins at the commits in lazy-lock.json after an upgrade.
--
-- lazy.nvim installs *missing* plugins on startup and then rewrites
-- lazy-lock.json from what is on disk. After an upgrade (a new release tree,
-- or `git pull` with a new lockfile) that order is wrong: the new release's
-- new plugin gets installed first, the lockfile is rewritten with the *old*
-- commits of every plugin already on disk, and the pins the release was
-- tested with are lost (rustaceanvim stayed at the old commit).
--
-- So: remember a hash of the lockfile that the plugins were last synced to.
-- When plugins exist and the lockfile changed, skip lazy's missing-install for
-- this start and run a restore instead: it installs what is missing and checks
-- out every plugin at the locked commit, and never moves the lockfile.
local M = {}

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function stamp_path()
  return vim.fn.stdpath("state") .. "/lazy-lock.applied"
end

--- Hash of the lockfile, or nil when there is none.
---@param lockfile string
---@return string|nil
function M.lock_hash(lockfile)
  local s = read(lockfile)
  return s and vim.fn.sha256(s) or nil
end

--- Should this start restore instead of installing missing plugins?
--- Only when plugins were installed before (else it is a first install, which
--- already follows the lockfile) and the lockfile is not the one last synced.
---@param lockfile string
---@param plugin_root string  lazy.nvim's plugin folder
---@return boolean
function M.needs_restore(lockfile, plugin_root)
  local hash = M.lock_hash(lockfile)
  if not hash then return false end
  local entries = vim.fn.readdir(plugin_root) -- {} when missing
  local installed = vim.tbl_filter(function(n) return n ~= "lazy.nvim" end, entries)
  if #installed == 0 then return false end
  local s = read(stamp_path())
  return s == nil or vim.trim(s) ~= hash
end

--- Record that the plugins now match the lockfile with this hash. Atomic, 0600.
---@param hash string
function M.mark(hash)
  local p = stamp_path()
  vim.fn.mkdir(vim.fs.dirname(p), "p")
  local tmp = p .. ".tmp"
  local f = io.open(tmp, "wb")
  if not f then return end
  f:write(hash, "\n")
  f:close()
  vim.uv.fs_chmod(tmp, 384) -- 0600
  vim.uv.fs_rename(tmp, p)
end

--- Before lazy.setup: decide, and keep the lockfile as the release shipped it.
---@param lockfile string
---@param plugin_root string  lazy.nvim's plugin folder
---@return boolean restore_needed  (pass `not restore_needed` as install.missing)
function M.before_setup(lockfile, plugin_root)
  M.lockfile = lockfile
  M.snapshot = read(lockfile)
  M.pending = M.snapshot ~= nil and M.needs_restore(lockfile, plugin_root)
  return M.pending
end

--- After lazy.setup. Order matters, because every lazy task ends by rewriting
--- the lockfile from disk (dropping plugins that are not installed):
---   1. install missing plugins at their locked commits,
---   2. put the shipped lockfile back (step 1 rewrote it with the old commits),
---   3. restore every plugin to it, 4. remember it.
function M.after_setup()
  if not M.snapshot then return end
  local hash = vim.fn.sha256(M.snapshot)
  if not M.pending then
    M.mark(hash)
    return
  end
  local manage = require("lazy.manage")
  local headless = #vim.api.nvim_list_uis() == 0
  vim.notify("rustim: plugin pins changed (upgrade?); restoring plugins to lazy-lock.json")
  local function restore()
    local f = io.open(M.lockfile, "wb")
    if not f then return end
    f:write(M.snapshot)
    f:close()
    require("lazy.manage.lock")._loaded = false -- re-read the file we just wrote
    vim.api.nvim_create_autocmd("User", {
      pattern = "LazyRestore",
      once = true,
      callback = function()
        M.pending = false
        M.mark(hash) -- a failed plugin leaves the lockfile different: retried next start
      end,
    })
    manage.restore({ wait = headless, show = not headless })
  end
  if headless then
    manage.install({ wait = true, lockfile = true, show = false })
    restore()
  else
    vim.api.nvim_create_autocmd("User", {
      pattern = "LazyInstall",
      once = true,
      callback = function() vim.schedule(restore) end,
    })
    manage.install({ lockfile = true, show = true })
  end
end

return M
