-- reflection-docs.lua
-- Call C# MethodInfoExtractor to get 100% accurate overload information

local M = {}

local docs_buf = nil
local docs_win = nil
local last_docs_text = nil

-- Close window
local function close_window()
  if docs_win and vim.api.nvim_win_is_valid(docs_win) then
    vim.api.nvim_win_close(docs_win, true)
    docs_win = nil
  end
end

-- Create floating window
local function create_window(lines, title, symbol)
  close_window()

  docs_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(docs_buf, 0, -1, false, lines)
  vim.bo[docs_buf].filetype = "markdown"
  vim.bo[docs_buf].bufhidden = "wipe"

  local width = math.floor(vim.o.columns * 0.75)
  local height = math.floor(vim.o.lines * 0.75)

  docs_win = vim.api.nvim_open_win(docs_buf, true, {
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

  vim.wo[docs_win].wrap = true
  vim.wo[docs_win].linebreak = true
  vim.wo[docs_win].conceallevel = 2
  vim.wo[docs_win].cursorline = true

  -- Keymaps
  vim.keymap.set("n", "q", close_window, { buffer = docs_buf, silent = true })
  vim.keymap.set("n", "<Esc>", close_window, { buffer = docs_buf, silent = true })

  -- Browser
  vim.keymap.set("n", "B", function()
    local base_url = "https://learn.microsoft.com/en-us/search/?terms="
    local search_url = base_url .. vim.fn.shellescape(symbol)
    vim.fn.system("open '" .. search_url .. "'")
    vim.notify("Opening Microsoft Learn for: " .. symbol, vim.log.levels.INFO)
  end, { buffer = docs_buf, silent = true })

  -- Gemini AI
  vim.keymap.set("n", "A", function()
    if not last_docs_text then
      return
    end
    if _G.send_request then
      local prompt = string.format(
        "Explain all these C# overloads for `%s` like a senior engineer:\n\n"
          .. "1. **Core Purpose** (2 sentences)\n"
          .. "2. **Common Use Cases** (3 real examples)\n"
          .. "3. **Which Overload to Use When**\n"
          .. "4. **Gotchas & Best Practices**\n\n"
          .. "Documentation:\n%s",
        symbol,
        last_docs_text:sub(1, 8000)
      )
      close_window()
      _G.send_request("gemini-3-flash-preview", prompt, "C# Overloads: " .. symbol)
    else
      vim.notify("Gemini not available. Use <leader>A first to initialize.", vim.log.levels.WARN)
    end
  end, { buffer = docs_buf, silent = true })

  vim.api.nvim_win_set_cursor(docs_win, { 1, 0 })
end

-- Format JSON response into markdown
local function format_overloads(data)
  local lines = {}

  table.insert(lines, "# 📚 All Overloads: `" .. data.symbol .. "`")
  table.insert(lines, "")
  table.insert(lines, "**Type:** `" .. data.type .. "`")
  table.insert(lines, "**Found:** " .. data.overloadCount .. " overloads (via .NET Reflection)")
  table.insert(lines, "")
  table.insert(lines, "---")
  table.insert(lines, "")

  for i, overload in ipairs(data.overloads) do
    table.insert(lines, string.format("## Overload %d/%d", i, data.overloadCount))
    table.insert(lines, "")
    table.insert(lines, "```csharp")
    table.insert(lines, overload.signature)
    table.insert(lines, "```")
    table.insert(lines, "")

    -- Documentation
    if overload.documentation and overload.documentation ~= "" then
      for line in overload.documentation:gmatch("[^\r\n]+") do
        table.insert(lines, line)
      end
      table.insert(lines, "")
    end

    -- Parameters
    if overload.parameters and #overload.parameters > 0 then
      table.insert(lines, "**Parameters:**")
      table.insert(lines, "")
      for _, param in ipairs(overload.parameters) do
        local param_line = string.format("- **`%s`** (`%s`)", param.name, param.type)
        if param.documentation and param.documentation ~= "" then
          param_line = param_line .. ": " .. param.documentation
        end
        if param.isOptional then
          param_line = param_line .. " *(optional"
          if param.defaultValue then
            param_line = param_line .. ", default: `" .. param.defaultValue .. "`"
          end
          param_line = param_line .. ")*"
        end
        table.insert(lines, param_line)
      end
      table.insert(lines, "")
    end

    -- Return type
    if overload.returnDocumentation and overload.returnDocumentation ~= "" then
      table.insert(lines, "**Returns:** `" .. overload.returnType .. "`")
      table.insert(lines, "")
      table.insert(lines, overload.returnDocumentation)
      table.insert(lines, "")
    end

    if i < data.overloadCount then
      table.insert(lines, "---")
      table.insert(lines, "")
    end
  end

  -- Footer
  table.insert(lines, "")
  table.insert(lines, "---")
  table.insert(lines, "")
  table.insert(lines, "**Quick Actions:**")
  table.insert(lines, "- Press **'A'** to explain with Gemini AI")
  table.insert(lines, "- Press **'B'** to open Microsoft Learn")
  table.insert(lines, "- Press **'q'** or **ESC** to close")

  return lines
end

-- Type name mapping for common .NET types
local TYPE_MAP = {
  WriteLine = "System.Console",
  ReadLine = "System.Console",
  Write = "System.Console",
  Format = "System.String",
  Join = "System.String",
  Split = "System.String",
  Parse = "System.Int32",
  TryParse = "System.Int32",
  ToString = "System.Object",
}

-- Main function: Get overloads via reflection
function M.get_overloads()
  local symbol = vim.fn.expand("<cword>")

  if not symbol or symbol == "" then
    vim.notify("No symbol under cursor", vim.log.levels.WARN)
    return
  end

  -- Determine type name
  local type_name = TYPE_MAP[symbol]

  if not type_name then
    -- Try to get from LSP hover
    local bufnr = vim.api.nvim_get_current_buf()
    local clients = vim.lsp.get_clients({ bufnr = bufnr })

    if #clients > 0 then
      local params = vim.lsp.util.make_position_params()
      clients[1].request("textDocument/hover", params, function(err, result)
        if not err and result and result.contents then
          local hover_text = ""
          if type(result.contents) == "string" then
            hover_text = result.contents
          elseif result.contents.value then
            hover_text = result.contents.value
          end

          -- Extract type: "void System.Console.WriteLine(...)"
          type_name = hover_text:match("([%w%.]+)%." .. symbol)

          if type_name then
            M.call_extractor(type_name, symbol)
          else
            vim.notify("Could not determine type for: " .. symbol, vim.log.levels.WARN)
          end
        end
      end, bufnr)
      return
    else
      vim.notify(
        "Unknown type for symbol: " .. symbol .. ". Add to TYPE_MAP or ensure LSP is attached.",
        vim.log.levels.WARN
      )
      return
    end
  end

  M.call_extractor(type_name, symbol)
end

-- Call the C# MethodInfoExtractor tool
function M.call_extractor(type_name, symbol)
  local tool_path = vim.fn.stdpath("config") .. "/bin/MethodInfoExtractor/MethodInfoExtractor.dll"

  if vim.fn.filereadable(tool_path) == 0 then
    vim.notify("MethodInfoExtractor not found. Run installation first.", vim.log.levels.ERROR)
    return
  end

  vim.notify("Fetching ALL overloads for: " .. symbol .. " (via Reflection)...", vim.log.levels.INFO)

  local cmd = string.format('dotnet "%s" "%s" "%s"', tool_path, type_name, symbol)

  vim.fn.jobstart(cmd, {
    stdout_buffered = true,
    on_stdout = function(_, data)
      if not data or #data == 0 then
        return
      end

      local json_str = table.concat(data, "\n")
      local ok, result = pcall(vim.json.decode, json_str)

      if not ok or not result then
        vim.notify("Failed to parse MethodInfoExtractor output", vim.log.levels.ERROR)
        return
      end

      if result.overloadCount == 0 then
        vim.notify("No overloads found for: " .. symbol, vim.log.levels.WARN)
        return
      end

      local lines = format_overloads(result)
      last_docs_text = table.concat(lines, "\n")

      local title = string.format(" 📚 %s - %d Overloads (Reflection) ", symbol, result.overloadCount)
      create_window(lines, title, symbol)

      vim.notify(
        string.format("Found %d overloads for %s with full XML documentation!", result.overloadCount, symbol),
        vim.log.levels.INFO
      )
    end,
    on_stderr = function(_, data)
      if data and #data > 0 then
        local err_msg = table.concat(data, "\n")
        if err_msg:match("%S") then
          vim.notify("MethodInfoExtractor error: " .. err_msg, vim.log.levels.ERROR)
        end
      end
    end,
    on_exit = function(_, code)
      if code ~= 0 then
        vim.notify("MethodInfoExtractor failed with code: " .. code, vim.log.levels.ERROR)
      end
    end,
  })
end

return M
