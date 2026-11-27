-- coach/ui.lua
-- Whisper-mode UI for the C# Coach:
--   * Dedicated `coach` diagnostic namespace (HINT severity only, zero popups/toasts on save)
--   * Lualine badge component (`💡N`, pulse-throttled to max 1 pulse / 5 min)
--   * Interactive Socratic Card float (`<leader>mc`) with [a] [n] [d] [k] [x] [q]
--   * Mistake Ledger float (`<leader>ml`)

local M = {}

local rules = require("coach.rules")
local ladder = require("coach.ladder")
local ledger = require("coach.ledger")
local ui_helpers = require("utils.ui-helpers")

M.ns = vim.api.nvim_create_namespace("coach")

local card_buf_mgr = ui_helpers.create_buffer_manager("CoachCard")
local card_win_mgr = ui_helpers.create_window_manager(card_buf_mgr)

local ledger_buf_mgr = ui_helpers.create_buffer_manager("CoachLedger")
local ledger_win_mgr = ui_helpers.create_window_manager(ledger_buf_mgr)

local badge_state = {
  counts = {}, -- [bufnr] = N
  pulsed_until = 0,
}

-- ==================== PASSIVE WHISPER SURFACE (L0) ====================

local function repaint_lualine()
  pcall(function()
    if package.loaded.lualine then
      require("lualine").refresh({ place = { "statusline" } })
    end
  end)
end

--- Publish HINT-severity diagnostics ONLY (never opens floats or toasts).
function M.publish_hints(bufnr, episodes)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  local diags = {}
  for _, ep in ipairs(episodes or {}) do
    local rule = rules.get(ep.rule_id)
    local msg = (rule and rule.levels[0]) or ep.message or ep.rule_id
    local prefix = ep.blind_spot_match and "★ " or ""
    table.insert(diags, {
      bufnr = bufnr,
      lnum = ep.lnum or 0,
      col = ep.col or 0,
      end_lnum = ep.end_lnum or ep.lnum or 0,
      end_col = ep.end_col or ep.col or 0,
      severity = vim.diagnostic.severity.HINT,
      source = "coach",
      code = ep.rule_id,
      message = string.format("%sCoach [%s]: %s", prefix, ep.rule_id, msg),
    })
  end

  vim.diagnostic.set(M.ns, bufnr, diags, {})

  local prev = badge_state.counts[bufnr] or 0
  badge_state.counts[bufnr] = #diags
  if #diags > prev and ladder.can_pulse_badge() then
    badge_state.pulsed_until = os.time() + 10
  end
  repaint_lualine()
end

