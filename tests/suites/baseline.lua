-- tests/suites/baseline.lua
-- P01 baseline suite: verifies the reproducible offline test harness,
-- plugin-free module loading, Neovim 0.10.4 API floor, and existing study-mode refusal.

local M = {}

local CORE_MODULES = {
  "coach.policy",
  "coach.rules",
  "coach.detectors",
  "coach.ladder",
  "coach.ledger",
  "coach.bridge",
  "coach.capture",
  "coach.ui",
  "coach.diff_coach",
  "coach.test_coach",
  "coach.health",
  "coach.keymaps",
  "coach",
  "config.ai",
  "ai-tools",
  "mentor-rag",
  "utils.ai-apply",
  "utils.ai-spinner",
  "utils.ai-tracker",
  "utils.lsp-context",
  "utils.ui-helpers",
  "utils.keybind-helper",
}

local REQUIRED_010_APIS = {
  { name = "vim.uv", val = function() return vim.uv end, expected = "table" },
  { name = "vim.uv.hrtime", val = function() return vim.uv and vim.uv.hrtime end, expected = "function" },
  { name = "vim.system", val = function() return vim.system end, expected = "function" },
  { name = "vim.schedule_wrap", val = function() return vim.schedule_wrap end, expected = "function" },
  { name = "vim.fs.joinpath", val = function() return vim.fs and vim.fs.joinpath end, expected = "function" },
  { name = "vim.fn.stdpath", val = function() return vim.fn and vim.fn.stdpath end, expected = "function" },
  { name = "vim.lsp.get_clients", val = function() return vim.lsp and vim.lsp.get_clients end, expected = "function" },
  { name = "vim.lsp.buf_request_all", val = function() return vim.lsp and vim.lsp.buf_request_all end, expected = "function" },
  { name = "vim.diagnostic.goto_next", val = function() return vim.diagnostic and vim.diagnostic.goto_next end, expected = "function" },
  { name = "vim.diagnostic.goto_prev", val = function() return vim.diagnostic and vim.diagnostic.goto_prev end, expected = "function" },
}

local FORBIDDEN_POST_010_PATTERNS = {
  "vim%.diagnostic%.jump",
  "vim%.lsp%.config",
  "vim%.lsp%.enable",
}

local function normalize_path(p)
  p = tostring(p or ""):gsub("\\", "/")
  if #p > 1 then
    p = p:gsub("/+$", "")
  end
  return p
end

local function collect_lua_files(dir, out)
  out = out or {}
  for name, kind in vim.fs.dir(dir) do
    local full = vim.fs.joinpath(dir, name)
    if kind == "directory" then
      collect_lua_files(full, out)
    elseif kind == "file" and name:match("%.lua$") then
      table.insert(out, full)
    end
  end
  return out
end

