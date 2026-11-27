-- coach/keymaps.lua
-- Single authoritative keybind table for the C# Coach.
--
-- Physical keyboard constraints (Keebio FoldKB — split ortholinear 60%):
--   5 rows x 7 cols per half + 5-key outer left macro column + MO(1) layer 1.
--   Because the owner's custom layer-1 programming map is hand-tuned and not
--   checked in here, ALL coach bindings follow defensive ergonomic rules:
--     1. Strictly <leader>-prefixed, lowercase, two-keystroke, zero Shift/Ctrl
--        chords (the single exception is <leader>aE, intentionally shifted as
--        mild friction on the logged work-mode escape hatch).
--     2. Strictly inside unused lowercase <leader>m* slots (mc, md, mk, ml,
--        mw, mz, ms) + <leader>aE. Never shadows existing <leader>a*, c*, t*,
--        o*, h*, v*, q, fk, or mentor's mI/mq/mr/me/mi/mo/mR bindings.
--     3. In-float actions use single letters inside the float only — zero new
--        global keymaps.
--     4. Editing any binding later when layer-1 is mapped is a 1-line edit in
--        M.bindings below. Run :CoachKeys anytime to inspect the full table.

local M = {}

M.bindings = {
  {
    lhs = "<leader>mc",
    rhs = function()
      require("coach").open_card_at_cursor()
    end,
    mode = "n",
    desc = "Coach: open Socratic Card (L1-L5)",
    layer_hint = "L0 left-hand bottom cluster (frequent)",
  },
  {
    lhs = "<leader>md",
    rhs = function()
      require("coach").diff_coach()
    end,
    mode = "n",
    desc = "Coach: staged C# Diff review",
    layer_hint = "L0 left-hand home row (commit-time)",
  },
  {
    lhs = "<leader>mk",
    rhs = function()
      require("coach").capture_concept()
    end,
    mode = { "n", "v" },
    desc = "Coach: capture Concept to local inbox",
    layer_hint = "L0 right-hand home row (infrequent)",
  },
  {
    lhs = "<leader>ml",
    rhs = function()
      require("coach").open_ledger()
    end,
    mode = "n",
    desc = "Coach: mistake Ledger & blind spots",
    layer_hint = "L0 right-hand home row (periodic review)",
  },
  {
    lhs = "<leader>mw",
    rhs = function()
      require("coach").weekly_review()
    end,
    mode = "n",
    desc = "Coach: Weekly self-review",
    layer_hint = "L0 left-hand top row (weekly)",
  },
  {
    lhs = "<leader>mz",
    rhs = function()
      require("coach").toggle_quiet()
    end,
    mode = "n",
    desc = "Coach: toggle Quiet / focus mode",
    layer_hint = "L0 far left-bottom pinky (rare toggle)",
  },
  {
    lhs = "<leader>ms",
    rhs = function()
      require("coach").sync_tutor()
    end,
    mode = "n",
    desc = "Coach: Sync with Study Studio (Phase 4)",
    layer_hint = "L0 left-hand home row (sync)",
  },
  {
    lhs = "<leader>aE",
    rhs = function()
      require("coach").escape_hatch_explain()
    end,
    mode = { "n", "v" },
    desc = "AI: Direct Explain/Fix (logged work-mode escape hatch)",
    layer_hint = "L0 shifted E (intentional friction, work mode)",
  },
}

M.float_actions = {
  { surface = "Socratic Card (<leader>mc)", keys = "[a] answer (Laya/rubric) | [n] next hint | [!] L5 (work) | [r] diff apply (L5) | [d] doc | [k] capture | [x] dismiss | [q] close" },
  { surface = "Study Guard (<leader>ae / <leader>aw)", keys = "[n] next Coach hint | [a] continue to AI (logs bypassed_ladder) | [d] doc | [q] close" },
  { surface = "Diff Coach (<leader>md)", keys = "<CR> jump to line | [n] hint | ]/[ next/prev hunk | [d] doc | [s] queue Phase 4 handoff | [x] dismiss | [q] close" },
  { surface = "Mistake Ledger (<leader>ml)", keys = "[d] open top rule doc | [q] close" },
}

function M.apply()
  for _, row in ipairs(M.bindings) do
    vim.keymap.set(row.mode or "n", row.lhs, row.rhs, {
      silent = true,
      desc = row.desc,
    })
  end
end

function M.format_lines()
  local lines = {
    "# Coach Keymaps (Keebio FoldKB layout)",
    "",
    "## Global Bindings (Reserved Slots)",
    "",
    "| Binding | Mode | Description | Reachability Hint |",
    "|---------|------|-------------|-------------------|",
  }
  for _, row in ipairs(M.bindings) do
    local mode_str = type(row.mode) == "table" and table.concat(row.mode, ",") or (row.mode or "n")
    table.insert(
      lines,
      string.format("| `%s` | `%s` | %s | %s |", row.lhs, mode_str, row.desc, row.layer_hint or "")
    )
  end

  vim.list_extend(lines, {
    "",
    "## In-Float Actions (Single-Key, Buffer-Local)",
    "",
    "| Surface | Keys |",
    "|---------|------|",
  })
  for _, row in ipairs(M.float_actions) do
    table.insert(lines, string.format("| %s | %s |", row.surface, row.keys))
  end

  table.insert(lines, "")
  table.insert(lines, "_Edit `lua/coach/keymaps.lua` to remap any binding in one line._")
  return lines
end

function M.show_keys()
  local lines = M.format_lines()
  if #vim.api.nvim_list_uis() == 0 then
    print(table.concat(lines, "\n"))
    return
  end
  local ok, ui_helpers = pcall(require, "utils.ui-helpers")
  if ok and ui_helpers.create_floating_window then
    ui_helpers.create_floating_window(lines, {
      title = " Coach Keymaps ",
      footer = " q close ",
      filetype = "markdown",
      modifiable = false,
      width_ratio = 0.78,
      height_ratio = 0.65,
    })
  else
    vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "Coach Keymaps" })
  end
end

pcall(vim.api.nvim_create_user_command, "CoachKeys", function()
  M.show_keys()
end, { desc = "Show Coach keybind table" })

return M
