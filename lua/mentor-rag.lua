local M = {}
local ai = require("config.ai")
local ui = require("utils.ui-helpers")
local policy = require("coach.policy")

local buf_mgr = ui.create_buffer_manager("Mentor")
local win_mgr = ui.create_window_manager(buf_mgr)

local config = {
  textbook_dir = vim.fs.joinpath(vim.fn.stdpath("config"), "mentor-textbooks"),
  index_path = vim.fs.joinpath(vim.fn.stdpath("data"), "mentor-rag-index.json"),
  chunk_chars = 3200, -- ~800 tokens
  overlap_chars = 400,
  top_k = 3,
  candidates = 10, -- TF-IDF prefilter width
  similarity_threshold = 0.3,
  model = "micro", -- cheap + precise is all RAG needs
}

local state = {
  index = nil,
  last_retrieved = nil,
  last_retrieved_origin = nil,
  last_result_origin = nil,
  last_result_lines = nil,
  last_result_title = nil,
  request_id = 0,
  active_handle = nil,
}

local function scrub_output(reason)
  state.request_id = state.request_id + 1
  if state.active_handle and type(state.active_handle.cancel) == "function" then
    local h = state.active_handle
    state.active_handle = nil
    pcall(h.cancel, reason or "scrubbed")
  end
  state.last_retrieved = nil
  state.last_retrieved_origin = nil
  state.last_result_origin = nil
  state.last_result_lines = nil
  state.last_result_title = nil
  win_mgr.close()
  if buf_mgr.buf_id and vim.api.nvim_buf_is_valid(buf_mgr.buf_id) then
    vim.bo[buf_mgr.buf_id].modifiable = true
    vim.api.nvim_buf_set_lines(buf_mgr.buf_id, 0, -1, false, {})
    vim.bo[buf_mgr.buf_id].modifiable = false
  end
end

function M.clear_cached_output(reason)
  scrub_output(reason)
end

function M.reset_state_for_tests()
  scrub_output("test_reset")
  state.index = nil
  state.request_id = 0
end

local function redirect_study_to_card(origin)
  local bufnr = origin and origin.bufnr
  if type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr) then
    local ok_lad, ladder = pcall(require, "coach.ladder")
    local ok_ui, coach_ui = pcall(require, "coach.ui")
    if ok_lad and ok_ui and ladder.find_episode_at and coach_ui.open_card then
      local lnum = 0
      if vim.api.nvim_get_current_buf() == bufnr then
        lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
      end
      local ep = ladder.find_episode_at(bufnr, lnum, 1)
      if ep then
        coach_ui.open_card(ep)
        return
      end
    end
  end
  vim.notify(policy.STUDY_REFUSAL_MSG, vim.log.levels.WARN, { title = "Mentor Policy" })
end

local function authorize_or_block(origin, action_label)
  local auth = policy.authorize_entrypoint({
    origin = origin,
    action = action_label,
    model = config.model,
  })
  if not auth.allowed then
    if auth.redirect_to_card then
      redirect_study_to_card(origin)
    else
      vim.notify(
        "Mentor request blocked by policy: " .. tostring(auth.reason),
        vim.log.levels.WARN,
        { title = "Mentor Policy" }
      )
    end
    return nil, auth.reason
  end
  return auth, nil
end

local function verify_live_display(origin)
  return policy.authorize_reopen(origin, {
    check_current_root = true,
    float_buf = buf_mgr.buf_id,
  })
end

-- ==================== TF-IDF ====================
local TFIDF = {}
function TFIDF.tokenize(text)
  local tokens = {}
  for word in text:lower():gmatch("[%w_]+") do
    if #word > 2 then
      table.insert(tokens, word)
    end
  end
  return tokens
end
function TFIDF.build_vocab(documents)
  local df, vocab, size = {}, {}, 0
  for _, doc in ipairs(documents) do
    local seen = {}
    for _, t in ipairs(TFIDF.tokenize(doc)) do
      if not seen[t] then
        seen[t] = true
        df[t] = (df[t] or 0) + 1
      end
      if not vocab[t] then
        size = size + 1
        vocab[t] = size
      end
    end
  end
  return vocab, df, #documents