M.tests = {
  {
    name = "runtimepath_prepended_and_plugin_free",
    fn = function(ctx)
      local A = ctx.assert
      local rtp = vim.opt.runtimepath:get()
      A.truthy(#rtp >= 2, "runtimepath should contain checkout and $VIMRUNTIME")
      A.eq(normalize_path(rtp[1]), normalize_path(ctx.root), "checkout root must be first on runtimepath")

      for _, entry in ipairs(rtp) do
        local norm = normalize_path(entry):lower()
        A.falsy(norm:match("/lazy/") or norm:match("/lazy$"), "lazy.nvim plugin dir must not be on rtp: " .. entry)
        A.falsy(norm:match("/site/pack/"), "plugin pack dir must not be on rtp: " .. entry)
      end

      A.eq(#vim.opt.packpath:get(), 0, "packpath must be empty during plugin-free runs")
    end,
  },
  {
    name = "temp_storage_isolated",
    fn = function(ctx)
      local A = ctx.assert
      for _, key in ipairs({ "data", "cache", "state", "config", "run" }) do
        local p = vim.fn.stdpath(key)
        A.truthy(ctx.storage.is_inside(p), "stdpath(" .. key .. ") must be inside temp storage: " .. tostring(p))
      end
      A.eq(vim.env.OPENROUTER_API_KEY, nil, "OPENROUTER_API_KEY must be scrubbed")
      A.eq(vim.env.COACH_TUTOR_TOKEN, nil, "COACH_TUTOR_TOKEN must be scrubbed")
    end,
  },
  {
    name = "deterministic_clock_hook",
    fn = function(ctx)
      local A = ctx.assert
      ctx.clock.reset(1766349000)
      local t0 = os.time()
      A.eq(t0, 1766349000, "os.time() should return injected epoch")
      A.eq(os.date("!%Y-%m-%dT%H:%M:%SZ"), "2025-12-21T20:30:00Z", "os.date() should default to injected epoch")

      ctx.clock.advance(90)
      A.eq(os.time(), 1766349090, "clock.advance(90) must move os.time() by 90s")
      A.eq(vim.uv.now(), 1766349090 * 1000, "vim.uv.now() must track injected clock")

      local h0 = vim.uv.hrtime()
      ctx.clock.advance_ns(5000000)
      A.eq(vim.uv.hrtime() - h0, 5000000, "vim.uv.hrtime() must advance deterministically by ns")
      ctx.clock.reset()
    end,
  },
  {
    name = "rejects_real_network_and_bootstrap",
    fn = function(ctx)
      local A = ctx.assert
      ctx.http.reset()

      local curl = require("plenary.curl")
      A.throws(function()
        curl.get("https://example.invalid/ping")
      end, "Real network call rejected", "plenary.curl.get must be rejected")

      A.throws(function()
        vim.system({ "curl", "-sS", "https://example.invalid/ping" })
      end, "External process call rejected", "vim.system curl must be rejected")

      A.throws(function()
        vim.fn.system({ "git", "clone", "https://example.invalid/repo.git", ctx.storage.path("repo") })
      end, "External process call rejected", "git clone bootstrap must be rejected")

      A.throws(function()
        vim.fn.jobstart({ "git", "clone", "https://example.invalid/repo.git" })
      end, "External process call rejected", "jobstart git clone bootstrap must be rejected")

      A.throws(function()
        require("lazy")
      end, "Plugin bootstrap rejected", "require('lazy') must be rejected")

      A.throws(function()
        vim.ui.open("https://example.invalid/docs")
      end, "External URL/file open rejected", "vim.ui.open must be rejected")

      A.eq(#ctx.http.http_calls, 4, "spy must record all 4 intercepted network/bootstrap calls")
      A.eq(#ctx.http.open_calls, 1, "spy must record intercepted vim.ui.open call")
      A.eq(#ctx.http.bootstrap_attempts, 1, "spy must record intercepted lazy bootstrap attempt")

      -- Verify optional mock handler works and does not leak state.
      ctx.http.mock_http(function(call)
        return { status = 200, body = '{"ok":true}', url = call.url }
      end)
      local resp = curl.get("https://example.invalid/mocked")
      A.eq(resp.status, 200, "mocked HTTP call should return stubbed status")
      ctx.http.reset()
    end,
  },
  {
    name = "require_core_modules_without_plugins",
    fn = function(ctx)
      local A = ctx.assert
      local failures = {}
      for _, mod_name in ipairs(CORE_MODULES) do
        local ok, mod = pcall(require, mod_name)
        if not ok then
          table.insert(failures, mod_name .. ": " .. tostring(mod))
        end
      end
      A.eq(#failures, 0, "failed to require core modules:\n" .. table.concat(failures, "\n"))

      local ledger = require("coach.ledger")
      local ladder = require("coach.ladder")
      local bridge = require("coach.bridge")
      local ai = require("config.ai")

      A.truthy(ctx.storage.is_inside(ledger.get_path()), "coach.ledger must resolve inside temp storage")
      A.truthy(ctx.storage.is_inside(ladder.get_cache_dir()), "coach.ladder cache must resolve inside temp storage")
      A.truthy(ctx.storage.is_inside(bridge.get_data_dir()), "coach.bridge data dir must resolve inside temp storage")
      A.eq(ai.openrouter_key, nil, "config.ai must not pick up a real OpenRouter key under test isolation")
    end,
  },
  {
    name = "neovim_010_api_set_and_floor_check",
    fn = function(ctx)
      local A = ctx.assert
      for _, spec in ipairs(REQUIRED_010_APIS) do
        A.eq(type(spec.val()), spec.expected, "required 0.10.4 API missing or wrong type: " .. spec.name)
      end

      -- Static check: project code under lua/ must not call APIs newer than 0.10.4.
      local lua_dir = vim.fs.joinpath(ctx.root, "lua")
      local files = collect_lua_files(lua_dir)
      table.sort(files)
      local violations = {}
      for _, file in ipairs(files) do
        local lines = vim.fn.readfile(file)
        for lnum, line in ipairs(lines) do
          if not line:match("^%s*%-%-") then
            for _, pat in ipairs(FORBIDDEN_POST_010_PATTERNS) do
              if line:match(pat) then
                table.insert(violations, string.format("%s:%d matches %s", file, lnum, pat))
              end
            end
          end
        end
      end
      A.eq(#violations, 0, "found forbidden post-0.10.4 API calls:\n" .. table.concat(violations, "\n"))
    end,
  },
  {
    name = "study_mode_refusal_enforced",
    fn = function(ctx)
      local A = ctx.assert
      local ladder = require("coach.ladder")
      local ledger = require("coach.ledger")

      local prev_mode = ladder.get_mode()
      local temp_ledger = vim.fs.joinpath(ctx.storage.dirs.data, "coach", "events.jsonl")
      ledger.set_path(temp_ledger)
      ctx.clock.reset(1766349000)

      local ok, err = pcall(function()
        A.eq(ladder.set_mode("study"), "study", "should enter study mode")

        local ep = ladder.new_episode({
          rule_id = "CA2000",
          bufnr = 0,
          lnum = 10,
          mode = "study",
          project_root = vim.fs.joinpath(ctx.fixtures_dir, "study_root"),
        })

        local p_status, p_msg = ladder.check_escalation_policy(ep, 5)
        A.eq(p_status, "refused_study_mode", "L5 policy check must refuse in study mode")
        A.match(p_msg, "study mode", "refusal message must explain study mode guard")

        local l5_status, l5_msg = ladder.escalate(ep, 5)
        A.eq(l5_status, "refused_study_mode", "L5 escalate must refuse in study mode")
        A.match(l5_msg, "study mode", "L5 refusal message must explain study mode guard")
        A.eq(ep.level, 0, "refused L5 must not advance episode level")
        A.eq(ep.max_level_viewed, 0, "refused L5 must not raise max_level_viewed")

        local l4_status = ladder.escalate(ep, 4)
        A.eq(l4_status, "refused_study_mode", "L4 escalate without allow_skeleton must refuse in study mode")
        A.eq(ep.level, 0, "refused L4 must not advance episode level")

        local l1_status, l1_err = ladder.escalate(ep, 1)
        A.eq(l1_status, "allowed", "L1 question must remain allowed in study mode: " .. tostring(l1_err))
        A.eq(ep.level, 1, "allowed L1 must advance episode level")
        A.eq(ep.max_level_viewed, 1, "allowed L1 must record max_level_viewed = 1")

        -- coach.ledger.record writes asynchronously via vim.uv; pump loop using real clock.
        local flushed = ctx.wait_until(function()
          return vim.fn.filereadable(temp_ledger) == 1 and #vim.fn.readfile(temp_ledger) >= 1
        end, 500)
        A.truthy(flushed, "allowed L1 should flush into temp ledger via vim.uv")
        local lines = vim.fn.readfile(temp_ledger)
        A.eq(#lines, 1, "exactly one event should be recorded (refused L5/L4 must not record hint/answer)")
        local ev = vim.json.decode(lines[1])
        A.eq(ev.mode, "study", "recorded event mode must be study")
        A.eq(ev.event_type, "hint_shown", "recorded event type must be hint_shown")
        A.eq(ev.level, 1, "recorded event level must be 1")
        A.eq(ev.ts_epoch, 1766349000, "recorded event timestamp must use deterministic clock")

        -- Verify synthetic study_root fixture triggers auto study-mode detection.
        local fixture_cs = vim.fs.joinpath(ctx.fixtures_dir, "study_root", "Example.cs")
        local buf = vim.api.nvim_create_buf(true, false)
        vim.api.nvim_buf_set_name(buf, fixture_cs)
        local detected = ladder.detect_mode(buf)
        vim.api.nvim_buf_delete(buf, { force = true })
        A.eq(detected, "study", "study_root fixture with .coach-study marker must detect study mode")
      end)

      ladder.set_mode(prev_mode or "auto")
      ledger.set_path(nil)

      if not ok then
        error(err, 0)
      end
    end,
  },
}

return M
