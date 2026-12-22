local M = {}
local ai = require("config.ai")
local ui = require("utils.ui-helpers")
local lsp_ctx = require("utils.lsp-context")
local apply = require("utils.ai-apply")
local policy = require("coach.policy")

-- ==================== STATE ====================
local buf_mgr = ui.create_buffer_manager("AI-Tools")
local win_mgr = ui.create_window_manager(buf_mgr)
local last_model = "flash"
local last_context = nil -- { target, filetype, errors }

-- ==================== STREAMING RENDER ====================
-- Reasoning models (the "deep" tier) emit thinking tokens before the answer.
-- They render as a dim blockquote so the wait is visible progress, and get
-- replaced by the answer the moment content starts arriving.
local function render_streaming(title_suffix, on_done)
  local buf = buf_mgr.get()
  buf_mgr.clear()
  buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = true

  local win = win_mgr.show({ title = " AI: " .. title_suffix .. " ", footer = " streaming… " })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "…" })
  local content_started = false

  local function write(lines)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
    end
    vim.bo[buf].modifiable = false
  end

  return function(delta, full_text)
    content_started = true
    write(vim.split(full_text, "\n"))
  end, function() end, function(reasoning_full)
    if content_started then
      return
    end
    local lines = { "> 💭 thinking…" }
    for _, l in ipairs(vim.split(reasoning_full, "\n")) do
      table.insert(lines, "> " .. l)
    end
    write(lines)
  end
end

-- ==================== RESULT WINDOW ====================
local function show_result(model_name, title_suffix, text, usage, req_opts)
  req_opts = req_opts or {}
  local buf = buf_mgr.get()
  vim.bo[buf].modifiable = true
  buf_mgr.set_lines(vim.split(text, "\n"))
  buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false

  win_mgr.show({
    title = " AI: " .. (title_suffix or "") .. " ",
    footer = " a follow-up | r apply | q close ",
    extra_keymaps = {
      {
        key = "a",
        desc = "Ask Follow-up",
        action = function()
          vim.ui.input({ prompt = "Follow-up: " }, function(input)
            if not input or input == "" then
              return
            end
            M.send_request({
              origin = req_opts.origin,
              model = model_name,
              prompt = "CONTEXT:\n" .. text .. "\n\nFOLLOW-UP:\n" .. input,
              title = "Follow Up",
              temperature = 0.7,
              max_tokens = req_opts.max_tokens,
              target = req_opts.target,
              open_buffer = req_opts.open_buffer,
              filetype = req_opts.filetype,
            })
          end)
        end,
      },
      {
        key = "r",
        desc = "Apply first code block",
        action = function()
          local target = req_opts.target or (last_context and last_context.target) or apply.get_target()
          apply.offer(target, text, {
            open_buffer = req_opts.open_buffer,
            filetype = req_opts.filetype,
          })
        end,
      },
    },
  })
end

-- ==================== REQUEST ====================
-- req = { prompt, system, model, title, temperature, max_tokens, target, open_buffer, filetype, origin }
function M.send_request(req)
  local origin = req.origin or policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
  local auth = policy.authorize_ai_request({ origin = origin, model = req.model })
  if not auth.allowed then
    vim.notify("AI request blocked by policy: " .. tostring(auth.reason), vim.log.levels.WARN, { title = "AI Policy" })
    return false, auth.reason
  end

  last_model = req.model or last_model

  local on_delta, on_finish, on_reasoning = render_streaming(req.title or "Response")

  ai.call_ai({
    origin = origin,
    model = req.model,
    prompt = req.prompt,
    system = req.system,
    temperature = req.temperature,
    max_tokens = req.max_tokens,
    operation = req.title or "AI Call",
    stream = true,
    on_delta = on_delta,
    on_reasoning = on_reasoning,
    callback = function(data, error, usage)
      if error then
        on_finish()
        vim.bo[buf_mgr.get()].modifiable = true
        buf_mgr.set_lines({ "**Error**: " .. error })
        buf_mgr.set_filetype("markdown")
        vim.bo[buf_mgr.get()].modifiable = false
        win_mgr.show({ title = " AI Error " })
        return
      end
      on_finish()
      show_result(req.model or last_model, req.title, data.text, usage, {
        max_tokens = req.max_tokens,
        target = req.target,
        open_buffer = req.open_buffer,
        filetype = req.filetype,
        origin = origin,
      })
    end,
  })
  return true, nil
