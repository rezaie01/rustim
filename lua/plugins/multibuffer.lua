-- Multi-buffer editing: quicker.nvim (editable quickfix with context lines)
-- and grug-far.nvim (ripgrep / optional ast-grep search-and-replace buffer).
-- Hardened: blocks rg --pre/--pre-glob/-z/--search-zip, forces --no-config,
-- and disables lua/vimscript replacement interpreters.

local function terminal_caps()
  local ok, plat = pcall(require, "config.platform")
  local nerd
  if vim.g.have_nerd_font ~= nil then
    nerd = vim.g.have_nerd_font == true
  elseif ok and type(plat) == "table" and type(plat.nerd_font) == "function" then
    nerd = plat.nerd_font()
  else
    nerd = vim.env.NVIM_NERD_FONT == "1"
  end
  local lc = (vim.env.LC_ALL or vim.env.LC_CTYPE or vim.env.LANG or "UTF-8"):upper()
  local term = (vim.env.TERM or ""):lower()
  local utf8 = lc:find("UTF%-?8") ~= nil and term ~= "linux" and term ~= "dumb" and not term:match("^vt%d")
  return nerd, utf8
end

-- Flags that execute external commands or load external config in ripgrep.
local UNSAFE_RG_FLAGS = {
  "--pre",
  "--pre-glob",
  "--hostname-bin",
  "-z",
  "--search-zip",
}

local function find_unsafe_flags(str, blocked)
  if type(str) ~= "string" or str == "" then return {} end
  local found = {}
  for token in str:gmatch("%S+") do
    for _, flag in ipairs(blocked) do
      if token == flag or vim.startswith(token, flag .. "=") then
        found[#found + 1] = token
        break
      elseif flag:sub(1, 1) == "-" and flag:sub(2, 2) ~= "-" and #flag == 2 then
        -- Combined short flags like -iz or -zi
        local short = flag:sub(2, 2)
        if token:match("^%-[%a]+$") and token:find(short, 2, true) then
          found[#found + 1] = token
          break
        end
      end
    end
  end
  return found
end

local function harden_grug_far()
  -- Single choke point for every grug-far path (search, replace, sync, fetch*):
  -- getArgs calls utils.isBlacklistedFlag() on every flag, even when blacklistedFlags is nil.
  local ok_utils, gf_utils = pcall(require, "grug-far.utils")
  if ok_utils and type(gf_utils) == "table" and not gf_utils.__user_hardened then
    gf_utils.__user_hardened = true
    local orig_is_blacklisted = gf_utils.isBlacklistedFlag
    gf_utils.isBlacklistedFlag = function(flag, blacklistedFlags)
      if #find_unsafe_flags(flag, UNSAFE_RG_FLAGS) > 0 then
        return true
      end
      return orig_is_blacklisted(flag, blacklistedFlags)
    end
  end

  local ok_search, rg_search = pcall(require, "grug-far.engine.ripgrep.search")
  if ok_search and type(rg_search) == "table" and not rg_search.__user_hardened then
    rg_search.__user_hardened = true
    local orig_search = rg_search.search
    if type(orig_search) == "function" then
      rg_search.search = function(params)
        local bad = find_unsafe_flags(params and params.inputs and params.inputs.flags or "", UNSAFE_RG_FLAGS)
        if #bad > 0 then
          local msg = "Blocked unsafe ripgrep flag(s): " .. table.concat(bad, ", ")
          vim.notify(msg, vim.log.levels.WARN)
          if params and type(params.on_finish) == "function" then
            params.on_finish("error", msg)
          end
          return nil
        end
        return orig_search(params)
      end
    end
  end

  -- ast-grep auto-reads project sgconfig.yml (which can load native .so via customLanguages),
  -- so disable ast-grep search/replace completely outside trusted roots.
  local ok_trust, trust = pcall(require, "config.trust")
  for _, mod_name in ipairs({ "grug-far.engine.astgrep.search", "grug-far.engine.astgrep.replace" }) do
    local ok_ast, ast_mod = pcall(require, mod_name)
    if ok_ast and type(ast_mod) == "table" and not ast_mod.__user_hardened then
      ast_mod.__user_hardened = true
      local fn_name = mod_name:match("%.([^.]+)$")
      local orig_fn = ast_mod[fn_name]
      if type(orig_fn) == "function" then
        ast_mod[fn_name] = function(params)
          if ok_trust and not trust.cwd_trusted() then
            local msg = "ast-grep blocked: cwd outside trusted roots (sgconfig.yml can load native code) — use :Trust first"
            vim.notify(msg, vim.log.levels.WARN)
            if params and type(params.on_finish) == "function" then
              params.on_finish("error", msg)
            end
            return nil
          end
          return orig_fn(params)
        end
      end
    end
  end
end

return {
  {
    "stevearc/quicker.nvim",
    ft = "qf",
    keys = {
      { "<leader>xq", function() require("quicker").toggle() end, desc = "Toggle quickfix" },
      { "<leader>xl", function() require("quicker").toggle({ loclist = true }) end, desc = "Toggle loclist" },
    },
    opts = function()
      local nerd, utf8 = terminal_caps()
      local opts = {
        edit = {
          enabled = true,
          autosave = "unmodified",
        },
        keys = {
          {
            ">",
            function()
              require("quicker").expand({ before = 2, after = 2, add_to_existing = true })
            end,
            desc = "Expand quickfix context",
          },
          {
            "<",
            function()
              require("quicker").collapse()
            end,
            desc = "Collapse quickfix context",
          },
        },
      }
      if not nerd then
        opts.type_icons = {
          E = "E ",
          W = "W ",
          I = "I ",
          N = "N ",
          H = "H ",
        }
      end
      if not utf8 then
        opts.borders = {
          vert = "|",
          strong_header = "=",
          strong_cross = "+",
          strong_end = "+",
          soft_header = "-",
          soft_cross = "+",
          soft_end = "+",
        }
      end
      return opts
    end,
  },
  {
    "MagicDuck/grug-far.nvim",
    cmd = { "GrugFar", "GrugFarWithin" },
    keys = {
      {
        "<leader>sr",
        function() require("grug-far").open() end,
        mode = "n",
        desc = "Search & replace (workspace)",
      },
      {
        "<leader>sr",
        function() require("grug-far").with_visual_selection() end,
        mode = "x",
        desc = "Search & replace (selection)",
      },
      {
        "<leader>sw",
        function()
          require("grug-far").open({ prefills = { search = vim.fn.expand("<cword>") } })
        end,
        mode = "n",
        desc = "Search & replace (word)",
      },
      {
        "<leader>sf",
        function()
          require("grug-far").open({ prefills = { paths = vim.fn.expand("%") } })
        end,
        mode = "n",
        desc = "Search & replace (current file)",
      },
    },
    opts = function()
      local nerd = terminal_caps()
      local engines = { "ripgrep" }
      if vim.fn.executable("ast-grep") == 1 then
        engines[#engines + 1] = "astgrep"
      end
      return {
        enabledEngines = engines,
        enabledReplacementInterpreters = { "default" },
        replacementInterpreter = "default",
        icons = {
          enabled = nerd,
        },
        engines = {
          ripgrep = {
            extraArgs = "--no-config",
          },
        },
      }
    end,
    config = function(_, opts)
      require("grug-far").setup(opts)
      harden_grug_far()
    end,
  },
}
