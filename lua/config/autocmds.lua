local aug = vim.api.nvim_create_augroup("user_config", { clear = true })

vim.api.nvim_create_autocmd("TextYankPost", {
  group = aug,
  callback = function() (vim.hl.hl_op or vim.hl.on_yank)() end, -- on_yank is deprecated in 0.13
})

vim.diagnostic.config({
  virtual_text = { current_line = false },
  virtual_lines = { current_line = true },
  severity_sort = true,
})

-- Opt-in debounced auto-hover on cursor pause (default off; toggle with <leader>cH).
vim.g.auto_hover_enabled = false

local function has_open_float()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      return true
    end
  end
  return false
end

local function smart_hover(bufnr)
  if package.loaded["dap"] and require("dap").session() then
    require("dapui").eval()
    return
  end
  if vim.bo[bufnr].filetype == "rust" and vim.fn.exists(":RustLsp") == 2 then
    vim.cmd.RustLsp({ "hover", "actions" })
    return
  end
  vim.lsp.buf.hover()
end

vim.api.nvim_create_autocmd("LspAttach", {
  group = aug,
  callback = function(ev)
    local buf = ev.buf
    local client = vim.lsp.get_client_by_id(ev.data.client_id)
    local map = function(lhs, rhs, desc, mode)
      vim.keymap.set(mode or "n", lhs, rhs, { buffer = buf, desc = desc })
    end

    map("gd", vim.lsp.buf.definition, "Goto definition")
    map("gy", vim.lsp.buf.type_definition, "Goto type definition")
    map("K", function() smart_hover(buf) end, "Hover / DAP eval")
    map("<leader>cr", vim.lsp.buf.rename, "Rename")
    map("<leader>ca", vim.lsp.buf.code_action, "Code action", { "n", "x" }) -- x: extract function/variable
    if client and client:supports_method("textDocument/prepareCallHierarchy") then
      map("<leader>ci", "<cmd>Telescope lsp_incoming_calls<CR>", "Incoming calls")
      map("<leader>co", "<cmd>Telescope lsp_outgoing_calls<CR>", "Outgoing calls")
    end
    map("<leader>ch", function()
      local on = vim.lsp.inlay_hint.is_enabled({ bufnr = buf })
      vim.lsp.inlay_hint.enable(not on, { bufnr = buf })
    end, "Toggle inlay hints")
    map("<leader>cH", function()
      vim.g.auto_hover_enabled = not vim.g.auto_hover_enabled
      vim.notify("Auto-hover: " .. (vim.g.auto_hover_enabled and "ON" or "OFF"))
    end, "Toggle auto-hover")

    if client and client:supports_method("textDocument/codeLens") and vim.lsp.codelens.enable then
      vim.lsp.codelens.enable(true, { bufnr = buf })
      -- Running a lens can start cargo/tests: only in trusted buffers (run_gate checks cwd too).
      map("<leader>cl", function()
        if not require("config.trust").buf_trusted(buf) then
          return vim.notify("CodeLens run blocked: buffer outside trusted roots — use :Trust first",
            vim.log.levels.WARN)
        end
        vim.lsp.codelens.run()
      end, "Run code lens")
      map("<leader>cL", function()
        vim.lsp.codelens.enable(not vim.lsp.codelens.is_enabled({ bufnr = buf }), { bufnr = buf })
      end, "Toggle code lenses")
    end

    if client and client:supports_method("textDocument/inlayHint") then
      pcall(vim.lsp.inlay_hint.enable, true, { bufnr = buf })
    end

    -- Debounced auto-hover on CursorHold (when enabled)
    if client and client:supports_method("textDocument/hover") then
      local hover_group = vim.api.nvim_create_augroup("user_lsp_hover_" .. buf, { clear = true })
      local timer = vim.uv.new_timer()
      local function cancel_timer()
        if timer and not timer:is_closing() then timer:stop() end
      end
      vim.api.nvim_create_autocmd("CursorHold", {
        group = hover_group,
        buffer = buf,
        callback = function()
          if not vim.g.auto_hover_enabled or vim.fn.mode() ~= "n" or has_open_float() then
            return
          end
          cancel_timer()
          timer:start(450, 0, vim.schedule_wrap(function()
            if not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_get_current_buf() ~= buf then
              return
            end
            if not vim.g.auto_hover_enabled or vim.fn.mode() ~= "n" or has_open_float() then
              return
            end
            vim.lsp.buf.hover({ focus = false, silent = true })
          end))
        end,
      })
      vim.api.nvim_create_autocmd({ "CursorMoved", "InsertEnter", "BufLeave" }, {
        group = hover_group,
        buffer = buf,
        callback = cancel_timer,
      })
      vim.api.nvim_create_autocmd("BufWipeout", {
        group = hover_group,
        buffer = buf,
        callback = function()
          cancel_timer()
          if timer and not timer:is_closing() then timer:close() end
        end,
      })
    end

    -- Highlight symbol occurrences under cursor (only when server supports it)
    if client and client:supports_method("textDocument/documentHighlight") then
      local hl_group = vim.api.nvim_create_augroup("user_lsp_highlight_" .. buf, { clear = true })
      vim.api.nvim_create_autocmd({ "CursorHold", "CursorHoldI" }, {
        group = hl_group,
        buffer = buf,
        callback = vim.lsp.buf.document_highlight,
      })
      vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "BufLeave" }, {
        group = hl_group,
        buffer = buf,
        callback = vim.lsp.buf.clear_references,
      })
    end
  end,
})

vim.api.nvim_create_autocmd("LspDetach", {
  group = aug,
  callback = function(ev)
    local buf = ev.buf
    local remaining = vim.lsp.get_clients({ bufnr = buf })
    local has_hl, has_hover = false, false
    for _, c in ipairs(remaining) do
      if c.id ~= ev.data.client_id then
        if c:supports_method("textDocument/documentHighlight") then has_hl = true end
        if c:supports_method("textDocument/hover") then has_hover = true end
      end
    end
    if not has_hl then
      pcall(vim.lsp.buf.clear_references)
      pcall(vim.api.nvim_del_augroup_by_name, "user_lsp_highlight_" .. buf)
    end
    if not has_hover then
      pcall(vim.api.nvim_del_augroup_by_name, "user_lsp_hover_" .. buf)
    end
  end,
})
