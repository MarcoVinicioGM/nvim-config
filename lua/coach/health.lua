-- coach/health.lua
-- :checkhealth coach — reports:
--   1. Neovim version + 0.10.4 API availability
--   2. Active coach mode (study vs work) + rules catalog
--   3. Treesitter c_sharp parser presence
--   4. Roslyn C# LSP client attached?
--   5. Laya /health (live bounded GET: status, device, threads)
--   6. Study Studio reachability (COACH_TUTOR_URL, bounded GET only)
--   7. Ledger size & queue lag (events.jsonl, unsynced bytes, inbox, pending diffs)
--   8. Daily OpenRouter spend vs soft/hard budget

local M = {}

local PROBE_TIMEOUT_SEC = "2"
local PROBE_WAIT_MS = 2500

local function bounded_http_get(url)
  if not (vim and vim.system) then
    return nil, nil, "vim.system unavailable"
  end
  local marker = "\n__HEALTH_STATUS__:"
  local ok_run, proc = pcall(vim.system, {
    "curl",
    "-sS",
    "--max-time",
    PROBE_TIMEOUT_SEC,
    "--connect-timeout",
    PROBE_TIMEOUT_SEC,
    "-w",
    marker .. "%{http_code}",
    url,
  }, { text = true })
  if not ok_run or not proc then
    return nil, nil, "curl spawn failed"
  end
  local res = proc:wait(PROBE_WAIT_MS)
  if not res or res.code ~= 0 then
    local err = (res and res.stderr and res.stderr ~= "") and vim.trim(res.stderr) or "unreachable"
    return nil, nil, err
  end
  local out = res.stdout or ""
  local idx = out:find(marker, 1, true)
  if not idx then
    return nil, out, "missing status marker"
  end
  local body = out:sub(1, idx - 1)
  local code = tonumber(out:sub(idx + #marker))
  return code, body, nil
end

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
    health.info("Roslyn C# LSP client: not currently attached (normal when no .cs buffer is open)")
  end

  -- 5. Laya /health (GET only, checks HTTP 200 + status == "ok", reports device/threads)
  local ok_s1, s1 = pcall(require, "utils.system1")
  local laya_url = (ok_s1 and s1.get_url and s1.get_url()) or (vim.env.COACH_LAYA_URL or "http://127.0.0.1:8720")
  if offline_mode then
    health.info(string.format("Laya /health (%s): probe skipped (offline / no-download mode)", laya_url))
  else
    local laya_code, laya_body, laya_err = bounded_http_get(laya_url .. "/health")
    if laya_code == 200 and laya_body then
      local ok_j, data = pcall(vim.json.decode, laya_body)
      if ok_j and type(data) == "table" and data.status == "ok" then
        health.ok(
          string.format(
            "Laya /health (%s): status=%s, device=%s, threads=%s, default_model=%s",
            laya_url,
            tostring(data.status),
            tostring(data.device or "?"),
            tostring(data.threads or "?"),
            tostring(data.default_model or "?")
          )
        )
      else
        health.warn(string.format("Laya /health (%s): HTTP 200 but unexpected payload", laya_url))
      end
    else
      health.warn(
        string.format(
          "Laya /health (%s): offline (%s) — Tier 0/1 local coaching still works",
          laya_url,
          tostring(laya_err or ("HTTP " .. tostring(laya_code)))
        )
      )
    end
  end

  -- 6. Study Studio bridge & reachability (COACH_TUTOR_URL, GET only)
  local ok_br, bridge = pcall(require, "coach.bridge")
  local br_status = ok_br and bridge.status() or nil
  local tutor_url = (br_status and br_status.tutor_url)
    or (vim.env.COACH_TUTOR_URL or "http://127.0.0.1:8850"):gsub("/+$", "")
  local has_token = (vim.env.COACH_TUTOR_TOKEN and vim.env.COACH_TUTOR_TOKEN ~= "") and "set" or "unset"

  if offline_mode then
    health.info(
      string.format("Study Studio bridge (%s): probe skipped (offline / no-download mode, COACH_TUTOR_TOKEN: %s)", tutor_url, has_token)
    )
  else
    local ctx_code, ctx_body, ctx_err = bounded_http_get(tutor_url .. "/api/ide/context")
    if ctx_code == 200 and ctx_body then
      local ok_j, ctx = pcall(vim.json.decode, ctx_body)
      local active = ok_j and type(ctx) == "table" and ctx.curriculum and ctx.curriculum.active
      local ch_desc = active
          and string.format("Book %s Ch %s (%s)", tostring(active.book), tostring(active.chapter), tostring(active.title))
        or "ready"
      health.ok(
        string.format(
          "Study Studio bridge (%s): reachable (GET /api/ide/context HTTP 200, %s, COACH_TUTOR_TOKEN: %s)",
          tutor_url,
          ch_desc,
          has_token
        )
      )
    else
      local root_code, _, root_err = bounded_http_get(tutor_url .. "/")
      if root_code and root_code >= 200 and root_code < 400 then
        health.warn(
          string.format(
            "Study Studio (%s): reachable (GET / HTTP %d) but GET /api/ide/context returned %s (live service not restarted yet? COACH_TUTOR_TOKEN: %s)",
            tutor_url,
            root_code,
            tostring(ctx_err or ("HTTP " .. tostring(ctx_code))),
            has_token
          )
        )
      else
        health.warn(
          string.format(
            "Study Studio (%s): unreachable (%s, COACH_TUTOR_TOKEN: %s) — local spool remains active",
            tutor_url,
            tostring(root_err or ("HTTP " .. tostring(root_code))),
            has_token
          )
        )
      end
    end
  end

  if br_status then
    local snap_msg
    if br_status.snapshot_age_sec == nil then
      snap_msg = "missing (will fetch on next C# buffer or <leader>ms)"
    else
      snap_msg = string.format(
        "%ds old (%s, TTL %ds)",
        br_status.snapshot_age_sec,
        br_status.snapshot_fresh and "fresh" or "stale",
        br_status.snapshot_ttl_sec or 900
      )
    end
    health.info(
      string.format(
        "Bridge sync: last_sync=%s | unsent events=%d (%d bytes) | unsent concepts=%d | unsent handoffs=%d | snapshot=%s",
        tostring(br_status.last_sync_ts or "never"),
        br_status.unsent_events or 0,
        br_status.unsynced_bytes or 0,
        br_status.unsent_concepts or 0,
        br_status.unsent_handoffs or 0,
        snap_msg
      )
    )
  else
    health.error("Failed to load coach.bridge: " .. tostring(bridge))
  end

  -- 7. Ledger size & queue lag
  local ok_led, ledger = pcall(require, "coach.ledger")
  if ok_led then
    local summary = ledger.get_summary(true)
    local lag = ledger.queue_lag()
    health.ok(
      string.format(
        "Ledger: %s (%d bytes, %d events total, %d nudges / 7d)",
        ledger.get_path(),
        lag.total_bytes,
        summary.totals.total_events,
        summary.totals.nudges_7d
      )
    )
    health.info(
      string.format(
        "Queue lag: %d unsynced bytes | %d concept_inbox entries | %d pending diff reviews (last sync: %s)",
        lag.unsynced_bytes,
        lag.concept_inbox_count,
        lag.pending_diff_reviews,
        tostring(lag.last_sync_ts or "never")
      )
    )
  else
    health.error("Failed to load coach.ledger: " .. tostring(ledger))
  end

  -- 8. Daily OpenRouter spend
  local ok_tr, tracker = pcall(require, "utils.ai-tracker")
  if ok_tr then
    local daily = tracker.get_daily_spend()
    local soft = tracker.budget.soft_daily_usd
    local hard = tracker.budget.hard_daily_usd
    local msg = string.format("OpenRouter daily spend: $%.4f (soft $%.2f / hard $%.2f)", daily, soft, hard)
    if daily >= hard and not tracker.is_budget_overridden() then
      health.warn(msg .. " — HARD CAP ACTIVE (:CoachBudgetOverride to allow)")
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
