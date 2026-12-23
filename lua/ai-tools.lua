local M = {}
local ai = require("config.ai")
local ui = require("utils.ui-helpers")
local lsp_ctx = require("utils.lsp-context")
local apply = require("utils.ai-apply")
local policy = require("coach.policy")

-- ==================== STATE ====================
local buf_mgr = ui.create_buffer_manager("AI-Tools")
local win_mgr = ui.create_window_manager(buf_mgr)
local state = {
  last_model = "flash",
  last_context = nil, -- { target, filetype, errors }
  last_result = nil, -- { origin, model, title, text, max_tokens, target, open_buffer, filetype }
  request_id = 0,
  active_handle = nil,
}

local function scrub_output(reason)
  state.request_id = state.request_id + 1
  if state.active_handle and type(state.active_handle.cancel) == "function" then
    local h = state.active_handle
    state.active_handle = nil
    pcall(h.cancel, reason or "scrubbed")
  end
  state.last_result = nil
  state.last_context = nil
  -- A scrubbed output can never be applied later: close any open diff preview.
  apply.cancel_previews(reason or "scrubbed")
  win_mgr.close()
  if buf_mgr.buf_id and vim.api.nvim_buf_is_valid(buf_mgr.buf_id) then
    vim.bo[buf_mgr.buf_id].modifiable = true
    vim.api.nvim_buf_set_lines(buf_mgr.buf_id, 0, -1, false, {})
    vim.bo[buf_mgr.buf_id].modifiable = false
  end
end

function M.clear_cached_output(reason)
  scrub_output(reason)
end

function M.reset_state_for_tests()
  scrub_output("test_reset")
  state.last_model = "flash"
  state.request_id = 0
end

local function redirect_study_to_card(origin)
  local bufnr = origin and origin.bufnr
  if type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr) then
    local ok_lad, ladder = pcall(require, "coach.ladder")
    local ok_ui, coach_ui = pcall(require, "coach.ui")
    if ok_lad and ok_ui and ladder.find_episode_at and coach_ui.open_card then
      local lnum = 0
      if vim.api.nvim_get_current_buf() == bufnr then
        lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
      end
      local ep = ladder.find_episode_at(bufnr, lnum, 1)
      if ep then
        coach_ui.open_card(ep)
        return
      end
    end
  end
  vim.notify(policy.STUDY_REFUSAL_MSG, vim.log.levels.WARN, { title = "Coach Study Policy" })
end

local function authorize_or_block(origin, action_label, opts)
  opts = opts or {}
  local auth = policy.authorize_entrypoint({
    origin = origin,
    action = action_label,
    model = opts.model,
    api_base = opts.api_base,
    check_tick = opts.check_tick,
  })
  if not auth.allowed then
    if auth.redirect_to_card then
      redirect_study_to_card(origin)
    else
      vim.notify(
        "AI request blocked by policy: " .. policy.format_denial_reason(auth.reason),
        vim.log.levels.WARN,
        { title = "AI Policy" }
      )
    end
    return nil, auth.reason
  end
  return auth, nil
end

local function verify_live_display(origin, check_tick)
  return policy.authorize_reopen(origin, {
    check_tick = check_tick == true,
    check_current_root = true,
    float_buf = buf_mgr.buf_id,
  })
end

