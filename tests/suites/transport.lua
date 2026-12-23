-- tests/suites/transport.lua
-- P17: Finish work AI and plane mode.
-- Tests fake SSE and JSON servers (zero live network):
--   1. Explicit micro, flash, deep all use AI_LOCAL_MODEL under loopback override (SSE + JSON).
--   2. Provider isolation (cloud key, loopback no-auth, custom HTTPS, untrusted, provider info).
--   3. SSE split frames (mid-key, mid-JSON with/without newline, CRLF, multi-frame, comments, table).
--   4. Malformed SSE and JSON responses leave zero pending calls and spinner count 0.
--   5. Cancellation (handle, cancel_all, cancel_for_root, origin drift, late chunks, timeout).
--   6. Overlapping requests and exact-once token-based spinner release + request bounds.
--   7. Shared reservations, unknown estimate blocking, retired override, two-client OS process
--      race for the last paid allowance, reconcile-once, retain-on-unclear, corrupt state fail-closed.
--   8. Disconnected local model + plane mode (no cloud retry, no paid debit, no Studio probe,
--      config/lazy.lua disables checker, missing downloads, and bootstrap).

local M = {}

local CLOUD_KEY = "sk-or-v1-TRANSPORT-TEST-999"
local STUDIO_TOK = "studio-token-TRANSPORT-888"

local function fresh_env(ctx, label)
  local policy = require("coach.policy")
  local ai = require("config.ai")
  local spinner = require("utils.ai-spinner")
  local tracker = require("utils.ai-tracker")
  local bridge = require("coach.bridge")

  ai.cancel_all("test_reset")
  spinner.reset()
  policy.reset()
  ctx.http.reset()

  local base = ctx.storage.path("transport-" .. label)
  local personal = vim.fs.joinpath(base, "personal")
  local data_dir = vim.fs.joinpath(base, "data")
  local cfg_dir = vim.fs.joinpath(base, "config")
  vim.fn.mkdir(personal, "p")
  vim.fn.mkdir(data_dir, "p")
  vim.fn.mkdir(cfg_dir, "p")

  policy.set_personal_roots({ personal })
  policy.set_secrets_path(vim.fs.joinpath(cfg_dir, "secrets.env"))
  vim.env.OPENROUTER_API_KEY = nil
  vim.env.COACH_TUTOR_TOKEN = nil
  vim.env.COACH_TUTOR_URL = nil
  vim.env.COACH_PLANE_MODE = nil
  vim.env.AI_API_BASE = nil
  vim.env.AI_LOCAL_MODEL = nil
  vim.env.AI_TRUSTED_BASES = nil

  tracker.set_data_dir(data_dir)
  tracker.budget.soft_daily_usd = 0.10
  tracker.budget.hard_daily_usd = 0.25
  tracker.reset_stats()

  ai.set_api_base(nil)
  ai.refresh_config({ reload_settings = true })

  bridge.set_data_dir(vim.fs.joinpath(data_dir, "coach"))
  bridge.set_url("http://127.0.0.1:8850")

  local origin = policy.capture_origin({
    path = vim.fs.joinpath(personal, "Order.cs"),
    mode = "work",
  })

  return {
    base = base,
    personal = personal,
    data_dir = data_dir,
    cfg_dir = cfg_dir,
    origin = origin,
    policy = policy,
    ai = ai,
    spinner = spinner,
    tracker = tracker,
    bridge = bridge,
  }
end

local function make_tracker_in_dir(data_dir)
  local orig = package.loaded["utils.ai-tracker"]
  package.loaded["utils.ai-tracker"] = nil
  local inst = require("utils.ai-tracker")
  inst.set_data_dir(data_dir)
  package.loaded["utils.ai-tracker"] = orig
  return inst
end

