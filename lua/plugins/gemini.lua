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
      -- === 1. THE FAST ACTION (<leader>a) ===
      {
        "<leader>a",
        function()
          _G.ask_gemini("gemini-2.5-flash-lite", "explain")
        end,
        mode = { "n", "v" },
        desc = "AI: Explain/Fix (Lite)",
      },

      -- === 2. GENERAL QUESTIONS ===
      {
        "<leader>Ap",
        function()
          _G.ask_gemini("gemini-2.5-flash", "ask_general")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask General (Flash)",
      },
      {
        "<leader>AP",
        function()
          _G.ask_gemini("gemini-2.5-pro", "ask_general")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask General (Pro)",
      },

      -- === 3. CODE QUESTIONS ===
      {
        "<leader>Aq",
        function()
          _G.ask_gemini("gemini-2.5-flash", "ask_code")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask Code (Flash)",
      },
      {
        "<leader>AQ",
        function()
          _G.ask_gemini("gemini-2.5-pro", "ask_code")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask Code (Pro)",
      },

      -- === 4. TOOLS ===
      {
        "<leader>A",
        function()
          _G.ask_gemini("gemini-2.5-flash", "explain")
        end,
        mode = { "n", "v" },
        desc = "AI: Flash Explain",
      },
      {
        "<leader>AG",
        function()
          _G.ask_gemini("gemini-2.5-pro", "refactor")
        end,
        mode = { "n", "v" },
        desc = "AI: Pro Refactor",
      },
      {
        "<leader>At",
        function()
          _G.ask_gemini("gemini-2.5-pro", "test")
        end,
        mode = { "n", "v" },
        desc = "AI: Unit Test",
      },
      {
        "<leader>Ad",
        function()
          _G.ask_gemini("gemini-2.5-flash-lite", "docstring")
        end,
        mode = { "n", "v" },
        desc = "AI: Docstring",
      },
      {
        "<leader>Am",
        function()
          _G.generate_commit_message()
        end,
        desc = "AI: Git Commit Msg",
      },
    },
    config = function()
      -- 1. HELPER: Get Context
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
          for i = start_line - 1, end_line - 1 do
            local diags = vim.diagnostic.get(0, { lnum = i })
            for _, d in pairs(diags) do
              table.insert(error_list, d.message)
            end
          end
          vim.api.nvim_input("<Esc>")
        else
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

      -- 2. MAIN LOGIC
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
          -- "explain" (Default <leader>a)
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
        local diff = handle:read("*a")
        handle:close()
        if diff == "" then
          vim.notify("No staged changes!", vim.log.levels.WARN)
          return
        end
        _G.send_request(
          "gemini-2.5-flash-lite",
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

        local timeout = (model_name == "gemini-2.5-pro") and 20000 or 3000
        vim.notify("Asking " .. model_name .. "...", vim.log.levels.INFO, { title = "Gemini", timeout = timeout })

        require("plenary.curl").post(
          "https://generativelanguage.googleapis.com/v1beta/models/" .. model_name .. ":generateContent?key=" .. api_key,
          {
            body = vim.fn.json_encode({ contents = { { parts = { { text = prompt } } } } }),
            headers = { ["Content-Type"] = "application/json" },
            callback = vim.schedule_wrap(function(response)
              if response.status ~= 200 then
                vim.notify("API Error", vim.log.levels.ERROR)
                return
              end
              local data = vim.fn.json_decode(response.body)
              if not data or not data.candidates then
                return
              end
              local text = data.candidates[1].content.parts[1].text

              local buf = vim.api.nvim_create_buf(false, true)
              vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))
              vim.bo[buf].filetype = "markdown"

              local width = math.floor(vim.o.columns * 0.75)
              local height = math.floor(vim.o.lines * 0.75)
              local win = vim.api.nvim_open_win(buf, true, {
                relative = "editor",
                width = width,
                height = height,
                col = (vim.o.columns - width) / 2,
                row = (vim.o.lines - height) / 2,
                style = "minimal",
                border = "rounded",
                title = " Gemini: " .. title_suffix .. " ",
              })
              vim.wo[win].wrap = true
              vim.wo[win].linebreak = true
              vim.wo[win].conceallevel = 2
              vim.keymap.set("n", "q", ":close<CR>", { buffer = buf, silent = true })
              vim.keymap.set("n", "<Esc>", ":close<CR>", { buffer = buf, silent = true })
            end),
          }
        )
      end
    end,
  },
}