-- ==================== STREAMING RENDER ====================
-- Reasoning models (the "deep" tier) emit thinking tokens before the answer.
-- They render as a dim blockquote so the wait is visible progress, and get
-- replaced by the answer the moment content starts arriving.
local function render_streaming(title_suffix, rid, origin)
  local buf = buf_mgr.get()
  vim.bo[buf].modifiable = true
  buf_mgr.clear()
  buf_mgr.set_filetype("markdown")

  local win = win_mgr.show({ title = " AI: " .. title_suffix .. " ", footer = " streaming… " })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "…" })
  vim.bo[buf].modifiable = false
  local content_started = false

  local function write(lines)
    if rid ~= state.request_id then
      return
    end
    local live = verify_live_display(origin, false)
    if not live.allowed then
      scrub_output(live.reason)
      return
    end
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

  return function(_delta, full_text)
    if rid ~= state.request_id then
      return
    end
    local live = verify_live_display(origin, false)
    if not live.allowed then
      scrub_output(live.reason)
      return
    end
    content_started = true
    write(vim.split(full_text, "\n"))
  end, function() end, function(reasoning_full)
    if content_started or rid ~= state.request_id then
      return
    end
    local live = verify_live_display(origin, false)
    if not live.allowed then
      scrub_output(live.reason)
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
local function show_result(model_name, title_suffix, text, _usage, req_opts)
  req_opts = req_opts or {}
  local origin = req_opts.origin
  -- The `r` key below belongs to THIS result only; a newer request supersedes it.
  local shown_rid = state.request_id
  local live = verify_live_display(origin, false)
  if not live.allowed then
    scrub_output(live.reason)
    vim.notify("AI display blocked by policy: " .. policy.format_denial_reason(live.reason), vim.log.levels.WARN, { title = "AI Policy" })
    return false, live.reason
  end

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
          local pre_live = verify_live_display(origin, false)
          if not pre_live.allowed then
            scrub_output(pre_live.reason)
            vim.notify(
              "AI follow-up blocked by policy: " .. policy.format_denial_reason(pre_live.reason),
              vim.log.levels.WARN,
              { title = "AI Policy" }
            )
            return
          end
          vim.ui.input({ prompt = "Follow-up: " }, function(input)
            if not input or input == "" then
              return
            end
            local post_live = verify_live_display(origin, false)
            if not post_live.allowed then
              scrub_output(post_live.reason)
              vim.notify(
                "AI follow-up cancelled by policy: " .. tostring(post_live.reason),
                vim.log.levels.WARN,
                { title = "AI Policy" }
              )
              return
            end
            M.send_request({
              origin = origin,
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
          if shown_rid ~= state.request_id then
            vim.notify("AI apply blocked: a newer request replaced this result.", vim.log.levels.WARN, { title = "AI Policy" })
            return
          end
          -- Scratch output (generated tests) never edits the source buffer, so the
          -- buffer-tick policy only gates in-place edits.
          local apply_live = verify_live_display(origin, not req_opts.open_buffer)
          if not apply_live.allowed then
            scrub_output(apply_live.reason)
            vim.notify(
              "AI apply blocked by policy: " .. policy.format_denial_reason(apply_live.reason),
              vim.log.levels.WARN,
              { title = "AI Policy" }
            )
            return
          end
          -- Only the target captured for THIS request. A target left over from an
          -- earlier request (state.last_context) is never a valid fallback.
          local target = req_opts.target
          if not target or (origin and target.bufnr ~= origin.bufnr) then
            vim.notify("AI apply blocked: target no longer matches request origin.", vim.log.levels.WARN, { title = "AI Policy" })
            return
          end
          apply.offer(target, text, {
            open_buffer = req_opts.open_buffer,
            filetype = req_opts.filetype,
            origin = origin,
            float_buf = buf_mgr.buf_id,
          })
        end,
      },
    },
  })
  return true, nil
end

