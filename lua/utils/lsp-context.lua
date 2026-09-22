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

-- Source of the definition under the cursor (LSP + treesitter expansion).
function M.get_implementation_context(callback)
  local params = vim.lsp.util.make_position_params()
  local handler = function(err, result, ctx, config)
    if err or not result or vim.tbl_isempty(result) then
      callback(nil, nil)
      return
    end
    local location = result[1] -- Take first definition
    local bufnr = vim.uri_to_bufnr(location.uri)
    local range = location.range
    if not vim.api.nvim_buf_is_loaded(bufnr) then
      vim.fn.bufload(bufnr)
    end
    local node_range = M.enclosing_node_range(bufnr, range.start.line + 1)
    if node_range then
      local lines = vim.api.nvim_buf_get_lines(bufnr, node_range.start - 1, node_range["end"], false)
      callback(table.concat(lines, "\n"), "Implementation")
      return
    end
    local lines = vim.api.nvim_buf_get_lines(
      bufnr,
      range.start.line,
      math.min(range["end"].line + 10, vim.api.nvim_buf_line_count(bufnr)),
      false
    )
    callback(table.concat(lines, "\n"), "LSP Range")
  end
  vim.lsp.buf_request(0, "textDocument/definition", params, handler)
end

return M
