-- coach/ui.lua
-- Whisper-mode UI for the C# Coach:
--   * Dedicated `coach` diagnostic namespace (HINT severity only, zero popups/toasts on save)
--   * Lualine badge component (`💡N`, pulse-throttled to max 1 pulse / 5 min)
--   * Interactive Socratic Card float (`<leader>mc`) across L1-L5 with [a] [n] [!] [d] [k] [r] [x] [q]
--   * Study-mode Socratic Guard card (`open_guard_card`) for <leader>ae / <leader>aw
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

-- ==================== HELPERS ====================

local function extract_episode_snippet(ep)
  local bufnr = ep and ep.bufnr
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return ep and ep.message or ""
  end
  local total = vim.api.nvim_buf_line_count(bufnr)
  local start_l = math.max(0, (ep.lnum or 0) - 8)
  local end_l = math.min(total, (ep.end_lnum or ep.lnum or 0) + 12)
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_l, end_l, false)
  return table.concat(lines, "\n")
end

-- ==================== SOCRATIC CARD FLOAT (<leader>mc) ====================

local render_card

local function run_tier3_escalation(ep, target_level)
  local snippet = extract_episode_snippet(ep)
  render_card(ep, string.format("_Requesting L%d (%s) via OpenRouter `flash` (or 30-day cache)…_", target_level, target_level == 4 and "guided skeleton" or "worked answer"))

  ladder.fetch_escalation(ep, target_level, snippet, {
    on_delta = function(_, full_text)
      if target_level == 4 then
        ep.l4_text = full_text
      else
        ep.l5_text = full_text
      end
      render_card(ep, "_Streaming…_")
    end,
  }, function(res, err_code, err_msg)
    if not res then
      if err_code == "refused_study_mode" then
        render_card(ep, "**Blocked (Study Mode):** " .. tostring(err_msg))
      elseif err_code == "budget_blocked" then
        render_card(ep, "**Budget Cap Reached:** " .. tostring(err_msg))
      else
        render_card(ep, "**Escalation Error:** " .. tostring(err_msg or err_code))
      end
      return
    end
    local tag = res.cached and "_Served from 30-day local cache ($0)._"
      or string.format("_Generated via OpenRouter (`flash`, $%.5f) & cached for 30 days._", res.cost_usd or 0)
    render_card(ep, tag)
  end)
end

