local map = vim.keymap.set
map("n", "<Esc>", "<cmd>nohlsearch<CR>")
map("n", "<C-h>", "<C-w>h")
map("n", "<C-j>", "<C-w>j")
map("n", "<C-k>", "<C-w>k")
map("n", "<C-l>", "<C-w>l")
map("n", "<leader>w", "<cmd>write<CR>", { desc = "Write" })
map({ "n", "x" }, "<leader>y", '"+y', { desc = "Yank to clipboard" })
map("n", "<leader>Y", '"+Y', { desc = "Yank line to clipboard" })
map({ "n", "x" }, "<leader>p", '"+p', { desc = "Paste from clipboard" })
map({ "n", "x" }, "<leader>P", '"+P', { desc = "Paste before from clipboard" })
map("n", "<leader>e", vim.diagnostic.open_float, { desc = "Line diagnostics" })
map("n", "<leader>q", vim.diagnostic.setloclist, { desc = "Diagnostics list" })
map("n", "<leader>Ts", function()
  local t = require("config.trust")
  vim.notify("buffer: " .. (t.buf_trusted(0) and "TRUSTED" or "untrusted")
    .. " | cwd: " .. (t.cwd_trusted() and "TRUSTED" or "untrusted"))
end, { desc = "Show trust status" })
map("n", "<leader>Td", "<cmd>Trust<CR>", { desc = "Trust cwd" })
map("n", "<leader>Tf", "<cmd>TrustFile<CR>", { desc = "Trust current file" })
map("n", "<leader>Tl", "<cmd>TrustList<CR>", { desc = "List trusted" })
map("n", "<leader>re", function()
  vim.ui.input({ prompt = "Remote edit (user@host:/path): " }, function(input)
    if input and input ~= "" then
      vim.cmd("RemoteEdit " .. vim.fn.fnameescape(input))
    end
  end)
end, { desc = "Remote SSH edit" })
map("n", "<leader>rb", function()
  vim.ui.input({ prompt = "Remote browse (user@host[:/dir]): " }, function(input)
    if input and input ~= "" then
      vim.cmd("RemoteBrowse " .. vim.fn.fnameescape(input))
    end
  end)
end, { desc = "Remote SSH browse" })
map("n", "<leader>ut", function()
  local themes = { "abyssal-ember", "veridian-noir", "solaris-velvet", "tokyonight-night" }
  vim.ui.select(themes, { prompt = "Colorscheme:" }, function(choice)
    if choice then
      vim.cmd.colorscheme(choice)
      vim.notify("Colorscheme: " .. choice)
    end
  end)
end, { desc = "Switch colorscheme" })
