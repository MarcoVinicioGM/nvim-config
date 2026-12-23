-- coach/keymaps.lua
-- Single authoritative keybind table for the C# Coach and Mentor specs.
--
-- Physical keyboard constraints (Keebio FoldKB — split ortholinear 60%):
--   5 rows x 7 cols per half + 5-key outer left macro column + MO(1) layer 1.
--   Because the owner's custom layer-1 programming map is hand-tuned and not
--   checked in here, ALL coach bindings follow defensive ergonomic rules:
--     1. Strictly <leader>-prefixed, lowercase, two-keystroke, zero Shift/Ctrl
--        chords (the single exception is <leader>aE, intentionally shifted as
--        an optional legacy alias on the logged work-mode escape hatch).
--     2. Strictly inside unused lowercase <leader>m* slots (mc, md, mk, ml,
--        mw, mz, ms) + <leader>aE. Never shadows existing <leader>a*, c*, t*,
--        o*, h*, v*, q, fk, or mentor's mI/mq/mr/me/mi/mo/mR bindings.
--     3. In-window actions use single letters inside the single reusable Coach
--        window only — zero new global keymaps. In review, j/p cycle hunks so
--        k stays capture; ]/[ remain as bracket aliases.
--     4. Editing any binding later when layer-1 is mapped is a 1-line edit in
--        M.bindings / M.mentor_bindings / M.*_actions below. Run :CoachKeys
--        anytime to inspect the full single-owner table.

local M = {}

M.group_specs = {
  { "<leader>a", group = "AI" },
  { "<leader>m", group = "Mentor / Coach" },
  { "<leader>c", group = "C#" },
  { "<leader>h", group = "Harpoon" },
  { "<leader>v", group = "View/Buffer" },
  { "<leader>t", group = "Tests" },
  { "<leader>o", group = "Tasks" },
  { "<leader>R", group = "HTTP" },
  { "<leader>D", group = "Database" },
}

-- Global Coach bindings (owned exclusively by coach/keymaps.lua via M.apply()).
M.bindings = {
  {
    lhs = "<leader>mc",
    rhs = function()
      require("coach").open_card_at_cursor()
    end,
    mode = "n",
    owner = "coach",
    desc = "Coach: open Card or practice exercise at cursor (L1-L5)",
    layer_hint = "L0 left-hand bottom cluster (frequent)",
  },
  {
    lhs = "<leader>md",
    rhs = function()
      require("coach").diff_coach()
    end,
    mode = "n",
    owner = "coach",
    desc = "Coach: staged C# Diff review",
    layer_hint = "L0 left-hand home row (commit-time)",
  },
  {
    lhs = "<leader>mk",
    rhs = function()
      require("coach").capture_concept()
    end,
    mode = { "n", "v" },
    owner = "coach",
    desc = "Coach: capture Concept to local inbox",
    layer_hint = "L0 right-hand home row (infrequent)",
  },
  {
    lhs = "<leader>ml",
    rhs = function()
      require("coach").open_ledger()
    end,
    mode = "n",
    owner = "coach",
    desc = "Coach: mistake Ledger & blind spots",
    layer_hint = "L0 right-hand home row (periodic review)",
  },
  {
    lhs = "<leader>mw",
    rhs = function()
      require("coach").weekly_review()
    end,
    mode = "n",
    owner = "coach",
    desc = "Coach: Weekly self-review",
    layer_hint = "L0 left-hand top row (weekly)",
  },
  {
    lhs = "<leader>mz",
    rhs = function()
      require("coach").toggle_quiet()
    end,
    mode = "n",
    owner = "coach",
    desc = "Coach: toggle Quiet / focus mode",
    layer_hint = "L0 far left-bottom pinky (rare toggle)",
  },
  {
    lhs = "<leader>ms",
    rhs = function()
      require("coach").sync_tutor()
    end,
    mode = "n",
    owner = "coach",
    desc = "Coach: Sync with Study Studio",
    layer_hint = "L0 left-hand home row (sync)",
  },
  {
    lhs = "<leader>aE",
    rhs = function()
      require("coach").escape_hatch_explain()
    end,
    mode = { "n", "v" },
    owner = "coach",
    legacy = true,
    desc = "AI: Direct Explain/Fix (logged work-mode escape hatch, legacy alias)",
    layer_hint = "L0 shifted E (optional legacy alias, work mode)",
  },
}

-- Global Mentor bindings consumed by `lua/plugins/mentor.lua` (zero double registration).
M.mentor_bindings = {
  {
    lhs = "<leader>mI",
    rhs = function()
      require("mentor-rag").index_textbooks()
    end,
    mode = "n",
    owner = "mentor",
    desc = "Mentor: build Index",
    layer_hint = "Preserved uppercase mentor slot",
  },
  {
    lhs = "<leader>mq",
    rhs = function()
      require("mentor-rag").ask_question()
    end,
    mode = "n",
    owner = "mentor",
    desc = "Mentor: ask Question (retrieval inside)",
    layer_hint = "Preserved mentor slot",
  },
  {
    lhs = "<leader>mr",
    rhs = function()
      require("mentor-rag").review_buffer()
    end,
    mode = { "n", "v" },
    owner = "mentor",
    desc = "Mentor: Review buffer",
    layer_hint = "Preserved mentor slot",
  },
  {
    lhs = "<leader>me",
    rhs = function()
      require("mentor-rag").explain_diagnostics()
    end,
    mode = "n",
    owner = "mentor",
    desc = "Mentor: Explain diagnostics",
    layer_hint = "Preserved mentor slot",
  },
  {
    lhs = "<leader>mi",
    rhs = function()
      require("mentor-rag").index_info()
    end,
    mode = "n",
    owner = "mentor",
    desc = "Mentor: index info (rebuild inside)",
    layer_hint = "Preserved mentor slot",
  },
  {
    lhs = "<leader>mo",
    rhs = function()
      require("mentor-rag").toggle_window()
    end,
    mode = "n",
    owner = "mentor",
    desc = "Mentor: reOpen window",
    layer_hint = "Preserved mentor slot",
  },
  {
    lhs = "<leader>mR",
    rhs = function()
      require("mentor-rag").show_retrieved()
    end,
    mode = "n",
    owner = "mentor",
    desc = "Mentor: Retrieved chunks",
    layer_hint = "Preserved uppercase mentor slot",
  },
}

-- Authoritative buffer-local actions for the single reusable Coach window.
-- Consumed directly by `coach/ui.lua`, `coach/diff_coach.lua`, and `:CoachKeys`.
M.card_actions = {
  { key = "a", label = "[a] Answer/predict", footer = "[a] answer", desc = "Commit private prediction/mechanism or self-explain" },
  { key = "v", label = "[v] Record check", footer = "[v] check", desc = "Record observed check (test/debugger/docs/self-report)" },
  { key = "c", label = "[c] Change one thing", footer = "[c] next case", desc = "Advance to next variation after committing prediction" },
  { key = "n", label = "[n] Next hint", footer = "[n] next", desc = "Advance hint level (asks to skip at L1 without prediction)" },
  { key = "f", label = "[f] Reveal L5", footer = "[f] L5", desc = "Logged work L5 shortcut (confirm; work mode only)" },
  { key = "!", label = "[!] Reveal L5", footer = "[!] L5", desc = "Legacy alias for logged work L5 shortcut (confirm)", legacy = true, alias_of = "f" },
  { key = "r", label = "[r] Diff apply", footer = "[r] apply", desc = "Preview unified diff apply (L5 work mode only)" },
  { key = "d", label = "[d] Doc", footer = "[d] doc", desc = "Open checked Microsoft Learn reference (marks assisted)" },
  { key = "k", label = "[k] Capture", footer = "[k] capture", desc = "Capture concept to local inbox" },
  { key = "x", label = "[x] Dismiss", footer = "[x] dismiss", desc = "Dismiss occurrence, repo, or 30-day global mute" },
  { key = "q", label = "[q] Close", footer = "[q] close", desc = "Close Coach window and restore focus" },
  { key = "<Esc>", label = "<Esc> Close", footer = "<Esc> close", desc = "Close Coach window and restore focus", legacy = true, alias_of = "q" },
}

-- Staged review actions in the single reusable Coach window.
-- Uses `j` next / `p` previous so `k` never collides with capture; retains `]`/`[` aliases.
M.review_actions = {
  { key = "<CR>", label = "<CR> Open staged/file", footer = "<CR> open", desc = "Jump to line if index matches worktree, else open read-only staged view" },
  { key = "a", label = "[a] Answer/predict", footer = "[a] answer", desc = "Commit private prediction for this staged hunk" },
  { key = "v", label = "[v] Record check", footer = "[v] check", desc = "Record observed check for this staged hunk" },
  { key = "n", label = "[n] Next hint", footer = "[n] next", desc = "Advance hint level via shared episode (L1-L3; L2 logged)" },
  { key = "j", label = "[j] Next hunk", footer = "[j] next hunk", desc = "Show next staged hunk" },
  { key = "p", label = "[p] Prev hunk", footer = "[p] prev hunk", desc = "Show previous staged hunk" },
  { key = "]", label = "[]] Next hunk", footer = "[]] next", desc = "Legacy alias for next staged hunk", legacy = true, alias_of = "j" },
  { key = "[", label = "[[] Prev hunk", footer = "[[] prev", desc = "Legacy alias for previous staged hunk", legacy = true, alias_of = "p" },
  { key = "d", label = "[d] Doc", footer = "[d] doc", desc = "Open checked Microsoft Learn reference (marks assisted)" },
  { key = "k", label = "[k] Capture", footer = "[k] capture", desc = "Capture concept to local inbox (no collision with j/p)" },
  { key = "s", label = "[s] Handoff", footer = "[s] handoff", desc = "Send metadata-only staged summary handoff to Study Studio" },
  { key = "x", label = "[x] Dismiss", footer = "[x] dismiss", desc = "Dismiss current hunk via shared episode" },
  { key = "q", label = "[q] Close", footer = "[q] close", desc = "Close Coach window and restore focus" },
  { key = "<Esc>", label = "<Esc> Close", footer = "<Esc> close", desc = "Close Coach window and restore focus", legacy = true, alias_of = "q" },
}

M.ledger_actions = {
  { key = "d", label = "[d] Top rule doc", footer = "[d] top rule doc", desc = "Open top rule Microsoft Learn doc" },
  { key = "q", label = "[q] Close", footer = "[q] close", desc = "Close Coach window and restore focus" },
  { key = "<Esc>", label = "<Esc> Close", footer = "<Esc> close", desc = "Close Coach window and restore focus", legacy = true, alias_of = "q" },
}

M.mentor_actions = {
  { key = "b", label = "[b] Rebuild index", footer = "[b] rebuild", desc = "Lowercase action inside mi view to rebuild TF-IDF index" },
  { key = "r", label = "[r] Retrieve chunks", footer = "[r] retrieve", desc = "Lowercase action inside mq view to show retrieved chunks" },
  { key = "q", label = "[q] Close", footer = "[q] close", desc = "Close Coach window and restore focus" },
  { key = "<Esc>", label = "<Esc> Close", footer = "<Esc> close", desc = "Close Coach window and restore focus", legacy = true, alias_of = "q" },
}

M.keys_actions = {
  { key = "q", label = "[q] Close", footer = "[q] close", desc = "Close Coach window and restore focus" },
  { key = "<Esc>", label = "<Esc> Close", footer = "<Esc> close", desc = "Close Coach window and restore focus", legacy = true, alias_of = "q" },
}

local SURFACE_TABLES = {
  card = M.card_actions,
  review = M.review_actions,
  ledger = M.ledger_actions,
  mentor = M.mentor_actions,
  keys = M.keys_actions,
}

local ACTION_INDEX = {}
for surface, tbl in pairs(SURFACE_TABLES) do
  local by_key = {}
  for _, row in ipairs(tbl) do
    by_key[row.key] = row
  end
  ACTION_INDEX[surface] = by_key
end

function M.surface_actions(surface)
  return SURFACE_TABLES[surface] or {}
end

function M.surface_action(surface, key)
  local idx = ACTION_INDEX[surface]
  return idx and idx[key] or nil
end

function M.card_action(key)
  return M.surface_action("card", key)
end

function M.review_action(key)
  return M.surface_action("review", key)
end

function M.ledger_action(key)
  return M.surface_action("ledger", key)
end

--- Build buffer-local keymap specs directly from the authoritative action table for `surface`.
--- Aliases automatically resolve to their canonical handler when not overridden explicitly.
--- `handlers` maps key -> function.
function M.build_local_keymaps(surface, handlers, opts)
  opts = opts or {}
  handlers = handlers or {}
  local tbl = SURFACE_TABLES[surface] or {}
  local out = {}
  for _, row in ipairs(tbl) do
    local fn = handlers[row.key]
    if fn == nil and row.alias_of then
      fn = handlers[row.alias_of]
    end
    local allowed = true
    if opts.include_keys ~= nil then
      allowed = opts.include_keys[row.key] == true
        or (row.alias_of ~= nil and opts.include_keys[row.alias_of] == true)
    end
    if type(fn) == "function" and allowed then
      table.insert(out, {
        key = row.key,
        mode = row.mode or "n",
        desc = row.desc,
        action = fn,
        legacy = row.legacy == true,
        alias_of = row.alias_of,
      })
    end
  end
  return out
end

--- Convert `M.bindings` or `M.mentor_bindings` into lazy.nvim `keys` spec rows.
function M.lazy_keys(group)
  local src = (group == "mentor") and M.mentor_bindings or M.bindings
  local out = {}
  for _, row in ipairs(src) do
    local entry = {
      row.lhs,
      row.rhs,
      desc = row.desc,
    }
    if row.mode and row.mode ~= "n" then
      entry.mode = row.mode
    end
    table.insert(out, entry)
  end
  return out
end

--- Return which-key group header specs ONLY (zero duplicate mappings registered).
function M.wk_specs()
  local out = {}
  for _, row in ipairs(M.group_specs) do
    table.insert(out, { row[1], group = row.group })
  end
  return out
end

M.float_actions = {
  { surface = "Coach Card (<leader>mc)", keys = "[a] answer/predict | [v] record check | [c] change one thing | [n] next hint | [f]/[!] L5 work escape (confirm) | [r] diff apply (L5) | [d] doc | [k] capture | [x] dismiss | [q] close" },
  { surface = "Diff Review (<leader>md)", keys = "<CR> open staged/file | [a] answer/predict | [v] record check | [n] next hint (L2 logged) | [j]/[p] (aliases ]/[) next/prev hunk | [d] doc | [k] capture | [s] Study Studio handoff | [x] dismiss | [q] close" },
  { surface = "Mistake Ledger (<leader>ml)", keys = "[d] open top rule doc | [q] close" },
  { surface = "Mentor (<leader>mi / <leader>mq)", keys = "[b] rebuild index (inside mi) | [r] retrieve chunks (inside mq) | [q] close" },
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
    "# Coach Keymaps (Keebio FoldKB layout — single owner)",
    "",
    "## Global Coach Bindings (Owner: `lua/coach/keymaps.lua`)",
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
    "## Global Mentor Bindings (Consumed by `lua/plugins/mentor.lua`)",
    "",
    "| Binding | Mode | Description | Reachability Hint |",
    "|---------|------|-------------|-------------------|",
  })
  for _, row in ipairs(M.mentor_bindings) do
    local mode_str = type(row.mode) == "table" and table.concat(row.mode, ",") or (row.mode or "n")
    table.insert(
      lines,
      string.format("| `%s` | `%s` | %s | %s |", row.lhs, mode_str, row.desc, row.layer_hint or "")
    )
  end

  vim.list_extend(lines, {
    "",
    "## In-Window Actions (Single Reusable Coach Window, Buffer-Local)",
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
  local loaded_ui = package.loaded["coach.ui"]
  if not loaded_ui then
    local ok_ui, ui_mod = pcall(require, "coach.ui")
    if ok_ui then
      loaded_ui = ui_mod
    end
  end
  if loaded_ui and type(loaded_ui.show_view) == "function" then
    loaded_ui.show_view({
      surface = "keys",
      title = " Coach Keymaps ",
      footer = " [q] close ",
      filetype = "markdown",
      lines = lines,
      handlers = {
        q = function()
          loaded_ui.close_window("user_closed")
        end,
      },
    })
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