end

-- ==================== INTENTS ====================
local INTENTS = {
  explain = {
    title = "Explain/Fix",
    model = "deep", -- reasoning tier: quality matters more than latency here
    temperature = 0.1,
    open_buffer = false,
    -- Reasoning models burn tokens thinking; give them room.
    max_tokens = 8192,
    build = function(ctx)
      if ctx.errors ~= "" then
        return "Act as a Senior Code Reviewer fixing a bug in "
          .. ctx.filetype
          .. ".\n1. **Diagnosis**: Explain root cause.\n2. **The Fix**: Provide the corrected code in ONE code block.\n3. **Best Practice**: Prevention.\n\nError: "
          .. ctx.errors
          .. "\nCode Context:\n"
          .. ctx.code
      end
      return "Analyze this "
        .. ctx.filetype
        .. " code as a Senior Engineer.\n1. **Architecture**: Goal summary.\n2. **Critical Mechanics**: Complex logic details.\n3. **Gotchas**: Runtime issues.\n\nCode:\n"
        .. ctx.code
    end,
  },
  test = {
    title = "Unit Test",
    model = "flash",
    temperature = 0.2,
    open_buffer = true,
    build = function(ctx)
      return "Write a Unit Test for this "
        .. ctx.filetype
        .. " code. Use standard libs. Include edge cases. Return ONLY the code in a single code block.\n\nCode:\n"
        .. ctx.code
    end,
  },
  docstring = {
    title = "Docstring",
    model = "micro",
    temperature = 0.3,
    open_buffer = false,
    build = function(ctx)
      return "Write a "
        .. ctx.filetype
        .. " Docstring/XML comment for the following code. Return ONLY the comment in a single code block, positioned to be inserted above the code.\n\nCode:\n"
        .. ctx.code
    end,
  },
  refactor = {
    title = "Refactor",
    model = "flash",
    temperature = 0.4,
    open_buffer = false,
    build = function(ctx)
      return "Refactor this "
        .. ctx.filetype
        .. " code for performance/readability. Return the full refactored code in ONE code block (it will be diffed against the original), then briefly explain the changes.\n\nCode:\n"
        .. ctx.code
    end,
  },
}

local function gather_context(intent)
  local code, errors = ui.get_context_data()
  local filetype = vim.bo.filetype
  local target = apply.get_target()
  -- For "replace" targets, use the captured target lines as canonical context.
  if target.kind == "replace" and intent ~= "explain" then
    code = table.concat(target.original, "\n")
  end
  return {
    code = code,
    errors = errors,
    filetype = filetype,
    target = target,
  }
end

-- ==================== STUDY-MODE SOCRATIC GUARD (PLAN §4 Rank 9) ====================
-- In study mode on a .cs buffer with an active coach finding at the cursor,
-- <leader>ae and <leader>aw first offer the Coach card ([n] next hint / [a] continue to AI,
-- logging bypassed_ladder = true). Work mode leaves these tools direct.
local function maybe_socratic_guard(action_label, continue_fn, opts)
  if opts and opts.skip_socratic_guard then
    continue_fn()
    return
  end
  if vim.bo.filetype ~= "cs" then
    continue_fn()
    return
  end
  local ok_lad, ladder = pcall(require, "coach.ladder")
  local ok_ui, coach_ui = pcall(require, "coach.ui")
  if not (ok_lad and ok_ui and ladder.get_mode and ladder.find_episode_at and coach_ui.open_guard_card) then
    continue_fn()
    return
  end
  if ladder.get_mode() ~= "study" then
    continue_fn()
    return
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
  local ep = ladder.find_episode_at(bufnr, lnum, 1)
  if not ep then
    continue_fn()
    return
  end
  coach_ui.open_guard_card(ep, action_label, continue_fn)