-- ==================== REQUEST ====================
-- req = { prompt, system, model, title, temperature, max_tokens, target, open_buffer, filetype, origin, episode }
function M.send_request(req)
  req = req or {}
  local origin = req.origin or policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
  local auth, deny_reason = authorize_or_block(origin, req.title or "AI", {
    model = req.model,
    check_tick = req.check_tick,
  })
  if not auth then
    return false, deny_reason
  end

  if state.active_handle and type(state.active_handle.cancel) == "function" then
    local prev = state.active_handle
    state.active_handle = nil
    pcall(prev.cancel, "superseded")
  end

  local resolved_tier = ai.resolve_tier(req.model, {
    prompt = req.prompt,
    system = req.system,
    operation = req.title or "AI Call",
  })
  state.last_model = resolved_tier or state.last_model
  state.request_id = state.request_id + 1
  local rid = state.request_id

  local on_delta, on_finish, on_reasoning = render_streaming(req.title or "Response", rid, origin)

  local handle = ai.call_ai({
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
    callback = function(data, err, usage)
      if rid ~= state.request_id then
        return
      end
      state.active_handle = nil

      local live = verify_live_display(origin, false)
      if not live.allowed then
        scrub_output(live.reason)
        return
      end

      if err then
        on_finish()
        if type(err) == "string" and (err:find("cancelled", 1, true) or err:find("blocked by policy", 1, true)) then
          scrub_output(err)
          return
        end
        vim.bo[buf_mgr.get()].modifiable = true
        buf_mgr.set_lines({ "**Error**: " .. tostring(err) })
        buf_mgr.set_filetype("markdown")
        vim.bo[buf_mgr.get()].modifiable = false
        win_mgr.show({ title = " AI Error " })
        return
      end

      on_finish()
      local text = (data and data.text) or ""
      if req.episode and text ~= "" then
        local ok_lad, ladder = pcall(require, "coach.ladder")
        if ok_lad and ladder.reduce then
          pcall(ladder.reduce, req.episode, {
            type = "disclose_solution",
            mode = origin.mode,
            origin = origin,
          })
        end
      end

      state.last_result = {
        origin = origin,
        model = req.model or state.last_model,
        title = req.title,
        text = text,
        max_tokens = req.max_tokens,
        target = req.target,
        open_buffer = req.open_buffer,
        filetype = req.filetype,
      }
      show_result(state.last_result.model, req.title, text, usage, {
        max_tokens = req.max_tokens,
        target = req.target,
        open_buffer = req.open_buffer,
        filetype = req.filetype,
        origin = origin,
      })
    end,
  })
  state.active_handle = handle
  return true, nil
end

