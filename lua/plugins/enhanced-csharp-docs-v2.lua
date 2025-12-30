-- enhanced-csharp-docs.lua
-- Comprehensive C# Quick-Reference Documentation System
-- v3: Smart namespace extraction from URIs + typeDefinition support
--
-- Resolution Strategy:
-- 1. Extension method map (LINQ)
-- 2. Hover text parsing (extracts full namespace from LSP hover)
-- 3. Definition URI parsing (extracts namespace from metadata URI structure)
-- 4. TypeDefinition (resolves variable types like client -> HttpClient)
--
-- Keymaps:
-- <leader>ch - Show comprehensive docs
-- Inside window: A=AI, B=Browser, g=Jump, t=Table, D=Debug, q=Close

return {
  {
    name = "enhanced-csharp-docs",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    ft = { "cs" },
    config = function()
      -- ============================================================
      -- SMART TYPE RESOLVER v3
      -- ============================================================

      local TypeResolver = {}
      TypeResolver.debug_log = {} -- Store debug info for troubleshooting

      local function log_debug(msg)
        table.insert(TypeResolver.debug_log, os.date("%H:%M:%S") .. " " .. msg)
        if #TypeResolver.debug_log > 50 then
          table.remove(TypeResolver.debug_log, 1)
        end
      end

      -- C# keyword aliases (these are the ONLY automatic mappings)
      TypeResolver.TYPE_ALIASES = {
        ["string"] = "System.String",
        ["int"] = "System.Int32",
        ["uint"] = "System.UInt32",
        ["long"] = "System.Int64",
        ["ulong"] = "System.UInt64",
        ["short"] = "System.Int16",
        ["ushort"] = "System.UInt16",
        ["byte"] = "System.Byte",
        ["sbyte"] = "System.SByte",
        ["bool"] = "System.Boolean",
        ["char"] = "System.Char",
        ["float"] = "System.Single",
        ["double"] = "System.Double",
        ["decimal"] = "System.Decimal",
        ["object"] = "System.Object",
      }

      -- LINQ extension methods -> containing type
      TypeResolver.EXTENSION_METHODS = {
        ["Where"] = "System.Linq.Enumerable",
        ["Select"] = "System.Linq.Enumerable",
        ["SelectMany"] = "System.Linq.Enumerable",
        ["OrderBy"] = "System.Linq.Enumerable",
        ["OrderByDescending"] = "System.Linq.Enumerable",
        ["ThenBy"] = "System.Linq.Enumerable",
        ["ThenByDescending"] = "System.Linq.Enumerable",
        ["GroupBy"] = "System.Linq.Enumerable",
        ["Join"] = "System.Linq.Enumerable",
        ["Take"] = "System.Linq.Enumerable",
        ["TakeWhile"] = "System.Linq.Enumerable",
        ["Skip"] = "System.Linq.Enumerable",
        ["SkipWhile"] = "System.Linq.Enumerable",
        ["First"] = "System.Linq.Enumerable",
        ["FirstOrDefault"] = "System.Linq.Enumerable",
        ["Last"] = "System.Linq.Enumerable",
        ["LastOrDefault"] = "System.Linq.Enumerable",
        ["Single"] = "System.Linq.Enumerable",
        ["SingleOrDefault"] = "System.Linq.Enumerable",
        ["Any"] = "System.Linq.Enumerable",
        ["All"] = "System.Linq.Enumerable",
        ["Count"] = "System.Linq.Enumerable",
        ["Sum"] = "System.Linq.Enumerable",
        ["Min"] = "System.Linq.Enumerable",
        ["Max"] = "System.Linq.Enumerable",
        ["Average"] = "System.Linq.Enumerable",
        ["Aggregate"] = "System.Linq.Enumerable",
        ["Contains"] = "System.Linq.Enumerable",
        ["Distinct"] = "System.Linq.Enumerable",
        ["Except"] = "System.Linq.Enumerable",
        ["Intersect"] = "System.Linq.Enumerable",
        ["Union"] = "System.Linq.Enumerable",
        ["Concat"] = "System.Linq.Enumerable",
        ["Zip"] = "System.Linq.Enumerable",
        ["Reverse"] = "System.Linq.Enumerable",
        ["ToList"] = "System.Linq.Enumerable",
        ["ToArray"] = "System.Linq.Enumerable",
        ["ToDictionary"] = "System.Linq.Enumerable",
        ["ToHashSet"] = "System.Linq.Enumerable",
        ["AsEnumerable"] = "System.Linq.Enumerable",
        ["Cast"] = "System.Linq.Enumerable",
        ["OfType"] = "System.Linq.Enumerable",
        ["Append"] = "System.Linq.Enumerable",
        ["Prepend"] = "System.Linq.Enumerable",
      }

      -- ============================================================
      -- SMART URI PARSING
      -- Extracts full namespace from metadata URI structure
      -- ============================================================

      function TypeResolver.parse_definition_uri(uri)
        if not uri or uri == "" then
          return nil
        end

        -- Decode URI encoding (%2F -> /, %20 -> space, etc.)
        local decoded = uri:gsub("%%(%x%x)", function(hex)
          return string.char(tonumber(hex, 16))
        end)

        log_debug("Parsing URI: " .. decoded:sub(1, 200))

        -- =========================================================
        -- ROSLYN METADATA PATTERNS
        -- =========================================================

        -- Pattern 1: Roslyn with symbols path (most common for external packages)
        -- csharp:/metadata/projects/.../assemblies/Newtonsoft.Json/symbols/Newtonsoft.Json/JsonConvert.cs
        -- Extract: namespace from /symbols/NAMESPACE/, type from filename
        do
          local namespace_path, typename = decoded:match("/symbols/([^/]+)/([^/]+)%.cs$")
          if namespace_path and typename then
            log_debug("Pattern 1 match: ns=" .. namespace_path .. " type=" .. typename)
            return namespace_path .. "." .. typename
          end
        end

        -- Pattern 2: Roslyn with assembly in path (use assembly as namespace hint)
        -- csharp:/metadata/projects/.../assemblies/System.Net.Http/...
        do
          local assembly = decoded:match("/assemblies/([^/]+)/")
          local typename = decoded:match("/([%w_]+)%.cs$")
          if assembly and typename then
            -- Assembly name often IS the namespace (System.Net.Http, Newtonsoft.Json, etc.)
            log_debug("Pattern 2 match: assembly=" .. assembly .. " type=" .. typename)
            return assembly .. "." .. typename
          end
        end

        -- Pattern 3: Simple Roslyn metadata
        -- csharp:/metadata/System.Console.cs -> System.Console
        do
          local full_name = decoded:match("/metadata/([%w_%.]+)%.cs$")
          if full_name and full_name:find("%.") then
            log_debug("Pattern 3 match: " .. full_name)
            return full_name
          end
        end

        -- =========================================================
        -- OMNISHARP METADATA PATTERNS
        -- =========================================================

        -- Pattern 4: OmniSharp metadata with namespace in path
        -- omnisharp-metadata://PROJECT/Newtonsoft.Json.dll/Newtonsoft.Json/JsonConvert.cs
        do
          local assembly = decoded:match("/([%w_%.]+)%.dll/")
          local ns_in_path = decoded:match("%.dll/([%w_%.]+)/[^/]+%.cs$")
          local typename = decoded:match("/([%w_]+)%.cs$")

          if ns_in_path and typename then
            log_debug("Pattern 4a match: ns=" .. ns_in_path .. " type=" .. typename)
            return ns_in_path .. "." .. typename
          elseif assembly and typename then
            log_debug("Pattern 4b match: assembly=" .. assembly .. " type=" .. typename)
            return assembly .. "." .. typename
          end
        end

        -- =========================================================
        -- NUGET PACKAGE PATHS
        -- =========================================================

        -- Pattern 5: NuGet package path structure
        -- ~/.nuget/packages/newtonsoft.json/13.0.1/.../Newtonsoft.Json/JsonConvert.cs
        do
          local package_name = decoded:match("/packages/([%w_%.%-]+)/[%d%.]+/")
          local typename = decoded:match("/([%w_]+)%.cs$")
          if package_name and typename then
            -- Convert package name to namespace (newtonsoft.json -> Newtonsoft.Json)
            local namespace = package_name:gsub("^%l", string.upper):gsub("%.%l", function(s)
              return "." .. s:sub(2):upper()
            end)
            log_debug("Pattern 5 match: package=" .. package_name .. " -> " .. namespace .. "." .. typename)
            return namespace .. "." .. typename
          end
        end

        -- =========================================================
        -- NAMESPACE FROM DIRECTORY STRUCTURE
        -- =========================================================

        -- Pattern 6: Multi-level namespace in directory path
        -- .../src/Newtonsoft.Json/Converters/JsonConverter.cs
        -- Look for directories that look like namespaces (contain dots or PascalCase)
        do
          -- Extract path segments before filename
          local path_before_file = decoded:match("(.+)/[^/]+%.cs$")
          if path_before_file then
            -- Look for namespace-like segments (e.g., "Newtonsoft.Json", "System.Text")
            local ns_segment = path_before_file:match("/([%u][%w_]*%.[%u][%w_%.]*)/[^/]*$")
              or path_before_file:match("/([%u][%w_]*%.[%u][%w_%.]*)")
            local typename = decoded:match("/([%w_]+)%.cs$")

            if ns_segment and typename then
              log_debug("Pattern 6 match: ns=" .. ns_segment .. " type=" .. typename)
              return ns_segment .. "." .. typename
            end
          end
        end

        -- =========================================================
        -- FALLBACK: Just filename (will need further resolution)
        -- =========================================================

        local typename = decoded:match("/([%w_]+)%.cs$")
        if typename then
          log_debug("Fallback: filename only = " .. typename)
          -- Return just the type name - caller must resolve further
          return typename
        end

        log_debug("No pattern matched")
        return nil
      end

      -- ============================================================
      -- HOVER TEXT PARSING
      -- Extracts fully qualified type from LSP hover response
      -- ============================================================

      function TypeResolver.parse_hover(hover_text, symbol)
        if not hover_text or hover_text == "" then
          return nil, nil
        end

        log_debug("Parsing hover for '" .. symbol .. "': " .. hover_text:sub(1, 200))

        local member_kind = nil
        local type_name = nil

        -- Detect member kind from "(method)", "(property)", "(field)", etc.
        local kind = hover_text:match("^%s*%((%w+)%)")
        if kind then
          member_kind = kind:lower()
          log_debug("Member kind: " .. member_kind)
        end

        local escaped = vim.pesc(symbol)

        -- KEY INSIGHT: The hover text typically contains the FULL namespace
        -- Example: "string Newtonsoft.Json.JsonConvert.SerializeObject(object value)"
        -- We need to capture "Newtonsoft.Json.JsonConvert" (everything before .SerializeObject)

        -- Pattern 1: Method with return type
        -- "ReturnType Full.Namespace.Type.Method("
        -- Capture the qualified name which may have multiple dots
        do
          local match = hover_text:match("[%w_<>%[%],%s%?]+%s+([%w_%.]+)%." .. escaped .. "%s*%(")
          if match then
            type_name = match:gsub("<[^>]*>", "") -- Remove generic params
            log_debug("Hover pattern 1 (method): " .. type_name)
          end
        end

        -- Pattern 2: Property
        -- "Type Full.Namespace.Type.Property { get; }" or "... Property =>"
        if not type_name then
          local match = hover_text:match("([%w_%.]+)%." .. escaped .. "%s*[%{%=]")
          if match then
            type_name = match:gsub("<[^>]*>", "")
            member_kind = member_kind or "property"
            log_debug("Hover pattern 2 (property): " .. type_name)
          end
        end

        -- Pattern 3: Extension method shown as static
        -- "IEnumerable<T> Enumerable.Where<T>(...)"
        if not type_name then
          local match = hover_text:match("([%w_%.]+)%." .. escaped .. "[%s<]")
          if match then
            type_name = match:gsub("<[^>]*>", "")
            log_debug("Hover pattern 3 (extension): " .. type_name)
          end
        end

        -- Pattern 4: Just Type.Member anywhere in text
        if not type_name then
          local match = hover_text:match("([%w_%.]+)%." .. escaped)
          if match and match:find("%.") then
            type_name = match:gsub("<[^>]*>", "")
            log_debug("Hover pattern 4 (fallback): " .. type_name)
          end
        end

        -- Only return if we found something with a namespace (has dots)
        if type_name and type_name:find("%.") then
          return type_name, member_kind
        end

        log_debug("No qualified type found in hover")
        return nil, member_kind
      end

      -- ============================================================
      -- RESOLVE TYPE NAME (minimal - no guessing!)
      -- ============================================================

      function TypeResolver.resolve_name(type_name)
        if not type_name then
          return nil
        end

        -- Remove generic parameters for lookup
        local clean_name = type_name:gsub("<[^>]*>", "")

        -- Already fully qualified (has at least one dot)?
        if clean_name:find("%.") then
          return type_name -- Trust it as-is
        end

        -- Check C# keyword aliases (string -> System.String)
        local lower = clean_name:lower()
        if TypeResolver.TYPE_ALIASES[lower] then
          return TypeResolver.TYPE_ALIASES[lower]
        end

        -- NOT FOUND - return nil instead of guessing!
        -- The caller should try other resolution strategies
        log_debug("resolve_name: '" .. type_name .. "' not qualified, returning nil")
        return nil
      end

      -- ============================================================
      -- LSP RESOLUTION FUNCTIONS
      -- ============================================================

      --- Get type from LSP hover (primary strategy - usually has full namespace)
      function TypeResolver.get_from_hover(client, bufnr, symbol, callback)
        local win = vim.api.nvim_get_current_win()
        local encoding = client.offset_encoding or "utf-16"
        local params = vim.lsp.util.make_position_params(win, encoding)

        client.request("textDocument/hover", params, function(err, result)
          if err or not result or not result.contents then
            callback(nil, nil, nil)
            return
          end

          -- Extract text from various hover response formats
          local text = ""
          if type(result.contents) == "string" then
            text = result.contents
          elseif result.contents.value then
            text = result.contents.value
          elseif type(result.contents) == "table" then
            for _, item in ipairs(result.contents) do
              if type(item) == "string" then
                text = text .. item .. "\n"
              elseif item.value then
                text = text .. item.value .. "\n"
              end
            end
          end

          local type_name, member_kind = TypeResolver.parse_hover(text, symbol)
          callback(type_name, member_kind, text)
        end, bufnr)
      end

      --- Get type from LSP definition (for metadata files)
      function TypeResolver.get_from_definition(client, bufnr, callback)
        local win = vim.api.nvim_get_current_win()
        local encoding = client.offset_encoding or "utf-16"
        local params = vim.lsp.util.make_position_params(win, encoding)

        client.request("textDocument/definition", params, function(err, result)
          if err or not result then
            callback(nil)
            return
          end

          local locations = result
          if locations.uri or locations.targetUri then
            locations = { locations }
          end

          if #locations == 0 then
            callback(nil)
            return
          end

          local uri = locations[1].uri or locations[1].targetUri
          log_debug("Definition URI: " .. (uri or "nil"))

          local type_name = TypeResolver.parse_definition_uri(uri)

          -- If URI parsing returned unqualified name, it needs further resolution
          if type_name and not type_name:find("%.") then
            local resolved = TypeResolver.resolve_name(type_name)
            if resolved then
              type_name = resolved
            else
              -- Can't resolve - return nil to try other strategies
              log_debug("Definition returned unqualified '" .. type_name .. "', trying other strategies")
              type_name = nil
            end
          end

          callback(type_name)
        end, bufnr)
      end

      --- Get type from LSP typeDefinition (critical for instance methods!)
      --- This resolves variable types: client -> HttpClient
      function TypeResolver.get_from_type_definition(client, bufnr, callback)
        if not client.server_capabilities.typeDefinitionProvider then
          log_debug("typeDefinition not supported by server")
          callback(nil)
          return
        end

        local win = vim.api.nvim_get_current_win()
        local encoding = client.offset_encoding or "utf-16"
        local params = vim.lsp.util.make_position_params(win, encoding)

        client.request("textDocument/typeDefinition", params, function(err, result)
          if err or not result then
            callback(nil)
            return
          end

          local locations = result
          if locations.uri or locations.targetUri then
            locations = { locations }
          end

          if #locations == 0 then
            callback(nil)
            return
          end

          local uri = locations[1].uri or locations[1].targetUri
          log_debug("TypeDefinition URI: " .. (uri or "nil"))

          local type_name = TypeResolver.parse_definition_uri(uri)

          -- If unqualified, try to resolve
          if type_name and not type_name:find("%.") then
            local resolved = TypeResolver.resolve_name(type_name)
            type_name = resolved -- May be nil, that's ok
          end

          callback(type_name)
        end, bufnr)
      end

      --- Try to get variable's type by hovering on the variable part
      --- For "client.GetAsync", position cursor on "client" and hover
      function TypeResolver.get_variable_type_from_context(client, bufnr, callback)
        -- Get current line and cursor position
        local cursor = vim.api.nvim_win_get_cursor(0)
        local line = vim.api.nvim_buf_get_lines(bufnr, cursor[1] - 1, cursor[1], false)[1]
        local col = cursor[2]

        -- Find the variable before the dot
        -- Pattern: find "word." before current position
        local before_cursor = line:sub(1, col)
        local var_name = before_cursor:match("([%w_]+)%.[%w_]*$")

        if not var_name then
          log_debug("No variable found before cursor")
          callback(nil)
          return
        end

        log_debug("Found variable: " .. var_name)

        -- Find position of the variable in the line
        local var_start = before_cursor:find(var_name .. "%.[%w_]*$")
        if not var_start then
          callback(nil)
          return
        end

        -- Create position params for the variable
        local win = vim.api.nvim_get_current_win()
        local encoding = client.offset_encoding or "utf-16"
        local params = {
          textDocument = vim.lsp.util.make_text_document_params(bufnr),
          position = {
            line = cursor[1] - 1,
            character = var_start - 1 + math.floor(#var_name / 2), -- Middle of variable
          },
        }

        -- Hover on the variable to get its type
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

          log_debug("Variable hover: " .. text:sub(1, 100))

          -- Parse type from hover: "(local variable) HttpClient client" or "HttpClient client"
          -- Pattern: look for qualified type name
          local type_match = text:match("([%w_%.]+)%s+" .. vim.pesc(var_name))
          if type_match and type_match:find("%.") then
            log_debug("Variable type from hover: " .. type_match)
            callback(type_match)
            return
          end

          -- Try typeDefinition on the variable position
          client.request("textDocument/typeDefinition", params, function(td_err, td_result)
            if td_err or not td_result then
              callback(nil)
              return
            end

            local locations = td_result
            if locations.uri or locations.targetUri then
              locations = { locations }
            end

            if #locations > 0 then
              local uri = locations[1].uri or locations[1].targetUri
              local type_name = TypeResolver.parse_definition_uri(uri)
              log_debug("Variable typeDefinition: " .. (type_name or "nil"))
              callback(type_name)
            else
              callback(nil)
            end
          end, bufnr)
        end, bufnr)
      end

      -- ============================================================
      -- MAIN RESOLUTION FUNCTION (orchestrates all strategies)
      -- ============================================================

      function TypeResolver.resolve(bufnr, symbol, callback)
        TypeResolver.debug_log = {} -- Clear log for new resolution
        log_debug("=== Resolving: " .. symbol .. " ===")

        -- Strategy 1: Known extension method (instant)
        if TypeResolver.EXTENSION_METHODS[symbol] then
          log_debug("Strategy 1: Extension method map hit")
          vim.schedule(function()
            callback(TypeResolver.EXTENSION_METHODS[symbol], "extension", "extension_map")
          end)
          return
        end

        local clients = vim.lsp.get_clients({ bufnr = bufnr })
        if #clients == 0 then
          log_debug("No LSP clients attached")
          vim.schedule(function()
            callback(nil, nil, "no_lsp")
          end)
          return
        end

        local client = clients[1]
        log_debug("Using LSP client: " .. client.name)

        -- Strategy 2: Hover (usually contains full namespace)
        TypeResolver.get_from_hover(client, bufnr, symbol, function(hover_type, member_kind, hover_text)
          if hover_type then
            log_debug("Strategy 2: Hover succeeded -> " .. hover_type)
            callback(hover_type, member_kind, "hover")
            return
          end

          log_debug("Strategy 2: Hover failed, trying definition")

          -- Strategy 3: Definition URI parsing
          TypeResolver.get_from_definition(client, bufnr, function(def_type)
            if def_type then
              log_debug("Strategy 3: Definition succeeded -> " .. def_type)
              callback(def_type, member_kind or "member", "definition")
              return
            end

            log_debug("Strategy 3: Definition failed, trying typeDefinition")

            -- Strategy 4: TypeDefinition (for methods on the symbol itself)
            TypeResolver.get_from_type_definition(client, bufnr, function(typedef_type)
              if typedef_type then
                log_debug("Strategy 4: TypeDefinition succeeded -> " .. typedef_type)
                callback(typedef_type, "member", "type_definition")
                return
              end

              log_debug("Strategy 4: TypeDefinition failed, trying variable context")

              -- Strategy 5: Variable context (hover on variable before dot)
              TypeResolver.get_variable_type_from_context(client, bufnr, function(var_type)
                if var_type then
                  log_debug("Strategy 5: Variable context succeeded -> " .. var_type)
                  callback(var_type, "instance", "variable_context")
                  return
                end

                log_debug("All strategies failed")
                callback(nil, nil, "failed")
              end)
            end)
          end)
        end)
      end

      -- ============================================================
      -- CONFIGURATION & STATE
      -- ============================================================

      local config = {
        extractor_path = vim.fn.stdpath("data") .. "/csharp-docs",
        cache_enabled = true,
        cache_ttl = 600,
        window_width = 0.85,
        window_height = 0.85,
        show_comparison = true,
      }

      local state = {
        buf = nil,
        win = nil,
        last_result = nil,
        cache = {},
        show_table = config.show_comparison,
        debug_info = {},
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

      local function setup_keymaps()
        local opts = { buffer = state.buf, silent = true, nowait = true }

        vim.keymap.set("n", "q", close_window, opts)
        vim.keymap.set("n", "<Esc>", close_window, opts)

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

        vim.keymap.set("n", "t", function()
          state.show_table = not state.show_table
          if state.last_result and state.last_result.data then
            local lines = format_result(state.last_result.data)
            vim.bo[state.buf].modifiable = true
            vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
            vim.bo[state.buf].modifiable = false
          end
        end, opts)

        vim.keymap.set("n", "/", function()
          vim.api.nvim_feedkeys("/", "n", false)
        end, opts)

        -- Debug info - now shows full resolution log
        vim.keymap.set("n", "D", function()
          local info = state.debug_info or {}
          local log_text = table.concat(TypeResolver.debug_log, "\n")
          local msg = string.format(
            "=== Resolution Debug ===\n"
              .. "Symbol: %s\n"
              .. "Resolved: %s\n"
              .. "Kind: %s\n"
              .. "Method: %s\n"
              .. "\n=== Resolution Log ===\n%s",
            info.symbol or "nil",
            info.type_name or "nil",
            info.member_kind or "nil",
            info.resolution_method or "nil",
            log_text
          )

          -- Show in a floating window for better readability
          local debug_buf = vim.api.nvim_create_buf(false, true)
          local lines = vim.split(msg, "\n")
          vim.api.nvim_buf_set_lines(debug_buf, 0, -1, false, lines)

          local width = math.min(80, vim.o.columns - 4)
          local height = math.min(#lines + 2, vim.o.lines - 4)

          vim.api.nvim_open_win(debug_buf, true, {
            relative = "editor",
            width = width,
            height = height,
            col = math.floor((vim.o.columns - width) / 2),
            row = math.floor((vim.o.lines - height) / 2),
            style = "minimal",
            border = "rounded",
            title = " Debug Info ",
            title_pos = "center",
          })

          vim.bo[debug_buf].bufhidden = "wipe"
          vim.keymap.set("n", "q", ":close<CR>", { buffer = debug_buf, silent = true })
          vim.keymap.set("n", "<Esc>", ":close<CR>", { buffer = debug_buf, silent = true })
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

        setup_keymaps()
        vim.api.nvim_win_set_cursor(state.win, { 1, 0 })
      end

      -- ============================================================
      -- FORMATTING
      -- ============================================================

      function format_result(data)
        local lines = {}
        local function add(...)
          for _, l in ipairs({ ... }) do
            table.insert(lines, l)
          end
        end
        local function add_blank()
          table.insert(lines, "")
        end

        add("# 📚 " .. data.symbol .. " - Complete Reference")
        add_blank()
        add("**Type:** `" .. data.type .. "`")
        if data.typeDescription then
          add("*" .. data.typeDescription .. "*")
        end
        add("**Overloads:** " .. data.overloadCount)
        add_blank()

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

        if data.commonPatterns and #data.commonPatterns > 0 then
          add("---")
          add_blank()
          add("## 💡 Common Patterns")
          add_blank()
          for _, p in ipairs(data.commonPatterns) do
            add("### " .. p.title)
            add(p.description)
            add("```csharp")
            add(p.example)
            add("```")
            add_blank()
          end
        end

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
              add("#### " .. i .. ". `" .. overload.shortSignature .. "`")
              add_blank()
              if overload.tags and #overload.tags > 0 then
                add("*Tags: " .. table.concat(overload.tags, ", ") .. "*")
              end
              add("```csharp")
              add(overload.signature)
              add("```")
              if overload.useCase and overload.useCase ~= "" then
                add("**Use Case:** " .. overload.useCase)
              end
              if overload.performanceRating then
                add("**Performance:** " .. string.rep("⭐", overload.performanceRating))
              end
              if overload.summary and overload.summary ~= "" then
                add_blank()
                add(overload.summary)
              end
              if overload.parameters and #overload.parameters > 0 then
                add_blank()
                add("**Parameters:**")
                for _, param in ipairs(overload.parameters) do
                  local pl = string.format("- `%s` (%s)", param.name, param.type)
                  if param.description and param.description ~= "" then
                    pl = pl .. ": " .. param.description
                  end
                  if param.isOptional then
                    pl = pl .. " *(optional" .. (param.defaultValue and (": " .. param.defaultValue) or "") .. ")*"
                  end
                  add(pl)
                end
              end
              if overload.returns and overload.returns ~= "" then
                add_blank()
                add("**Returns:** " .. overload.returns)
              end
              add_blank()
              add("---")
              add_blank()
            end
          end
        else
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

        if data.performanceTips and #data.performanceTips > 0 then
          add("## ⚡ Performance Tips")
          add_blank()
          for _, tip in ipairs(data.performanceTips) do
            add("- " .. tip)
          end
          add_blank()
        end

        if data.relatedMethods and #data.relatedMethods > 0 then
          add("## 🔗 Related")
          add_blank()
          for _, rel in ipairs(data.relatedMethods) do
            add("- " .. rel)
          end
          add_blank()
        end

        add("---")
        add_blank()
        add("**Keys:** `A` AI | `B` MS Learn | `g` Jump | `t` Table | `/` Search | `D` Debug | `q` Close")

        return lines
      end

      -- ============================================================
      -- MAIN FUNCTION
      -- ============================================================

      local function ensure_extractor()
        local proj_file = config.extractor_path .. "/EnhancedExtractor.csproj"
        if vim.fn.filereadable(proj_file) == 1 then
          return true
        end
        vim.fn.mkdir(config.extractor_path, "p")
        vim.notify("Extractor not found. Copy files to:\n" .. config.extractor_path, vim.log.levels.WARN)
        return false
      end

      local function fetch_comprehensive_docs()
        local symbol = vim.fn.expand("<cword>")
        if not symbol or symbol == "" then
          vim.notify("No symbol under cursor", vim.log.levels.WARN)
          return
        end

        if not ensure_extractor() then
          return
        end

        vim.notify("Resolving: " .. symbol .. "...", vim.log.levels.INFO)
        local bufnr = vim.api.nvim_get_current_buf()

        state.debug_info = { symbol = symbol }

        TypeResolver.resolve(bufnr, symbol, function(type_name, member_kind, resolution_method)
          state.debug_info.type_name = type_name
          state.debug_info.member_kind = member_kind
          state.debug_info.resolution_method = resolution_method

          if not type_name then
            vim.notify(
              "Could not resolve type for: "
                .. symbol
                .. "\n\n"
                .. "Press D after opening docs to see debug log.\n\n"
                .. "Tips:\n"
                .. "• Ensure cursor is on the method/property name\n"
                .. "• Check LSP is attached (:LspInfo)\n"
                .. "• For external libs, ensure package is restored",
              vim.log.levels.WARN
            )
            return
          end

          vim.notify(
            string.format("Resolved: %s.%s [%s]", type_name, symbol, resolution_method or "?"),
            vim.log.levels.INFO
          )

          local cache_key = type_name .. "." .. symbol
          if config.cache_enabled and state.cache[cache_key] then
            local cached = state.cache[cache_key]
            if os.time() - cached.time < config.cache_ttl then
              state.last_result = cached.result
              state.last_result.member_kind = member_kind
              create_window(format_result(cached.result.data), cached.result.title)
              return
            end
          end

          local cmd = string.format(
            "cd %s && dotnet run -c Release --no-build -- %s %s 2>&1",
            vim.fn.shellescape(config.extractor_path),
            vim.fn.shellescape(type_name),
            vim.fn.shellescape(symbol)
          )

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
                  vim.notify("Building extractor...", vim.log.levels.INFO)
                  vim.fn.system("cd " .. config.extractor_path .. " && dotnet build -c Release")
                  vim.notify("Build complete. Try again.", vim.log.levels.INFO)
                  return
                end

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
                  member_kind = member_kind,
                }

                if config.cache_enabled then
                  state.cache[cache_key] = { result = state.last_result, time = os.time() }
                end

                create_window(format_result(result), title)
              end)
            end,
            on_stderr = function(_, data)
              if data and #data > 0 and data[1] ~= "" then
                vim.schedule(function()
                  local err = table.concat(data, "\n")
                  if err:match("Method not found") then
                    if member_kind == "property" then
                      vim.notify("'" .. symbol .. "' is a property. Use K for hover.", vim.log.levels.INFO)
                    else
                      vim.notify("Method '" .. symbol .. "' not found on '" .. type_name .. "'", vim.log.levels.WARN)
                    end
                  elseif err:match("Type not found") then
                    vim.notify(
                      "Type '"
                        .. type_name
                        .. "' not found in loaded assemblies.\n"
                        .. "The extractor may need the package reference added.",
                      vim.log.levels.WARN
                    )
                  end
                end)
              end
            end,
          })
        end)
      end

      -- ============================================================
      -- REGISTER
      -- ============================================================

      _G.csharp_comprehensive_docs = fetch_comprehensive_docs
      _G.csharp_type_resolver = TypeResolver -- Expose for debugging

      vim.api.nvim_create_user_command("CSharpDocs", fetch_comprehensive_docs, {
        desc = "Show comprehensive C# documentation",
      })

      vim.keymap.set("n", "<leader>ch", fetch_comprehensive_docs, {
        desc = "C# Comprehensive Docs (Enhanced)",
      })
    end,
  },
}