end

-- M.ask(intent, opts)
-- opts = { model = "...", user_prompt = "...", skip_socratic_guard = bool }
-- Also accepts legacy M.ask(model_name, intent) if second arg is a string.
function M.ask(intent, opts)
  if type(opts) == "string" then
    local legacy_model = intent
    intent = opts
    opts = { model = legacy_model }
  end
  opts = opts or {}

  -- General question: no buffer context, no apply flow.
  if intent == "ask_general" then
    if opts.user_prompt and opts.user_prompt ~= "" then
      M.send_request({
        model = opts.model or "flash",
        prompt = opts.user_prompt,
        title = "Question",
        temperature = 0.7,
      })
      return
    end
    vim.ui.input({ prompt = "Ask AI: " }, function(input)
      if not input or input == "" then
        return
      end
      M.send_request({ model = opts.model or "flash", prompt = input, title = "Question", temperature = 0.7 })
    end)
    return
  end

  if intent == "ask_code" then
    local function dispatch_code_question(input)
      local ctx = gather_context(intent)
      last_context = ctx
      local prompt = string.format(
        "Question: %s\n\nFiletype: %s\nError Context: %s\n\nCode:\n%s",
        input,
        ctx.filetype,
        ctx.errors,
        ctx.code
      )
      M.send_request({
        model = opts.model or "flash",
        prompt = prompt,
        title = "Code Question",
        temperature = 0.7,
        target = ctx.target,
        filetype = ctx.filetype,
      })
    end

    if opts.user_prompt and opts.user_prompt ~= "" then
      dispatch_code_question(opts.user_prompt)
      return
    end

    vim.ui.input({ prompt = "Ask about Code: " }, function(input)
      if not input or input == "" then
        return
      end
      dispatch_code_question(input)
    end)
    return
  end

  local spec = INTENTS[intent]
  if not spec then
    return vim.notify("Unknown intent: " .. tostring(intent), vim.log.levels.ERROR)
  end

  local function dispatch_intent()
    local origin = policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
    local pre_auth = policy.authorize_ai_request({ origin = origin, model = opts.model or spec.model })
    if not pre_auth.allowed then
      vim.notify("AI request blocked by policy: " .. tostring(pre_auth.reason), vim.log.levels.WARN, { title = "AI Policy" })
      return
    end
    lsp_ctx.get_implementation_context(function(impl_code, source_lbl)
      local ok_orig = policy.verify_origin(origin)
      if not ok_orig then
        vim.notify("AI request cancelled: buffer origin drifted.", vim.log.levels.WARN, { title = "AI Policy" })
        return
      end
      local ctx = gather_context(intent)
      last_context = ctx
      if impl_code then
        ctx.code = ctx.code .. "\n\n### Linked Code (" .. source_lbl .. "):\n" .. impl_code
        vim.notify("Linked context added: " .. source_lbl, vim.log.levels.INFO)
      end

      local prompt = spec.build(ctx)
      if opts.user_prompt and opts.user_prompt ~= "" then
        prompt = prompt .. "\n\nUser request:\n" .. opts.user_prompt
      end

      M.send_request({
        origin = origin,
        model = opts.model or spec.model,
        prompt = prompt,
        title = spec.title,
        temperature = spec.temperature,
        max_tokens = spec.max_tokens,
        target = ctx.target,
        open_buffer = spec.open_buffer,
        filetype = ctx.filetype,
      })
    end)
  end

  if intent == "explain" then
    maybe_socratic_guard("<leader>ae (Explain/Fix)", dispatch_intent, opts)
    return
  end

  dispatch_intent()
end