-- ==================== INTENTS ====================
local INTENTS = {
  explain = {
    title = "Explain/Fix",
    model = nil, -- auto tier via config.ai.pick_tier (explicit "deep" used only by Coach work-escape)
    temperature = 0.1,
    open_buffer = false,
    -- Give room when auto-escalated to reasoning tier.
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
    model = nil, -- auto tier via config.ai.pick_tier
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
    model = nil, -- auto tier via config.ai.pick_tier (Docstring -> micro for modest code)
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
    model = nil, -- auto tier via config.ai.pick_tier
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

-- M.ask(intent, opts)
-- opts = { model = "...", user_prompt = "...", origin = ..., captured_ctx = ..., episode = ... }
-- Unchecked bypass flags are intentionally unsupported.
-- Also accepts legacy M.ask(model_name, intent) if second arg is a string.
function M.ask(intent, opts)
  if type(opts) == "string" then
    local legacy_model = intent
    intent = opts
    opts = { model = legacy_model }
  end
  opts = opts or {}

  -- Bind origin synchronously BEFORE any input/LSP callback.
  local origin = opts.origin or policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })

  -- General question: still strictly routed through the same study/origin policy.
  if intent == "ask_general" then
    local auth, deny_reason = authorize_or_block(origin, "Question", { model = opts.model })
    if not auth then
      return false, deny_reason
    end
    if opts.user_prompt and opts.user_prompt ~= "" then
      return M.send_request({
        origin = origin,
        model = opts.model,
        prompt = opts.user_prompt,
        title = "Question",
        temperature = 0.7,
      })
    end
    vim.ui.input({ prompt = "Ask AI: " }, function(input)
      if not input or input == "" then
        return
      end
      local live = verify_live_display(origin, false)
      if not live.allowed then
        vim.notify("AI request cancelled: " .. tostring(live.reason), vim.log.levels.WARN, { title = "AI Policy" })
        return
      end
      M.send_request({
        origin = origin,
        model = opts.model,
        prompt = input,
        title = "Question",
        temperature = 0.7,
      })
    end)
    return true, nil
  end

  if intent == "ask_code" then
    -- Capture context synchronously BEFORE vim.ui.input!
    local pre_ctx = opts.captured_ctx or gather_context(intent)
    local auth, deny_reason = authorize_or_block(origin, "Code Question", { model = opts.model })
    if not auth then
      return false, deny_reason
    end

    local function dispatch_code_question(input)
      local live = verify_live_display(origin, false)
      if not live.allowed then
        vim.notify("AI request cancelled: " .. tostring(live.reason), vim.log.levels.WARN, { title = "AI Policy" })
        return false, live.reason
      end
      state.last_context = pre_ctx
      local prompt = string.format(
        "Question: %s\n\nFiletype: %s\nError Context: %s\n\nCode:\n%s",
        input,
        pre_ctx.filetype,
        pre_ctx.errors,
        pre_ctx.code
      )
      return M.send_request({
        origin = origin,
        model = opts.model,
        prompt = prompt,
        title = "Code Question",
        temperature = 0.7,
        target = pre_ctx.target,
        filetype = pre_ctx.filetype,
      })
    end

    if opts.user_prompt and opts.user_prompt ~= "" then
      return dispatch_code_question(opts.user_prompt)
    end

    vim.ui.input({ prompt = "Ask about Code: " }, function(input)
      if not input or input == "" then
        return
      end
      dispatch_code_question(input)
    end)
    return true, nil
  end

  local spec = INTENTS[intent]
  if not spec then
    vim.notify("Unknown intent: " .. tostring(intent), vim.log.levels.ERROR)
    return false, "unknown_intent"
  end

  -- Capture context & target synchronously BEFORE any async LSP definition lookup!
  local pre_ctx = opts.captured_ctx or gather_context(intent)
  local auth, deny_reason = authorize_or_block(origin, spec.title, { model = opts.model or spec.model })
  if not auth then
    return false, deny_reason
  end

  lsp_ctx.get_implementation_context(function(impl_code, source_lbl)
    local live = verify_live_display(origin, false)
    if not live.allowed then
      vim.notify("AI request cancelled: " .. tostring(live.reason), vim.log.levels.WARN, { title = "AI Policy" })
      return
    end
    local ctx = {
      code = pre_ctx.code,
      errors = pre_ctx.errors,
      filetype = pre_ctx.filetype,
      target = pre_ctx.target,
    }
    state.last_context = ctx
    if impl_code and impl_code ~= "" then
      ctx.code = ctx.code .. "\n\n### Linked Code (" .. tostring(source_lbl or "linked") .. "):\n" .. impl_code
      vim.notify("Linked context added: " .. tostring(source_lbl or "linked"), vim.log.levels.INFO)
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
      episode = opts.episode,
    })
  end)
  return true, nil
end

-- ==================== INSTANT CONTEXT (/ zero-input) ====================
-- <leader>aw: no typing. Bound to origin & context before async LSP lookup.
function M.explain_here(opts)
  opts = opts or {}
  local origin = opts.origin or policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
  local pre_ctx = opts.captured_ctx or gather_context("explain")

  local auth, deny_reason = authorize_or_block(origin, "Here", { model = opts.model })
  if not auth then
    return false, deny_reason
  end

  lsp_ctx.get_implementation_context(function(impl_code, source_lbl)
    local live = verify_live_display(origin, false)
    if not live.allowed then
      vim.notify("AI request cancelled: " .. tostring(live.reason), vim.log.levels.WARN, { title = "AI Policy" })
      return
    end
    local ctx = {
      code = pre_ctx.code,
      errors = pre_ctx.errors,
      filetype = pre_ctx.filetype,
      target = pre_ctx.target,
    }
    state.last_context = ctx
    if impl_code and impl_code ~= "" then
      ctx.code = ctx.code .. "\n\n### Linked Code (" .. tostring(source_lbl or "linked") .. "):\n" .. impl_code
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
      model = opts.model,
      prompt = prompt,
      title = "Here",
      temperature = 0.1,
      target = ctx.target,
      filetype = ctx.filetype,
      episode = opts.episode,
    })
  end)
  return true, nil
