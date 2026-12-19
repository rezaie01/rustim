-- Dynamic, mode-aware, which-key-styled popup keymap menu for rich Telescope popups.
--
-- Design (no passive static dock):
--   * Hidden while typing; opens dynamically on <C-/>, <C-_>, <F1> (Insert & Normal)
--     or ? / <leader> (Normal mode only — Space is never intercepted in Insert mode).
--   * Driven by LIVE buffer-local keymaps (`nvim_buf_get_keymap(prompt_bufnr, mode)`)
--     intersected with clean descriptions, so it NEVER shows unmapped keys, NEVER
--     shows global editor mappings (<leader>ff, <leader>w), and NEVER shows raw
--     Telescope JSON (`telescopej|{...}`).
--   * Mode-aware: Insert mode shows Insert chords; Normal mode shows Normal keys.
--   * Interactive: modal `getcharstr()` loop closes the menu first and immediately
--     executes the chosen key's live callback/rhs on the current popup. <Esc>, <C-c>,
--     or an unknown key closes ONLY the menu (never closes Telescope, never types a
--     stray character into the query).
--   * Non-overlapping geometry: avoids the union rectangle of ALL picker windows
--     (prompt, results, preview + borders) when a free band fits; otherwise places
--     itself cleanly away from the prompt window (never covering the prompt line).
--   * ASCII-safe (`have_nerd_font == false` uses plain key names & ASCII arrows).
--
-- Configuration:
--   vim.g.rustim_popup_keys = "on"  (default; "auto"/"manual" also mean "on")
--   vim.g.rustim_popup_keys = "off" (disable dynamic popup menu triggers)
local M = {}

local platform = require("config.platform")

local NS = vim.api.nvim_create_namespace("rustim_popup_help")

-- Registered popup specs keyed by prompt_bufnr:
--   [bufnr] = { spec = table, win = int|nil, buf = int|nil }
local state = {}

--- Whether dynamic popup keymaps are enabled.
---@return boolean
function M.enabled()
  return vim.g.rustim_popup_keys ~= "off"
end

--- Normalize a Vim key notation string to raw termcodes for reliable comparison
--- (`<M-c>` == `<A-c>`, `<C-T>` == `<C-t>`, etc.).
---@param lhs string
---@return string
function M.norm_key(lhs)
  if type(lhs) ~= "string" or lhs == "" then return "" end
  return vim.api.nvim_replace_termcodes(lhs, true, true, true)
end

--- Human-readable ASCII display label for a key string.
---@param lhs string
---@return string
local function display_key(lhs)
  if type(lhs) ~= "string" then return "" end
  -- Normalize `<M-x>` to `<A-x>` for consistency with rustim docs/keys.
  return (lhs:gsub("^<M%-", "<A-"))
end

--- Curated descriptions for Telescope & file-browser named actions (`telescope|<name>`).
local ACTION_DESCS = {
  select_default = "Open / select",
  select_horizontal = "Horizontal split",
  select_vertical = "Vertical split",
  select_tab = "Open in new tab",
  send_to_qflist = "All to quickfix",
  ["send_to_qflist + open_qflist"] = "All to quickfix",
  send_selected_to_qflist = "Marked to quickfix",
  ["send_selected_to_qflist + open_qflist"] = "Marked to quickfix",
  add_to_qflist = "Add all to qf",
  add_selected_to_qflist = "Add marked to qf",
  toggle_selection = "Mark item",
  ["toggle_selection + move_selection_worse"] = "Mark item",
  delete_buffer = "Delete buffer",
  -- telescope-file-browser actions
  create = "New file",
  remove = "Delete",
  rename = "Rename",
  move = "Move",
  copy = "Copy",
  open = "System open",
  goto_parent_dir = "Parent folder",
  goto_home_dir = "Home folder",
  goto_cwd = "Go to cwd",
  change_cwd = "Change cwd",
  toggle_browser = "Files / folders",
  toggle_hidden = "Toggle hidden",
  toggle_all = "Toggle all",
}

