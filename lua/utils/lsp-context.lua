local M = {}

-- Line range (1-indexed, inclusive) of the treesitter function/method/class
-- node enclosing the given line, or nil.
function M.enclosing_node_range(bufnr, lnum)
  local ok, parser = pcall(vim.treesitter.get_parser, bufnr)
  if not ok or not parser then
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

-- ============================================================================
-- POSITION ENCODING (LSP character offsets -> Neovim byte columns)
-- ============================================================================

--- Convert an LSP `character` offset on `line_text` to a 0-based byte column.
--- `encoding` is the negotiated offset encoding of the client that produced the
--- position ("utf-8" | "utf-16" | "utf-32"). Out-of-range offsets clamp to the
--- end of the line; an offset inside a surrogate pair rounds down.
function M.position_to_byte(line_text, character, encoding)
  line_text = line_text or ""
  character = math.max(0, tonumber(character) or 0)
  encoding = tostring(encoding or "utf-16"):lower()
  if encoding == "utf-8" then
    return math.min(character, #line_text)
  end
  local use_utf16 = encoding ~= "utf-32"
  for c = character, math.max(0, character - 1), -1 do
    local ok, idx = pcall(vim.str_byteindex, line_text, c, use_utf16)
    if ok and type(idx) == "number" then
      if use_utf16 and c == character and c > 0 then
        -- Neovim rounds a mid-surrogate offset UP to the next character; LSP
        -- says to treat it as the start of the pair, so detect and round down.
        local okr, _, u16 = pcall(vim.str_utfindex, line_text, idx)
        if okr and type(u16) == "number" and u16 ~= c then
          local okd, down = pcall(vim.str_byteindex, line_text, c - 1, true)
          if okd and type(down) == "number" then
            return down
          end
        end
      end
      return idx
    end
  end
  return #line_text
end

local function line_at(bufnr, row0)
  return (vim.api.nvim_buf_get_lines(bufnr, row0, row0 + 1, false)[1]) or ""
end

--- Resolve an LSP range into an exact, byte-addressed span of `bufnr`.
--- Returns { srow, scol, erow, ecol } (0-based rows, byte columns, end exclusive)
--- or nil when the range does not exist in the buffer.
function M.range_to_span(bufnr, range, encoding)
  if not (range and range.start and range["end"]) then
    return nil
  end
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr)) then
    return nil
  end
  local count = vim.api.nvim_buf_line_count(bufnr)
  local srow, erow = range.start.line, range["end"].line
  if srow < 0 or srow >= count or erow < srow then
    return nil
  end
  local scol = M.position_to_byte(line_at(bufnr, srow), range.start.character, encoding)
  local ecol
  if erow >= count then
    -- Range ends past the last line: clamp to the end of the buffer.
    erow = count - 1
    ecol = #line_at(bufnr, erow)
  else
    ecol = M.position_to_byte(line_at(bufnr, erow), range["end"].character, encoding)
  end
  if erow == srow and ecol < scol then
    return nil
  end
  return { srow = srow, scol = scol, erow = erow, ecol = ecol }
end

--- Build an exact apply target (see utils.ai-apply) from an LSP range. The
--- original bytes are captured now so a later preview/apply can prove the
--- range is unchanged.
function M.range_to_target(bufnr, range, encoding)
  local span = M.range_to_span(bufnr, range, encoding)
  if not span then
    return nil
  end
  local original = vim.api.nvim_buf_get_text(bufnr, span.srow, span.scol, span.erow, span.ecol, {})
  return {
    bufnr = bufnr,
    changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
    kind = "replace",
    start = span.srow + 1,
    stop = span.erow + 1,
    start_col = span.scol,
    end_col = span.ecol,
    original = original,
    name = vim.api.nvim_buf_get_name(bufnr),
  }
end

-- ============================================================================
-- DEFINITION LOOKUP
-- ============================================================================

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

local DEFAULT_TIMEOUT_MS = 3000