function M.clear_hints(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.diagnostic.reset(M.ns, bufnr)
    badge_state.counts[bufnr] = 0
  end
  repaint_lualine()
end

-- ==================== LUALINE BADGE ====================

function M.lualine_cond()
  if ladder.is_quiet() then
    return false
  end
  local bufnr = vim.api.nvim_get_current_buf()
  return (badge_state.counts[bufnr] or 0) > 0
end

function M.lualine_badge()
  if ladder.is_quiet() then
    return ""
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local count = badge_state.counts[bufnr] or 0
  if count <= 0 then
    return ""
  end
  return string.format("💡%d", count)
end

-- ==================== SOCRATIC CARD FLOAT (<leader>mc) ====================

local function render_card(ep, extra_notice)
  local rule = rules.get(ep.rule_id)
  if not rule then
    vim.notify("Coach: unknown rule " .. tostring(ep.rule_id), vim.log.levels.WARN)
    return
  end

  local lvl = math.max(1, math.min(ep.level or 1, 3))
  local mode = ep.mode or ladder.get_mode()
  local max_label = (mode == "study") and "3 (study cap)" or "5"
  local blind_badge = ep.blind_spot_match and " · ★ Blind Spot" or ""

  local title = string.format(" Coach [%s · L%d/%s · %s%s] ", rule.id, lvl, max_label, rule.habit, blind_badge)

  local lines = {
    string.format("# %s — %s", rule.id, rule.title),
    "",
    string.format(
      "**Mode:** `%s` | **Level:** `L%d` | **Line:** `%d`%s",
      mode,
      lvl,
      (ep.lnum or 0) + 1,
      ep.blind_spot_match and " | **★ Active Blind Spot**" or ""
    ),
    "",
    "---",
    "",
  }

  local body = rule.levels[lvl] or rule.levels[1] or ""
  for _, l in ipairs(vim.split(body, "\n")) do
    table.insert(lines, l)
  end

  if lvl >= 3 then
    vim.list_extend(lines, {
      "",
      string.format("**Official Doc:** [%s](%s)", rule.doc_title or rule.id, rule.doc_url),
    })
    if rule.curriculum_ref then
      table.insert(
        lines,
        string.format(
          "**Curriculum:** Book %d Ch %d — %s",
          rule.curriculum_ref.book,
          rule.curriculum_ref.chapter,
          rule.curriculum_ref.topic
        )
      )
    end
  end

  if extra_notice and extra_notice ~= "" then
    vim.list_extend(lines, { "", "---", "" })
    for _, l in ipairs(vim.split(extra_notice, "\n")) do
      table.insert(lines, l)
    end
  end

  vim.list_extend(lines, {
    "",
    "---",
    "**Keys:** `[a]` Answer | `[n]` Next hint | `[d]` Open doc | `[k]` Capture concept | `[x]` Dismiss | `[q]` Close",
  })

  local buf = card_buf_mgr.get()
  vim.bo[buf].modifiable = true
  card_buf_mgr.set_lines(lines)
  card_buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false

  card_win_mgr.show({
    title = title,
    footer = " [a] answer | [n] next | [d] doc | [k] capture | [x] dismiss | [q] close ",
    extra_keymaps = {
      {
        key = "a",
        desc = "Self-explain mechanism",
        action = function()
          vim.ui.input({ prompt = "Explain the mechanism (1-2 sentences): " }, function(answer)
            if not answer or vim.trim(answer) == "" then
              return
            end
            local rubric = rule.mechanism_rubric or "Verify against the official Microsoft Learn doc."
            vim.ui.select(
              { "Yes — matched mechanism", "No — guessed / missed" },
              { prompt = "Canonical mechanism: " .. rubric .. " | Did your answer match?" },
              function(choice)
                if not choice then
                  return
                end
                local passed = choice:sub(1, 3) == "Yes"
                ladder.record_self_explanation(ep, passed)
                if passed then
                  render_card(ep, "**Verified:** Mechanism explained. Edit the buffer and save — Coach will auto-verify the fix.")
                else
                  render_card(
                    ep,
                    "**Verify, don't guess:** "
                      .. rubric
                      .. "\nPress `[d]` for official Microsoft Learn docs or `[n]` for the next hint."
                  )
                end
              end
            )
          end)
        end,
      },
      {
        key = "n",
        desc = "Next hint level",
        action = function()
          local next_lvl = (ep.level or 1) + 1
          if next_lvl <= 3 then
            ladder.escalate(ep, next_lvl)
            render_card(ep)
            return
          end

          -- Level 4+ boundary: study mode refuses; work mode requires confirmation
          local status, msg = ladder.escalate(ep, next_lvl, { record_ledger = false })
          if status == "refused_study_mode" then
            render_card(ep, "**Blocked (Study Mode):** " .. msg)
            return
          end
          render_card(
            ep,
            "**Work Mode Escalation:** Static hints end at L3. Use `[d]` to read the official Microsoft Learn doc, or `<leader>aE` (logged work-mode escape hatch) if you need a direct AI fix right now."
          )
        end,
      },
      {
        key = "d",
        desc = "Open Microsoft Learn doc",
        action = function()
          if rule.doc_url and rule.doc_url ~= "" then
            vim.ui.open(rule.doc_url)
          end
        end,
      },
      {
        key = "k",
        desc = "Capture concept to ledger",
        action = function()
          pcall(ledger.record, {
            mode = ep.mode or ladder.get_mode(),
            event_type = "concept_captured",
            rule_id = ep.rule_id,
            habit_category = ep.habit_category,
            curriculum_ref = ep.curriculum_ref,
            blind_spot_match = ep.blind_spot_match,
            level = ep.level,
            max_level_viewed = ep.max_level_viewed,
            project_root = ep.project_root,
          })
          render_card(ep, string.format("**Captured:** `%s` logged to local concept ledger.", rule.id))
        end,
      },
      {
        key = "x",
        desc = "Dismiss and memorize",
        action = function()
          vim.ui.select(
            {
              "1: This occurrence only",
              "2: This rule in this repo (.coach-ignore.json)",
              "3: Mute rule globally for 30 days",
            },
            { prompt = "Dismiss scope for " .. rule.id .. ":" },
            function(scope_choice)
              if not scope_choice then
                return
              end
              local scope = "occurrence"
              if scope_choice:sub(1, 1) == "2" then
                scope = "repo"
              elseif scope_choice:sub(1, 1) == "3" then
                scope = "global_30d"
              end
              vim.ui.select(
                { "f: False positive", "k: Already know this" },
                { prompt = "Reason:" },
                function(reason_choice)
                  if not reason_choice then
                    return
                  end
                  local reason = (reason_choice:sub(1, 1) == "f") and "fp" or "known"
                  ladder.dismiss(ep, scope, reason)
                  card_win_mgr.close()
                  M.publish_hints(ep.bufnr, ladder.get_episodes(ep.bufnr))
                end
              )
            end
          )
        end,
      },
    },
  })
end

function M.open_card(ep)
  if not ep then
    vim.notify("Coach: no active hint in this buffer.", vim.log.levels.INFO)
    return
  end
  if (ep.level or 0) < 1 then
    ladder.escalate(ep, 1)
  end
  render_card(ep)
end

-- ==================== MISTAKE LEDGER FLOAT (<leader>ml) ====================

function M.open_ledger()
  local summary = ledger.get_summary(true)
  local t = summary.totals

  local lines = {
    "# Coach Mistake Ledger & Blind-Spot Radar",
    "",
    string.format(
      "**Mode:** `%s` | **Quiet:** `%s` | **Log:** `%s`",
      ladder.get_mode(),
      ladder.is_quiet() and "on" or "off",
      ledger.get_path()
    ),
    "",
    "## Rolling 7-Day Summary",
    "",
    string.format("- **Proactive nudges:** %d (30d: %d)", t.nudges_7d, t.nudges_30d),
    string.format(
      "- **Self-solved (L0–L3):** %d | **Guided (L4):** %d | **Needed answer (L5/bypass):** %d (**%d%% self-solve**)",
      t.resolved_self_7d,
      t.resolved_guided_7d,
      t.needed_answer_7d,
      t.self_solve_pct_7d
    ),
    string.format("- **False-positive dismissals:** %d | **Escape-hatch bypasses:** %d", t.dismissed_fp_7d, t.bypasses_7d),
    "",
    "## Recurring Rules",
    "",
  }

  local top_rule_url = nil
  if #summary.ranked == 0 then
    table.insert(lines, "_No events recorded yet. Save a `.cs` file to begin local tracking._")
  else
    table.insert(lines, "| Rule | Habit | 7d | 30d | Self-Solve | Blind Spot |")
    table.insert(lines, "|------|-------|---:|----:|-----------:|:----------:|")
    for idx, r in ipairs(summary.ranked) do
      if idx == 1 then
        local rule_obj = rules.get(r.rule_id)
        top_rule_url = rule_obj and rule_obj.doc_url or nil
      end
      table.insert(
        lines,
        string.format(
          "| `%s` | %s | %d | %d | %s | %s |",
          r.rule_id,
          r.habit_category,
          r.count_7d,
          r.count_30d,
          r.self_solve_pct and (tostring(r.self_solve_pct) .. "%") or "—",
          r.blind_spot and "★" or ""
        )
      )
    end
  end

  vim.list_extend(lines, {
    "",
    "---",
    "**Keys:** `[d]` Open top rule doc | `[q]` Close",
  })

  local buf = ledger_buf_mgr.get()
  vim.bo[buf].modifiable = true
  ledger_buf_mgr.set_lines(lines)
  ledger_buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false

  local extra = {}
  if top_rule_url then
    table.insert(extra, {
      key = "d",
      desc = "Open top rule Microsoft Learn doc",
      action = function()
        vim.ui.open(top_rule_url)
      end,
    })
  end

  ledger_win_mgr.show({
    title = " Coach Ledger ",
    footer = top_rule_url and " [d] top rule doc | [q] close " or " [q] close ",
    extra_keymaps = extra,
  })
end

return M