--- Telescope action names to omit (basic navigation / scrolling / internal / triggers).
local HIDDEN_ACTIONS = {
  move_selection_next = true,
  move_selection_previous = true,
  move_selection_worse = true,
  move_selection_better = true,
  move_to_top = true,
  move_to_middle = true,
  move_to_bottom = true,
  preview_scrolling_up = true,
  preview_scrolling_down = true,
  preview_scrolling_left = true,
  preview_scrolling_right = true,
  results_scrolling_up = true,
  results_scrolling_down = true,
  results_scrolling_left = true,
  results_scrolling_right = true,
  ["toggle_selection + move_selection_better"] = true,
  create_from_prompt = true,
  nop = true,
  complete_tag = true,
  which_key = true,
  close = true,
  backspace = true,
  path_separator = true,
  drop_all = true,
}

--- Raw key sequences always omitted from the popup action menu.
local function build_hidden_keys()
  local list = {
    "<Up>", "<Down>", "<Left>", "<Right>",
    "<PageUp>", "<PageDown>", "<Home>", "<End>",
    "<BS>", "<Del>", "<C-n>", "<C-p>", "<C-r>", "<C-R>",
    "<Esc>", "<C-c>", "<C-/>", "<C-_>", "<F1>",
  }
  local set = {}
  for _, k in ipairs(list) do set[M.norm_key(k)] = true end
  return set
end

local HIDDEN_KEYS = build_hidden_keys()

local NORMAL_NAV_KEYS = {
  j = true, k = true, H = true, M = true, L = true, G = true, gg = true, ["?"] = true,
}

--- Presets supplying clean descriptions for custom anonymous popup mappings.
--- Keys listed here are ONLY shown if they are actually mapped in the live buffer!
M.presets = {
  file_browser = {
    title = "File Browser",
    entries = {
      { key = "<CR>",  desc = "Open / enter",     mode = { "i", "n" } },
      { key = "/",     desc = "Enter typed dir",  mode = { "i" } },
      { key = "<A-c>", desc = "New file",         mode = { "i" } },
      { key = "c",     desc = "New file",         mode = { "n" } },
      { key = "<A-n>", desc = "New folder",       mode = { "i" } },
      { key = "n",     desc = "New folder",       mode = { "n" } },
      { key = "<A-d>", desc = "Delete",           mode = { "i" } },
      { key = "d",     desc = "Delete",           mode = { "n" } },
      { key = "<A-r>", desc = "Rename",           mode = { "i" } },
      { key = "r",     desc = "Rename",           mode = { "n" } },
      { key = "<A-m>", desc = "Move",             mode = { "i" } },
      { key = "m",     desc = "Move",             mode = { "n" } },
      { key = "<A-y>", desc = "Copy",             mode = { "i" } },
      { key = "y",     desc = "Copy",             mode = { "n" } },
      { key = "<C-t>", desc = "cd here",          mode = { "i" } },
      { key = "t",     desc = "cd here",          mode = { "n" } },
      { key = "<A-p>", desc = "Open as project",  mode = { "i" } },
      { key = "p",     desc = "Open as project",  mode = { "n" } },
      { key = "<C-g>", desc = "Parent folder",    mode = { "i" } },
      { key = "g",     desc = "Parent folder",    mode = { "n" } },
      { key = "<C-e>", desc = "Home folder",      mode = { "i" } },
      { key = "e",     desc = "Home folder",      mode = { "n" } },
      { key = "<C-w>", desc = "Go to cwd",        mode = { "i" } },
      { key = "w",     desc = "Go to cwd",        mode = { "n" } },
      { key = "<C-h>", desc = "Toggle hidden",    mode = { "i" } },
      { key = "h",     desc = "Toggle hidden",    mode = { "n" } },
      { key = "<C-f>", desc = "Files / folders",  mode = { "i" } },
      { key = "f",     desc = "Files / folders",  mode = { "n" } },
    },
  },
  projects = {
    title = "Projects",
    entries = {
      { key = "<CR>",  desc = "Open (browser)",    mode = { "i", "n" } },
      { key = "<C-o>", desc = "Browse new folder", mode = { "i", "n" } },
      { key = "<C-f>", desc = "Find files",        mode = { "i", "n" } },
      { key = "<C-g>", desc = "Live grep",         mode = { "i", "n" } },
      { key = "<C-e>", desc = "File browser",      mode = { "i", "n" } },
      { key = "<C-d>", desc = "Remove from list",  mode = { "i", "n" } },
    },
  },
  recent = {
    title = "Recent Files",
    entries = {
      { key = "<CR>",  desc = "Open file",        mode = { "i", "n" } },
      { key = "<C-d>", desc = "Forget remote",    mode = { "i", "n" } },
      { key = "<C-x>", desc = "Horizontal split", mode = { "i", "n" } },
      { key = "<C-v>", desc = "Vertical split",   mode = { "i", "n" } },
      { key = "<C-t>", desc = "Open in new tab",  mode = { "i", "n" } },
    },
  },
  remote_dir = {
    title = "Remote Folder",
    entries = {
      { key = "<CR>",  desc = "Open / enter",    mode = { "i", "n" } },
      { key = "<A-c>", desc = "New file",        mode = { "i" } },
      { key = "c",     desc = "New file",        mode = { "n" } },
      { key = "<A-n>", desc = "New folder",      mode = { "i" } },
      { key = "n",     desc = "New folder",      mode = { "n" } },
      { key = "<A-d>", desc = "Delete",          mode = { "i" } },
      { key = "d",     desc = "Delete",          mode = { "n" } },
      { key = "<A-r>", desc = "Rename",          mode = { "i" } },
      { key = "r",     desc = "Rename",          mode = { "n" } },
      { key = "<C-g>", desc = "Parent folder",   mode = { "i" } },
      { key = "g",     desc = "Parent folder",   mode = { "n" } },
    },
  },
}

