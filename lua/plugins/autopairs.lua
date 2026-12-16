-- Pure-Lua language-aware auto-pairs.
-- Rust-specific rules:
--   * Disable `'` pairing (avoids breaking lifetimes `'a` and loop labels `'outer:`).
--   * Pair `<` -> `<>` only after PascalCase types (`Vec<`) or turbofish (`::<`),
--     never after whitespace or ALL_CAPS constants (`MAX_LEN<10`).
-- check_ts stays false for compatibility with nvim-treesitter `main` branch.
return {
  "windwp/nvim-autopairs",
  event = "InsertEnter",
  opts = {
    check_ts = false,
    fast_wrap = {},
  },
  config = function(_, opts)
    local npairs = require("nvim-autopairs")
    local Rule = require("nvim-autopairs.rule")
    local cond = require("nvim-autopairs.conds")
    local helpers = require("config.rust_helpers")

    npairs.setup(opts)

    -- Disable single-quote auto-pairing in Rust (lifetimes & loop labels)
    local sq = npairs.get_rules("'")
    if sq and sq[1] then
      sq[1]:with_pair(cond.not_filetypes({ "rust" }))
    end

    -- Pair `<` -> `<>` in Rust only for PascalCase generics and turbofish (`::<`)
    npairs.add_rule(
      Rule("<", ">", "rust")
        :with_pair(function(o)
          local before = o.line:sub(1, o.col - 1)
          return helpers.rust_should_pair_angle(before)
        end)
        :with_pair(cond.not_after_regex("[%w_]"))
        :with_move(function(o) return o.char == ">" end)
        :use_key(">")
    )
  end,
}
