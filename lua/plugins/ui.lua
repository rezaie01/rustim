return {
  {
    "folke/tokyonight.nvim",
    lazy = false,
    priority = 1000,
    config = function() vim.cmd.colorscheme("abyssal-ember") end,
  },
  {
    "nvim-lualine/lualine.nvim",
    event = "VeryLazy",
    opts = function()
      local trust = require("config.trust")
      local lsp_progress = ""
      vim.api.nvim_create_autocmd("LspProgress", {
        group = vim.api.nvim_create_augroup("user_lualine_lsp_progress", { clear = true }),
        callback = function(ev)
          local val = ev.data and ev.data.params and ev.data.params.value
          if not val then return end
          if val.kind == "end" then
            lsp_progress = ""
          else
            lsp_progress = (val.title or "") .. (val.percentage and (" " .. val.percentage .. "%%") or "")
          end
        end,
      })

      local function trust_badge()
        local ok = vim.api.nvim_buf_get_name(0) ~= "" and trust.buf_trusted(0) or trust.cwd_trusted()
        return ok and "TRUSTED" or "UNTRUSTED"
      end

      local function trust_color()
        local ok = vim.api.nvim_buf_get_name(0) ~= "" and trust.buf_trusted(0) or trust.cwd_trusted()
        return ok and { fg = "#9ece6a" } or { fg = "#e0af68", gui = "bold" }
      end

      local function lsp_status()
        if lsp_progress ~= "" then return lsp_progress end
        local clients = vim.lsp.get_clients({ bufnr = 0 })
        if #clients == 0 then return "" end
        local names = {}
        for _, c in ipairs(clients) do names[#names + 1] = c.name end
        return "LSP:" .. table.concat(names, ",")
      end

      local function jj_status()
        local ok, jj = pcall(require, "config.jj")
        return ok and jj.statusline() or ""
      end

      local function remote_changed_badge()
        local st = vim.b.rustim_remote_changed
        if type(st) ~= "string" or st == "" then return "" end
        return "REMOTE:" .. st:upper()
      end

      return {
        options = {
          globalstatus = true,
          theme = "auto",
          -- No Nerd Font (Linux VT, conhost, NVIM_NERD_FONT=0): plain ASCII separators, no icons.
          icons_enabled = vim.g.have_nerd_font ~= false,
          section_separators = vim.g.have_nerd_font == false and "" or nil,
          component_separators = vim.g.have_nerd_font == false and "|" or nil,
        },
        sections = {
          lualine_b = {
            "branch",
            jj_status,
            "diff",
            "diagnostics",
          },
          lualine_x = {
            { remote_changed_badge, color = { fg = "#e0af68", gui = "bold" } },
            lsp_status,
            { trust_badge, color = trust_color },
            "encoding",
            "fileformat",
            "filetype",
          },
        },
      }
    end,
  },
  {
    "nvim-mini/mini.icons",
    lazy = false,
    opts = function()
      -- "ascii" = first letter in brackets, readable in every terminal font
      return { style = vim.g.have_nerd_font == false and "ascii" or "glyph" }
    end,
    config = function(_, opts)
      require("mini.icons").setup(opts)
      require("mini.icons").mock_nvim_web_devicons()
    end,
  },
  {
    "folke/which-key.nvim",
    event = "VeryLazy",
    opts = function()
      local spec = {
        { "<leader>c", group = "Code / LSP" },
        { "<leader>d", group = "Debug" },
        { "<leader>f", group = "Find" },
        { "<leader>g", group = "Git" },
        { "<leader>j", group = "Jujutsu" },
        { "<leader>r", group = "Rust" },
        { "<leader>R", group = "Remote SSH" },
        { "<leader>s", group = "Search & replace" },
        { "<leader>t", group = "Test" },
        { "<leader>T", group = "Trust" },
        { "<leader>u", group = "UI" },
        { "<leader>x", group = "Quickfix / Loclist" },
      }
      if vim.g.have_nerd_font ~= false then
        return { spec = spec }
      end
      -- No Nerd Font: no mapping icons, and key names as text instead of PUA glyphs
      -- (the defaults drew the "close" / "back" hints and <C-…> keys as tofu boxes).
      local keys = {}
      for _, k in ipairs({ "Up", "Down", "Left", "Right", "C", "M", "D", "S", "CR", "Esc", "NL", "BS", "Space", "Tab" }) do
        keys[k] = "<" .. k .. "> "
      end
      keys.ScrollWheelDown, keys.ScrollWheelUp = "<ScrollWheelDown> ", "<ScrollWheelUp> "
      for i = 1, 12 do keys["F" .. i] = "<F" .. i .. ">" end
      return { spec = spec, icons = { mappings = false, keys = keys } }
    end,
  },
  {
    "lewis6991/gitsigns.nvim",
    event = { "BufReadPre", "BufNewFile" },
    opts = {
      on_attach = function(bufnr)
        local gs = require("gitsigns")
        local map = function(lhs, rhs, desc)
          vim.keymap.set("n", lhs, rhs, { buffer = bufnr, desc = desc })
        end
        map("]h", function() gs.nav_hunk("next") end, "Next git hunk")
        map("[h", function() gs.nav_hunk("prev") end, "Prev git hunk")
        map("<leader>gp", gs.preview_hunk, "Preview git hunk")
        map("<leader>gb", function() gs.blame_line({ full = true }) end, "Git blame line")
        map("<leader>gs", gs.stage_hunk, "Stage git hunk")
        map("<leader>gr", gs.reset_hunk, "Reset git hunk")
      end,
    },
  },
}
