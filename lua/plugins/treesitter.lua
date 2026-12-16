-- nvim-treesitter `main` branch (required for Nvim 0.12+). Parsers are compiled
-- locally with the tree-sitter CLI; highlighting is started per-buffer via pcall.
return {
  {
    "nvim-treesitter/nvim-treesitter",
    branch = "main",
    lazy = false,
    build = ":TSUpdate",
    config = function()
      local parsers = { "rust", "toml", "lua", "vim", "vimdoc", "markdown", "markdown_inline", "json", "yaml", "bash" }
      local platform = require("config.platform")
      if vim.fn.executable("tree-sitter") == 1 and platform.has_c_compiler() then
        require("nvim-treesitter").install(parsers)
      else
        vim.notify_once(
          "rustim: skipping treesitter parser install (need tree-sitter CLI and a C compiler; on macOS run `xcode-select --install`)",
          vim.log.levels.WARN
        )
      end

      local function apply_ts_fold(win)
        vim.wo[win].foldmethod = "expr"
        vim.wo[win].foldexpr = "v:lua.vim.treesitter.foldexpr()"
      end

      local aug = vim.api.nvim_create_augroup("user_treesitter", { clear = true })
      vim.api.nvim_create_autocmd("FileType", {
        group = aug,
        callback = function(ev)
          if pcall(vim.treesitter.start, ev.buf) then
            vim.bo[ev.buf].indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
            vim.b[ev.buf].ts_folding = true
            if vim.api.nvim_get_current_buf() == ev.buf then
              apply_ts_fold(0)
            end
          end
        end,
      })
      -- foldmethod/foldexpr are window-local: also apply on BufWinEnter for new splits / bg buffers.
      vim.api.nvim_create_autocmd("BufWinEnter", {
        group = aug,
        callback = function(ev)
          if vim.b[ev.buf].ts_folding then
            apply_ts_fold(0)
          end
        end,
      })
    end,
  },
  {
    "nvim-treesitter/nvim-treesitter-textobjects",
    branch = "main",
    event = { "BufReadPost", "BufNewFile" },
    opts = { select = { lookahead = true } },
    config = function(_, opts)
      require("nvim-treesitter-textobjects").setup(opts)
      local select = require("nvim-treesitter-textobjects.select")
      local maps = {
        ["af"] = "@function.outer",
        ["if"] = "@function.inner",
        ["ac"] = "@class.outer",
        ["ic"] = "@class.inner",
        ["aa"] = "@parameter.outer",
        ["ia"] = "@parameter.inner",
      }
      for lhs, query in pairs(maps) do
        vim.keymap.set({ "x", "o" }, lhs, function()
          select.select_textobject(query, "textobjects")
        end, { desc = "TS " .. query })
      end
      local move = require("nvim-treesitter-textobjects.move")
      vim.keymap.set({ "n", "x", "o" }, "]f", function()
        move.goto_next_start("@function.outer", "textobjects")
      end, { desc = "Next function" })
      vim.keymap.set({ "n", "x", "o" }, "[f", function()
        move.goto_previous_start("@function.outer", "textobjects")
      end, { desc = "Previous function" })
    end,
  },
}
