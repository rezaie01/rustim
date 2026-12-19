-- Safe file and folder operations shared by the local File Browser
-- (config.projects) and the remote folder browser (config.remote).
--
--   * Names typed by the user are relative to the folder shown: no absolute
--     paths, no "." or ".." parts, no control characters.
--   * Delete never follows symbolic links: a link is removed as a link (its
--     target stays), and links inside a deleted folder are not walked into.
--   * Delete refuses "/", the home folder, the folder shown and Neovim's cwd
--     (and every folder that contains them), and always asks first.
local M = {}

local uv = vim.uv

--- Check a name typed into a "New file" / "New folder" prompt.
--- Nested names ("src/bin/x.rs") are fine; they stay inside the folder shown.
---@param name string|nil
---@return string|nil clean, string|nil err
function M.validate_name(name)
  if type(name) ~= "string" then return nil, "no name given" end
  local clean = vim.trim(name)
  clean = clean:gsub("/+", "/")
  clean = clean:gsub("/$", "")
  if clean == "" then return nil, "empty name" end
  if clean:find("[%z\1-\31\127]") then return nil, "the name contains control characters" end
  if clean:sub(1, 1) == "/" or clean:sub(1, 1) == "~" then
    return nil, "type a name relative to the folder shown"
  end
  for part in clean:gmatch("[^/]+") do
    if part == "." or part == ".." then return nil, "'.' and '..' are not allowed in names" end
  end
  return clean, nil
end

local function norm(p)
  p = vim.fs.normalize(p)
  if #p > 1 then p = p:gsub("/+$", "") end
  return p
end

--- Canonical form of `p` without resolving its last part (a link stays a link).
local function canon_keep_last(p)
  p = norm(p)
  if p == "/" then return p end
  local parent = uv.fs_realpath(vim.fs.dirname(p))
  if not parent then return p end
  return norm(vim.fs.joinpath(parent, vim.fs.basename(p)))
end

local function contains(outer, inner)
  if not outer or not inner then return false end
  if outer == "/" then return true end
  return inner == outer or vim.startswith(inner, outer .. "/")
end

--- Why `path` must not be deleted, or nil when it may be.
---@param path string absolute local path
---@param keep string[] folders that must survive (folder shown, cwd)
---@return string|nil reason
function M.protected_reason(path, keep)
  local forms = { norm(path), canon_keep_last(path) }
  local home = uv.os_homedir()
  local hforms = home and { norm(home), uv.fs_realpath(home) } or {}
  for _, p in ipairs(forms) do
    if p == "/" or p == "" then return "the root folder cannot be deleted" end
    for _, h in ipairs(hforms) do
      -- The home folder itself, and every folder that contains it (/home, /Users).
      if contains(p, h) then return "the home folder cannot be deleted" end
    end
  end
  -- `forms` never resolve the last part, so a link is judged by its own path, not its target.
  for _, k in ipairs(keep or {}) do
    if k and k ~= "" then
      local kforms = { norm(k), uv.fs_realpath(k) }
      for _, p in ipairs(forms) do
        for _, kf in ipairs(kforms) do
          if contains(p, kf) then
            return string.format("'%s' contains the folder shown or Neovim's cwd", vim.fs.basename(path))
          end
        end
      end
    end
  end
  return nil
end

--- Describe what deleting `path` removes: kind ("link", "file", "folder") and item count inside a folder.
---@param path string
---@param cap? integer stop counting at this many items
---@return { kind: string, items: integer, capped: boolean }|nil
function M.describe(path, cap)
  cap = cap or 10000
  local st = uv.fs_lstat(path)
  if not st then return nil end
  if st.type == "link" then return { kind = "link", items = 0, capped = false } end
  if st.type ~= "directory" then return { kind = "file", items = 0, capped = false } end
  local n = 0
  -- vim.fs.dir recurses only into real directories (dirent type), never into links.
  for _ in vim.fs.dir(path, { depth = math.huge }) do
    n = n + 1
    if n >= cap then return { kind = "folder", items = n, capped = true } end
  end
  return { kind = "folder", items = n, capped = false }
end

local function items_text(d)
  return string.format("%s%d item%s", d.capped and "over " or "", d.items, d.items == 1 and "" or "s")
end

