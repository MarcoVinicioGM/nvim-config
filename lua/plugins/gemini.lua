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
          _G.ask_gemini("gemini-3-flash-preview", "explain")
        end,
        mode = { "n", "v" },
        desc = "AI: Explain/Fix (Lite)",
      },

      -- === 2. GENERAL QUESTIONS ===
      {
        "<leader>ap",
        function()
          _G.ask_gemini("gemini-3-flash-preview", "ask_general")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask General (Flash)",
      },
      {
        "<leader>aP",
        function()
          _G.ask_gemini("gemini-3-pro-preview", "ask_general")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask General (Pro)",
      },

      -- === 3. CODE QUESTIONS ===
      {
        "<leader>aq",
        function()
          _G.ask_gemini("gemini-3-flash-preview", "ask_code")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask Code (Flash)",
      },
      {
        "<leader>aQ",
        function()
          _G.ask_gemini("gemini-3-pro-preview", "ask_code")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask Code (Pro)",
      },

      -- === 4. TOOLS ===
      {
        "<leader>ae",
        function()
          _G.ask_gemini("gemini-3-flash-preview", "explain")
        end,
        mode = { "n", "v" },
        desc = "AI: Flash Explain",
      },
      {
        "<leader>ag",
        function()
          _G.ask_gemini("gemini-3-pro-preview", "refactor")
        end,
        mode = { "n", "v" },
        desc = "AI: Pro Refactor",
      },
      {
        "<leader>at",
        function()
          _G.ask_gemini("gemini-3-pro-preview", "test")
        end,
        mode = { "n", "v" },
        desc = "AI: Unit Test",
      },
      {
        "<leader>ad",
        function()
          _G.ask_gemini("gemini-3-flash-preview", "docstring")
        end,
        mode = { "n", "v" },
        desc = "AI: Docstring",
      },
      {
        "<leader>am",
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
      -- === STATE MANAGEMENT ===
      local gemini_buf_id = nil
      local gemini_win_id = nil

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
          title = title or " Gemini AI (Press q to close) ",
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
        if intent == "ask_general" then
          vim.ui.input({ prompt = "Ask Gemini (" .. model_name .. "): " }, function(input)
            if not input or input == "" then
              return
            end
            _G.send_request(model_name, input, "General Question")
          end)
          return
        end

        local code, errors = get_context_data()
        local filetype = vim.bo.filetype
        local prompt = ""

        if intent == "ask_code" then
          vim.ui.input({ prompt = "Ask about Code (" .. model_name .. "): " }, function(input)
            if not input or input == "" then
              return
            end
            local full_prompt = string.format(
              "Question: %s\n\nFiletype: %s\nError Context: %s\n\nCode:\n%s",
              input,
              filetype,
              errors,
              code
            )
            _G.send_request(model_name, full_prompt, "Code Question")
          end)
          return
        end

        if intent == "test" then
          prompt = string.format(
            "Write a Unit Test for this %s code. Use standard libs. Include edge cases.\n\nCode:\n%s",
            filetype,
            code
          )
        elseif intent == "docstring" then
          prompt =
            string.format("Write a %s Docstring/XML comment. Return ONLY the comment.\n\nCode:\n%s", filetype, code)
        elseif intent == "refactor" then
          prompt = string.format(
            "Refactor this %s code for performance/readability. Explain changes.\n\nCode:\n%s",
            filetype,
            code
          )
        else
          -- "explain" (Default <leader>A) - YOUR ORIGINAL DETAILED PROMPTS
          if errors ~= "" then
            -- === SCENARIO 1: ERROR (ROBUST FIX) ===
            prompt = string.format(
              "Act as a Senior Code Reviewer fixing a bug in %s.\n"
                .. "1. **Diagnosis**: Explain the root cause in 2 clear sentences.\n"
                .. "2. **The Fix**: Provide ONLY the corrected lines.\n"
                .. "3. **Best Practice**: Briefly mention how to prevent this.\n"
                .. "Format in Markdown.\n\nError: %s\nCode Context:\n%s",
              filetype,
              errors,
              code
            )
          else
            -- === SCENARIO 2: GOOD CODE (SENIOR REVIEW) ===
            prompt = string.format(
              "Analyze this %s code as a Senior Engineer performing a high-level review.\n"
                .. "1. **Architecture**: One sentence summary of the goal.\n"
                .. "2. **Critical Mechanics**: List 3-4 bullet points focusing ONLY on the complex logic (e.g. memory, syscalls, algorithms, protocol details). Skip basic syntax (no 'if' or 'print' explanations).\n"
                .. "3. **Gotchas**: Mention potential runtime issues (permissions, race conditions) in 1 sentence.\n"
                .. "Keep it dense, professional, and under 15 lines of text.\n\nCode:\n%s",
              filetype,
              code
            )
          end
        end

        _G.send_request(model_name, prompt, intent)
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
          "gemini-3-flash-preview",
          "Write a conventional commit message for this diff. Return ONLY the message.\n\n" .. diff,
          "Commit Message"
        )
      end

      _G.send_request = function(model_name, prompt, title_suffix)
        local api_key = os.getenv("API_KEY")
        if not api_key then
          vim.notify("Missing API_KEY", vim.log.levels.ERROR)
          return
        end

        local timeout = (model_name == "gemini-3-pro") and 20000 or 3000
        vim.notify("Asking " .. model_name .. "...", vim.log.levels.INFO, { title = "Gemini", timeout = timeout })

        local url = "https://generativelanguage.googleapis.com/v1beta/models/"
          .. model_name
          .. ":generateContent?key="
          .. api_key

        require("plenary.curl").post(url, {
          body = vim.fn.json_encode({ contents = { { parts = { { text = prompt } } } } }),
          headers = { ["Content-Type"] = "application/json" },
          callback = vim.schedule_wrap(function(response)
            if response.status ~= 200 then
              vim.notify("API Error: " .. tostring(response.status), vim.log.levels.ERROR)
              return
            end

            local ok, data = pcall(vim.fn.json_decode, response.body)
            if not ok or not data or not data.candidates then
              vim.notify("Failed to parse response", vim.log.levels.ERROR)
              return
            end

            local text = data.candidates[1].content.parts[1].text

            -- Clear and write fresh
            clear_gemini_buf()
            local buf = get_gemini_buf()
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))

            -- Show window with title
            show_gemini_window(" Gemini: " .. title_suffix .. " ")
          end),
        })
      end
    end,
  },
}