local function entry_matches_mode(entry, mode)
  if not entry.mode then return true end
  if type(entry.mode) == "string" then return entry.mode == mode end
  for _, m in ipairs(entry.mode) do
    if m == mode then return true end
  end
  return false
end

local function is_noise_lhs(lhs, raw, mode)
  if HIDDEN_KEYS[raw] then return true end
  if lhs:find("Mouse", 1, true) or lhs:find("ScrollWheel", 1, true)
    or lhs:find("<Plug>", 1, true) or lhs:find("<SNR>", 1, true)
    or lhs:find("<C%-R>", 1) or lhs:find("<C%-r>", 1)
    or lhs:find("<2%-") or lhs:find("<3%-") or lhs:find("<4%-") then
    return true
  end
  if mode == "n" then
    if NORMAL_NAV_KEYS[lhs] then return true end
    local leader = M.norm_key("<leader>")
    if leader ~= "" and raw == leader then return true end
  end
  return false
end

local function humanize_action(name)
  local clean = name:gsub("_", " ")
  return clean:sub(1, 1):upper() .. clean:sub(2)
end

--- Discover live buffer-local actions for `prompt_bufnr` in `mode` ("i" or "n").
--- Only keys actually mapped on `prompt_bufnr` right now are returned.
---@param prompt_bufnr integer
---@param mode "i"|"n"
---@return table[] items  each `{ key, raw, desc, map }`
function M.discover(prompt_bufnr, mode)
  if not vim.api.nvim_buf_is_valid(prompt_bufnr) then return {} end
  local st = state[prompt_bufnr]
  local spec = st and st.spec or nil

  -- Index spec entries by normalized lhs for O(1) lookup + stable ordering.
  local spec_by_raw = {}
  local spec_order = {}
  if spec and type(spec.entries) == "table" then
    for i, e in ipairs(spec.entries) do
      if e.key and entry_matches_mode(e, mode) then
        local r = M.norm_key(e.key)
        if r ~= "" and not spec_by_raw[r] then
          spec_by_raw[r] = e
          spec_order[r] = i
        end
      end
    end
  end

  local raw_maps = vim.api.nvim_buf_get_keymap(prompt_bufnr, mode)
  local found = {}
  local seen = {}

  for _, m in ipairs(raw_maps) do
    local lhs = m.lhs or ""
    local raw = M.norm_key(lhs)
    if raw ~= "" and not seen[raw] and not is_noise_lhs(lhs, raw, mode) then
      local desc_raw = type(m.desc) == "string" and m.desc or ""
      local action_name = desc_raw:match("^telescope|(.+)$")
      local is_json = vim.startswith(desc_raw, "telescopej|")

      if action_name and HIDDEN_ACTIONS[action_name] then
        -- Skip internal navigation / nop / menu triggers.
      else
        local se = spec_by_raw[raw]
        local desc
        local key_label
        if se then
          desc = se.desc
          key_label = display_key(se.key)
        elseif action_name then
          desc = ACTION_DESCS[action_name] or humanize_action(action_name)
          key_label = display_key(lhs)
        elseif desc_raw ~= "" and not is_json then
          desc = desc_raw
          key_label = display_key(lhs)
        end

        if desc and desc ~= "" then
          seen[raw] = true
          found[#found + 1] = {
            key = key_label,
            raw = raw,
            desc = desc,
            map = m,
            order = spec_order[raw] or 1000,
          }
        end
      end
    end
  end

  table.sort(found, function(a, b)
    if a.order ~= b.order then return a.order < b.order end
    return a.key < b.key
  end)
  return found
