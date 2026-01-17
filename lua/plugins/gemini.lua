return {
  {
    "nvim-lua/plenary.nvim",
    lazy = true,
  },
  {
    "saadparwaiz1/cmp_luasnip",
    name = "gemini-explainer",
    dir = vim.fn.stdpath("config"),
    keys = {
      -- === 1. THE FAST ACTION (<leader>A) ===
      {
        "<leader>A",
        function()
          _G.ask_gemini("google/gemini-3-flash-preview", "explain")
        end,
        mode = { "n", "v" },
        desc = "AI: Explain/Fix (Powerful)",
      },
      {
        "<leader>aa",
        function()
          _G.ask_gemini("google/gemini-3-flash-preview", "ask_general")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask (General)",
      },

      -- === 2. CODE QUESTIONS ===
      {
        "<leader>aq",
        function()
          _G.ask_gemini("openai/gpt-oss-20b", "ask_code")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask Code (Flash)",
      },
      {
        "<leader>aQ",
        function()
          _G.ask_gemini("google/gemini-3-flash-preview", "ask_code")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask Code (Powerful)",
      },

      -- === 4. TOOLS ===
      {
        "<leader>ar",
        function()
          _G.ask_gemini("google/gemini-3-flash-preview", "refactor")
        end,
        mode = { "n", "v" },
        desc = "AI: Powerful Refactor",
      },
      {
        "<leader>at",
        function()
          _G.ask_gemini("google/gemini-3-flash-preview", "test")
        end,
        mode = { "n", "v" },
        desc = "AI: Unit Test",
      },
      {
        "<leader>aD",
        function()
          _G.ask_gemini("openai/gpt-oss-20b", "docstring")
        end,
        mode = { "n", "v" },
        desc = "AI: Docstring",
      },
      {
        "<leader>gm",
        function()
          _G.generate_commit_message()
        end,
        desc = "AI: Git Commit Msg",
      },
      -- Reopen window
      {
        "<leader>ao",
        function()
          _G.gemini_toggle_window()
        end,
        mode = { "n", "v" },
        desc = "AI: Reopen Window",
      },
    },
    config = function()
      -- === UNIFIED AI CONFIGURATION ===
      local ai = require("config.ai")
      local Ui = require("utils.ui-helpers")

      -- === STATE MANAGEMENT ===
      local buf_mgr = Ui.create_buffer_manager("Gemini")
      local win_mgr = Ui.create_window_manager(buf_mgr)

      _G.gemini_ask_followup = function()
        local buf = buf_mgr.get()
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local context = table.concat(lines, "\n")
        vim.ui.input({ prompt = "Follow-up: " }, function(input)
          if not input or input == "" then return end
          local prompt = "PREVIOUS CONTEXT:\n" .. context .. "\n\nUSER FOLLOW-UP QUESTION:\n" .. input
          _G.send_request(last_model, prompt, "Follow Up", 0.7)
        end)
      end

      -- 1. BUFFER HELPER
      local function get_gemini_buf()
        if gemini_buf_id and vim.api.nvim_buf_is_valid(gemini_buf_id) then
          return gemini_buf_id
        end
        gemini_buf_id = vim.api.nvim_create_buf(false, true)
        pcall(vim.api.nvim_buf_set_name, gemini_buf_id, "Gemini-Response-" .. gemini_buf_id)
        vim.bo[gemini_buf_id].filetype = "markdown"
        vim.bo[gemini_buf_id].bufhidden = "hide"
        vim.bo[gemini_buf_id].swapfile = false
        return gemini_buf_id
      end

      -- 2. Clear buffer
      local function clear_gemini_buf()
        local buf = get_gemini_buf()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
      end

      -- 3. Get window if valid
      local function get_gemini_win()
        if gemini_win_id and vim.api.nvim_win_is_valid(gemini_win_id) then
          if vim.api.nvim_win_get_buf(gemini_win_id) == gemini_buf_id then
            return gemini_win_id
          end
        end
        local buf = get_gemini_buf()
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_buf(win) == buf then
            gemini_win_id = win
            return win
          end
        end
        return nil
      end

      -- 4. Open floating window
      local function open_gemini_window(title)
        local buf = get_gemini_buf()
        local width = math.floor(vim.o.columns * 0.75)
        local height = math.floor(vim.o.lines * 0.75)

        gemini_win_id = vim.api.nvim_open_win(buf, true, {
          relative = "editor",
          width = width,
          height = height,
          col = math.floor((vim.o.columns - width) / 2),
          row = math.floor((vim.o.lines - height) / 2),
          style = "minimal",
          border = "rounded",
          title = title or " AI (Press q to close) ",
          title_pos = "center",
        })

        vim.wo[gemini_win_id].wrap = true
        vim.wo[gemini_win_id].linebreak = true
        vim.wo[gemini_win_id].conceallevel = 2
        vim.wo[gemini_win_id].cursorline = true

        vim.keymap.set("n", "q", function()
          if gemini_win_id and vim.api.nvim_win_is_valid(gemini_win_id) then
            vim.api.nvim_win_close(gemini_win_id, true)
            gemini_win_id = nil
          end
        end, { buffer = buf, silent = true })
        vim.keymap.set("n", "<Esc>", function()
          if gemini_win_id and vim.api.nvim_win_is_valid(gemini_win_id) then
            vim.api.nvim_win_close(gemini_win_id, true)
            gemini_win_id = nil
          end
        end, { buffer = buf, silent = true })

        return gemini_win_id
      end

      -- 5. Toggle window (for <leader>ao)
      _G.gemini_toggle_window = function()
        local existing_win = get_gemini_win()
        if existing_win then
          vim.api.nvim_set_current_win(existing_win)
        else
          open_gemini_window()
        end
      end

      -- 6. Show window after response
      local function show_gemini_window(title)
        local existing_win = get_gemini_win()
        if not existing_win then
          existing_win = open_gemini_window(title)
        end
        vim.api.nvim_set_current_win(existing_win)
        pcall(vim.api.nvim_win_set_cursor, existing_win, { 1, 0 })
      end

      -- 7. CONTEXT HELPER (from your old code - gets more lines)
      local function get_context_data()
        local mode = vim.fn.mode()
        local code_content = ""
        local error_list = {}

        if mode == "v" or mode == "V" then
          local _, srow, scol = unpack(vim.fn.getpos("v"))
          local _, erow, ecol = unpack(vim.fn.getpos("."))
          local start_line = math.min(srow, erow)
          local end_line = math.max(srow, erow)
          local lines = (mode == "V") and vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, true)
            or vim.api.nvim_buf_get_text(0, srow - 1, scol - 1, erow - 1, ecol, {})
          code_content = table.concat(lines, "\n")
          -- Get errors from ALL selected lines
          for i = start_line - 1, end_line - 1 do
            local diags = vim.diagnostic.get(0, { lnum = i })
            for _, d in pairs(diags) do
              table.insert(error_list, d.message)
            end
          end
          vim.api.nvim_input("<Esc>")
        else
          -- Normal mode: get ±10 lines of context
          local line_num = vim.api.nvim_win_get_cursor(0)[1] - 1
          code_content = table.concat(
            vim.api.nvim_buf_get_lines(
              0,
              math.max(0, line_num - 10),
              math.min(vim.api.nvim_buf_line_count(0), line_num + 10),
              false
            ),
            "\n"
          )
          local diags = vim.diagnostic.get(0, { lnum = line_num })
          for _, d in pairs(diags) do
            table.insert(error_list, d.message)
          end
        end
        return code_content, table.concat(error_list, "\n")
      end

      -- 8. MAIN LOGIC
      _G.ask_gemini = function(model_name, intent)
        local temperature = 0.7

        if intent == "ask_general" then
          vim.ui.input({ prompt = "Ask AI (" .. model_name .. "): " }, function(input)
            if not input or input == "" then return end
            _G.send_request(model_name, input, "General Question", temperature)
          end)
          return
        end

        local code, errors = get_context_data()
        local filetype = vim.bo.filetype
        local prompt = ""

        -- WRAPPER STARTS HERE
        require("utils.lsp-context").get_implementation_context(function(impl_code, source_lbl)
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
              _G.send_request(model_name, full_prompt, "Code Question", temperature)
            end)
            return
          end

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

          _G.send_request(model_name, prompt, intent, temperature)
        end) -- CLOSING THE WRAPPER HERE
      end

      _G.generate_commit_message = function()
        local handle = io.popen("git diff --cached")
        if not handle then
          vim.notify("Failed to run git diff", vim.log.levels.ERROR)
          return
        end
        local diff = handle:read("*a")
        handle:close()
        if diff == "" then
          vim.notify("No staged changes!", vim.log.levels.WARN)
          return
        end
        _G.send_request(
          "openai/gpt-oss-20b",
          "Write a conventional commit message for this diff. Return ONLY the message.\n\n" .. diff,
          "Commit Message",
          0.1 -- Low temperature for precise commit messages
        )
      end

      _G.send_request = function(model_name, prompt, title_suffix, temperature)
        last_model = model_name
        local timeout = (model_name == "google/gemini-3-flash-preview") and 20000 or 3000
        vim.notify("Asking AI...", vim.log.levels.INFO, { title = "AI", timeout = timeout })

        ai.call_ai({
          model = model_name,
          prompt = prompt,
          temperature = temperature, -- Allow custom temperature per intent
          operation = title_suffix or "Unknown",
          callback = function(data, error, usage)
            if error then
              vim.notify("API Error: " .. error, vim.log.levels.ERROR)
              return
            end

            local text = data.text

            -- Clear and write fresh
            clear_gemini_buf()
            local buf = get_gemini_buf()
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))

            -- Show window with title
            show_gemini_window(" AI: " .. title_suffix .. " ")
            vim.keymap.set("n", "a", _G.gemini_ask_followup, { buffer = buf_mgr.get(), desc = "Ask Follow-up", silent = true })
          end,
        })
      end
    end,
  },
}
