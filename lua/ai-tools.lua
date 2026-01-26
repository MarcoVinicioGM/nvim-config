local M = {}
local ai = require("config.ai")
local ui = require("utils.ui-helpers")
local lsp_ctx = require("utils.lsp-context")

-- ==================== STATE ====================
local buf_mgr = ui.create_buffer_manager("AI-Tools")
local win_mgr = ui.create_window_manager(buf_mgr)
local last_model = "openai/gpt-oss-20b"

-- ==================== CORE LOGIC ====================
function M.ask(model_name, intent)
  last_model = model_name
  local temperature = 0.7

  -- 1. General Question
  if intent == "ask_general" then
    vim.ui.input({ prompt = "Ask AI (" .. model_name .. "): " }, function(input)
      if not input or input == "" then return end
      M.send_request(model_name, input, "General Question", temperature)
    end)
    return
  end

  -- 2. Code Context Operations
  local code, errors = ui.get_context_data()
  local filetype = vim.bo.filetype
  local prompt = ""

  lsp_ctx.get_implementation_context(function(impl_code, source_lbl)
    if impl_code then
      code = code .. "\n\n### Linked Code (" .. source_lbl .. "):\n" .. impl_code
      vim.notify("🔗 Linked context added", vim.log.levels.INFO)
    end

    if intent == "ask_code" then
      vim.ui.input({ prompt = "Ask about Code (" .. model_name .. "): " }, function(input)
        if not input or input == "" then return end
        local full_prompt = string.format(
          "Question: %s\n\nFiletype: %s\nError Context: %s\n\nCode:\n%s",
          input, filetype, errors, code
        )
        M.send_request(model_name, full_prompt, "Code Question", temperature)
      end)
      return
    end

    -- Preset Intents
    if intent == "test" then
      temperature = 0.2
      prompt = string.format("Write a Unit Test for this %s code. Use standard libs. Include edge cases.\n\nCode:\n%s", filetype, code)
    elseif intent == "docstring" then
      prompt = string.format("Write a %s Docstring/XML comment. Return ONLY the comment.\n\nCode:\n%s", filetype, code)
    elseif intent == "refactor" then
      prompt = string.format("Refactor this %s code for performance/readability. Explain changes.\n\nCode:\n%s", filetype, code)
    else 
      -- "explain"
      temperature = 0.1
      if errors ~= "" then
        prompt = string.format(
          "Act as a Senior Code Reviewer fixing a bug in %s.\n1. **Diagnosis**: Explain root cause.\n2. **The Fix**: Provide corrected lines.\n3. **Best Practice**: Prevention.\n\nError: %s\nCode Context:\n%s",
          filetype, errors, code
        )
      else
        prompt = string.format(
          "Analyze this %s code as a Senior Engineer.\n1. **Architecture**: Goal summary.\n2. **Critical Mechanics**: Complex logic details.\n3. **Gotchas**: Runtime issues.\n\nCode:\n%s",
          filetype, code
        )
      end
    end

    M.send_request(model_name, prompt, intent, temperature)
  end)
end

function M.send_request(model_name, prompt, title_suffix, temperature)
  vim.notify("Asking AI...", vim.log.levels.INFO)
  
  ai.call_ai({
    model = model_name,
    prompt = prompt,
    temperature = temperature,
    operation = title_suffix or "Unknown",
    callback = function(data, error)
      if error then return vim.notify("API Error: " .. error, vim.log.levels.ERROR) end
      
      buf_mgr.set_lines(vim.split(data.text, "\n"))
      buf_mgr.set_filetype("markdown")
      
      win_mgr.show({ 
        title = " AI: " .. (title_suffix or "") .. " ",
        extra_keymaps = {
          { 
            key = "a", 
            action = function() 
              local lines = vim.api.nvim_buf_get_lines(buf_mgr.get(), 0, -1, false)
              local context = table.concat(lines, "\n")
              vim.ui.input({ prompt = "Follow-up: " }, function(input)
                if not input or input == "" then return end
                M.send_request(model_name, "CONTEXT:\n" .. context .. "\n\nFOLLOW-UP:\n" .. input, "Follow Up", 0.7)
              end)
            end, 
            desc = "Ask Follow-up" 
          }
        }
      })
    end,
  })
end

function M.generate_commit_message()
  local handle = io.popen("git diff --cached")
  if not handle then return end
  local diff = handle:read("*a")
  handle:close()
  
  if diff == "" then return vim.notify("No staged changes!", vim.log.levels.WARN) end
  
  M.send_request(
    "openai/gpt-oss-20b",
    "Write a conventional commit message for this diff. Return ONLY the message.\n\n" .. diff,
    "Commit Message",
    0.1
  )
end

function M.toggle_window()
  win_mgr.toggle({ title = " AI Output " })
end

return M