render_card = function(ep, extra_notice)
  local rule = rules.get(ep.rule_id)
  if not rule then
    vim.notify("Coach: unknown rule " .. tostring(ep.rule_id), vim.log.levels.WARN)
    return
  end

  local lvl = math.max(1, math.min(ep.level or 1, 5))
  local mode = ep.mode or ladder.get_mode()
  local max_label = (mode == "study") and (rule.allow_skeleton and "4 (study skeleton)" or "3 (study cap)") or "5"
  local blind_badge = ep.blind_spot_match and " · ★ Blind Spot" or ""

  local title = string.format(" Coach [%s · L%d/%s · %s%s] ", rule.id, lvl, max_label, rule.habit, blind_badge)

  local lines = {
    string.format("# %s — %s", rule.id, rule.title),
    "",
    string.format(
      "**Mode:** `%s` | **Level:** `L%d` | **Max Viewed:** `L%d` | **Line:** `%d`%s",
      mode,
      lvl,
      ep.max_level_viewed or lvl,
      (ep.lnum or 0) + 1,
      ep.blind_spot_match and " | **★ Active Blind Spot**" or ""
    ),
    "",
    "---",
    "",
  }

  local body
  if lvl == 4 then
    body = ep.l4_text or rule.levels[3] or ""
  elseif lvl == 5 then
    body = ep.l5_text or ep.l4_text or rule.levels[3] or ""
  else
    body = rule.levels[lvl] or rule.levels[1] or ""
  end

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

  if lvl == 4 then
    table.insert(lines, "")
    if mode == "study" then
      table.insert(lines, "_Study mode: L5 full code answer is disabled (`SOUL.md`)._")
    else
      table.insert(lines, "_Next step `[!]` reveals full L5 worked answer (logged)._")
    end
  end

  if extra_notice and extra_notice ~= "" then
    vim.list_extend(lines, { "", "---", "" })
    for _, l in ipairs(vim.split(extra_notice, "\n")) do
      table.insert(lines, l)
    end
  end

  local key_hints = { "[a] Answer", "[n] Next hint" }
  if lvl == 4 and mode == "work" then
    table.insert(key_hints, "[!] Reveal L5")
  end
  if lvl == 5 and ep.l5_text then
    table.insert(key_hints, "[r] Diff apply")
  end
  vim.list_extend(key_hints, { "[d] Doc", "[k] Capture", "[x] Dismiss", "[q] Close" })

  vim.list_extend(lines, {
    "",
    "---",
    "**Keys:** " .. table.concat(key_hints, " | "),
  })

  local buf = card_buf_mgr.get()
  vim.bo[buf].modifiable = true
  card_buf_mgr.set_lines(lines)
  card_buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false

  local extra_keymaps = {
    {
      key = "a",
      desc = "Self-explain mechanism",
      action = function()
        vim.ui.input({ prompt = "Explain the mechanism (1-2 sentences): " }, function(answer)
          if not answer or vim.trim(answer) == "" then
            return
          end
          render_card(ep, "_Checking explanation…_")
          ladder.grade_explanation(ep, answer, function(res)
            if res.source == "laya" and res.verdict then
              local lat = res.latency_ms and string.format(" (Laya %.0fms)", res.latency_ms) or ""
              if res.verdict == "got_it" then
                render_card(
                  ep,
                  string.format(
                    "**Verified%s:** Mechanism nailed. Edit the buffer and save — Coach will auto-verify the fix.",
                    lat
                  )
                )
              elseif res.verdict == "partial" then
                render_card(
                  ep,
                  string.format(
                    "**Partial%s:** You have part of the mechanism, not the full CLR cause. Verify with `[d]` official doc or refine your explanation with `[a]` (L5 stays gated until verified).",
                    lat
                  )
                )
              else
                render_card(
                  ep,
                  string.format(
                    "**Verify, don't guess%s:** That reads like speculation. Check `[d]` Microsoft Learn docs or inspect in the debugger (`<leader>td`) before advancing.",
                    lat
                  )
                )
              end
              return
            end

            -- Offline fallback: honest self-grade against canonical rubric
            local rubric = res.rubric or rule.mechanism_rubric or "Verify against the official Microsoft Learn doc."
            vim.ui.select(
              { "Yes — matched mechanism", "No — guessed / missed" },
              { prompt = "Canonical mechanism: " .. rubric .. " | Did your answer match?" },
              function(choice)
                if not choice then
                  return
                end
                local passed = choice:sub(1, 3) == "Yes"
                ladder.record_self_explanation(ep, passed, "none")
                if passed then
                  render_card(
                    ep,
                    "**Verified:** Mechanism explained. Edit the buffer and save — Coach will auto-verify the fix."
                  )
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
        end)
      end,
    },
    {
      key = "n",
      desc = "Next hint level",
      action = function()
        local cur_lvl = ep.level or 1
        local next_lvl = cur_lvl + 1
        if next_lvl <= 3 then
          ladder.escalate(ep, next_lvl)
          render_card(ep)
          return
        end

        if next_lvl == 4 then
          local policy, policy_msg = ladder.check_escalation_policy(ep, 4)
          if policy == "refused_study_mode" then
            render_card(ep, "**Blocked (Study Mode):** " .. policy_msg)
            return
          end
          local prompt_txt = (ep.attempts or 0) == 0
              and "Skip self-attempt and request L4 guided skeleton (cached 30d / OpenRouter flash)?"
            or "Generate L4 guided skeleton (cached 30d / OpenRouter flash)?"
          vim.ui.select({ "Yes — show L4 guided skeleton", "No — stay at L3" }, { prompt = prompt_txt }, function(choice)
            if choice and choice:sub(1, 3) == "Yes" then
              run_tier3_escalation(ep, 4)
            end
          end)
          return
        end

        if cur_lvl == 4 then
          local policy, policy_msg = ladder.check_escalation_policy(ep, 5)
          if policy == "refused_study_mode" then
            render_card(ep, "**Blocked (Study Mode):** " .. policy_msg)
            return
          end
          render_card(ep, "Press `[!]` to confirm and reveal the full L5 worked answer (logged).")
          return
        end

        render_card(ep, "Already at L5 (worked answer). Press `[r]` for unified diff preview or `[d]` for official docs.")
      end,
    },
    {
      key = "!",
      desc = "Reveal L5 worked answer (work mode)",
      action = function()
        local policy, policy_msg = ladder.check_escalation_policy(ep, 5)
        if policy == "refused_study_mode" then
          render_card(ep, "**Blocked (Study Mode):** " .. policy_msg)
          return
        end
        vim.ui.select(
          { "Yes — reveal L5 full code answer (logged)", "No — cancel" },
          { prompt = "Reveal L5 worked answer for " .. rule.id .. "?" },
          function(choice)
            if choice and choice:sub(1, 3) == "Yes" then
              run_tier3_escalation(ep, 5)
            end
          end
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
      desc = "Capture concept to inbox",
      action = function()
        local ok_cap, capture = pcall(require, "coach.capture")
        if ok_cap and capture.capture_rule then
          capture.capture_rule(rule, ep)
        else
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
        end
        render_card(ep, string.format("**Captured:** `%s` queued in local `concept_inbox.jsonl`.", rule.id))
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
  }

  if lvl == 5 and ep.l5_text and ep.l5_text ~= "" then
    table.insert(extra_keymaps, {
      key = "r",
      desc = "Preview unified diff apply",
      action = function()
        local ok_apply, apply = pcall(require, "utils.ai-apply")
        if not ok_apply then
          vim.notify("Coach: utils.ai-apply unavailable", vim.log.levels.WARN)
          return
        end
        local bufnr = ep.bufnr
        if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
          vim.notify("Coach: original buffer is no longer open", vim.log.levels.WARN)
          return
        end
        card_win_mgr.close()
        local start_l = math.max(1, (ep.lnum or 0) + 1)
        local end_l = math.max(start_l, (ep.end_lnum or ep.lnum or 0) + 1)
        local orig = vim.api.nvim_buf_get_lines(bufnr, start_l - 1, end_l, false)
        apply.offer({
          bufnr = bufnr,
          kind = "replace",
          start = start_l,
          stop = end_l,
          original = orig,
        }, ep.l5_text, { filetype = "cs" })
      end,
    })
  end

  local footer_parts = { "[a] answer", "[n] next" }
  if lvl == 4 and mode == "work" then
    table.insert(footer_parts, "[!] L5")
  end
  if lvl == 5 and ep.l5_text then
    table.insert(footer_parts, "[r] apply")
  end
  vim.list_extend(footer_parts, { "[d] doc", "[k] capture", "[x] dismiss", "[q] close" })

  card_win_mgr.show({
    title = title,
    footer = " " .. table.concat(footer_parts, " | ") .. " ",
    extra_keymaps = extra_keymaps,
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

-- ==================== STUDY-MODE SOCRATIC GUARD CARD ====================
-- Offered when <leader>ae or <leader>aw is invoked in study mode on a .cs
-- buffer with an active coach finding at the cursor.

function M.open_guard_card(ep, action_label, continue_cb)
  if not ep then
    if continue_cb then
      continue_cb()
    end
    return
  end

  local rule = rules.get(ep.rule_id)
  if not rule then
    if continue_cb then
      continue_cb()
    end
    return
  end

  if (ep.level or 0) < 1 then
    ladder.escalate(ep, 1)
  end

  local lvl = math.max(1, math.min(ep.level or 1, 3))
  local lines = {
    string.format("# Socratic Guard — %s (%s)", rule.id, rule.title),
    "",
    string.format(
      "> **Study Mode:** Active Coach finding on line `%d` before `%s`. Try the Socratic hint first, or press `[a]` to continue straight to AI (logged as `bypassed_ladder = true`).",
      (ep.lnum or 0) + 1,
      action_label or "AI"
    ),
    "",
    "---",
    "",
  }

  for _, l in ipairs(vim.split(rule.levels[lvl] or rule.levels[1] or "", "\n")) do
    table.insert(lines, l)
  end

  vim.list_extend(lines, {
    "",
    "---",
    "**Keys:** `[n]` Next Coach hint | `[a]` Continue to AI (logged bypass) | `[d]` Open Microsoft Learn doc | `[q]` Close",
  })

  local buf = card_buf_mgr.get()
  vim.bo[buf].modifiable = true
  card_buf_mgr.set_lines(lines)
  card_buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false

  card_win_mgr.show({
    title = string.format(" Coach Guard [%s · L%d/3] ", rule.id, lvl),
    footer = " [n] next hint | [a] continue to AI (logged) | [d] doc | [q] close ",
    extra_keymaps = {
      {
        key = "n",
        desc = "Advance Socratic Coach hint",
        action = function()
          local next_lvl = math.min(3, (ep.level or 1) + 1)
          ladder.escalate(ep, next_lvl)
          render_card(ep)
        end,
      },
      {
        key = "a",
        desc = "Continue to AI (logs bypassed_ladder)",
        action = function()
          ep.bypassed_ladder = true
          pcall(ledger.record, {
            mode = ep.mode or ladder.get_mode(),
            event_type = "bypassed_ladder",
            rule_id = ep.rule_id,
            habit_category = ep.habit_category,
            curriculum_ref = ep.curriculum_ref,
            blind_spot_match = ep.blind_spot_match,
            level = ep.level,
            max_level_viewed = ep.max_level_viewed,
            bypassed_ladder = true,
            llm_tier = "deep",
            project_root = ep.project_root,
          })
          card_win_mgr.close()
          if continue_cb then
            continue_cb()
          end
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
    },
  })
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
    string.format(
      "- **False-positive dismissals:** %d | **Ladder bypasses:** %d | **Budget blocks:** %d",
      t.dismissed_fp_7d,
      t.bypasses_7d,
      t.budget_blocked_7d or 0
    ),
    string.format(
      "- **Diff reviews:** %d | **Concepts captured:** %d | **Test failures:** %d",
      t.diff_reviews_7d or 0,
      t.concepts_7d or 0,
      t.test_failures_7d or 0
    ),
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