end

--- Pure layout renderer: turns discovered items into aligned ASCII-safe columns
--- with `WhichKey*` highlight spans.
---@param items table[]
---@param width integer
---@return string[] lines, table[] highlights
function M.render_lines(items, width)
  width = math.max(20, width or 80)
  if not items or #items == 0 then
    return { " (no popup actions)" }, {}
  end

  local sep = " -> "
  local max_key, max_desc = 0, 0
  for _, e in ipairs(items) do
    local kw = #tostring(e.key or "")
    local dw = #tostring(e.desc or "")
    if kw > max_key then max_key = kw end
    if dw > max_desc then max_desc = dw end
  end

  local cell_w = max_key + #sep + max_desc + 3
  local avail = math.max(1, width - 2)
  local cols = math.max(1, math.min(6, math.floor((avail + 3) / cell_w)))
  local rows = math.ceil(#items / cols)
  local lines, hls = {}, {}

  for r = 1, rows do
    local parts = { " " }
    local col_pos = 1
    for c = 1, cols do
      local idx = (r - 1) * cols + c
      local e = items[idx]
      if e then
        local k = tostring(e.key or "")
        local d = tostring(e.desc or "")
        local k_pad = k .. string.rep(" ", max_key - #k)
        local d_pad = d .. string.rep(" ", max_desc - #d)

        local k_start = col_pos
        local s_start = k_start + #k_pad
        local d_start = s_start + #sep

        parts[#parts + 1] = k_pad
        parts[#parts + 1] = sep
        parts[#parts + 1] = d_pad
        if c < cols then parts[#parts + 1] = "   " end

        hls[#hls + 1] = { row = r - 1, col = k_start, end_col = k_start + #k, group = "WhichKey" }
        hls[#hls + 1] = { row = r - 1, col = s_start, end_col = s_start + #sep, group = "WhichKeySeparator" }
        hls[#hls + 1] = { row = r - 1, col = d_start, end_col = d_start + #d, group = "WhichKeyDesc" }

        col_pos = d_start + #d_pad + (c < cols and 3 or 0)
      end
    end
    lines[#lines + 1] = table.concat(parts)
  end

  return lines, hls
end

--- Outer screen rectangle of a floating window (inclusive 0-based coordinates).
local function float_rect(win)
  local c = vim.api.nvim_win_get_config(win)
  local pos = vim.api.nvim_win_get_position(win)
  local h = vim.api.nvim_win_get_height(win)
  local w = vim.api.nvim_win_get_width(win)
  local b = (c.border and c.border ~= "none" and c.border ~= "") and 1 or 0
  -- In Neovim, `nvim_win_get_position` returns the outer top-left (including border),
  -- while `height`/`width` return the inner area.
  return {
    top = pos[1],
    bottom = pos[1] + h - 1 + 2 * b,
    left = pos[2],
    right = pos[2] + w - 1 + 2 * b,
  }
end

--- Compute union rectangle of all picker floating windows and the prompt's outer rect.
---@param prompt_bufnr integer
---@param ignore_win integer|nil
---@return table|nil union_rect, table|nil prompt_rect
local function picker_rects(prompt_bufnr, ignore_win)
  local prompt_win = vim.fn.bufwinid(prompt_bufnr)
  local p_rect = nil
  if prompt_win ~= -1 and vim.api.nvim_win_is_valid(prompt_win) then
    local r = float_rect(prompt_win)
    -- Telescope draws borders as separate border="none" windows 1 cell outside the prompt.
    local c = vim.api.nvim_win_get_config(prompt_win)
    local has_b = c.border and c.border ~= "none" and c.border ~= ""
    p_rect = {
      top = has_b and r.top or math.max(0, r.top - 1),
      bottom = has_b and r.bottom or (r.bottom + 1),
      left = has_b and r.left or math.max(0, r.left - 1),
      right = has_b and r.right or (r.right + 1),
    }
  end

  local picker_wins = {}
  local ok_as, action_state = pcall(require, "telescope.actions.state")
  if ok_as then
    local ok_p, picker = pcall(action_state.get_current_picker, prompt_bufnr)
    if ok_p and type(picker) == "table" then
      for _, w in ipairs({
        picker.prompt_win,
        picker.results_win,
        picker.preview_win,
        picker.prompt_border and picker.prompt_border.winid,
        picker.results_border and picker.results_border.winid,
        picker.preview_border and picker.preview_border.winid,
      }) do
        if type(w) == "number" and w > 0 and w ~= ignore_win and vim.api.nvim_win_is_valid(w) then
          picker_wins[#picker_wins + 1] = w
        end
      end
    end
  end
  if #picker_wins == 0 then
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if win ~= ignore_win and vim.api.nvim_win_is_valid(win) then
        local c = vim.api.nvim_win_get_config(win)
        if c.relative and c.relative ~= "" then
          picker_wins[#picker_wins + 1] = win
        end
      end
    end
  end

  local u_top, u_bottom, u_left, u_right
  for _, win in ipairs(picker_wins) do
    local r = float_rect(win)
    u_top = u_top and math.min(u_top, r.top) or r.top
    u_bottom = u_bottom and math.max(u_bottom, r.bottom) or r.bottom
    u_left = u_left and math.min(u_left, r.left) or r.left
    u_right = u_right and math.max(u_right, r.right) or r.right
  end

  if not u_top then return nil, p_rect end
  return { top = u_top, bottom = u_bottom, left = u_left, right = u_right }, p_rect
end

--- Choose non-overlapping window geometry for the menu.
--- Prefers the largest free band outside the union of ALL picker windows;
--- if none fits >= 3 rows / 20 cols, overlays the results/preview area while
--- strictly avoiding the prompt window's rows.
---@param prompt_bufnr integer
---@param items table[]
---@param ignore_win integer|nil
---@return table layout `{ row, col, width, height, lines, hls }`
function M.compute_layout(prompt_bufnr, items, ignore_win)
  local total_lines = vim.o.lines
  local total_cols = vim.o.columns
  local usable_bottom = total_lines - (vim.o.cmdheight or 1) - ((vim.o.laststatus or 0) > 0 and 1 or 0) - 1
  usable_bottom = math.max(4, usable_bottom)

  local union, prect = picker_rects(prompt_bufnr, ignore_win)

  local function fit_horizontal(top_row, max_outer_h, left_col, max_outer_w)
    local inner_w = math.max(20, math.min(max_outer_w - 2, 180))
    local lines, hls = M.render_lines(items, inner_w)
    local inner_h = math.max(1, math.min(#lines, max_outer_h - 2))
    local col = left_col + math.max(0, math.floor((max_outer_w - (inner_w + 2)) / 2))
    return {
      row = top_row,
      col = col,
      width = inner_w,
      height = inner_h,
      lines = lines,
      hls = hls,
    }
  end

  if union then
    local bands = {}
    local below_h = usable_bottom - union.bottom
    if below_h >= 3 then
      bands[#bands + 1] = { kind = "below", area = below_h * total_cols, top = union.bottom + 1, h = below_h, left = 1, w = math.max(22, total_cols - 2) }
    end
    local above_h = union.top
    if above_h >= 3 then
      bands[#bands + 1] = { kind = "above", area = above_h * total_cols, top = 0, h = above_h, left = 1, w = math.max(22, total_cols - 2) }
    end
    local right_w = total_cols - (union.right + 1)
    if right_w >= 24 and usable_bottom + 1 >= 5 then
      bands[#bands + 1] = { kind = "right", area = right_w * (usable_bottom + 1), top = union.top, h = math.min(usable_bottom + 1 - union.top, union.bottom - union.top + 1), left = union.right + 1, w = right_w }
    end
    local left_w = union.left
    if left_w >= 24 and usable_bottom + 1 >= 5 then
      bands[#bands + 1] = { kind = "left", area = left_w * (usable_bottom + 1), top = union.top, h = math.min(usable_bottom + 1 - union.top, union.bottom - union.top + 1), left = 0, w = left_w }
    end

    if #bands > 0 then
      table.sort(bands, function(a, b) return a.area > b.area end)
      for _, b in ipairs(bands) do
        local cand = fit_horizontal(b.top, b.h, b.left, b.w)
        if cand.height >= #cand.lines then
          return cand
        end
      end
    end
  end

  -- No outer band fits cleanly: overlay the results/preview region, NEVER the prompt rows.
  local max_outer_w = math.max(22, math.min(total_cols - 2, 122))
  local inner_w = max_outer_w - 2
  local lines, hls = M.render_lines(items, inner_w)
  local want_outer_h = #lines + 2
  local col = math.max(0, math.floor((total_cols - max_outer_w) / 2))

  if prect then
    local above_p = prect.top
    local below_p = usable_bottom - prect.bottom
    if above_p >= below_p and above_p >= 3 then
      local outer_h = math.min(want_outer_h, above_p)
      local inner_h = math.max(1, outer_h - 2)
      -- Dock just above the prompt border (or top of screen if tall).
      local row = math.max(0, prect.top - outer_h)
      return { row = row, col = col, width = inner_w, height = inner_h, lines = lines, hls = hls }
    elseif below_p >= 3 then
      local outer_h = math.min(want_outer_h, below_p)
      local inner_h = math.max(1, outer_h - 2)
      local row = prect.bottom + 1
      return { row = row, col = col, width = inner_w, height = inner_h, lines = lines, hls = hls }
    end
  end

  local inner_h = math.max(1, math.min(#lines, math.max(1, usable_bottom - 2)))
  return {
    row = math.max(0, usable_bottom - inner_h - 1),
    col = col,
    width = inner_w,
    height = inner_h,
    lines = lines,
    hls = hls,
  }
end

--- Close the menu float associated with `prompt_bufnr` (if open).
---@param prompt_bufnr integer
function M.close(prompt_bufnr)
  local st = state[prompt_bufnr]
  if not st then return end
  if st.win and vim.api.nvim_win_is_valid(st.win) then
    pcall(vim.api.nvim_win_close, st.win, true)
  end
  if st.buf and vim.api.nvim_buf_is_valid(st.buf) then
    pcall(vim.api.nvim_buf_delete, st.buf, { force = true })
  end
  st.win = nil
  st.buf = nil
end

--- Open the menu float without blocking (used internally and by layout tests).
---@param prompt_bufnr integer
---@param mode "i"|"n"
---@param items table[]
---@return integer|nil win, integer|nil buf
local function show_float(prompt_bufnr, mode, items)
  local st = state[prompt_bufnr]
  if not st then return nil, nil end
  M.close(prompt_bufnr)

  local layout = M.compute_layout(prompt_bufnr, items, st.win)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "rustim_popup_help"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, layout.lines)
  vim.bo[buf].modifiable = false

  for _, hl in ipairs(layout.hls) do
    if hl.row < #layout.lines then
      pcall(vim.api.nvim_buf_set_extmark, buf, NS, hl.row, hl.col, {
        end_row = hl.row,
        end_col = hl.end_col,
        hl_group = hl.group,
      })
    end
  end

  local title_base = (st.spec and st.spec.title) or "Popup"
  local mode_label = mode == "i" and "insert" or "normal"
  local title = string.format(" %s keys (%s)  [<Esc> close] ", title_base, mode_label)

  local win = vim.api.nvim_open_win(buf, false, {
    relative = "editor",
    width = layout.width,
    height = layout.height,
    row = layout.row,
    col = layout.col,
    style = "minimal",
    border = platform.border(),
    title = title,
    title_pos = "left",
    focusable = false,
    zindex = 60,
    noautocmd = true,
  })
  pcall(
    vim.api.nvim_set_option_value,
    "winhighlight",
    "Normal:WhichKeyNormal,FloatBorder:WhichKeyBorder,FloatTitle:WhichKeyTitle",
    { win = win }
  )

  st.win = win
  st.buf = buf
  return win, buf
end

--- Open the dynamic modal keymap menu for `prompt_bufnr`.
--- Reads one key, closes the menu immediately, and executes the matching live
--- action (if any). Pass `opts.no_wait = true` to inspect the float in tests,
--- or `opts.read_key = fn` to inject a keystroke in headless tests.
---@param prompt_bufnr integer
---@param opts? { mode?: "i"|"n", no_wait?: boolean, read_key?: fun(): string }
---@return integer|nil win, table[]|nil items
function M.open(prompt_bufnr, opts)
  opts = opts or {}
  if not M.enabled() then return nil, nil end
  if not vim.api.nvim_buf_is_valid(prompt_bufnr) then return nil, nil end

  local st = state[prompt_bufnr]
  if not st then
    -- Unregistered Telescope picker: defer to Telescope's built-in which_key.
    local ok_a, actions = pcall(require, "telescope.actions")
    if ok_a and type(actions.which_key) == "function" then
      actions.which_key(prompt_bufnr)
    end
    return nil, nil
  end

  local mode = opts.mode
  if not mode then
    local cur = vim.api.nvim_get_mode().mode
    mode = cur:sub(1, 1) == "i" and "i" or "n"
  end

  local items = M.discover(prompt_bufnr, mode)
  if #items == 0 then
    vim.notify("No popup actions available in " .. mode .. " mode", vim.log.levels.INFO)
    return nil, items
  end

  local win = show_float(prompt_bufnr, mode, items)
  if not win then return nil, items end
  if opts.no_wait then
    return win, items
  end

  pcall(vim.cmd, "redraw")

  local by_raw = {}
  for _, it in ipairs(items) do
    by_raw[it.raw] = it
  end

  local reader = opts.read_key or vim.fn.getcharstr
  local ok_k, key = pcall(reader)
  -- Always close the menu BEFORE executing any action (so nested prompts are never covered).
  M.close(prompt_bufnr)
  pcall(vim.cmd, "redraw")

  if not ok_k or type(key) ~= "string" or key == "" then
    return nil, items
  end

  -- `getcharstr()` already returns raw termcodes — never run nvim_replace_termcodes
  -- on it again, or special keys like <A-n> (\x80\xfcn) get double-encoded!
  local raw = key
  -- Dismiss keys: <Esc>, <C-c>, triggers themselves, or unknown keys -> do nothing.
  local dismiss = {
    [M.norm_key("<Esc>")] = true,
    [M.norm_key("<C-c>")] = true,
    [M.norm_key("<C-/>")] = true,
    [M.norm_key("<C-_>")] = true,
    [M.norm_key("<F1>")] = true,
  }
  if mode == "n" then
    dismiss[M.norm_key("?")] = true
    local leader = M.norm_key("<leader>")
    if leader ~= "" then dismiss[leader] = true end
  end
  if dismiss[raw] then return nil, items end

  local chosen = by_raw[raw]
  if not chosen then
    -- Unknown key: close menu silently, never pass through into the prompt query.
    return nil, items
  end

  if type(chosen.map.callback) == "function" then
    chosen.map.callback()
  elseif type(chosen.map.rhs) == "string" and chosen.map.rhs ~= "" then
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(chosen.map.rhs, true, true, true), "m", false)
  end
  return nil, items
end

--- Backward-compatible alias for `M.open`.
function M.toggle(prompt_bufnr, opts)
  return M.open(prompt_bufnr, opts)
end

--- Register dynamic popup keymap triggers on a Telescope prompt buffer.
--- Does NOT auto-open any static dock; the menu appears only when triggered.
---@param prompt_bufnr integer
---@param map fun(mode: string|string[], lhs: string, rhs: function|string, opts?: table)
---@param spec_or_name string|table Preset name from `M.presets` or custom spec `{ title, entries }`
function M.attach(prompt_bufnr, map, spec_or_name)
  local spec = type(spec_or_name) == "string" and M.presets[spec_or_name] or spec_or_name
  if type(spec) ~= "table" then return end

  state[prompt_bufnr] = {
    spec = spec,
    win = nil,
    buf = nil,
  }

  local function trigger_i()
    M.open(prompt_bufnr, { mode = "i" })
  end
  local function trigger_n()
    M.open(prompt_bufnr, { mode = "n" })
  end

  map("i", "<C-/>", trigger_i)
  map("i", "<C-_>", trigger_i)
  map("i", "<F1>", trigger_i)
  map("n", "<C-/>", trigger_n)
  map("n", "<C-_>", trigger_n)
  map("n", "<F1>", trigger_n)
  map("n", "?", trigger_n)
  -- In Normal mode inside a Telescope prompt, <leader> opens this popup's dynamic
  -- keymap menu instead of triggering global editor mappings. Never bound in Insert mode.
  vim.keymap.set("n", "<leader>", trigger_n, {
    buffer = prompt_bufnr,
    nowait = true,
    silent = true,
    desc = "Popup keymaps",
  })

  local aug = vim.api.nvim_create_augroup("rustim_popup_help_" .. prompt_bufnr, { clear = true })
  -- Leaving the prompt (mouse into the results, a nested window) only closes
  -- the menu; the registration stays until the prompt buffer itself goes.
  vim.api.nvim_create_autocmd("BufLeave", {
    group = aug,
    buffer = prompt_bufnr,
    callback = function() M.close(prompt_bufnr) end,
  })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufUnload", "BufDelete" }, {
    group = aug,
    buffer = prompt_bufnr,
    once = true,
    callback = function()
      M.close(prompt_bufnr)
      state[prompt_bufnr] = nil
      pcall(vim.api.nvim_del_augroup_by_id, aug)
    end,
  })
end

--- Inspect active state (for tests).
---@param prompt_bufnr integer
---@return table|nil
function M._state(prompt_bufnr)
  return state[prompt_bufnr]
end

return M
