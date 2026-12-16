-- vim.ui.select as a fuzzy Telescope picker. The built-in one is a numbered
-- inputlist(): unusable for 30 runnables. Telescope loads on first use.
local M = {}

function M.select(items, opts, on_choice)
  opts = opts or {}
  if #items == 0 then return on_choice(nil, nil) end
  local format = opts.format_item or tostring
  local actions, state = require("telescope.actions"), require("telescope.actions.state")
  local entries = {}
  for i, item in ipairs(items) do
    entries[i] = { idx = i, item = item, text = (tostring(format(item)):gsub("%s*\n%s*", " ")) }
  end

  local done = false
  local function finish(item, idx)
    if done then return end
    done = true
    on_choice(item, idx)
  end

  require("telescope.pickers").new(require("telescope.themes").get_dropdown({ previewer = false }), {
    prompt_title = vim.trim((opts.prompt or "Select"):gsub(":%s*$", "")),
    finder = require("telescope.finders").new_table({
      results = entries,
      entry_maker = function(e) return { value = e, display = e.text, ordinal = e.text } end,
    }),
    sorter = require("telescope.config").values.generic_sorter({}),
    attach_mappings = function(buf)
      actions.select_default:replace(function()
        local entry = state.get_selected_entry()
        if entry then done = true end -- closing must not report a cancel
        actions.close(buf)
        if entry then on_choice(entry.value.item, entry.value.idx) end
      end)
      -- <Esc>, :q and <C-c> must still call back with nil, as vim.ui.select promises.
      vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = buf,
        once = true,
        callback = function() vim.schedule(finish) end,
      })
      return true
    end,
  }):find()
end

function M.setup()
  local builtin = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    -- Headless runs and a missing Telescope keep the built-in prompt.
    if #vim.api.nvim_list_uis() > 0 and pcall(require, "telescope.pickers") then
      return M.select(items, opts, on_choice)
    end
    return builtin(items, opts, on_choice)
  end
end

return M
