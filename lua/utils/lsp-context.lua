local M = {}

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
    local ok, parser = pcall(vim.treesitter.get_parser, bufnr)
    if ok and parser then
      parser:parse(true)
      local root = parser:parse()[1]:root()
      local node = root:named_descendant_for_range(
        range.start.line,
        range.start.character,
        range.start.line,
        range.start.character
      )
      while node do
        local type = node:type()
        if
          type:match("method_declaration")
          or type:match("function_declaration")
          or type:match("class_declaration")
        then
          break
        end
        node = node:parent()
        -- this is weird
      end
      if node then
        callback(vim.treesitter.get_node_text(node, bufnr), "Implementation")
        return
      end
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
