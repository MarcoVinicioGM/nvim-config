-- code-mentor.lua
-- AI Code Mentor: Professional code review with textbook knowledge
-- Uses diagnostics + buffer content + preloaded best practices

return {
  {
    name = "code-mentor",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      {
        "<leader>mr",
        function()
          require("code-mentor").review_buffer()
        end,
        desc = "Mentor: Review Buffer",
      },
      {
        "<leader>ms",
        function()
          require("code-mentor").review_selection()
        end,
        mode = "v",
        desc = "Mentor: Review Selection",
      },
      {
        "<leader>mf",
        function()
          require("code-mentor").review_function()
        end,
        desc = "Mentor: Review Function",
      },
      {
        "<leader>md",
        function()
          require("code-mentor").explain_diagnostics()
        end,
        desc = "Mentor: Explain All Diagnostics",
      },
      {
        "<leader>mq",
        function()
          require("code-mentor").quick_tip()
        end,
        desc = "Mentor: Quick Tip",
      },
    },
    config = function()
      local M = {}

      -- ============================================================
      -- CONFIGURATION
      -- ============================================================
      local config = {
        model = "gemini-3-flash-preview",
        window_width = 0.8,
        window_height = 0.8,

        -- Your "textbook" context - add excerpts from Clean Code, etc.
        knowledge_base = [[
## Professional Coding Principles (Pre-loaded Context)

### From "Clean Code" by Robert C. Martin:
1. **Meaningful Names**: Variables/functions should reveal intent. Avoid mental mapping.
2. **Functions Should Do One Thing**: If a function does more than one thing, extract.
3. **DRY (Don't Repeat Yourself)**: Every piece of knowledge must have a single, unambiguous representation.
4. **Boy Scout Rule**: Leave the code cleaner than you found it.
5. **Comments are a Failure**: Code should be self-documenting. Comments lie over time.

### From "The Pragmatic Programmer":
1. **Don't Live with Broken Windows**: Fix bad designs, wrong decisions, poor code immediately.
2. **Be a Catalyst for Change**: Show people a glimpse of the future and get them to rally around.
3. **Make it Easy to Reuse**: If it's hard to reuse, people won't.
4. **Eliminate Effects Between Unrelated Things** (Orthogonality).

### From "Code Complete" by Steve McConnell:
1. **Defensive Programming**: Protect your code from invalid inputs and your own mistakes.
2. **Keep Conditionals Simple**: Complex boolean expressions should be encapsulated.
3. **Limit Variable Scope**: Declare variables as close to first use as possible.

### SOLID Principles:
- **S**ingle Responsibility: A class should have only one reason to change.
- **O**pen/Closed: Open for extension, closed for modification.
- **L**iskov Substitution: Subtypes must be substitutable for their base types.
- **I**nterface Segregation: Many specific interfaces > one general interface.
- **D**ependency Inversion: Depend on abstractions, not concretions.

### Language-Specific (.NET/C#):
- Prefer `IEnumerable<T>` over concrete collections in parameters
- Use `async/await` properly - don't block on async code
- Favor composition over inheritance
- Use pattern matching where it improves readability
- Seal classes that aren't designed for inheritance
]],
      }

      local state = {
        buf = nil,
        win = nil,
      }

      -- ============================================================
      -- UI HELPERS
      -- ============================================================
      local function close_window()
        if state.win and vim.api.nvim_win_is_valid(state.win) then
          vim.api.nvim_win_close(state.win, true)
          state.win = nil
        end
      end

      local function create_window(lines, title)
        close_window()

        state.buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
        vim.bo[state.buf].filetype = "markdown"
        vim.bo[state.buf].modifiable = false
        vim.bo[state.buf].bufhidden = "wipe"

        local width = math.floor(vim.o.columns * config.window_width)
        local height = math.floor(vim.o.lines * config.window_height)
        local col = math.floor((vim.o.columns - width) / 2)
        local row = math.floor((vim.o.lines - height) / 2)

        state.win = vim.api.nvim_open_win(state.buf, true, {
          relative = "editor",
          width = width,
          height = height,
          col = col,
          row = row,
          style = "minimal",
          border = "rounded",
          title = title or " Code Mentor ",
          title_pos = "center",
        })

        vim.wo[state.win].wrap = true
        vim.wo[state.win].conceallevel = 2
        vim.wo[state.win].cursorline = true

        local opts = { buffer = state.buf, silent = true, nowait = true }
        vim.keymap.set("n", "q", close_window, opts)
        vim.keymap.set("n", "<Esc>", close_window, opts)
      end

      -- ============================================================
      -- DIAGNOSTIC HELPERS
      -- ============================================================
      local function get_all_diagnostics()
        local diags = vim.diagnostic.get(0)
        if #diags == 0 then
          return nil
        end

        local formatted = {}
        for _, d in ipairs(diags) do
          local severity = ({ "ERROR", "WARN", "INFO", "HINT" })[d.severity] or "UNKNOWN"
          table.insert(
            formatted,
            string.format("[%s] Line %d: %s (Source: %s)", severity, d.lnum + 1, d.message, d.source or "unknown")
          )
        end
        return table.concat(formatted, "\n")
      end

      -- ============================================================
      -- GEMINI API
      -- ============================================================
      local function send_to_gemini(prompt, title, callback)
        local api_key = os.getenv("API_KEY")
        if not api_key then
          vim.notify("Missing API_KEY environment variable", vim.log.levels.ERROR)
          return
        end

        vim.notify("🎓 Analyzing code...", vim.log.levels.INFO)

        local url = "https://generativelanguage.googleapis.com/v1beta/models/"
          .. config.model
          .. ":generateContent?key="
          .. api_key

        require("plenary.curl").post(url, {
          body = vim.fn.json_encode({
            contents = { { parts = { { text = prompt } } } },
            generationConfig = { maxOutputTokens = 8192 },
          }),
          headers = { ["Content-Type"] = "application/json" },
          callback = vim.schedule_wrap(function(response)
            if response.status ~= 200 then
              vim.notify("API Error: " .. response.status, vim.log.levels.ERROR)
              return
            end

            local ok, data = pcall(vim.fn.json_decode, response.body)
            if not ok or not data.candidates then
              vim.notify("Failed to parse response", vim.log.levels.ERROR)
              return
            end

            local text = data.candidates[1].content.parts[1].text
            local lines = vim.split(text, "\n")
            create_window(lines, title)

            if callback then
              callback(text)
            end
          end),
        })
      end

      -- ============================================================
      -- CORE FUNCTIONS
      -- ============================================================

      -- Full buffer review
      function M.review_buffer()
        local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
        local code = table.concat(lines, "\n")
        local filetype = vim.bo.filetype
        local filename = vim.fn.expand("%:t")
        local diagnostics = get_all_diagnostics() or "No diagnostics"

        local prompt = string.format(
          [[
%s

---

You are a **Senior Code Mentor**. Review the following %s code from file "%s".

## Your Task:
1. **Overall Assessment** (1-2 sentences): Is this production-ready? What's the skill level?

2. **Violations of Best Practices** (be specific):
   - Quote the problematic line(s)
   - Explain which principle it violates (reference the knowledge base above)
   - Show the professional way to write it

3. **Code Smells Detected**:
   - List any anti-patterns, complexity issues, or maintainability concerns

4. **Diagnostics Analysis**:
   The linter/LSP reported these issues:
   ```
   %s
   ```
   Explain what each means and how a professional would fix them.

5. **Refactoring Suggestions** (prioritized):
   - What would a senior engineer change first?
   - Provide before/after code snippets

6. **Learning Resources**:
   - What concepts should this developer study next?

## Code to Review:
```%s
%s
```

Be constructive but honest. Use markdown formatting.
]],
          config.knowledge_base,
          filetype,
          filename,
          diagnostics,
          filetype,
          code
        )

        send_to_gemini(prompt, " 🎓 Code Review: " .. filename .. " ")
      end

      -- Visual selection review
      function M.review_selection()
        local start_pos = vim.fn.getpos("'<")
        local end_pos = vim.fn.getpos("'>")
        local lines = vim.api.nvim_buf_get_lines(0, start_pos[2] - 1, end_pos[2], false)
        local code = table.concat(lines, "\n")
        local filetype = vim.bo.filetype

        local prompt = string.format(
          [[
%s

---

You are a **Senior Code Mentor**. Review this selected %s code snippet.

## Focus on:
1. **What's wrong?** (Quote specific lines)
2. **Why it matters** (Reference principles from the knowledge base)
3. **The professional alternative** (Show corrected code)
4. **One key learning**: What's the most important thing to remember?

## Code:
```%s
%s
```

Be concise and educational.
]],
          config.knowledge_base,
          filetype,
          filetype,
          code
        )

        vim.api.nvim_input("<Esc>")
        send_to_gemini(prompt, " 🎓 Selection Review ")
      end

      -- Review current function (using Treesitter)
      function M.review_function()
        local ts_utils = require("nvim-treesitter.ts_utils")
        local node = ts_utils.get_node_at_cursor()

        -- Walk up to find function node
        while node do
          local type = node:type()
          if type:match("function") or type:match("method") or type == "local_declaration" then
            break
          end
          node = node:parent()
        end

        if not node then
          vim.notify("No function found at cursor", vim.log.levels.WARN)
          return
        end

        local start_row, _, end_row, _ = node:range()
        local lines = vim.api.nvim_buf_get_lines(0, start_row, end_row + 1, false)
        local code = table.concat(lines, "\n")
        local filetype = vim.bo.filetype

        local prompt = string.format(
          [[
%s

---

**Mentor Task**: Deep-dive review of this single %s function.

## Analyze:
1. **Single Responsibility**: Does it do ONE thing? If not, how to split?
2. **Naming**: Are the function/parameter names intention-revealing?
3. **Complexity**: Cyclomatic complexity estimate? Too many branches?
4. **Error Handling**: Is it defensive enough?
5. **Testability**: How easy would this be to unit test?

## The Function:
```%s
%s
```

Provide specific line-by-line feedback where relevant.
]],
          config.knowledge_base,
          filetype,
          filetype,
          code
        )

        send_to_gemini(prompt, " 🎓 Function Review ")
      end

      -- Explain all diagnostics in detail
      function M.explain_diagnostics()
        local diagnostics = get_all_diagnostics()
        if not diagnostics then
          vim.notify("No diagnostics in current buffer!", vim.log.levels.INFO)
          return
        end

        local filetype = vim.bo.filetype

        -- Get some surrounding code for context
        local lines = vim.api.nvim_buf_get_lines(0, 0, 100, false)
        local code_preview = table.concat(lines, "\n")

        local prompt = string.format(
          [[
%s

---

**Mentor Task**: Explain these %s linter/LSP diagnostics like a patient teacher.

## Diagnostics:
```
%s
```

## Code Context (first 100 lines):
```%s
%s
```

For EACH diagnostic:
1. **What it means** (in plain English)
2. **Why it's flagged** (the underlying principle)
3. **How professionals fix it** (show the fix)
4. **How to prevent it** (habit to develop)

Make this a learning experience, not just fixes.
]],
          config.knowledge_base,
          filetype,
          diagnostics,
          filetype,
          code_preview
        )

        send_to_gemini(prompt, " 🎓 Diagnostic Explanations ")
      end

      -- Quick contextual tip
      function M.quick_tip()
        local line = vim.api.nvim_get_current_line()
        local filetype = vim.bo.filetype
        local word = vim.fn.expand("<cword>")

        local prompt = string.format(
          [[
You are a code mentor. Give ONE quick, actionable tip about this %s code.

Current line: `%s`
Word under cursor: `%s`

Keep it under 3 sentences. Focus on professional best practice.
]],
          filetype,
          line,
          word
        )

        send_to_gemini(prompt, " 💡 Quick Tip ")
      end

      -- ============================================================
      -- EXPOSE MODULE
      -- ============================================================
      _G["code-mentor"] = M
      package.loaded["code-mentor"] = M

      return M
    end,
  },
}
