return {
  "nvim-telescope/telescope.nvim",
  cmd = "Telescope",
  dependencies = {
    "nvim-lua/plenary.nvim",
    "nvim-telescope/telescope-file-browser.nvim",
    { "nvim-telescope/telescope-fzf-native.nvim", build = require("config.platform").fzf_native_build() }, -- built locally (make, or cmake on Windows)
  },
  keys = {
    { "<leader>ff", "<cmd>Telescope find_files<CR>", desc = "Find files" },
    { "<leader>fg", "<cmd>Telescope live_grep<CR>", desc = "Live grep" },
    { "<leader>fb", "<cmd>Telescope buffers<CR>", desc = "Buffers" },
    { "<leader>fe", function() require("config.projects").file_browser(false) end, desc = "File browser (current dir)" },
    { "<leader>fE", function() require("config.projects").file_browser(true) end, desc = "File browser (cwd)" },
    { "<leader>fp", function() require("config.projects").pick() end, desc = "Projects" },
    { "<leader>fP", function() require("config.projects").open_folder() end, desc = "Open folder as project" },
    { "<leader>fo", function() require("config.recent").pick() end, desc = "Recent files (local + remote)" },
    { "<leader>fh", "<cmd>Telescope help_tags<CR>", desc = "Help" },
    { "<leader>fd", "<cmd>Telescope diagnostics<CR>", desc = "Diagnostics" },
    { "<leader>fs", "<cmd>Telescope lsp_document_symbols<CR>", desc = "Document symbols" },
    { "<leader>fS", "<cmd>Telescope lsp_dynamic_workspace_symbols<CR>", desc = "Workspace symbols" },
    { "<leader>fr", "<cmd>Telescope lsp_references<CR>", desc = "References" },
    { "<leader>fi", "<cmd>Telescope lsp_implementations<CR>", desc = "Implementations" },
    { "<leader>ft", "<cmd>Telescope treesitter<CR>", desc = "Treesitter symbols" },
  },
  config = function()
    local telescope = require("telescope")
    telescope.setup({
      extensions = {
        file_browser = {
          hijack_netrw = false, -- keep remote/virtual buffers untouched
          grouped = true,       -- folders first, then files
          respect_gitignore = false,
          -- fd lists only real files and folders unless told to follow links,
          -- so a linked folder (~/code -> /mnt/data/code) was missing. Depth stays 1:
          -- this lists the links, it does not walk into them.
          follow_symlinks = true,
          -- <CR> on a typed name that matches nothing would create a file with
          -- that name (typing "~" made a file called "~"). Create with <A-c>.
          create_from_prompt = false,
        },
      },
    })
    pcall(telescope.load_extension, "fzf")
    pcall(telescope.load_extension, "file_browser")
  end,
}
