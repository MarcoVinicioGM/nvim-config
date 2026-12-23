-- tests/suites/routing.lua
-- Model preset slugs, deterministic automatic tier selection (pick_tier / resolve_tier),
-- loopback local forcing, and caller auto-routing integration.

local M = {}

local function setup_env(ctx, tag)
  local policy = require("coach.policy")
  local ai = require("config.ai")
  local tracker = require("utils.ai-tracker")
  local spinner = require("utils.ai-spinner")
  local ai_tools = require("ai-tools")

  ai.cancel_all("routing_reset")
  spinner.reset()
  policy.reset()
  ctx.http.reset()
  ai_tools.reset_state_for_tests()

  local base = ctx.storage.path("routing-" .. tag)
  local personal = vim.fs.joinpath(base, "personal")
  local data_dir = vim.fs.joinpath(base, "data")
  local cfg_dir = vim.fs.joinpath(base, "config")
  vim.fn.mkdir(personal, "p")
  vim.fn.mkdir(data_dir, "p")
  vim.fn.mkdir(cfg_dir, "p")

  policy.set_personal_roots({ personal })
  policy.set_secrets_path(vim.fs.joinpath(cfg_dir, "secrets.env"))
  vim.env.OPENROUTER_API_KEY = "sk-or-routing-test"
  vim.env.AI_API_BASE = nil
  vim.env.AI_LOCAL_MODEL = nil
  vim.env.COACH_PLANE_MODE = nil

  tracker.set_data_dir(data_dir)
  tracker.budget.soft_daily_usd = 0.10
  tracker.budget.hard_daily_usd = 0.25
  tracker.reset_stats()

  ai.set_api_base(nil)
  ai.refresh_config({ reload_settings = true })

  return {
    base = base,
    personal = personal,
    data_dir = data_dir,
    policy = policy,
    ai = ai,
    tracker = tracker,
    ai_tools = ai_tools,
  }
end