--- The confirmation question for deleting these paths (pure; used by local and remote).
---@param list { name: string, kind: string, items: integer, capped?: boolean }[]
---@return string
function M.confirm_text(list)
  if #list == 1 then
    local d = list[1]
    if d.kind == "link" then
      return string.format("Delete link '%s' (its target stays)? [y/N] ", d.name)
    elseif d.kind == "folder" then
      if d.items == 0 then return string.format("Delete empty folder '%s'? [y/N] ", d.name) end
      return string.format("Delete folder '%s' and the %s inside? [y/N] ", d.name, items_text(d))
    end
    return string.format("Delete file '%s'? [y/N] ", d.name)
  end
  local links, files, folders, inner = 0, 0, 0, 0
  for _, d in ipairs(list) do
    if d.kind == "link" then links = links + 1
    elseif d.kind == "folder" then folders = folders + 1; inner = inner + d.items
    else files = files + 1 end
  end
  local parts = {}
  if folders > 0 then
    parts[#parts + 1] = string.format("%d folder%s with %d items", folders, folders == 1 and "" or "s", inner)
  end
  if files > 0 then parts[#parts + 1] = string.format("%d file%s", files, files == 1 and "" or "s") end
  if links > 0 then parts[#parts + 1] = string.format("%d link%s", links, links == 1 and "" or "s") end
  return string.format("Delete %d items (%s)? [y/N] ", #list, table.concat(parts, ", "))
end

--- Did the user answer yes?
function M.is_yes(answer)
  if type(answer) ~= "string" then return false end
  answer = vim.trim(answer):lower()
  return answer == "y" or answer == "yes"
end

--- Wipe unmodified buffers of deleted files; keep modified ones and say so.
local function drop_buffers(path, was_folder)
  local kept = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= "" and (name == path or (was_folder and vim.startswith(name, path .. "/"))) then
        if vim.bo[b].modified then
          kept[#kept + 1] = vim.fn.fnamemodify(name, ":~")
        else
          pcall(vim.api.nvim_buf_delete, b, { force = false })
        end
      end
    end
  end
  return kept
end

--- Ask, then delete local paths without following links.
---@param paths string[] absolute paths
---@param keep string[] folders that must survive
---@param on_done fun(removed: string[])|nil
function M.delete_local(paths, keep, on_done)
  local list = {}
  for _, raw in ipairs(paths) do
    -- No trailing "/": lstat("link/") would follow the link to its target.
    local p = norm(raw)
    local reason = M.protected_reason(p, keep)
    if reason then
      vim.notify("Delete refused: " .. reason, vim.log.levels.WARN)
      return
    end
    local d = M.describe(p)
    if not d then
      vim.notify("Delete: '" .. p .. "' does not exist", vim.log.levels.WARN)
      return
    end
    d.name, d.path = vim.fs.basename(p), p
    list[#list + 1] = d
  end
  if #list == 0 then return end
  vim.ui.input({ prompt = M.confirm_text(list) }, function(answer)
    if not M.is_yes(answer) then
      vim.notify("Nothing deleted")
      return
    end
    local removed, kept = {}, {}
    for _, d in ipairs(list) do
      -- Re-check right before deleting: a folder that became a link meanwhile is not walked into.
      local now = uv.fs_lstat(d.path)
      local now_kind = now and (now.type == "link" and "link" or now.type == "directory" and "folder" or "file")
      if now_kind ~= d.kind then
        vim.notify("Delete: '" .. d.name .. "' changed since you confirmed; skipped", vim.log.levels.WARN)
      else
        local ok, err = pcall(vim.fs.rm, d.path, { recursive = d.kind == "folder" })
        if ok then
          removed[#removed + 1] = d.name
          if d.kind ~= "link" then vim.list_extend(kept, drop_buffers(d.path, d.kind == "folder")) end
        else
          vim.notify("Delete '" .. d.name .. "' failed: " .. tostring(err), vim.log.levels.ERROR)
        end
      end
    end
    if #removed > 0 then vim.notify("Deleted: " .. table.concat(removed, ", ")) end
    if #kept > 0 then
      vim.notify("Kept open buffers with unsaved changes: " .. table.concat(kept, ", "), vim.log.levels.WARN)
    end
    if on_done then on_done(removed) end
  end)
end

--- Ask for a name, then create a local folder (nested parts allowed) inside `base`.
---@param base string folder shown
---@param on_done fun(path: string)|nil
function M.new_local_folder(base, on_done)
  vim.ui.input({ prompt = "New folder: " }, function(input)
    if input == nil then return end
    local name, err = M.validate_name(input)
    if not name then
      vim.notify("New folder: " .. err, vim.log.levels.WARN)
      return
    end
    local path = vim.fs.joinpath(base, name)
    local st = uv.fs_stat(path)
    if st and st.type == "directory" then
      vim.notify("Folder already exists: " .. name)
      if on_done then on_done(path) end
      return
    elseif st or uv.fs_lstat(path) then
      vim.notify("New folder: '" .. name .. "' already exists and is not a folder", vim.log.levels.ERROR)
      return
    end
    if vim.fn.mkdir(path, "p") == 0 then
      vim.notify("New folder: could not create '" .. name .. "'", vim.log.levels.ERROR)
      return
    end
    vim.notify("Created folder: " .. name)
    if on_done then on_done(path) end
  end)
end

return M
