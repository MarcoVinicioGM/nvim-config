local M = {}
local ai = require("config.ai")
local ui = require("utils.ui-helpers")
local lsp_ctx = require("utils.lsp-context")
local apply = require("utils.ai-apply")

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
local function show_result(model_name, title_suffix, text, usage)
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
            M.send_request(model_name, {
              prompt = "CONTEXT:\n" .. text .. "\n\nFOLLOW-UP:\n" .. input,
              title = "Follow Up",
              temperature = 0.7,
            })
          end)
        end,
      },
      {
        key = "r",
        desc = "Apply first code block",
        action = function()
          local target = last_context and last_context.target or apply.get_target()
          apply.offer(target, text, {})
        end,
      },
    },
  })
end

-- ==================== REQUEST ====================
-- req = { prompt, system, model, title, temperature, target, open_buffer, filetype }
function M.send_request(req)
  last_model = req.model or last_model

  local on_delta, on_finish, on_reasoning = render_streaming(req.title or "Response")

  ai.call_ai({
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
      show_result(req.model or last_model, req.title, data.text, usage)
    end,
  })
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

function M.ask(model_name, intent)
  -- General question: no buffer context, no apply flow.
  if intent == "ask_general" then
    vim.ui.input({ prompt = "Ask AI: " }, function(input)
      if not input or input == "" then
        return
      end
      M.send_request({ model = model_name or "flash", prompt = input, title = "Question", temperature = 0.7 })
    end)
    return
  end

  if intent == "ask_code" then
    vim.ui.input({ prompt = "Ask about Code: " }, function(input)
      if not input or input == "" then
        return
      end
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
        model = model_name or "flash",
        prompt = prompt,
        title = "Code Question",
        temperature = 0.7,
        target = ctx.target,
      })
    end)
    return
  end

  local spec = INTENTS[intent]
  if not spec then
    return vim.notify("Unknown intent: " .. intent, vim.log.levels.ERROR)
  end

  lsp_ctx.get_implementation_context(function(impl_code, source_lbl)
    local ctx = gather_context(intent)
    last_context = ctx
    if impl_code then
      ctx.code = ctx.code .. "\n\n### Linked Code (" .. source_lbl .. "):\n" .. impl_code
      vim.notify("Linked context added: " .. source_lbl, vim.log.levels.INFO)
    end

    M.send_request({
      model = spec.model,
      prompt = spec.build(ctx),
      title = spec.title,
      temperature = spec.temperature,
      target = ctx.target,
      open_buffer = spec.open_buffer,
      filetype = ctx.filetype,
    })
  end)
end

-- ==================== INSTANT CONTEXT (/ zero-input) ====================
-- <leader>ax: no typing. The model reads your cursor context (function,
-- diagnostics, linked implementation) and tells you what you're working on.
function M.explain_here()
  lsp_ctx.get_implementation_context(function(impl_code, source_lbl)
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

    M.send_request({ model = "flash", prompt = prompt, title = "Here", temperature = 0.1, target = ctx.target })
  end)
end

-- ==================== SMART ROUTER (System 1) ====================
-- One keymap: type a request, a fast local classifier routes it to the right
-- intent. Falls back to vim.ui.select when the System 1 sidecar is absent.
function M.ask_smart()
  vim.ui.input({ prompt = "AI (describe what you want): " }, function(input)
    if not input or input == "" then
      return
    end
    local system1 = require("utils.system1")

    local route = function(label)
      local intent = label
      -- question-ish requests have no buffer target
      if intent == "question" then
        M.send_request({ model = "flash", prompt = input, title = "Question", temperature = 0.7 })
        return
      end
      M.ask(nil, intent)
    end

    if system1 then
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
  local handle = io.popen("git diff --cached")
  if not handle then
    return
  end
  local diff = handle:read("*a")
  handle:close()

  if diff == "" then
    return vim.notify("No staged changes!", vim.log.levels.WARN)
  end

  M.send_request({
    model = "micro",
    prompt = "Write a conventional commit message for this diff. Return ONLY the message.\n\n" .. diff,
    title = "Commit Message",
    temperature = 0.1,
  })
end

-- ==================== MISC ====================
function M.toggle_window()
  win_mgr.toggle({ title = " AI Output " })
end

return M
