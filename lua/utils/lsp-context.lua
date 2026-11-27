local M = {}

-- Line range (1-indexed, inclusive) of the treesitter function/method/class
-- node enclosing the given line, or nil.
function M.enclosing_node_range(bufnr, lnum)
  local ok, parser = pcall(vim.treesitter.get_parser, bufnr)
  if not ok then
    return nil
  end
  local trees = parser:parse(true)
  if not trees or not trees[1] then
    return nil
  end
  local root = trees[1]:root()
  local node = root:named_descendant_for_range(lnum - 1, 0, lnum - 1, 0)
  while node do
    local t = node:type()
    if t:match("function") or t:match("method") or t:match("class") or t:match("implementation") then
      local sr, _, er, _ = node:range()
      if er >= sr then
        return { start = sr + 1, ["end"] = er + 1 }
      end
    end
    node = node:parent()
  end
  return nil
end

-- Normalize Location, LocationLink, or Location[] / LocationLink[] into { uri, range }.
local function extract_first_location(result)
  if type(result) ~= "table" or vim.tbl_isempty(result) then
    return nil
  end
  local item = (result.uri or result.targetUri) and result or result[1]
  if type(item) ~= "table" then
    return nil
  end
  local uri = item.uri or item.targetUri
  local range = item.range or item.targetSelectionRange or item.targetRange
  if uri and range and range.start then
    return { uri = uri, range = range }
  end
  return nil
end

-- Source of the definition under the cursor (LSP + treesitter expansion).
-- Uses vim.lsp.buf_request_all so callback fires exactly once across all clients.
function M.get_implementation_context(callback)
  local clients = vim.lsp.get_clients({ bufnr = 0, method = "textDocument/definition" })
  if not clients or #clients == 0 then
    callback(nil, nil)
    return
  end

  local params = vim.lsp.util.make_position_params(0, clients[1].offset_encoding or "utf-16")
  vim.lsp.buf_request_all(0, "textDocument/definition", params, function(results)
    local location = nil
    for _, res in pairs(results or {}) do
      if res and not res.err and res.result then
        location = extract_first_location(res.result)
        if location then
          break
        end
      end
    end

    if not location then
      callback(nil, nil)
      return
    end

    local bufnr = vim.uri_to_bufnr(location.uri)
    local range = location.range
    if not vim.api.nvim_buf_is_loaded(bufnr) then
      pcall(vim.fn.bufload, bufnr)
    end
    local node_range = M.enclosing_node_range(bufnr, range.start.line + 1)
    if node_range then
      local lines = vim.api.nvim_buf_get_lines(bufnr, node_range.start - 1, node_range["end"], false)
      callback(table.concat(lines, "\n"), "Implementation")
      return
    end
    local end_line = (range["end"] and range["end"].line or range.start.line) + 10
    local lines = vim.api.nvim_buf_get_lines(
      bufnr,
      range.start.line,
      math.min(end_line, vim.api.nvim_buf_line_count(bufnr)),
      false
    )
    callback(table.concat(lines, "\n"), "LSP Range")
  end)
end

return M