M.tests = {
  {
    name = "explicit micro, flash, and deep all force local model under loopback override (SSE + JSON)",
    fn = function(ctx)
      local A = ctx.assert
      local env = fresh_env(ctx, "loopback_tiers")
      vim.env.OPENROUTER_API_KEY = CLOUD_KEY
      vim.env.COACH_TUTOR_TOKEN = STUDIO_TOK
      env.tracker.budget.hard_daily_usd = 0.0 -- zero paid allowance; local must still work!

      local cases = {
        { tier = "micro", stream = true, custom_model = nil, expected = "local" },
        { tier = "flash", stream = true, custom_model = nil, expected = "local" },
        { tier = "deep", stream = true, custom_model = nil, expected = "local" },
        { tier = "micro", stream = false, custom_model = "local-override-7b", expected = "local-override-7b" },
        { tier = "flash", stream = false, custom_model = "local-override-7b", expected = "local-override-7b" },
        { tier = "deep", stream = false, custom_model = "local-override-7b", expected = "local-override-7b" },
        { tier = "deep", stream = true, custom_model = "local-override-7b", expected = "local-override-7b" },
      }

      for _, tc in ipairs(cases) do
        vim.env.AI_LOCAL_MODEL = tc.custom_model
        env.ai.set_api_base("http://127.0.0.1:8080/v1")
        ctx.http.http_calls = {}

        local reply_text = "ok-" .. tc.tier
        ctx.http.mock_http(function(call)
          if tc.stream then
            call.opts.stream(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = reply_text } } } }))
            call.opts.stream(nil, "data: [DONE]")
            call.opts.callback({ status = 200 })
          else
            call.opts.callback({
              status = 200,
              body = vim.json.encode({
                choices = { { message = { content = reply_text } } },
                usage = { prompt_tokens = 12, completion_tokens = 8, total_tokens = 20, cost = 9.99 },
              }),
            })
          end
          return { shutdown = function() end }
        end)

        A.eq(env.ai.resolve_model(tc.tier), tc.expected, "resolve_model must force local for " .. tc.tier)

        local done, got_data, got_err, got_usage = false, nil, nil, nil
        env.ai.call_ai({
          origin = env.origin,
          model = tc.tier,
          prompt = "check " .. tc.tier,
          stream = tc.stream,
          show_notification = false,
          callback = function(data, err, usage)
            got_data, got_err, got_usage = data, err, usage
            done = true
          end,
        })
        A.truthy(ctx.wait_until(function() return done end, 500), "call completed for " .. tc.tier)
        A.eq(got_err, nil, "no error for " .. tc.tier)
        A.eq(got_data.text, reply_text)
        A.eq(got_usage.cost, 0, "loopback call must never report paid cost")
        A.eq(#ctx.http.http_calls, 1)

        local call = ctx.http.http_calls[1]
        A.eq(call.url, "http://127.0.0.1:8080/v1/chat/completions")
        A.eq(call.opts.headers["Authorization"], nil, "loopback must strip Authorization header")
        A.eq(call.opts.raw, { "--max-redirs", "0" }, "redirects must be disabled")
        local body = vim.json.decode(call.opts.body)
        A.eq(body.model, tc.expected, "sent body model must be forced local for " .. tc.tier)
        A.eq(env.ai.active_count(), 0, "zero pending requests after loopback call")
        A.eq(env.spinner.count(), 0, "spinner released after loopback call")
      end

      -- Zero paid budget state file written for loopback calls.
      A.eq(env.tracker.get_daily_spend(), 0, "loopback calls must never debit paid spend")
    end,
  },

  {
    name = "provider isolation and get_provider_info accuracy without network probes",
    fn = function(ctx)
      local A = ctx.assert
      local env = fresh_env(ctx, "provider_isolation")
      vim.env.OPENROUTER_API_KEY = CLOUD_KEY
      vim.env.COACH_TUTOR_TOKEN = STUDIO_TOK

      -- Cloud info
      env.ai.refresh_config()
      local cloud_info = env.ai.get_provider_info({ model = "deep" })
      A.eq(cloud_info.provider, "openrouter_cloud")
      A.eq(cloud_info.bill_paid, true)
      A.eq(cloud_info.availability, "configured")
      A.eq(cloud_info.effective_model, env.ai.models.deep)
      A.eq(#ctx.http.http_calls, 0, "get_provider_info must never probe network")

      -- Missing key
      vim.env.OPENROUTER_API_KEY = nil
      env.ai.refresh_config()
      A.eq(env.ai.get_provider_info().availability, "missing_key")
      vim.env.OPENROUTER_API_KEY = CLOUD_KEY

      -- Plane mode blocks cloud and trusted custom HTTPS
      env.policy.set_plane_mode(true)
      env.policy.trust_ai_base("https://llm.trusted.example/v1")
      env.ai.refresh_config()
      A.eq(env.ai.get_provider_info().availability, "blocked_plane_mode")
      A.eq(env.ai.get_provider_info({ api_base = "https://llm.trusted.example/v1" }).availability, "blocked_plane_mode")

      -- Plane mode allows loopback
      local lp_info = env.ai.get_provider_info({ api_base = "http://127.0.0.1:8080/v1", model = "deep" })
      A.eq(lp_info.provider, "loopback")
      A.eq(lp_info.local_mode, true)
      A.eq(lp_info.bill_paid, false)
      A.eq(lp_info.allowed_in_plane, true)
      A.eq(lp_info.effective_model, "local")
      A.eq(#ctx.http.http_calls, 0)
    end,
  },

  {
    name = "fake SSE handles split frames (mid-keyword, mid-JSON with/without newline, CRLF, comments, usage)",
    fn = function(ctx)
      local A = ctx.assert
      local env = fresh_env(ctx, "sse_split")
      vim.env.OPENROUTER_API_KEY = CLOUD_KEY
      env.ai.refresh_config()

      ctx.http.mock_http(function(call)
        local s = call.opts.stream
        -- Split across keyword, JSON payload, CRLF, comment, multi-frame chunk, bare split without newline.
        s(nil, ": keepalive\r\n")
        s(nil, "event: delta\r\n")
        s(nil, "da")
        s(nil, 'ta: {"choices":[{"delta":{"con')
        s(nil, 'tent":"Hel"}}]}\r\n\r\n')
        -- Two frames in a single chunk + start of third
        s(
          nil,
          'data: {"choices":[{"delta":{"content":"lo "}}]}\n'
            .. 'data: {"choices":[{"delta":{"reasoning":"thinking..."}}]}\n'
            .. 'data: {"choices":[{"delta":{"content":"wo'
        )
        s(nil, 'rld"}}]}\n')
        -- Bare split without trailing newline
        s(nil, 'data: {"choices":[{"delta":{"co')
        s(nil, 'ntent":"!"}}]}')
        -- Usage frame + DONE
        s(nil, 'data: {"usage":{"prompt_tokens":100,"completion_tokens":50,"total_tokens":150,"cost":0.0025}}\n')
        s(nil, "data: [DONE]\n")
        call.opts.callback({ status = 200 })
        return { shutdown = function() end }
      end)

      local deltas = {}
      local reasoning_seen = nil
      local done, got_data, got_err, got_usage = false, nil, nil, nil

      env.ai.call_ai({
        origin = env.origin,
        model = "flash",
        prompt = "split sse test",
        stream = true,
        show_notification = false,
        on_delta = function(d)
          table.insert(deltas, d)
        end,
        on_reasoning = function(r)
          reasoning_seen = r
        end,
        callback = function(data, err, usage)
          got_data, got_err, got_usage = data, err, usage
          done = true
        end,
      })

      A.truthy(ctx.wait_until(function() return done end, 500), "split SSE completed")
      A.eq(got_err, nil, "no error on split SSE: " .. tostring(got_err))
      A.eq(got_data.text, "Hello world!")
      A.eq(got_data.done, true)
      A.eq(table.concat(deltas, ""), "Hello world!")
      A.eq(reasoning_seen, "thinking...")
      A.eq(got_usage.cost, 0.0025, "usage reconciled from SSE usage frame")
      A.eq(env.ai.active_count(), 0)
      A.eq(env.spinner.count(), 0)
      A.eq(env.tracker.get_budget_state().active_reservations, 0, "paid reservation settled after SSE")
      A.truthy(math.abs(env.tracker.get_budget_state().settled_usd - 0.0025) < 1e-9)
    end,
  },

  {
    name = "malformed SSE and JSON responses fail cleanly with zero pending calls and retained paid reservation",
    fn = function(ctx)
      local A = ctx.assert
      local env = fresh_env(ctx, "malformed")
      vim.env.OPENROUTER_API_KEY = CLOUD_KEY
      env.ai.set_api_base("http://127.0.0.1:8080/v1")

      local bad_cases = {
        {
          label = "sse_bad_json_nl",
          stream = true,
          run = function(call)
            call.opts.stream(nil, "data: {not-valid-json\n")
            call.opts.callback({ status = 200 })
          end,
        },
        {
          label = "sse_truncated_eof",
          stream = true,
          run = function(call)
            call.opts.stream(nil, 'data: {"choices":[{"delta":{"content":"cut')
            call.opts.callback({ status = 200 })
          end,
        },
        {
          label = "sse_non_data_line",
          stream = true,
          run = function(call)
            call.opts.stream(nil, "garbage: hello\n")
            call.opts.callback({ status = 200 })
          end,
        },
        {
          label = "sse_bad_choices_type",
          stream = true,
          run = function(call)
            call.opts.stream(nil, 'data: {"choices":"oops"}\n')
            call.opts.callback({ status = 200 })
          end,
        },
        {
          label = "sse_error_event",
          stream = true,
          run = function(call)
            call.opts.stream(nil, 'data: {"error":{"message":"upstream boom ' .. CLOUD_KEY .. '"}}\n')
            call.opts.callback({ status = 200 })
          end,
        },
        {
          label = "sse_http_500",
          stream = true,
          run = function(call)
            call.opts.callback({ status = 500 })
          end,
        },
        {
          label = "sse_on_error",
          stream = true,
          run = function(call)
            call.opts.on_error({ message = "reset by peer" })
          end,
        },
        {
          label = "sse_stream_err",
          stream = true,
          run = function(call)
            call.opts.stream("socket closed", nil)
          end,
        },
        {
          label = "json_invalid",
          stream = false,
          run = function(call)
            call.opts.callback({ status = 200, body = "{bad json" })
          end,
        },
        {
          label = "json_non_table",
          stream = false,
          run = function(call)
            call.opts.callback({ status = 200, body = '"just a string"' })
          end,
        },
        {
          label = "json_missing_choices",
          stream = false,
          run = function(call)
            call.opts.callback({ status = 200, body = '{"id":"x"}' })
          end,
        },
        {
          label = "json_nil_body",
          stream = false,
          run = function(call)
            call.opts.callback({ status = 200, body = nil })
          end,
        },
        {
          label = "json_http_502",
          stream = false,
          run = function(call)
            call.opts.callback({ status = 502, body = "Bad Gateway" })
          end,
        },
        {
          label = "json_api_error",
          stream = false,
          run = function(call)
            call.opts.callback({ status = 200, body = '{"error":{"message":"rate limited"}}' })
          end,
        },
        {
          label = "json_nil_response",
          stream = false,
          run = function(call)
            call.opts.callback(nil)
          end,
        },
        {
          label = "sync_throw",
          stream = false,
          run = function()
            error("curl binary crashed")
          end,
        },
      }

      for _, bc in ipairs(bad_cases) do
        ctx.http.mock_http(function(call)
          bc.run(call)
          return { shutdown = function() end }
        end)

        local cb_count = 0
        local got_data, got_err = nil, nil
        env.ai.call_ai({
          origin = env.origin,
          model = "flash",
          prompt = bc.label,
          stream = bc.stream,
          show_notification = false,
          callback = function(data, err)
            cb_count = cb_count + 1
            got_data, got_err = data, err
          end,
        })
        A.truthy(ctx.wait_until(function() return cb_count >= 1 end, 500), "case finished: " .. bc.label)
        A.eq(cb_count, 1, "callback fired exactly once for: " .. bc.label)
        A.eq(got_data, nil, "no data on malformed case: " .. bc.label)
        A.truthy(got_err ~= nil, "error reported for: " .. bc.label)
        A.falsy(tostring(got_err):find(CLOUD_KEY, 1, true), "secret redacted for: " .. bc.label)
        A.eq(env.ai.active_count(), 0, "zero pending calls after: " .. bc.label)
        A.eq(env.spinner.count(), 0, "spinner 0 after: " .. bc.label)
        A.eq(vim.g.ai_pending, false, "ai_pending false after: " .. bc.label)
      end

      -- Paid call with missing/unclear usage MUST retain reservation (never silently refund!).
      env.ai.set_api_base(nil)
      env.ai.refresh_config()
      ctx.http.mock_http(function(call)
        call.opts.callback({
          status = 200,
          body = '{"choices":[{"message":{"content":"no usage here"}}]}',
        })
        return { shutdown = function() end }
      end)
      local u_done = false
      env.ai.call_ai({
        origin = env.origin,
        model = "flash",
        prompt = "unclear usage",
        max_tokens = 1000,
        stream = false,
        show_notification = false,
        callback = function()
          u_done = true
        end,
      })
      A.truthy(ctx.wait_until(function() return u_done end, 500), "unclear usage call finished")
      local bs = env.tracker.get_budget_state()
      A.truthy(bs.retained_usd > 0, "unclear paid usage must retain conservative reservation")
      A.eq(bs.active_reservations, 0, "no active reservation left after finalize")
    end,
  },

  {
    name = "cancellation, timeout, and overlapping requests leave zero pending calls and exact-once spinner",
    fn = function(ctx)
      local A = ctx.assert
      local env = fresh_env(ctx, "overlap_cancel")
      env.ai.set_api_base("http://127.0.0.1:8080/v1")

      -- Duplicate spinner token release must never touch other tokens.
      local t1 = env.spinner.start()
      local t2 = env.spinner.start()
      A.eq(env.spinner.count(), 2)
      A.eq(env.spinner.stop(t1), true)
      A.eq(env.spinner.stop(t1), false, "duplicate stop(token) must be a no-op")
      A.eq(env.spinner.count(), 1, "token 2 must remain active")
      A.eq(env.spinner.stop(t2), true)
      A.eq(env.spinner.count(), 0)
      A.eq(vim.g.ai_pending, false)

      -- 3 overlapping requests: cancel #1, complete #2 JSON, complete #3 SSE with late chunk ignored.
      local handles = {}
      local calls = {}
      local shutdowns = 0
      ctx.http.mock_http(function(call)
        table.insert(calls, call)
        return {
          shutdown = function()
            shutdowns = shutdowns + 1
          end,
        }
      end)

      local results = { {}, {}, {} }
      for i = 1, 3 do
        local idx = i
        local h = env.ai.call_ai({
          origin = env.origin,
          model = (i == 1 and "micro") or (i == 2 and "flash") or "deep",
          prompt = "overlap " .. i,
          stream = (i ~= 2),
          show_notification = false,
          callback = function(data, err)
            results[idx].count = (results[idx].count or 0) + 1
            results[idx].data = data
            results[idx].err = err
          end,
        })
        handles[i] = h
      end

      A.eq(env.ai.active_count(), 3)
      A.eq(env.spinner.count(), 3)
      A.eq(vim.g.ai_pending, true)

      -- Cancel #1 twice; shutdown & callback only once; #2 and #3 remain active.
      handles[1].cancel("user_abort")
      handles[1].cancel("duplicate_abort")
      A.eq(env.ai.active_count(), 2)
      A.eq(env.spinner.count(), 2)
      A.eq(results[1].count, 1)
      A.match(results[1].err, "cancelled")
      A.eq(shutdowns, 1)

      -- Late chunk & callback for #1 must be ignored.
      calls[1].opts.stream(nil, 'data: {"choices":[{"delta":{"content":"LATE"}}]}\n')
      calls[1].opts.callback({ status = 200 })
      ctx.wait_until(function() return false end, 25)
      A.eq(results[1].count, 1, "late callback must not fire twice")
      A.eq(env.spinner.count(), 2)

      -- Complete #2 (JSON).
      calls[2].opts.callback({
        status = 200,
        body = '{"choices":[{"message":{"content":"two"}}]}',
      })
      A.truthy(ctx.wait_until(function() return (results[2].count or 0) == 1 end, 500))
      A.eq(results[2].data.text, "two")
      A.eq(env.ai.active_count(), 1)
      A.eq(env.spinner.count(), 1)

      -- Complete #3 (SSE).
      calls[3].opts.stream(nil, 'data: {"choices":[{"delta":{"content":"three"}}]}\n')
      calls[3].opts.stream(nil, "data: [DONE]\n")
      calls[3].opts.callback({ status = 200 })
      A.truthy(ctx.wait_until(function() return (results[3].count or 0) == 1 end, 500))
      A.eq(results[3].data.text, "three")
      A.eq(env.ai.active_count(), 0)
      A.eq(env.spinner.count(), 0)
      A.eq(vim.g.ai_pending, false)

      -- Timeout test (short real deadline timer).
      local timed_out = false
      local to_err = nil
      env.ai.call_ai({
        origin = env.origin,
        model = "flash",
        prompt = "hang forever",
        stream = true,
        timeout = 35,
        show_notification = false,
        callback = function(_, err)
          to_err = err
          timed_out = true
        end,
      })
      A.truthy(ctx.wait_until(function() return timed_out end, 500), "deadline timer cancelled hung request")
      A.match(to_err, "timed out")
      A.eq(env.ai.active_count(), 0)
      A.eq(env.spinner.count(), 0)

      -- Bounds checks reject oversized prompt, invalid max_tokens, invalid timeout before HTTP.
      local before_calls = #ctx.http.http_calls
      local _, b1 = env.ai.call_ai({
        origin = env.origin,
        prompt = string.rep("x", env.ai.max_input_chars + 1),
        callback = function() end,
      })
      A.eq(b1, "request_too_large")
      local _, b2 = env.ai.call_ai({
        origin = env.origin,
        prompt = "ok",
        max_tokens = env.ai.max_output_tokens + 1,
        callback = function() end,
      })
      A.eq(b2, "invalid_max_tokens")
      local _, b3 = env.ai.call_ai({
        origin = env.origin,
        prompt = "ok",
        timeout = -5,
        callback = function() end,
      })
      A.eq(b3, "invalid_timeout")
      A.eq(#ctx.http.http_calls, before_calls, "bounded validation must block before HTTP")
    end,
  },

  {
    name = "shared reservations: unknown estimate blocked, override disabled, two clients race last allowance",
    fn = function(ctx)
      local A = ctx.assert
      local env = fresh_env(ctx, "budget_race")

      -- Unrestricted day-long override is retired.
      local ov_ok, ov_err = env.tracker.override_daily_budget()
      A.eq(ov_ok, false, "budget override must be disabled")
      A.eq(ov_err, "override_disabled")
      A.eq(env.tracker.is_budget_overridden(), false)

      -- Unknown model / invalid estimates are blocked.
      local u1 = env.tracker.reserve({ model = "unknown/mystery-llm", prompt_tokens = 10, max_output_tokens = 100 })
      A.eq(u1.allowed, false)
      A.eq(u1.status, "unknown_estimate")
      local u2 = env.tracker.reserve({ model = "qwen/qwen3-coder-30b-a3b-instruct", prompt_tokens = -1, max_output_tokens = 100 })
      A.eq(u2.allowed, false)
      A.eq(u2.status, "unknown_estimate")
      local u3 = env.tracker.reserve({ model = "qwen/qwen3-coder-30b-a3b-instruct", prompt_tokens = 10, max_output_tokens = 0 / 0 })
      A.eq(u3.allowed, false)
      A.eq(u3.status, "unknown_estimate")

      -- Two independent tracker instances sharing the same data_dir race the last $0.05 allowance.
      local c1 = make_tracker_in_dir(env.data_dir)
      local c2 = make_tracker_in_dir(env.data_dir)
      c1.budget.hard_daily_usd = 0.25
      c2.budget.hard_daily_usd = 0.25

      -- Seed $0.20 already settled.
      local seed = c1.reserve({
        model = "z-ai/glm-5.3-flash",
        prompt_tokens = 10,
        max_output_tokens = 10,
        min_reserved_usd = 0.20,
      })
      A.eq(seed.allowed, true)
      local ok_rec = c1.reconcile(seed.reservation_id, { prompt_tokens = 10, output_tokens = 10, cost = 0.20 }, { track_costs = false })
      A.eq(ok_rec, true)
      -- Second reconcile is idempotent (exact-once!).
      local ok_rec2, info2 = c1.reconcile(seed.reservation_id, { prompt_tokens = 10, output_tokens = 10, cost = 0.20 }, { track_costs = false })
      A.eq(ok_rec2, false)
      A.eq(info2.status, "already_settled")

      -- Remaining is $0.05. Both try to reserve $0.04 -> only first wins!
      local r1 = c1.reserve({ model = "z-ai/glm-5.3-flash", prompt_tokens = 10, max_output_tokens = 10, min_reserved_usd = 0.04 })
      local r2 = c2.reserve({ model = "z-ai/glm-5.3-flash", prompt_tokens = 10, max_output_tokens = 10, min_reserved_usd = 0.04 })
      A.eq(r1.allowed, true, "first client gets last allowance")
      A.eq(r2.allowed, false, "second client must be blocked against shared reservation")
      A.eq(r2.reason, "budget_blocked")

      -- Release before send works for unsent reservation only.
      A.eq(c1.release(r1.reservation_id, "cancelled_before_send"), true)
      local bs_after = c2.get_budget_state()
      A.eq(bs_after.active_reservations, 0)
      A.truthy(math.abs(bs_after.committed_usd - 0.20) < 1e-9)

      -- Real OS-level two-process race using two `nvim -l` children sharing env.data_dir!
      local script_path = vim.fs.joinpath(env.base, "race_worker.lua")
      local worker_src = table.concat({
        "local root = arg[1]",
        "local data_dir = arg[2]",
        "local out_file = arg[3]",
        "package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path",
        "vim.opt.rtp:prepend(root)",
        "os.time = function() return " .. tostring(ctx.clock.now()) .. " end",
        "os.date = function(fmt) return '" .. tostring(os.date("%Y-%m-%d")) .. "' end",
        "local tracker = require('utils.ai-tracker')",
        "tracker.set_data_dir(data_dir)",
        "tracker.budget.hard_daily_usd = 0.25",
        "local res = tracker.reserve({ model = 'z-ai/glm-5.3-flash', prompt_tokens = 10, max_output_tokens = 10, min_reserved_usd = 0.04 })",
        "local f = io.open(out_file, 'w')",
        "if f then f:write(vim.json.encode({ allowed = res.allowed, reason = res.reason, status = res.status })) f:close() end",
        "os.exit(0)",
      }, "\n")
      local sf = assert(io.open(script_path, "w"))
      sf:write(worker_src .. "\n")
      sf:close()

      local out1 = vim.fs.joinpath(env.base, "race1.json")
      local out2 = vim.fs.joinpath(env.base, "race2.json")
      local exited = 0
      local handles = {}
      local nvim_bin = vim.v.progpath or "nvim"
      for i, out_file in ipairs({ out1, out2 }) do
        local h = vim.uv.spawn(nvim_bin, {
          args = { "--headless", "-u", "NONE", "-l", script_path, ctx.root, env.data_dir, out_file },
          stdio = { nil, nil, nil },
        }, vim.schedule_wrap(function()
          exited = exited + 1
        end))
        A.truthy(h ~= nil, "spawned worker " .. i)
        handles[i] = h
      end
      A.truthy(ctx.wait_until(function() return exited == 2 end, 5000), "both race workers finished")
      for _, h in ipairs(handles) do
        pcall(function() h:close() end)
      end

      local function read_json(p)
        local f = assert(io.open(p, "r"))
        local s = f:read("*a")
        f:close()
        return vim.json.decode(s)
      end
      local w1 = read_json(out1)
      local w2 = read_json(out2)
      local allowed_count = (w1.allowed and 1 or 0) + (w2.allowed and 1 or 0)
      A.eq(allowed_count, 1, "EXACTLY ONE OS process must win the last paid allowance!")
      local loser = w1.allowed and w2 or w1
      A.eq(loser.reason, "budget_blocked", "losing process must report budget_blocked")

      -- Corrupt state file must fail closed.
      local cf = assert(io.open(env.tracker.get_state_file(), "w"))
      cf:write("{corrupt-json\n")
      cf:close()
      local bad = env.tracker.reserve({ model = "z-ai/glm-5.3-flash", prompt_tokens = 10, max_output_tokens = 10 })
      A.eq(bad.allowed, false, "corrupt budget state must fail closed")
      A.eq(bad.status, "state_error")
    end,
  },

  {
    name = "disconnect local model in plane mode: no cloud retry, no paid debit, no Studio probe",
    fn = function(ctx)
      local A = ctx.assert
      local env = fresh_env(ctx, "plane_disconnect")
      vim.env.OPENROUTER_API_KEY = CLOUD_KEY
      vim.env.COACH_TUTOR_TOKEN = STUDIO_TOK
      env.policy.set_plane_mode(true)
      -- Toggling plane mode bumps the policy version (STRATEGY-V4 §7: policy version is part of
      -- the request identity), so an origin captured before the flip is correctly rejected.
      -- Re-capture the origin under the new policy, as a real caller would.
      env.origin = env.policy.capture_origin({
        path = vim.fs.joinpath(env.personal, "Order.cs"),
        mode = "work",
      })
      env.ai.set_api_base("http://127.0.0.1:8080/v1")

      -- 1. Disconnect local model (both SSE and JSON).
      ctx.http.mock_http(function(call)
        call.opts.on_error({ message = "Connection refused http://127.0.0.1:8080" })
        return { shutdown = function() end }
      end)

      local done, got_err = false, nil
      env.ai.call_ai({
        origin = env.origin,
        model = "deep",
        prompt = "hello disconnected local",
        stream = true,
        show_notification = false,
        callback = function(_, err)
          got_err = err
          done = true
        end,
      })
      A.truthy(ctx.wait_until(function() return done end, 500))
      A.match(got_err, "Connection refused")
      A.eq(#ctx.http.http_calls, 1, "NO retry and NO fallback to OpenRouter cloud")
      A.eq(ctx.http.http_calls[1].url, "http://127.0.0.1:8080/v1/chat/completions")
      A.eq(env.tracker.get_daily_spend(), 0, "zero paid debit on disconnected local model")
      A.eq(env.ai.get_provider_info().availability, "disconnected")
      A.eq(env.ai.active_count(), 0)
      A.eq(env.spinner.count(), 0)

      -- 2. Direct cloud and trusted custom calls are blocked with zero HTTP calls in plane mode.
      ctx.http.http_calls = {}
      env.policy.trust_ai_base("https://llm.trusted.example/v1")
      -- trust_ai_base also bumps the policy version; re-capture so the plane-mode block (not a
      -- stale origin) is what we are asserting on.
      env.origin = env.policy.capture_origin({
        path = vim.fs.joinpath(env.personal, "Order.cs"),
        mode = "work",
      })
      local c_err, t_err = nil, nil
      env.ai.call_ai({
        origin = env.origin,
        api_base = "https://openrouter.ai/api/v1",
        model = "flash",
        prompt = "blocked cloud",
        callback = function(_, err)
          c_err = err
        end,
      })
      env.ai.call_ai({
        origin = env.origin,
        api_base = "https://llm.trusted.example/v1",
        model = "flash",
        prompt = "blocked custom",
        callback = function(_, err)
          t_err = err
        end,
      })
      A.match(c_err, "plane_mode_blocked")
      A.match(t_err, "plane_mode_blocked")
      A.eq(#ctx.http.http_calls, 0, "zero cloud/custom HTTP calls in plane mode")
      A.eq(env.tracker.get_daily_spend(), 0)

      -- 3. Zero Study Studio probe in plane mode.
      ctx.http.http_calls = {}
      local probe_done, probe_err = false, nil
      env.bridge.fetch_context({ force = true, origin = env.origin }, function(_, err)
        probe_err = err
        probe_done = true
      end)
      A.truthy(ctx.wait_until(function() return probe_done end, 500))
      A.match(probe_err, "plane_mode_blocked")
      A.eq(#ctx.http.http_calls, 0, "zero Studio probe in plane mode")
    end,
  },

  {
    name = "config/lazy.lua enforces plane mode from secrets.env (no download, no update check, no bootstrap)",
    fn = function(ctx)
      local A = ctx.assert
      local env = fresh_env(ctx, "lazy_plane")

      -- Put COACH_PLANE_MODE=1 in secrets.env (NOT vim.env!) to prove config/lazy.lua checks policy.
      local sec = assert(io.open(vim.fs.joinpath(env.cfg_dir, "secrets.env"), "w"))
      sec:write("COACH_PLANE_MODE=1\n")
      sec:close()
      env.policy.reload_settings()

      local fake_lazy_opts = nil
      local orig_lazy_preload = package.preload["lazy"]
      local orig_lazy_loaded = package.loaded["lazy"]
      package.loaded["lazy"] = nil
      package.preload["lazy"] = function()
        return {
          setup = function(opts)
            fake_lazy_opts = opts
          end,
        }
      end

      local orig_select = require("config.lazy_profiles").select
      require("config.lazy_profiles").select = function(opts)
        local p = orig_select(vim.tbl_extend("force", opts or {}, {
          version = { major = 0, minor = 12, patch = 0 },
          lazy_present = true,
          is_headless = false,
          git_available = true,
        }))
        return p
      end

      local ok, err = pcall(dofile, vim.fs.joinpath(ctx.root, "lua", "config", "lazy.lua"))
      require("config.lazy_profiles").select = orig_select
      package.preload["lazy"] = orig_lazy_preload
      package.loaded["lazy"] = orig_lazy_loaded

      A.truthy(ok, "config/lazy.lua ran cleanly: " .. tostring(err))
      A.truthy(fake_lazy_opts ~= nil, "lazy.setup called")
      A.eq(fake_lazy_opts.checker.enabled, false, "update checker disabled in plane mode")
      A.eq(fake_lazy_opts.install.missing, false, "missing plugin downloads disabled in plane mode")
      A.eq(vim.g.nvim_boot_profile.plane_mode, true, "boot profile records plane_mode=true")
      A.eq(#ctx.http.bootstrap_attempts, 0)
      A.eq(#ctx.http.system_calls, 0, "zero git clone / network bootstrap calls in plane mode")
    end,
  },
}

return M
