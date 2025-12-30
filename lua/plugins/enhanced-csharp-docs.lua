-- enhanced-csharp-docs.lua
-- Comprehensive C# Quick-Reference Documentation System
--
-- Features:
-- - Smart overload grouping by category
-- - Use case guidance with examples
-- - Comparison tables for quick decisions
-- - Performance tips and best practices
-- - Searchable tags and keywords
-- - AI-powered explanation on demand
--
-- Setup:
-- 1. Build the extractor:
--    cd ~/.local/share/nvim/csharp-docs && dotnet build
-- 2. Copy this file to ~/.config/nvim/lua/plugins/
--
-- Keymaps:
-- <leader>cd - Show comprehensive docs (uses reflection)
-- <leader>cD - Show quick reference only
-- Within the docs window:
--   A - AI explain with Gemini
--   B - Open Microsoft Learn
--   / - Search within docs
--   g - Jump to group (shows picker)
--   t - Toggle comparison table
--   q/Esc - Close

-- Enhanced C# Documentation Plugin
-- Works independently - doesn't configure LSP (that's handled by roslyn.lua)
return {
  {
    name = "enhanced-csharp-docs",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    ft = { "cs" },
    config = function()
      -- ============================================================
      -- CONFIGURATION
      -- ============================================================

      local config = {
        -- Path to the enhanced extractor project
        extractor_path = vim.fn.stdpath("data") .. "/csharp-docs",
        -- Cache results
        cache_enabled = true,
        cache_ttl = 600, -- 10 minutes
        -- UI settings
        window_width = 0.85,
        window_height = 0.85,
        -- Show comparison table by default
        show_comparison = true,
      }

      -- ============================================================
      -- STATE
      -- ============================================================

      local state = {
        buf = nil,
        win = nil,
        last_result = nil,
        cache = {},
        show_table = config.show_comparison,
      }

      -- ============================================================
      -- SETUP: Ensure extractor exists
      -- ============================================================

      local function ensure_extractor()
        local proj_file = config.extractor_path .. "/EnhancedExtractor.csproj"
        local prog_file = config.extractor_path .. "/Program.cs"

        if vim.fn.filereadable(proj_file) == 1 then
          return true
        end

        -- Create directory
        vim.fn.mkdir(config.extractor_path, "p")

        -- The Program.cs content is embedded - in real use, copy from the provided file
        vim.notify(
          "Enhanced extractor not found. Please copy Program.cs and .csproj to:\n" .. config.extractor_path,
          vim.log.levels.WARN
        )
        return false
      end

      -- ============================================================
      -- UI HELPERS
      -- ============================================================

      local function close_window()
        if state.win and vim.api.nvim_win_is_valid(state.win) then
          vim.api.nvim_win_close(state.win, true)
          state.win = nil
        end
      end

      local function setup_keymaps()
        local opts = { buffer = state.buf, silent = true, nowait = true }

        -- Close
        vim.keymap.set("n", "q", close_window, opts)
        vim.keymap.set("n", "<Esc>", close_window, opts)

        -- AI explain
        vim.keymap.set("n", "A", function()
          if state.last_result and _G.send_request then
            local prompt = string.format(
              "You are a senior C# developer. Explain `%s.%s` comprehensively:\n\n"
                .. "1. **Purpose**: What problem does this solve?\n"
                .. "2. **Key Overloads**: Explain the 3-4 most important overloads\n"
                .. "3. **Real Examples**: Show 3 practical code examples\n"
                .. "4. **Common Mistakes**: What do beginners get wrong?\n"
                .. "5. **Best Practices**: Professional tips\n\n"
                .. "Context:\n%s",
              state.last_result.type,
              state.last_result.symbol,
              state.last_result.raw_text:sub(1, 3000)
            )
            close_window()
            _G.send_request("gemini-3-flash-preview", prompt, state.last_result.symbol .. " Explained")
          else
            vim.notify("Gemini not loaded. Use <leader>A first.", vim.log.levels.WARN)
          end
        end, opts)

        -- Open Microsoft Learn
        vim.keymap.set("n", "B", function()
          if state.last_result then
            local url = string.format(
              "https://learn.microsoft.com/en-us/dotnet/api/%s.%s",
              state.last_result.type:lower():gsub("%.", "-"),
              state.last_result.symbol:lower()
            )
            vim.fn.system("open '" .. url .. "'")
            vim.notify("Opening Microsoft Learn...", vim.log.levels.INFO)
          end
        end, opts)

        -- Jump to section
        vim.keymap.set("n", "g", function()
          local sections = {}
          local lines = vim.api.nvim_buf_get_lines(state.buf, 0, -1, false)

          for i, line in ipairs(lines) do
            if line:match("^## ") then
              table.insert(sections, { line = i, text = line:gsub("^## ", "") })
            end
          end

          if #sections == 0 then
            return
          end

          vim.ui.select(
            vim.tbl_map(function(s)
              return s.text
            end, sections),
            { prompt = "Jump to section:" },
            function(_, idx)
              if idx then
                vim.api.nvim_win_set_cursor(state.win, { sections[idx].line, 0 })
              end
            end
          )
        end, opts)

        -- Toggle table
        vim.keymap.set("n", "t", function()
          state.show_table = not state.show_table
          if state.last_result and state.last_result.data then
            local lines = format_result(state.last_result.data)
            vim.bo[state.buf].modifiable = true
            vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
            vim.bo[state.buf].modifiable = false
          end
        end, opts)

        -- Search
        vim.keymap.set("n", "/", function()
          vim.api.nvim_feedkeys("/", "n", false)
        end, opts)
      end

      local function create_window(lines, title)
        close_window()

        state.buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
        vim.bo[state.buf].filetype = "markdown"
        vim.bo[state.buf].bufhidden = "wipe"
        vim.bo[state.buf].modifiable = false

        local width = math.floor(vim.o.columns * config.window_width)
        local height = math.floor(vim.o.lines * config.window_height)

        state.win = vim.api.nvim_open_win(state.buf, true, {
          relative = "editor",
          width = width,
          height = height,
          col = math.floor((vim.o.columns - width) / 2),
          row = math.floor((vim.o.lines - height) / 2),
          style = "minimal",
          border = "rounded",
          title = title,
          title_pos = "center",
        })

        vim.wo[state.win].wrap = true
        vim.wo[state.win].linebreak = true
        vim.wo[state.win].conceallevel = 2
        vim.wo[state.win].cursorline = true
        vim.wo[state.win].foldmethod = "marker"
        vim.wo[state.win].foldmarker = "{{{,}}}"

        setup_keymaps()
        vim.api.nvim_win_set_cursor(state.win, { 1, 0 })
      end

      -- ============================================================
      -- FORMATTING: Convert JSON to rich markdown
      -- ============================================================

      local function format_result(data)
        local lines = {}

        -- Helper to add lines
        local function add(...)
          for _, line in ipairs({ ... }) do
            table.insert(lines, line)
          end
        end

        local function add_blank()
          table.insert(lines, "")
        end

        -- ============ HEADER ============
        add("# 📚 " .. data.symbol .. " - Complete Reference")
        add_blank()
        add("**Type:** `" .. data.type .. "`")
        if data.typeDescription then
          add("*" .. data.typeDescription .. "*")
        end
        add("**Overloads:** " .. data.overloadCount)
        add_blank()

        -- ============ QUICK START (Always visible) ============
        add("---")
        add_blank()
        add("## 🎯 Quick Start")
        add_blank()
        add(data.quickStart or ("Use `" .. data.symbol .. "()` for basic operations."))
        add_blank()
        if data.mostCommon then
          add("**Most Common:** `" .. data.mostCommon .. "`")
          add_blank()
        end

        -- ============ COMMON PATTERNS ============
        if data.commonPatterns and #data.commonPatterns > 0 then
          add("---")
          add_blank()
          add("## 💡 Common Patterns")
          add_blank()

          for _, pattern in ipairs(data.commonPatterns) do
            add("### " .. pattern.title)
            add(pattern.description)
            add("```csharp")
            add(pattern.example)
            add("```")
            add_blank()
          end
        end

        -- ============ WHEN TO USE / NOT USE ============
        if data.whenToUse or data.whenNotToUse then
          add("---")
          add_blank()
          add("## ✅ When to Use / ❌ When Not To")
          add_blank()

          if data.whenToUse then
            add("**✅ Good For:**")
            for _, item in ipairs(data.whenToUse) do
              add("- " .. item)
            end
            add_blank()
          end

          if data.whenNotToUse then
            add("**❌ Avoid When:**")
            for _, item in ipairs(data.whenNotToUse) do
              add("- " .. item)
            end
            add_blank()
          end
        end

        -- ============ COMPARISON TABLE ============
        if state.show_table and data.comparisonTable and #data.comparisonTable > 0 then
          add("---")
          add_blank()
          add("## 🔍 Which Overload Should I Use?")
          add_blank()
          add("| Signature | Use Case | Perf | Complexity |")
          add("|-----------|----------|------|------------|")

          for _, row in ipairs(data.comparisonTable) do
            add(
              string.format(
                "| `%s` | %s | %s | %s |",
                row.signature or "",
                row.useCase or "",
                row.performance or "",
                row.complexity or ""
              )
            )
          end
          add_blank()
          add("*Press `t` to toggle this table*")
          add_blank()
        end

        -- ============ GROUPED OVERLOADS ============
        add("---")
        add_blank()
        add("## 📋 All Overloads by Category")
        add_blank()

        if data.groups and #data.groups > 0 then
          for _, group in ipairs(data.groups) do
            add("### " .. group.category)
            if group.description and group.description ~= "" then
              add("*" .. group.description .. "*")
            end
            add_blank()

            for i, overload in ipairs(group.overloads) do
              -- Signature
              add("#### " .. i .. ". `" .. overload.shortSignature .. "`")
              add_blank()

              -- Tags for searchability
              if overload.tags and #overload.tags > 0 then
                add("*Tags: " .. table.concat(overload.tags, ", ") .. "*")
              end

              -- Full signature in code block
              add("```csharp")
              add(overload.signature)
              add("```")

              -- Use case hint
              if overload.useCase and overload.useCase ~= "" then
                add("**Use Case:** " .. overload.useCase)
              end

              -- Performance rating
              if overload.performanceRating then
                local stars = string.rep("⭐", overload.performanceRating)
                add("**Performance:** " .. stars)
              end

              -- Summary
              if overload.summary and overload.summary ~= "" then
                add_blank()
                add(overload.summary)
              end

              -- Parameters
              if overload.parameters and #overload.parameters > 0 then
                add_blank()
                add("**Parameters:**")
                for _, param in ipairs(overload.parameters) do
                  local paramLine = string.format("- `%s` (%s)", param.name, param.type)
                  if param.description and param.description ~= "" then
                    paramLine = paramLine .. ": " .. param.description
                  end
                  if param.isOptional then
                    paramLine = paramLine .. " *(optional"
                    if param.defaultValue then
                      paramLine = paramLine .. ": " .. param.defaultValue
                    end
                    paramLine = paramLine .. ")*"
                  end
                  add(paramLine)
                end
              end

              -- Returns
              if overload.returns and overload.returns ~= "" then
                add_blank()
                add("**Returns:** " .. overload.returns)
              end

              -- Exceptions
              if overload.exceptions and #overload.exceptions > 0 then
                add_blank()
                add("**Exceptions:**")
                for _, exc in ipairs(overload.exceptions) do
                  add(string.format("- `%s`: %s", exc.type, exc.description or ""))
                end
              end

              add_blank()
              add("---")
              add_blank()
            end
          end
        else
          -- Fallback: flat list
          for i, overload in ipairs(data.overloads or {}) do
            add("### Overload " .. i)
            add("```csharp")
            add(overload.signature or "")
            add("```")
            if overload.summary then
              add(overload.summary)
            end
            add_blank()
          end
        end

        -- ============ PERFORMANCE TIPS ============
        if data.performanceTips and #data.performanceTips > 0 then
          add("## ⚡ Performance Tips")
          add_blank()
          for _, tip in ipairs(data.performanceTips) do
            add("- " .. tip)
          end
          add_blank()
        end

        -- ============ RELATED METHODS ============
        if data.relatedMethods and #data.relatedMethods > 0 then
          add("## 🔗 Related")
          add_blank()
          for _, related in ipairs(data.relatedMethods) do
            add("- " .. related)
          end
          add_blank()
        end

        -- ============ FOOTER ============
        add("---")
        add_blank()
        add("**Keys:** `A` AI explain | `B` MS Learn | `g` Jump to section | `t` Toggle table | `/` Search | `q` Close")

        return lines
      end

      -- ============================================================
      -- TYPE RESOLUTION FROM LSP
      -- ============================================================

      local function get_type_from_lsp(callback)
        local bufnr = vim.api.nvim_get_current_buf()
        local clients = vim.lsp.get_clients({ bufnr = bufnr })

        if #clients == 0 then
          callback(nil)
          return
        end

        local client = clients[1]
        local win = vim.api.nvim_get_current_win()
        local encoding = client.offset_encoding or "utf-16"
        local params = vim.lsp.util.make_position_params(win, encoding)

        client.request("textDocument/hover", params, function(err, result)
          if err or not result or not result.contents then
            callback(nil)
            return
          end

          local text = ""
          if type(result.contents) == "string" then
            text = result.contents
          elseif result.contents.value then
            text = result.contents.value
          end

          -- Parse type from hover text
          -- Handles both: "static void Console.WriteLine(...)" and "string string.ToUpper()"
          local type_name = text:match("([%w%.]+)%.[%w]+%s*%(")

          -- Map C# keywords to full type names
          local type_map = {
            ["string"] = "System.String",
            ["int"] = "System.Int32",
            ["bool"] = "System.Boolean",
            ["double"] = "System.Double",
            ["float"] = "System.Single",
            ["long"] = "System.Int64",
            ["short"] = "System.Int16",
            ["byte"] = "System.Byte",
            ["char"] = "System.Char",
            ["object"] = "System.Object",
            ["decimal"] = "System.Decimal",
          }

          if type_name then
            -- Map C# keywords to full names
            if type_map[type_name:lower()] then
              type_name = type_map[type_name:lower()]
            elseif not type_name:find("%.") then
              -- Add System. prefix if no namespace
              type_name = "System." .. type_name
            end
          end

          callback(type_name)
        end, bufnr)
      end

      -- ============================================================
      -- MAIN: Fetch and display docs
      -- ============================================================

      local function fetch_comprehensive_docs()
        local symbol = vim.fn.expand("<cword>")

        if not symbol or symbol == "" then
          vim.notify("No symbol under cursor", vim.log.levels.WARN)
          return
        end

        if not ensure_extractor() then
          return
        end

        vim.notify("Fetching comprehensive docs for: " .. symbol .. "...", vim.log.levels.INFO)

        get_type_from_lsp(function(type_name)
          if not type_name then
            vim.notify(
              "Could not determine type from LSP. Try positioning cursor on the method name.",
              vim.log.levels.WARN
            )
            return
          end

          -- Check cache
          local cache_key = type_name .. "." .. symbol
          if config.cache_enabled and state.cache[cache_key] then
            local cached = state.cache[cache_key]
            if os.time() - cached.time < config.cache_ttl then
              state.last_result = cached.result
              local lines = format_result(cached.result.data)
              create_window(lines, cached.result.title)
              return
            end
          end

          -- Run extractor
          local cmd = string.format(
            "cd %s && dotnet run -c Release --no-build -- %s %s 2>&1",
            vim.fn.shellescape(config.extractor_path),
            vim.fn.shellescape(type_name),
            vim.fn.shellescape(symbol)
          )

          -- First try with --no-build, fall back to build if needed
          vim.fn.jobstart(cmd, {
            stdout_buffered = true,
            stderr_buffered = true,
            on_stdout = function(_, data)
              if not data or #data == 0 then
                return
              end

              local json_str = table.concat(data, "\n")
              if json_str:match("^%s*$") then
                return
              end

              vim.schedule(function()
                local ok, result = pcall(vim.fn.json_decode, json_str)

                if not ok then
                  -- Maybe needs build
                  vim.notify("Building extractor...", vim.log.levels.INFO)
                  vim.fn.system("cd " .. config.extractor_path .. " && dotnet build -c Release")
                  vim.notify("Build complete. Please try again.", vim.log.levels.INFO)
                  return
                end

                local lines = format_result(result)
                local title = string.format(
                  " 📚 %s.%s — %d Overloads ",
                  result.type:match("([^%.]+)$") or result.type,
                  result.symbol,
                  result.overloadCount
                )

                state.last_result = {
                  symbol = result.symbol,
                  type = result.type,
                  title = title,
                  data = result,
                  raw_text = json_str,
                }

                -- Cache
                if config.cache_enabled then
                  state.cache[cache_key] = {
                    result = state.last_result,
                    time = os.time(),
                  }
                end

                create_window(lines, title)
              end)
            end,
            on_stderr = function(_, data)
              if data and #data > 0 and data[1] ~= "" then
                vim.schedule(function()
                  local err = table.concat(data, "\n")
                  if err:match("Method not found") then
                    vim.notify(
                      string.format("Method '%s' not found on type '%s'", symbol, type_name),
                      vim.log.levels.WARN
                    )
                  elseif err:match("Type not found") then
                    vim.notify(string.format("Type '%s' not found", type_name), vim.log.levels.WARN)
                  elseif err:match("error") then
                    vim.notify("Extractor error: " .. err, vim.log.levels.ERROR)
                  end
                end)
              end
            end,
          })
        end)
      end

      -- ============================================================
      -- QUICK REFERENCE (LSP-based, no external tool)
      -- ============================================================

      local function fetch_quick_reference()
        -- Use the simpler LSP completion approach for quick lookups
        -- Falls back gracefully when extractor isn't available
        local symbol = vim.fn.expand("<cword>")

        if not symbol or symbol == "" then
          vim.notify("No symbol under cursor", vim.log.levels.WARN)
          return
        end

        -- Just use LSP completion for quick reference
        if _G.csharp_get_overloads then
          _G.csharp_get_overloads()
        else
          vim.notify("Quick reference not available. Use <leader>cd for full docs.", vim.log.levels.INFO)
        end
      end

      -- ============================================================
      -- COMMANDS & KEYMAPS
      -- ============================================================

      _G.csharp_comprehensive_docs = fetch_comprehensive_docs
      _G.csharp_quick_reference = fetch_quick_reference

      vim.api.nvim_create_user_command("CSharpDocs", fetch_comprehensive_docs, {
        desc = "Show comprehensive C# documentation",
      })

      vim.api.nvim_create_user_command("CSharpQuickRef", fetch_quick_reference, {
        desc = "Show quick C# reference",
      })

      -- Primary: Comprehensive docs (changed from <leader>cd to avoid conflict with LazyVim diagnostics)
      vim.keymap.set("n", "<leader>ch", fetch_comprehensive_docs, {
        desc = "C# Comprehensive Docs (Enhanced)",
      })
    end,
  },
}