end
function TFIDF.vectorize(text, vocab, df, n)
  local tf, vec, mag = {}, {}, 0
  for _, t in ipairs(TFIDF.tokenize(text)) do
    tf[t] = (tf[t] or 0) + 1
  end
  for w, f in pairs(tf) do
    if vocab[w] and df[w] then
      local val = f * math.log(n / df[w])
      vec[vocab[w]] = val
      mag = mag + val * val
    end
  end
  mag = math.sqrt(mag)
  if mag > 0 then
    for i, v in pairs(vec) do
      vec[i] = v / mag
    end
  end
  return vec
end
function TFIDF.cosine_similarity(v1, v2)
  local dot = 0
  for i, v in pairs(v1) do
    if v2[i] then
      dot = dot + v * v2[i]
    end
  end
  return dot
end

-- ==================== CHUNKING (paragraph-aware) ====================
local function clean_text(text)
  text = text:gsub("[\128-\255]", "")
  return text:gsub("[\1-\8\11-\31\127]", "")
end

local function chunk_text(text, source_file)
  local chunks = {}
  local paragraphs = {}
  for para in (text .. "\n\n"):gmatch("(.-)\n%s*\n") do
    if #para > 10 then
      table.insert(paragraphs, para)
    end
  end

  local current = ""
  for _, para in ipairs(paragraphs) do
    if #current + #para > config.chunk_chars then
      if #current > 100 then
        table.insert(chunks, { text = current, source = source_file })
      end
      local overlap_start = math.max(1, #current - config.overlap_chars)
      current = current:sub(overlap_start) .. "\n\n" .. para
    else
      current = current .. "\n\n" .. para
    end
  end
  if #current > 100 then
    table.insert(chunks, { text = current, source = source_file })
  end
  return chunks
end

-- ==================== INDEX ====================
function M.index_textbooks()
  local dir = config.textbook_dir
  vim.fn.mkdir(dir, "p")
  local files = vim.fn.glob(dir .. "/*", false, true)
  if #files == 0 then
    return vim.notify("No textbooks found", 3)
  end

  local all_chunks = {}
  for _, f in ipairs(files) do
    local ext = vim.fn.fnamemodify(f, ":e")
    if ext == "md" or ext == "txt" or ext == "html" then
      local content = clean_text(table.concat(vim.fn.readfile(f), "\n"))
      if ext == "html" then
        content = content:gsub("<[^>]+>", " ")
      end
      local fname = vim.fn.fnamemodify(f, ":t")
      local chunks = chunk_text(content, fname)
      vim.notify(("  %s: %d chunks"):format(fname, #chunks), vim.log.levels.INFO)
      for _, c in ipairs(chunks) do
        table.insert(all_chunks, c)
      end
    end
  end

  local texts = {}
  for _, c in ipairs(all_chunks) do
    table.insert(texts, c.text)
  end
  local vocab, df, n = TFIDF.build_vocab(texts)
  local vectors = {}
  for i, c in ipairs(all_chunks) do
    vectors[i] = TFIDF.vectorize(c.text, vocab, df, n)
  end

  state.index = { chunks = all_chunks, vocab = vocab, df = df, n = n, vectors = vectors }
  vim.fn.writefile({ vim.fn.json_encode(state.index) }, config.index_path)
  vim.notify("Indexed " .. #all_chunks .. " chunks", vim.log.levels.INFO)
end

local function load_index()
  if state.index then
    return state.index
  end
  if vim.fn.filereadable(config.index_path) == 0 then
    return nil
  end
  state.index = vim.fn.json_decode(table.concat(vim.fn.readfile(config.index_path), "\n"))
  return state.index
end

-- ==================== RETRIEVAL (TF-IDF prefilter) ====================
local function tfidf_top(query, idx, k)
  local qv = TFIDF.vectorize(query, idx.vocab, idx.df, idx.n)
  local sims = {}
  for i, cv in ipairs(idx.vectors) do
    local s = TFIDF.cosine_similarity(qv, cv)
    if s > config.similarity_threshold then
      table.insert(sims, { idx = i, score = s })
    end
  end
  table.sort(sims, function(a, b)
    return a.score > b.score
  end)
  local res = {}
  for i = 1, math.min(k, #sims) do
    table.insert(
      res,
      { text = idx.chunks[sims[i].idx].text, source = idx.chunks[sims[i].idx].source, score = sims[i].score }
    )
  end
  return res
end

local function retrieve(query, callback)
  local idx = load_index()
  if not idx then
    return callback({})
  end

  local candidates = tfidf_top(query, idx, config.candidates)
  callback(vim.list_slice(candidates, 1, math.min(config.top_k, #candidates)))
end

-- ==================== LLM ====================
local function write_mentor_lines(lines, title, footer, origin)
  local live = verify_live_display(origin)
  if not live.allowed then
    scrub_output(live.reason)
    vim.notify("Mentor display blocked by policy: " .. tostring(live.reason), vim.log.levels.WARN, { title = "Mentor Policy" })
    return false, live.reason
  end

  local buf = buf_mgr.get()
  vim.bo[buf].modifiable = true
  buf_mgr.set_lines(lines)
  buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false
  state.last_result_origin = origin
  state.last_result_lines = lines
  state.last_result_title = title
  win_mgr.show({ title = title, footer = footer })
  return true, nil
end

local function query_llm(prompt, retrieved_chunks, title, origin)
  local auth, deny_reason = authorize_or_block(origin, title)
  if not auth then
    return false, deny_reason
  end

  local live_pre = verify_live_display(origin)
  if not live_pre.allowed then
    scrub_output(live_pre.reason)
    return false, live_pre.reason
  end

  if state.active_handle and type(state.active_handle.cancel) == "function" then
    local prev = state.active_handle
    state.active_handle = nil
    pcall(prev.cancel, "superseded")
  end

  local context = ""
  for _, c in ipairs(retrieved_chunks or {}) do
    context = context .. string.format("### Source: %s\n%s\n\n", c.source, c.text)
  end

  state.request_id = state.request_id + 1
  local rid = state.request_id

  local full_prompt = context ~= "" and ("Context:\n" .. context .. "\n\nQuery:\n" .. prompt) or prompt

  local handle = ai.call_ai({
    origin = origin,
    model = config.model,
    prompt = full_prompt,
    temperature = 0.1,
    stream = false,
    operation = title,
    callback = function(data, err)
      if rid ~= state.request_id then
        return
      end
      state.active_handle = nil

      local live_post = verify_live_display(origin)
      if not live_post.allowed then
        scrub_output(live_post.reason)
        return
      end

      if err then
        if type(err) == "string" and (err:find("cancelled", 1, true) or err:find("blocked by policy", 1, true)) then
          scrub_output(err)
          return
        end
        return vim.notify("API Error: " .. tostring(err), vim.log.levels.ERROR)
      end

      state.last_retrieved = retrieved_chunks
      state.last_retrieved_origin = origin
      write_mentor_lines(vim.split((data and data.text) or "", "\n"), title, " q close ", origin)
    end,
  })
  state.active_handle = handle
  return true, nil
end

-- ==================== COMMANDS ====================
function M.ask_question(opts)
  opts = opts or {}
  local origin = opts.origin or policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
  local auth, deny_reason = authorize_or_block(origin, "mentor_ask")
  if not auth then
    return false, deny_reason
  end

  vim.ui.input({ prompt = "Mentor: " }, function(input)
    if not input or input == "" then
      return
    end
    local live = verify_live_display(origin)
    if not live.allowed then
      vim.notify("Mentor request cancelled: " .. tostring(live.reason), vim.log.levels.WARN, { title = "Mentor Policy" })
      return
    end
    retrieve(input, function(c)
      local live2 = verify_live_display(origin)
      if not live2.allowed then
        return
      end
      query_llm(input, c or {}, " Mentor Response ", origin)
    end)
  end)
  return true, nil
end

function M.review_buffer(opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_get_current_buf()
  -- Bind origin & buffer snapshot synchronously BEFORE retrieval or LLM call.
  local origin = opts.origin or policy.capture_origin({ bufnr = bufnr })
  local code = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  local ft = vim.bo[bufnr].filetype

  local auth, deny_reason = authorize_or_block(origin, "mentor_review")
  if not auth then
    return false, deny_reason
  end

  retrieve(ft .. " " .. code:sub(1, 500), function(chunks)
    local live = verify_live_display(origin)
    if not live.allowed then
      return
    end
    query_llm("Review this code:\n```" .. ft .. "\n" .. code .. "\n```", chunks, " Mentor Review ", origin)
  end)
  return true, nil
end

function M.explain_diagnostics(opts)
  opts = opts or {}
  local bufnr = vim.api.nvim_get_current_buf()
  -- Bind origin & diagnostics snapshot synchronously BEFORE retrieval or LLM call.
  local origin = opts.origin or policy.capture_origin({ bufnr = bufnr })
  local diags = vim.diagnostic.get(bufnr)

  local auth, deny_reason = authorize_or_block(origin, "mentor_diagnostics")
  if not auth then
    return false, deny_reason
  end

  if #diags == 0 then
    vim.notify("No diagnostics!", vim.log.levels.INFO)
    return false, "no_diagnostics"
  end

  local listed = {}
  for i, d in ipairs(diags) do
    table.insert(listed, string.format("%d. [L%d] %s", i, d.lnum + 1, d.message))
  end

  local txt = table.concat(listed, "\n")
  retrieve(txt, function(c)
    local live = verify_live_display(origin)
    if not live.allowed then
      return
    end
    query_llm("Explain these diagnostics and how to fix them:\n" .. txt, c, " Mentor Diagnostics ", origin)
  end)
  return true, nil
end

function M.index_info()
  local idx = load_index()
  if idx then
    vim.notify("Index contains " .. #idx.chunks .. " chunks.", vim.log.levels.INFO)
  end
end

function M.show_retrieved()
  if not state.last_retrieved or not state.last_retrieved_origin then
    vim.notify("Nothing retrieved yet", vim.log.levels.INFO)
    return false, "nothing_retrieved"
  end
  local live = verify_live_display(state.last_retrieved_origin)
  if not live.allowed then
    scrub_output(live.reason)
    vim.notify(
      "Mentor retrieved chunks blocked by policy: " .. tostring(live.reason),
      vim.log.levels.WARN,
      { title = "Mentor Policy" }
    )
    return false, live.reason
  end
  local lines = {}
  for i, c in ipairs(state.last_retrieved) do
    table.insert(lines, "# Chunk " .. i .. " (" .. c.source .. ")")
    vim.list_extend(lines, vim.split(c.text, "\n"))
    table.insert(lines, "---")
  end
  return write_mentor_lines(lines, " Retrieved Chunks ", " q close ", state.last_retrieved_origin)
end

function M.toggle_window()
  local existing_win = win_mgr.get()
  if existing_win then
    win_mgr.close()
    return true, nil
  end
  if not state.last_result_origin or not state.last_result_lines then
    scrub_output("no_cached_result")
    vim.notify("Mentor: no permitted output to reopen for this root.", vim.log.levels.INFO, { title = "Mentor Policy" })
    return false, "no_cached_result"
  end
  local live = verify_live_display(state.last_result_origin)
  if not live.allowed then
    scrub_output(live.reason)
    vim.notify(
      "Mentor reopen blocked by policy: " .. tostring(live.reason),
      vim.log.levels.WARN,
      { title = "Mentor Policy" }
    )
    return false, live.reason
  end
  return write_mentor_lines(state.last_result_lines, state.last_result_title or " Mentor ", " q close ", state.last_result_origin)
end

function M._get_buffer_lines()
  if not (buf_mgr.buf_id and vim.api.nvim_buf_is_valid(buf_mgr.buf_id)) then
    return {}
  end
  return vim.api.nvim_buf_get_lines(buf_mgr.buf_id, 0, -1, false)
end

function M._is_window_open()
  return win_mgr.get() ~= nil
end

return M
