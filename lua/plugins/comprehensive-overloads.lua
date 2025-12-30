-- comprehensive-overloads.lua
-- Integrated solution: LSP Completion + XML Docs + Fallback
-- Place in: ~/.config/nvim/lua/plugins/comprehensive-overloads.lua

return {
  {
    "neovim/nvim-lspconfig",
    dependencies = {
      "nvim-lua/plenary.nvim",
    },
    config = function()
      -- ============================================================
      -- COMPREHENSIVE C# OVERLOAD EXTRACTION
      -- ============================================================
      
      -- State
      local result_buf = nil
      local result_win = nil
      local last_result = nil
      
      -- ==================== UTILITIES ====================
      
      local function close_window()
        if result_win and vim.api.nvim_win_is_valid(result_win) then
          vim.api.nvim_win_close(result_win, true)
          result_win = nil
        end
      end
      
      local function create_window(lines, title)
        close_window()
        
        result_buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(result_buf, 0, -1, false, lines)
        vim.bo[result_buf].filetype = "markdown"
        vim.bo[result_buf].bufhidden = "wipe"
        
        local width = math.floor(vim.o.columns * 0.8)
        local height = math.floor(vim.o.lines * 0.8)
        
        result_win = vim.api.nvim_open_win(result_buf, true, {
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
        
        vim.wo[result_win].wrap = true
        vim.wo[result_win].linebreak = true
        vim.wo[result_win].conceallevel = 2
        vim.wo[result_win].cursorline = true
        
        -- Keymaps
        vim.keymap.set("n", "q", close_window, { buffer = result_buf, silent = true })
        vim.keymap.set("n", "<Esc>", close_window, { buffer = result_buf, silent = true })
        
        -- AI explanation
        vim.keymap.set("n", "A", function()
          if not last_result then return end
          if _G.send_request then
            local prompt = string.format(
              "Explain these %d C# overloads for `%s`. When should I use each?\n\n%s",
              last_result.count,
              last_result.symbol,
              last_result.raw_text:sub(1, 4000)
            )
            close_window()
            _G.send_request("gemini-3-flash-preview", prompt, "Overloads: " .. last_result.symbol)
          else
            vim.notify("Gemini not available. Use <leader>A first.", vim.log.levels.WARN)
          end
        end, { buffer = result_buf, silent = true, desc = "Explain with AI" })
        
        -- Open MS Learn
        vim.keymap.set("n", "B", function()
          if last_result then
            local url = "https://learn.microsoft.com/en-us/search/?terms=" 
              .. vim.fn.shellescape(last_result.type .. " " .. last_result.symbol)
            vim.fn.system("open '" .. url .. "'")
            vim.notify("Opening Microsoft Learn...", vim.log.levels.INFO)
          end
        end, { buffer = result_buf, silent = true, desc = "Open MS Learn" })
        
        vim.api.nvim_win_set_cursor(result_win, { 1, 0 })
      end
      
      -- ==================== METHOD 1: LSP COMPLETION ====================
      
      local function get_overloads_via_completion(symbol, bufnr, client, callback)
        local cursor = vim.api.nvim_win_get_cursor(0)
        local line = vim.api.nvim_get_current_line()
        local col = cursor[2]
        
        -- Find end of word
        while col < #line and line:sub(col + 2, col + 2):match("[%w_]") do
          col = col + 1
        end
        
        local params = {
          textDocument = vim.lsp.util.make_text_document_params(),
          position = { line = cursor[1] - 1, character = col + 1 },
          context = { triggerKind = 1 },
        }
        
        client.request("textDocument/completion", params, function(err, result)
          if err or not result then
            callback(nil, "Completion failed")
            return
          end
          
          local items = result.items or result
          local overloads = {}
          
          for _, item in ipairs(items) do
            local label = item.label or ""
            local filter = item.filterText or label
            
            if filter:lower() == symbol:lower() then
              local kind = item.kind or 0
              -- Method = 2, Function = 3
              if kind == 2 or kind == 3 or kind == 0 then
                table.insert(overloads, item)
              end
            end
          end
          
          if #overloads == 0 then
            callback(nil, "No matching overloads")
            return
          end
          
          -- Resolve items for documentation
          local resolved = {}
          local pending = #overloads
          
          for i, item in ipairs(overloads) do
            if item.documentation then
              resolved[i] = item
              pending = pending - 1
            else
              client.request("completionItem/resolve", item, function(_, res)
                resolved[i] = res or item
                pending = pending - 1
                if pending == 0 then
                  callback(resolved, nil)
                end
              end, bufnr)
            end
          end
          
          if pending == 0 then
            callback(resolved, nil)
          end
        end, bufnr)
      end
      
      -- ==================== METHOD 2: GO TO DEFINITION ====================
      
      local function get_overloads_via_definition(symbol, bufnr, client, callback)
        local params = vim.lsp.util.make_position_params()
        
        client.request("textDocument/definition", params, function(err, result)
          if err or not result then
            callback(nil, "Definition failed")
            return
          end
          
          -- Result could be Location or Location[]
          local locations = vim.islist(result) and result or { result }
          
          if #locations == 0 then
            callback(nil, "No definition found")
            return
          end
          
          -- For multiple overloads, Roslyn returns multiple locations
          local overloads = {}
          
          for _, loc in ipairs(locations) do
            -- Each location is a different overload
            table.insert(overloads, {
              uri = loc.uri or loc.targetUri,
              range = loc.range or loc.targetSelectionRange,
            })
          end
          
          callback(overloads, nil)
        end, bufnr)
      end
      
      -- ==================== METHOD 3: HOVER + COUNT ====================
      
      local function get_overload_count_from_hover(bufnr, client, callback)
        local params = vim.lsp.util.make_position_params()
        
        client.request("textDocument/hover", params, function(err, result)
          if err or not result or not result.contents then
            callback(nil, nil, "Hover failed")
            return
          end
          
          local text = ""
          if type(result.contents) == "string" then
            text = result.contents
          elseif result.contents.value then
            text = result.contents.value
          end
          
          -- Parse: "void Console.WriteLine(...) (+ 19 overloads)"
          local count = text:match("%+%s*(%d+)%s*overload")
          local type_name = text:match("([%w%.]+)%.[%w]+%s*%(")
          
          count = count and (tonumber(count) + 1) or 1
          
          if type_name and not type_name:match("%.") then
            type_name = "System." .. type_name
          end
          
          callback(text, type_name, nil, count)
        end, bufnr)
      end
      
      -- ==================== FORMATTING ====================
      
      local function format_completion_overloads(items, symbol, type_name)
        local lines = {}
        local seen = {}
        local unique = {}
        
        for _, item in ipairs(items) do
          local sig = item.detail or item.label or ""
          sig = sig:gsub("^%(method%) ", ""):gsub("^%(extension%) ", "")
          
          if not seen[sig] and sig ~= "" then
            seen[sig] = true
            table.insert(unique, { sig = sig, item = item })
          end
        end
        
        table.insert(lines, "# 📚 All Overloads: `" .. symbol .. "`")
        table.insert(lines, "")
        if type_name then
          table.insert(lines, "**Type:** `" .. type_name .. "`")
        end
        table.insert(lines, "**Found:** " .. #unique .. " unique overloads")
        table.insert(lines, "")
        table.insert(lines, "---")
        
        for i, entry in ipairs(unique) do
          table.insert(lines, "")
          table.insert(lines, string.format("## Overload %d/%d", i, #unique))
          table.insert(lines, "")
          table.insert(lines, "```csharp")
          table.insert(lines, entry.sig)
          table.insert(lines, "```")
          
          -- Documentation
          local doc = ""
          if entry.item.documentation then
            if type(entry.item.documentation) == "string" then
              doc = entry.item.documentation
            elseif entry.item.documentation.value then
              doc = entry.item.documentation.value
            end
          end
          
          if doc ~= "" then
            table.insert(lines, "")
            for line in doc:gmatch("[^\r\n]+") do
              table.insert(lines, line)
            end
          end
          
          table.insert(lines, "")
          table.insert(lines, "---")
        end
        
        table.insert(lines, "")
        table.insert(lines, "**Keys:** `A` = AI explain | `B` = MS Learn | `q` = close")
        
        return lines, #unique
      end
      
      -- ==================== MAIN FUNCTION ====================
      
      _G.fetch_all_csharp_overloads = function()
        local bufnr = vim.api.nvim_get_current_buf()
        local clients = vim.lsp.get_clients({ bufnr = bufnr })
        
        if #clients == 0 then
          vim.notify("No LSP client attached", vim.log.levels.WARN)
          return
        end
        
        local client = clients[1]
        local symbol = vim.fn.expand("<cword>")
        
        if not symbol or symbol == "" then
          vim.notify("No symbol under cursor", vim.log.levels.WARN)
          return
        end
        
        vim.notify("Fetching ALL overloads for: " .. symbol .. "...", vim.log.levels.INFO)
        
        -- Step 1: Get hover info (for type name and overload count hint)
        get_overload_count_from_hover(bufnr, client, function(hover_text, type_name, err, expected_count)
          -- Step 2: Get overloads via completion
          get_overloads_via_completion(symbol, bufnr, client, function(overloads, comp_err)
            if comp_err or not overloads or #overloads == 0 then
              -- Fallback: Try definition-based extraction
              vim.notify("Completion returned no overloads, trying definition...", vim.log.levels.INFO)
              
              get_overloads_via_definition(symbol, bufnr, client, function(def_overloads, def_err)
                if def_err or not def_overloads then
                  -- Final fallback: Just show hover
                  if hover_text then
                    local lines = {
                      "# 📚 " .. symbol,
                      "",
                      "**Note:** Could not extract individual overloads.",
                      "Roslyn reported: " .. (expected_count or "unknown") .. " overloads",
                      "",
                      "---",
                      "",
                      "## Hover Information",
                      "",
                      "```csharp",
                    }
                    for line in hover_text:gmatch("[^\r\n]+") do
                      table.insert(lines, line)
                    end
                    table.insert(lines, "```")
                    table.insert(lines, "")
                    table.insert(lines, "---")
                    table.insert(lines, "")
                    table.insert(lines, "**Tip:** Type `(` after the method and use `K` for signature help,")
                    table.insert(lines, "or use `gd` to go to definition and browse the source.")
                    
                    last_result = {
                      symbol = symbol,
                      type = type_name or "Unknown",
                      count = expected_count or 1,
                      raw_text = hover_text,
                    }
                    
                    create_window(lines, " 📚 " .. symbol .. " (limited info) ")
                  else
                    vim.notify("Could not fetch overload information", vim.log.levels.WARN)
                  end
                  return
                end
                
                -- Show definition locations
                local lines = {
                  "# 📚 " .. symbol .. " - Definition Locations",
                  "",
                  "**Found:** " .. #def_overloads .. " definition locations",
                  "",
                  "Each location may represent a different overload.",
                  "Use `gd` (go to definition) to navigate.",
                  "",
                  "---",
                }
                
                for i, loc in ipairs(def_overloads) do
                  local uri = loc.uri or ""
                  local filename = uri:match("[^/]+$") or uri
                  table.insert(lines, "")
                  table.insert(lines, string.format("## Location %d", i))
                  table.insert(lines, "**File:** " .. filename)
                  if loc.range then
                    table.insert(lines, string.format("**Line:** %d", (loc.range.start.line or 0) + 1))
                  end
                end
                
                last_result = {
                  symbol = symbol,
                  type = type_name or "Unknown",
                  count = #def_overloads,
                  raw_text = table.concat(lines, "\n"),
                }
                
                create_window(lines, " 📚 " .. symbol .. " Definitions ")
              end)
              return
            end
            
            -- Success: Format and display
            local lines, count = format_completion_overloads(overloads, symbol, type_name)
            
            last_result = {
              symbol = symbol,
              type = type_name or "Unknown",
              count = count,
              raw_text = table.concat(lines, "\n"),
            }
            
            create_window(lines, string.format(" 📚 %s - %d Overloads ", symbol, count))
            
            -- Warn if count mismatch
            if expected_count and count < expected_count then
              vim.notify(
                string.format("Note: Found %d/%d overloads (some may be filtered)", count, expected_count),
                vim.log.levels.INFO
              )
            end
          end)
        end)
      end
      
      -- ==================== KEYMAPS ====================
      
      -- Primary: Get all overloads
      vim.keymap.set("n", "<leader>co", _G.fetch_all_csharp_overloads, {
        desc = "C# Get ALL Overloads",
      })
      
      -- Alternative binding
      vim.keymap.set("n", "go", _G.fetch_all_csharp_overloads, {
        desc = "Get Overloads",
      })
    end,
  },
}