-- ==================== INSTANT CONTEXT (/ zero-input) ====================
-- <leader>aw: no typing. The model reads your cursor context (function,
-- diagnostics, linked implementation) and tells you what you're working on.
function M.explain_here(opts)
  local function dispatch_here()
    local origin = policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
    local pre_auth = policy.authorize_ai_request({ origin = origin, model = "flash" })
    if not pre_auth.allowed then
      vim.notify("AI request blocked by policy: " .. tostring(pre_auth.reason), vim.log.levels.WARN, { title = "AI Policy" })
      return
    end
    lsp_ctx.get_implementation_context(function(impl_code, source_lbl)
      local ok_orig = policy.verify_origin(origin)
      if not ok_orig then
        vim.notify("AI request cancelled: buffer origin drifted.", vim.log.levels.WARN, { title = "AI Policy" })
        return
      end
      local ctx = gather_context("explain")
      last_context = ctx
      if impl_code then
        ctx.code = ctx.code .. "\n\n### Linked Code (" .. source_lbl .. "):\n" .. impl_code
      end

      local prompt
      if ctx.errors ~= "" then
        prompt = "I'm stopped on this code with an error. What am I looking at, why is it failing, and what's the likely fix?\n\nFiletype: "
          .. ctx.filetype
          .. "\nError: "
          .. ctx.errors
          .. "\n\nCode:\n"
          .. ctx.code
      else
        prompt = "What am I working on here? Explain what this code does, how it fits the surrounding file, and anything I should be careful about. Be brief and concrete.\n\nFiletype: "
          .. ctx.filetype
          .. "\n\nCode:\n"
          .. ctx.code
      end

      M.send_request({
        origin = origin,
        model = "flash",
        prompt = prompt,
        title = "Here",
        temperature = 0.1,
        target = ctx.target,
        filetype = ctx.filetype,
      })
    end)
  end

  maybe_socratic_guard("<leader>aw (What is this?)", dispatch_here, opts)
end

-- ==================== SMART ROUTER (System 1) ====================
-- One keymap: type a request, a fast local classifier routes it to the right
-- intent. Falls back to vim.ui.select when the System 1 sidecar is absent.
function M.ask_smart()
  vim.ui.input({ prompt = "AI (describe what you want): " }, function(input)
    if not input or input == "" then
      return
    end
    local ok_s1, system1 = pcall(require, "utils.system1")

    local route = function(label)
      local intent = label
      -- question-ish requests have no buffer target
      if intent == "question" then
        M.send_request({ model = "flash", prompt = input, title = "Question", temperature = 0.7 })
        return
      end
      -- Preserve the user's typed prompt when routing to a code intent
      M.ask(intent, { user_prompt = input })
    end

    if ok_s1 and system1 then
      system1.choice(input, {
        instructions = "What does the user want done with their code?",
        criteria = { "explain", "test", "refactor", "docstring", "question" },
      }, function(result)
        if result and result.confidence and result.confidence >= 0.6 then
          vim.notify(
            string.format("Routed: %s (%.0f%% local)", result.label, result.confidence * 100),
            vim.log.levels.INFO
          )
          route(result.label)
        else
          vim.ui.select(
            { "explain", "test", "refactor", "docstring", "question" },
            { prompt = "Pick intent" },
            function(choice)
              if choice then
                route(choice)
              end
            end
          )
        end
      end)
    else
      vim.ui.select(
        { "explain", "test", "refactor", "docstring", "question" },
        { prompt = "Pick intent" },
        function(choice)
          if choice then
            route(choice)
          end
        end
      )
    end
  end)
end

-- ==================== GIT ====================
function M.generate_commit_message()
  vim.system(
    { "git", "diff", "--cached" },
    { text = true },
    vim.schedule_wrap(function(obj)
      if obj.code ~= 0 then
        local err = (obj.stderr and obj.stderr ~= "") and obj.stderr or "git diff --cached failed"
        vim.notify(err, vim.log.levels.ERROR)
        return
      end
      local diff = obj.stdout or ""
      if diff == "" then
        vim.notify("No staged changes!", vim.log.levels.WARN)
        return
      end

      M.send_request({
        model = "micro",
        prompt = "Write a conventional commit message for this diff. Return ONLY the message.\n\n" .. diff,
        title = "Commit Message",
        temperature = 0.1,
      })
    end)
  )
end

-- ==================== MISC ====================
function M.toggle_window()
  win_mgr.toggle({ title = " AI Output " })
end

return M