M.tests = {
  {
    name = "model_slugs_default_model_and_tracker_pricing",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "slugs")
      local ai = env.ai
      local tracker = env.tracker

      A.eq(ai.models.micro, "openai/gpt-oss-20b", "micro preset slug")
      A.eq(ai.models.flash, "deepseek/deepseek-v4.1-flash-1214", "flash preset slug")
      A.eq(ai.models.deep, "deepseek/deepseek-v4-pro", "deep preset slug")
      A.eq(ai.default_model, "flash", "cloud default_model must be flash")
      A.eq(ai.resolve_model(nil), ai.models.flash, "resolve_model(nil) returns default flash slug")
      A.eq(ai.resolve_model("auto"), ai.models.flash, "resolve_model('auto') with no opts returns flash slug")

      -- All three preset models must have known pricing in ai-tracker so paid admission never rejects them.
      A.truthy(tracker.is_known_model(ai.models.micro), "micro model has pricing")
      A.truthy(tracker.is_known_model(ai.models.flash), "flash model has pricing")
      A.truthy(tracker.is_known_model(ai.models.deep), "deep model has pricing")

      -- Loopback sets default_model to "local" and sets M.models["local"].
      ai.set_api_base("http://127.0.0.1:8080/v1")
      A.eq(ai.default_model, "local", "loopback default_model must be local")
      A.eq(ai.models["local"], "local", "loopback sets M.models['local']")
      ai.set_api_base(nil)
      A.eq(ai.default_model, "flash", "restoring cloud base restores flash default_model")
    end,
  },

  {
    name = "pick_tier_and_resolve_tier_boundaries",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "boundaries")
      local ai = env.ai
      local tp = ai.tier_policy

      A.truthy(type(tp) == "table", "M.tier_policy must be exposed")
      A.eq(tp.deep_min_chars, 12000, "deep_min_chars threshold documented and exposed")
      A.eq(tp.micro_max_chars, 4000, "micro_max_chars threshold documented and exposed")

      -- Tiny deterministic ops -> micro
      A.eq(ai.pick_tier({ operation = "Commit Message", prompt = "x" }), "micro", "tiny Commit Message -> micro")
      A.eq(ai.pick_tier({ operation = "Docstring", prompt = "int Add(int a, int b) => a + b;" }), "micro", "tiny Docstring -> micro")
      A.eq(
        ai.pick_tier({ operation = "Commit Message", prompt = string.rep("a", tp.micro_max_chars) }),
        "micro",
        "Commit Message at exact micro_max_chars -> micro"
      )
      A.eq(
        ai.pick_tier({ operation = "Commit Message", prompt = string.rep("a", tp.micro_max_chars + 1) }),
        "flash",
        "Commit Message just above micro_max_chars -> flash"
      )

      -- Modest prompts & mid explain -> flash
      A.eq(ai.pick_tier({ prompt = "What does IDisposable do?" }), "flash", "modest general prompt -> flash")
      A.eq(
        ai.pick_tier({ operation = "Explain/Fix", prompt = "Explain this short method:\nint Foo() { return 1; }" }),
        "flash",
        "mid prompt explain -> flash"
      )
      A.eq(
        ai.pick_tier({ prompt = string.rep("a", tp.deep_min_chars) }),
        "flash",
        "plain prompt at exact deep_min_chars boundary stays flash"
      )

      -- >12k char prompt -> deep
      A.eq(
        ai.pick_tier({ prompt = string.rep("a", tp.deep_min_chars + 1) }),
        "deep",
        ">12k char prompt -> deep"
      )
      A.eq(
        ai.pick_tier({ prompt = string.rep("a", 60000) }),
        "deep",
        "60k char prompt -> deep"
      )
      A.eq(
        ai.pick_tier({ prompt = string.rep("a", 5000), system = string.rep("b", 4000), context = string.rep("c", 4000) }),
        "deep",
        "combined prompt + system + context > 12k -> deep"
      )

      -- Reasoning operations: long or code+fix -> deep; Coach L4/L5 and Deep -> deep
      A.eq(
        ai.pick_tier({ operation = "Explain/Fix", prompt = string.rep("x", tp.reasoning_deep_min_chars) }),
        "deep",
        "long Explain/Fix >= reasoning_deep_min_chars -> deep"
      )
      A.eq(
        ai.pick_tier({
          operation = "Explain/Fix",
          prompt = "Error: NullReferenceException\n```csharp\n" .. string.rep("x", tp.reasoning_code_min_chars) .. "\n```",
        }),
        "deep",
        "code + fix/error Explain/Fix >= reasoning_code_min_chars -> deep"
      )
      A.eq(ai.pick_tier({ operation = "Deep", prompt = "short" }), "deep", "explicit Deep op -> deep")
      A.eq(ai.pick_tier({ operation = "Coach CA2000 L4", prompt = "short" }), "deep", "Coach L4 op -> deep")
      A.eq(ai.pick_tier({ operation = "Coach CA2000 L5", prompt = "short" }), "deep", "Coach L5 op -> deep")

      -- Explicit preset keys honored unchanged by resolve_tier and pick_tier
      A.eq(ai.resolve_tier("deep", { operation = "Commit Message", prompt = "x" }), "deep", "explicit deep honored")
      A.eq(ai.resolve_tier("micro", { prompt = string.rep("a", 20000) }), "micro", "explicit micro honored")
      A.eq(ai.resolve_tier("flash", { prompt = string.rep("a", 20000) }), "flash", "explicit flash honored")
      A.eq(ai.resolve_tier("auto", { operation = "Commit Message", prompt = "x" }), "micro", "'auto' delegates to pick_tier")
      A.eq(ai.resolve_tier(nil, { prompt = string.rep("a", 20000) }), "deep", "nil delegates to pick_tier")

      -- Loopback forces local across pick_tier, resolve_tier, and resolve_model
      A.eq(
        ai.pick_tier({ prompt = string.rep("a", 20000), api_base = "http://127.0.0.1:8080/v1" }),
        "local",
        "loopback forces local in pick_tier"
      )
      A.eq(
        ai.resolve_tier("deep", { prompt = "x", api_base = "http://127.0.0.1:8080/v1" }),
        "local",
        "loopback forces local in resolve_tier even for explicit deep"
      )
      A.eq(
        ai.resolve_model("deep", { api_base = "http://127.0.0.1:8080/v1" }),
        "local",
        "loopback forces local model in resolve_model"
      )
    end,
  },

  {
    name = "callers_auto_route_while_coach_escalation_keeps_deep",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "callers")
      local ai = env.ai
      local ai_tools = env.ai_tools
      local ladder = require("coach.ladder")
      local policy = env.policy

      local file_path = vim.fs.joinpath(env.personal, "Demo.cs")
      local f = assert(io.open(file_path, "w"))
      f:write("class Demo { int Add(int a, int b) => a + b; }\n")
      f:close()
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, file_path)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "class Demo { int Add(int a, int b) => a + b; }" })
      vim.bo[buf].filetype = "cs"
      vim.api.nvim_set_current_buf(buf)

      local origin = policy.capture_origin({ bufnr = buf })
      local sent_models = {}

      ctx.http.mock_http(function(call)
        local body = vim.json.decode(call.opts.body)
        table.insert(sent_models, body.model)
        if call.opts.stream then
          call.opts.stream(nil, 'data: {"choices":[{"delta":{"content":"ok"}}]}\n')
          call.opts.stream(nil, "data: [DONE]\n")
          call.opts.callback({ status = 200 })
        else
          call.opts.callback({
            status = 200,
            body = vim.json.encode({
              choices = { { message = { content = "ok" } } },
              usage = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15, cost = 0.0001 },
            }),
          })
        end
        return { shutdown = function() end }
      end)

      -- 1. ai.call_ai with nil model auto-routes Commit Message -> micro, modest -> flash, >12k -> deep.
      local done = 0
      ai.call_ai({
        origin = origin,
        operation = "Commit Message",
        prompt = "diff --git a/a b/b\n+ok",
        stream = false,
        show_notification = false,
        callback = function() done = done + 1 end,
      })
      ai.call_ai({
        origin = origin,
        operation = "Explain/Fix",
        prompt = "Explain int Add(int a, int b) => a + b;",
        stream = false,
        show_notification = false,
        callback = function() done = done + 1 end,
      })
      ai.call_ai({
        origin = origin,
        operation = "Question",
        prompt = string.rep("x", 13000),
        stream = false,
        show_notification = false,
        callback = function() done = done + 1 end,
      })
      A.truthy(ctx.wait_until(function() return done == 3 end, 500), "3 auto-routed calls completed")
      A.eq(sent_models[1], ai.models.micro, "Commit Message auto-routed to micro")
      A.eq(sent_models[2], ai.models.flash, "short Explain/Fix auto-routed to flash")
      A.eq(sent_models[3], ai.models.deep, ">12k prompt auto-routed to deep")

      -- 2. ai-tools.send_request omits hardcoded model so docstring -> micro and modest explain -> flash.
      sent_models = {}
      ai_tools.send_request({
        origin = origin,
        title = "Docstring",
        prompt = "Write a docstring for int Add(int a, int b) => a + b;",
      })
      A.truthy(ctx.wait_until(function() return #sent_models == 1 end, 500), "ai-tools Docstring sent")
      A.eq(sent_models[1], ai.models.micro, "ai-tools Docstring auto-routed to micro")

      ai_tools.send_request({
        origin = origin,
        title = "Explain/Fix",
        prompt = "Analyze this short cs code: int x = 1;",
      })
      A.truthy(ctx.wait_until(function() return #sent_models == 2 end, 500), "ai-tools short Explain sent")
      A.eq(sent_models[2], ai.models.flash, "ai-tools short Explain auto-routed to flash")

      -- 3. Coach ladder L4/L5 escalation keeps explicit "deep".
      local captured_tier = nil
      local ep = ladder.new_episode({
        rule_id = "CA2000",
        bufnr = buf,
        project_root = env.personal,
        canonical_root = env.personal,
        mode = "work",
      })
      ladder.reduce(ep, { type = "open" })
      ladder.fetch_escalation(ep, 5, "var s = new StreamWriter(\"x\");", {
        origin = origin,
        confirmed = true,
        transport = function(t_opts)
          captured_tier = t_opts.model
          t_opts.callback({ text = "using var s = new StreamWriter(\"x\");" }, nil, { cost = 0.0001 })
        end,
      }, function() end)
      A.eq(captured_tier, "deep", "coach ladder L4/L5 escalation keeps explicit deep tier")

      -- 4. mentor-rag config.model defaults to nil (auto) instead of hardcoded micro.
      local mentor = require("mentor-rag")
      mentor.reset_state_for_tests()
      A.eq(mentor.get_config().model, nil, "mentor-rag defaults to auto tier (nil)")

      ai_tools.reset_state_for_tests()
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end,
  },
}

return M
