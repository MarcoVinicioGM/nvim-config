-- coach/health.lua
-- :checkhealth coach — reports:
--   1. Neovim version + 0.10.4 API availability
--   2. Active coach mode (study vs work) + rules catalog
--   3. Treesitter c_sharp parser presence
--   4. Roslyn C# LSP client attached?
--   5. Background inference status (retired in P03)
--   6. Study Studio bridge — CACHED async probe, capabilities & snapshot status (ZERO blocking probes)
--   7. Ledger size, cached queue lag & cached weekly delayed-check status
--   8. AI provider availability (specific reason when missing) & daily OpenRouter spend

local M = {}

function M.check()
  local health = vim.health
  health.start("C# Continuous-Learning Coach")

  -- 1. Neovim version + 0.10.4 baseline APIs
  local v = vim.version()
  local ver_str = string.format("%d.%d.%d", v.major, v.minor, v.patch)
  if (v.major == 0 and v.minor >= 10) or v.major > 0 then
    health.ok("Neovim version: " .. ver_str)
  else
    health.error("Neovim >= 0.10 required (found " .. ver_str .. ")")
  end

  local required_apis = {
    { "vim.uv", vim.uv },
    { "vim.system", vim.system },
    { "vim.json", vim.json },
    { "vim.ui.open", vim.ui and vim.ui.open },
    { "vim.fs.root", vim.fs and vim.fs.root },
    { "vim.lsp.buf_request_all", vim.lsp and vim.lsp.buf_request_all },
    { "vim.lsp.get_clients", vim.lsp and vim.lsp.get_clients },
    { "vim.treesitter.query.parse", vim.treesitter and vim.treesitter.query and vim.treesitter.query.parse },
  }
  for _, item in ipairs(required_apis) do
    if item[2] ~= nil then
      health.ok("API available: " .. item[1])
    else
      health.error("Missing required Neovim API: " .. item[1])
    end
  end

  -- 1b. Boot profile & isolated lockfile status (P04)
  local bp = vim.g.nvim_boot_profile
  if type(bp) ~= "table" then
    local ok_lp, lp = pcall(require, "config.lazy_profiles")
    if ok_lp then
      bp = lp.select()
    end
  end
  if type(bp) == "table" then
    local mode_label = bp.mode or (bp.lazy_present and "lazy" or "no_download_fallback")
    if bp.name == "full" then
      health.ok(string.format("Boot profile: %s (%s) — %s", bp.name, mode_label, bp.reason or ""))
    else
      health.warn(string.format("Boot profile: %s (%s) — %s", tostring(bp.name), mode_label, bp.reason or ""))
    end
    health.info(string.format("Plugin root: %s | Lockfile: %s (isolated: %s)", tostring(bp.root), tostring(bp.lockfile), tostring(bp.is_isolated)))
    health.info(
      string.format(
        "lazy.nvim provider: %s | no_download: %s | checker: %s",
        bp.lazy_present and "present" or "absent",
        tostring(bp.no_download == true),
        tostring(bp.checker_enabled == true)
      )
    )
    if type(bp.unavailable) == "table" and #bp.unavailable > 0 then
      for _, item in ipairs(bp.unavailable) do
        health.info("Unavailable in this profile: " .. tostring(item))
      end
    end
  end

  local offline_mode = (type(bp) == "table" and bp.no_download == true)
    or vim.env.COACH_PLANE_MODE == "1"
    or vim.env.NVIM_NO_DOWNLOAD == "1"
    or vim.env.NVIM_OFFLINE == "1"
  -- 2. Active Coach mode & rules catalog
  local ok_rules, rules = pcall(require, "coach.rules")
  if ok_rules then
    health.ok(string.format("Rules catalog loaded: %d curated C# rules", rules.count()))
  else
    health.error("Failed to load coach.rules: " .. tostring(rules))
  end

  local ok_ladder, ladder = pcall(require, "coach.ladder")
  if ok_ladder then
    health.ok(
      string.format("Active coach mode: %s | Quiet: %s", ladder.get_mode(), ladder.is_quiet() and "on" or "off")
    )
  else
    health.error("Failed to load coach.ladder: " .. tostring(ladder))
  end

  -- 3. Treesitter c_sharp parser presence
  local ok_det, detectors = pcall(require, "coach.detectors")
  if ok_det and detectors.has_treesitter_csharp() then
    health.ok("Treesitter c_sharp parser installed")
  else
    health.warn(
      "Treesitter c_sharp parser not installed (pure-Lua fallback active; run :TSInstall c_sharp for AST detection)"
    )
  end

  -- 4. Roslyn LSP client attached?
  local clients = (vim.lsp and vim.lsp.get_clients) and vim.lsp.get_clients() or {}
  local roslyn_found = false
  for _, c in ipairs(clients) do
    local lname = (c.name or ""):lower()
    if lname:find("roslyn") or lname:find("omnisharp") or lname:find("csharp") then
      roslyn_found = true
      health.ok("Roslyn / C# LSP client attached: " .. c.name)
    end
  end
  if not roslyn_found then
    local reason
    if not (v.major > 0 or (v.major == 0 and v.minor >= 11)) then
      reason = "Neovim " .. ver_str .. " < 0.11 (pinned easy-dotnet Roslyn skips below 0.11; manual card/CLI checks remain available)"
    elseif vim.fn.exepath("roslyn") == "" and vim.fn.exepath("csharp-ls") == "" and vim.fn.exepath("OmniSharp") == "" then
      reason = "no C# LSP executable found on PATH (roslyn / csharp-ls / OmniSharp)"
    else
      reason = "not currently attached (normal when no .cs buffer is open)"
    end
    health.info("Roslyn C# LSP client: " .. reason)
  end

  -- 5. Background inference retired (P03)
  health.info("Background inference (Laya): retired (P03) — local deterministic coaching active")

  -- 6. Study Studio bridge — cached async probe, capabilities & snapshot status (NO blocking probes)
  local ok_br, bridge = pcall(require, "coach.bridge")
  local br_status = ok_br and bridge.status() or nil
  local tutor_url = (br_status and br_status.tutor_url) or "http://127.0.0.1:8850"
  local has_token = (br_status and br_status.has_token) and "set" or "unset"

  if offline_mode then
    health.info(
      string.format(
        "Study Studio bridge (%s): probe skipped (offline / no-download mode; cached status only, COACH_TUTOR_TOKEN: %s)",
        tutor_url,
        has_token
      )
    )
  elseif br_status then
    local probe = br_status.last_probe
    if not probe then
      health.info(
        string.format(
          "Study Studio bridge (%s): no cached async probe yet (run <leader>ms to probe; COACH_TUTOR_TOKEN: %s)",
          tutor_url,
          has_token
        )
      )
    elseif probe.cert_error then
      health.error(
        string.format(
          "Study Studio bridge (%s): TLS certificate verification failed (%s) — pending work preserved; access not opened",
          tutor_url,
          tostring(probe.error or "tls_certificate_error")
        )
      )
    elseif probe.not_found then
      health.warn(
        string.format(
          "Study Studio bridge (%s): HTTP 404 on /api/ide/context — v1 fallback active; pending work preserved (COACH_TUTOR_TOKEN: %s)",
          tutor_url,
          has_token
        )
      )
    elseif probe.ok then
      health.ok(
        string.format(
          "Study Studio bridge (%s): last async probe HTTP %s at %s (COACH_TUTOR_TOKEN: %s)",
          tutor_url,
          tostring(probe.http_status or 200),
          tostring(probe.ts or "unknown"),
          has_token
        )
      )
    else
      health.warn(
        string.format(
          "Study Studio bridge (%s): last async probe failed (%s) — local spool remains active (COACH_TUTOR_TOKEN: %s)",
          tutor_url,
          tostring(probe.error or ("HTTP " .. tostring(probe.http_status))),
          has_token
        )
      )
    end
  end

  if br_status then
    local caps = (type(br_status.capabilities) == "table" and #br_status.capabilities > 0)
        and table.concat(br_status.capabilities, ", ")
      or "none (v1 fallback)"
    local snap_msg
    if br_status.snapshot_status == "missing" or br_status.snapshot_age_sec == nil then
      snap_msg = "missing (will negotiate on next sync)"
    elseif br_status.snapshot_expired then
      snap_msg = string.format(
        "%ds old (expired, TTL %ds — capabilities ignored, v1 fallback)",
        br_status.snapshot_age_sec,
        br_status.snapshot_ttl_sec or 900
      )
    else
      snap_msg = string.format(
        "%ds old (fresh, TTL %ds)",
        br_status.snapshot_age_sec,
        br_status.snapshot_ttl_sec or 900
      )
    end
    health.info(
      string.format(
        "Bridge queue: state=%s | last_sync=%s | unsent events=%d (%d bytes) | concepts=%d | handoffs=%d | held=%d | quarantined=%d/%d/%d | auth_blocked=%s | partial_tail=%s",
        tostring(br_status.sync_state or "unknown"),
        tostring(br_status.last_sync_ts or "never"),
        br_status.unsent_events or 0,
        br_status.unsynced_bytes or 0,
        br_status.unsent_concepts or 0,
        br_status.unsent_handoffs or 0,
        br_status.held_uncertain or 0,
        br_status.quarantined_events or 0,
        br_status.quarantined_concepts or 0,
        br_status.quarantined_handoffs or 0,
        tostring(br_status.auth_blocked == true),
        tostring(br_status.partial_tail == true)
      )
    )
    health.info(
      string.format(
        "Bridge capabilities: %s | snapshot=%s | migrated_events=%d",
        caps,
        snap_msg,
        br_status.migrated_events or 0
      )
    )
  else
    health.error("Failed to load coach.bridge: " .. tostring(bridge))
  end

  -- 7. Ledger size, cached queue lag & cached weekly aggregate (never forces full disk rescan)
  local ok_led, ledger = pcall(require, "coach.ledger")
  if ok_led then
    local summary = ledger.get_summary(false)
    local lag = ledger.get_cached_queue_status and ledger.get_cached_queue_status() or ledger.queue_lag()
    health.ok(
      string.format(
        "Ledger: %s (%d bytes, %d events total, %d nudges / 7d%s)",
        ledger.get_path(),
        lag.total_bytes,
        summary.totals.total_events,
        summary.totals.nudges_7d,
        summary.truncated and ", bounded cold read" or ""
      )
    )
    health.info(
      string.format(
        "Cached queue lag: state=%s | %d unsynced bytes | %d unsent events | %d concept_inbox | %d pending diffs | %d held handoffs (last sync: %s)",
        tostring(lag.sync_state or "unknown"),
        lag.unsynced_bytes or 0,
        lag.unsent_events or 0,
        lag.concept_inbox_count or 0,
        lag.pending_diff_reviews or 0,
        lag.held_uncertain_handoffs or 0,
        tostring(lag.last_sync_ts or "never")
      )
    )
    if type(ledger.get_weekly_review) == "function" then
      local wk = ledger.get_weekly_review()
      health.info(
        string.format(
          "Weekly check (cached): status=%s | awaiting=%d | due=%d | excluded_ambiguous=%d | overrides=%d",
          tostring(wk.status or "insufficient_evidence"),
          wk.awaiting_check_count or 0,
          wk.due_delayed_count or 0,
          wk.excluded_ambiguous_count or 0,
          wk.override_count or 0
        )
      )
    end
    if type(lag.last_migration) == "table" then
      health.info(
        string.format(
          "Legacy migration: preserved_ids=%d | legacy_events=%d | retired_rules=%d | ambiguous_rotations=%d",
          lag.last_migration.preserved_ids or 0,
          lag.last_migration.legacy_events or 0,
          lag.last_migration.retired_rule_ids or 0,
          lag.last_migration.ambiguous_rotation_files and #lag.last_migration.ambiguous_rotation_files or 0
        )
      )
    end
  else
    health.error("Failed to load coach.ledger: " .. tostring(ledger))
  end

  -- 8. AI provider availability (specific reason when missing; zero network probes) & daily spend
  local ok_ai, ai_cfg = pcall(require, "config.ai")
  if ok_ai and type(ai_cfg.get_provider_info) == "function" then
    local info = ai_cfg.get_provider_info()
    local av = tostring(info.availability or "unknown")
    if av == "available" or av == "configured" then
      health.ok(
        string.format(
          "AI provider: %s (%s, model=%s, plane_mode=%s)",
          tostring(info.provider or "unknown"),
          av,
          tostring(info.effective_model or "unknown"),
          tostring(info.plane_mode == true)
        )
      )
    elseif av == "missing_key" then
      health.warn(
        string.format(
          "AI provider unavailable: missing_key — OPENROUTER_API_KEY is unset for %s (set it in secrets.env or use loopback AI_API_BASE)",
          tostring(info.base or "openrouter")
        )
      )
    elseif av == "blocked_plane_mode" then
      health.info(
        string.format(
          "AI provider unavailable: blocked_plane_mode — plane mode blocks remote endpoint %s (configure loopback AI_API_BASE for local model)",
          tostring(info.base or "remote")
        )
      )
    elseif av == "disconnected" then
      health.warn(
        string.format(
          "AI provider unavailable: disconnected — local model endpoint %s did not respond (%s; cloud fallback disabled)",
          tostring(info.base or "loopback"),
          tostring(info.last_error or "unreachable")
        )
      )
    elseif av == "untrusted" then
      health.warn(
        string.format(
          "AI provider unavailable: untrusted — custom non-loopback endpoint %s rejected by policy",
          tostring(info.base or "custom")
        )
      )
    else
      health.warn(string.format("AI provider status: %s (%s)", av, tostring(info.base or "unknown")))
    end
  else
    health.warn("AI provider unavailable: config.ai failed to load (" .. tostring(ai_cfg) .. ")")
  end

  local ok_tr, tracker = pcall(require, "utils.ai-tracker")
  if ok_tr then
    local daily = tracker.get_daily_spend()
    local soft = tracker.budget.soft_daily_usd
    local hard = tracker.budget.hard_daily_usd
    local msg = string.format("OpenRouter daily spend: $%.4f (soft $%.2f / hard $%.2f)", daily, soft, hard)
    if daily >= hard then
      health.warn(msg .. " — HARD CAP ACTIVE (override disabled in v4; paid requests blocked)")
    elseif daily >= soft then
      health.warn(msg .. " — above soft limit")
    else
      health.ok(msg)
    end
  else
    health.warn("utils.ai-tracker unavailable: " .. tostring(tracker))
  end
end

return M