end

-- ==================== MANUAL INTENT PICKER ====================
-- One keymap: type a request, pick the intent manually, and preserve the typed prompt.
function M.ask_smart(opts)
  opts = opts or {}
  -- Bind origin & context synchronously BEFORE input/select prompts.
  local origin = opts.origin or policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
  local pre_ctx = opts.captured_ctx or gather_context("explain")

  -- In a study root, redirect immediately without offering free-form AI generation.
  if origin.root_class == "personal" and origin.mode == "study" then
    redirect_study_to_card(origin)
    return false, "denied_study_mode"
  end

  vim.ui.input({ prompt = "AI (describe what you want): " }, function(input)
    if not input or input == "" then
      return
    end

    local route = function(label)
      local intent = label
      -- question-ish requests have no buffer target
      if intent == "question" then
        M.send_request({
          origin = origin,
          model = opts.model,
          prompt = input,
          title = "Question",
          temperature = 0.7,
        })
        return
      end
      -- Preserve the user's typed prompt when routing to a code intent
      M.ask(intent, { user_prompt = input, origin = origin, captured_ctx = pre_ctx })
    end

    vim.ui.select(
      { "explain", "test", "refactor", "docstring", "question" },
      { prompt = "Pick intent" },
      function(choice)
        if choice then
          route(choice)
        end
      end
    )
  end)
  return true, nil
end

-- ==================== GIT ====================
function M.generate_commit_message(opts)
  opts = opts or {}
  local origin = opts.origin or policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
  local auth, deny_reason = authorize_or_block(origin, "Commit Message", { model = opts.model })
  if not auth then
    return false, deny_reason
  end

  vim.system(
    { "git", "diff", "--cached" },
    { text = true },
    vim.schedule_wrap(function(obj)
      local live = verify_live_display(origin, false)
      if not live.allowed then
        vim.notify("AI commit message cancelled: " .. tostring(live.reason), vim.log.levels.WARN, { title = "AI Policy" })
        return
      end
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
        origin = origin,
        model = opts.model,
        prompt = "Write a conventional commit message for this diff. Return ONLY the message.\n\n" .. diff,
        title = "Commit Message",
        temperature = 0.1,
      })
    end)
  )
  return true, nil
end

-- ==================== REOPEN (POLICY-GATED) ====================
function M.toggle_window()
  local existing_win = win_mgr.get()
  if existing_win then
    win_mgr.close()
    return true, nil
  end

  if not state.last_result or not state.last_result.origin then
    scrub_output("no_cached_result")
    vim.notify("AI: no permitted output to reopen for this root.", vim.log.levels.INFO, { title = "AI Policy" })
    return false, "no_cached_result"
  end

  local live = verify_live_display(state.last_result.origin, false)
  if not live.allowed then
    scrub_output(live.reason)
    vim.notify("AI reopen blocked by policy: " .. policy.format_denial_reason(live.reason), vim.log.levels.WARN, { title = "AI Policy" })
    return false, live.reason
  end

  local r = state.last_result
  return show_result(r.model, r.title, r.text, nil, {
    max_tokens = r.max_tokens,
    target = r.target,
    open_buffer = r.open_buffer,
    filetype = r.filetype,
    origin = r.origin,
  })
end

function M._get_buffer_lines()
  if not (buf_mgr.buf_id and vim.api.nvim_buf_is_valid(buf_mgr.buf_id)) then
    return {}
  end
  return vim.api.nvim_buf_get_lines(buf_mgr.buf_id, 0, -1, false)
end

function M._is_window_open()
  return win_mgr.get() ~= nil
end

return M