-- Source of the definition under the cursor (LSP + treesitter expansion).
--
-- Every capable client is asked with a position encoded in ITS OWN offset
-- encoding (one shared params table is wrong for mixed utf-8/utf-16 clients,
-- and Neovim 0.10 buf_request_all cannot take per-client params). The callback
-- fires exactly once. The winning client is the usable result from the lowest
-- client id, so the answer never depends on arrival order. The callback gets
-- (code, label, info); if the source buffer changed while the servers were
-- thinking, no linked context is returned.
function M.get_implementation_context(callback, opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)

  local clients = vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/definition" })
  if not clients or #clients == 0 then
    callback(nil, nil)
    return
  end
  table.sort(clients, function(a, b)
    return (a.id or 0) < (b.id or 0)
  end)

  local done = false
  local issuing = true
  local results = {}
  local outstanding = 0
  local issued = {}

  local function finish()
    if done then
      return
    end
    done = true
    -- cancel stragglers (timeout path)
    for _, entry in ipairs(issued) do
      if not results[entry.client.id] and entry.request_id and type(entry.client.cancel_request) == "function" then
        pcall(entry.client.cancel_request, entry.request_id)
      end
    end

    if not vim.api.nvim_buf_is_valid(bufnr) or vim.api.nvim_buf_get_changedtick(bufnr) ~= tick then
      callback(nil, nil)
      return
    end

    local location, winner
    for _, entry in ipairs(issued) do
      local res = results[entry.client.id]
      if res and not res.err and res.result then
        location = extract_first_location(res.result)
        if location then
          winner = entry.client
          break
        end
      end
    end
    if not location then
      callback(nil, nil)
      return
    end

    local encoding = winner.offset_encoding or "utf-16"
    local range = location.range
    local def_buf = vim.uri_to_bufnr(location.uri)
    if not vim.api.nvim_buf_is_loaded(def_buf) then
      pcall(vim.fn.bufload, def_buf)
    end
    if not vim.api.nvim_buf_is_loaded(def_buf) then
      callback(nil, nil)
      return
    end
    local count = vim.api.nvim_buf_line_count(def_buf)
    if range.start.line < 0 or range.start.line >= count then
      callback(nil, nil)
      return
    end
    local info = { client_id = winner.id, encoding = encoding, uri = location.uri, bufnr = def_buf }
    info.span = M.range_to_span(def_buf, range, encoding)
    local node_range = M.enclosing_node_range(def_buf, range.start.line + 1)
    if node_range then
      local lines = vim.api.nvim_buf_get_lines(def_buf, node_range.start - 1, node_range["end"], false)
      callback(table.concat(lines, "\n"), "Implementation", info)
      return
    end
    local end_line = (range["end"] and range["end"].line or range.start.line) + 10
    local lines = vim.api.nvim_buf_get_lines(def_buf, range.start.line, math.min(end_line, count), false)
    callback(table.concat(lines, "\n"), "LSP Range", info)
  end

  -- Count every request up-front so a synchronously answering client cannot
  -- finish the aggregate before the remaining clients have been asked.
  for _, client in ipairs(clients) do
    local encoding = client.offset_encoding or "utf-16"
    local ok_p, params = pcall(vim.lsp.util.make_position_params, win, encoding)
    if ok_p and params then
      local entry = { client = client }
      table.insert(issued, entry)
      outstanding = outstanding + 1
      local ok_r, request_id = client.request("textDocument/definition", params, function(err, result)
        if done or results[client.id] then
          return
        end
        results[client.id] = { err = err, result = result }
        outstanding = outstanding - 1
        if outstanding <= 0 and not issuing then
          finish()
        end
      end, bufnr)
      if ok_r then
        entry.request_id = request_id
      elseif not results[client.id] then
        -- request could not be sent (client shut down): count it as answered-empty
        results[client.id] = { err = "request_failed" }
        outstanding = outstanding - 1
      end
    end
  end
  issuing = false

  if outstanding <= 0 then
    finish()
    return
  end

  vim.defer_fn(function()
    finish()
  end, tonumber(opts.timeout_ms) or DEFAULT_TIMEOUT_MS)
end

return M
