local M = {}
local curl = require("plenary.curl")

-- ============================================================
-- CONFIGURATION
-- ============================================================
local config = {
  textbook_dir = vim.fn.stdpath("config") .. "/mentor-textbooks",
  index_path = vim.fn.stdpath("data") .. "/mentor-rag-index.json",

  chunk_size = 800,
  chunk_overlap = 100,
  top_k = 3,
  similarity_threshold = 0.3,

  embedding_method = "tfidf",
  ollama_model = "nomic-embed-text",
  model = "gemini-3-flash-preview",
}

-- State now manages the single buffer/window instance better
local state = {
  index = nil,
  last_retrieved = nil,
  buf = nil,
  win = nil,
}

-- ============================================================
-- TEXT CLEANING (THE NUCLEAR FIX)
-- ============================================================
local function clean_text(text)
  if not text then
    return ""
  end

  -- 1. THE NUCLEAR STRIP: Remove ANY byte that is not standard ASCII (0-127).
  local cleaned = text:gsub("[\128-\255]", "")

  -- 2. Strip control characters (but KEEP newlines \10 and tabs \9)
  cleaned = cleaned:gsub("[\1-\8\11-\31\127]", "")

  return cleaned
end

-- ============================================================
-- TF-IDF IMPLEMENTATION
-- ============================================================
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
  local doc_freq = {}
  local vocab = {}
  local vocab_size = 0
  for _, doc in ipairs(documents) do
    local seen = {}
    for _, token in ipairs(TFIDF.tokenize(doc)) do
      if not seen[token] then
        seen[token] = true
        doc_freq[token] = (doc_freq[token] or 0) + 1
      end
      if not vocab[token] then
        vocab_size = vocab_size + 1
        vocab[token] = vocab_size
      end
    end
  end
  return vocab, doc_freq, #documents
end

function TFIDF.vectorize(text, vocab, doc_freq, num_docs)
  local tokens = TFIDF.tokenize(text)
  local tf = {}
  local vec = {}
  for _, token in ipairs(tokens) do
    tf[token] = (tf[token] or 0) + 1
  end

  local magnitude = 0
  for word, freq in pairs(tf) do
    if vocab[word] and doc_freq[word] then
      local tfidf = freq * math.log(num_docs / doc_freq[word])
      vec[vocab[word]] = tfidf
      magnitude = magnitude + tfidf * tfidf
    end
  end

  magnitude = math.sqrt(magnitude)
  if magnitude > 0 then
    for idx, val in pairs(vec) do
      vec[idx] = val / magnitude
    end
  end
  return vec
end

function TFIDF.cosine_similarity(vec1, vec2)
  local dot = 0
  for idx, val in pairs(vec1) do
    if vec2[idx] then
      dot = dot + val * vec2[idx]
    end
  end
  return dot
end

-- ============================================================
-- OLLAMA EMBEDDINGS
-- ============================================================
local function get_ollama_embedding(text, callback)
  curl.post("http://localhost:11434/api/embeddings", {
    body = vim.fn.json_encode({ model = config.ollama_model, prompt = text }),
    headers = { ["Content-Type"] = "application/json" },
    callback = vim.schedule_wrap(function(response)
      if response.status ~= 200 then
        callback(nil)
        return
      end
      local ok, data = pcall(vim.fn.json_decode, response.body)
      if ok and data.embedding then
        callback(data.embedding)
      else
        callback(nil)
      end
    end),
  })
end

local function get_ollama_embedding_sync(text)
  local result = nil
  local done = false
  get_ollama_embedding(text, function(embedding)
    result = embedding
    done = true
  end)
  local start = os.time()
  while not done and os.time() - start < 30 do
    vim.wait(100)
  end
  return result
end

-- ============================================================
-- CHUNKING
-- ============================================================
local function chunk_text(text, source_file)
  local chunks = {}
  local chunk_chars = config.chunk_size * 4
  local overlap_chars = config.chunk_overlap * 4

  local paragraphs = {}
  for para in (text .. "\n\n"):gmatch("(.-)\n%s*\n") do
    if #para > 10 then
      table.insert(paragraphs, para)
    end
  end

  local current_chunk = ""
  for i, para in ipairs(paragraphs) do
    if #current_chunk + #para > chunk_chars then
      if #current_chunk > 100 then
        table.insert(chunks, { text = current_chunk, source = source_file })
      end
      local overlap_start = math.max(1, #current_chunk - overlap_chars)
      current_chunk = current_chunk:sub(overlap_start) .. "\n\n" .. para
    else
      current_chunk = current_chunk .. "\n\n" .. para
    end
  end
  if #current_chunk > 100 then
    table.insert(chunks, { text = current_chunk, source = source_file })
  end
  return chunks
end

-- ============================================================
-- INDEXING
-- ============================================================
function M.index_textbooks()
  local dir = config.textbook_dir
  vim.fn.mkdir(dir, "p")
  local files = vim.fn.glob(dir .. "/*", false, true)

  if #files == 0 then
    vim.notify("No textbooks found", vim.log.levels.WARN)
    return
  end

  vim.notify("📚 Indexing textbooks...", vim.log.levels.INFO)

  local all_chunks = {}
  for _, file in ipairs(files) do
    local ext = vim.fn.fnamemodify(file, ":e")
    if ext == "md" or ext == "txt" or ext == "html" then
      local raw_content = table.concat(vim.fn.readfile(file), "\n")
      local content = clean_text(raw_content)

      if ext == "html" then
        content = content:gsub("<[^>]+>", " ")
      end

      local filename = vim.fn.fnamemodify(file, ":t")
      local chunks = chunk_text(content, filename)
      for _, chunk in ipairs(chunks) do
        table.insert(all_chunks, chunk)
      end
      vim.notify("  📄 " .. filename .. ": " .. #chunks .. " chunks", vim.log.levels.INFO)
    end
  end

  local index = {
    method = config.embedding_method,
    created_at = os.date("%Y-%m-%d %H:%M:%S"),
    chunks = all_chunks,
  }

  if config.embedding_method == "tfidf" then
    local texts = {}
    for _, chunk in ipairs(all_chunks) do
      table.insert(texts, chunk.text)
    end
    local vocab, doc_freq, num_docs = TFIDF.build_vocab(texts)
    index.vocab = vocab
    index.doc_freq = doc_freq
    index.num_docs = num_docs
    index.vectors = {}
    for i, chunk in ipairs(all_chunks) do
      index.vectors[i] = TFIDF.vectorize(chunk.text, vocab, doc_freq, num_docs)
    end
    vim.notify("✅ Indexed " .. #all_chunks .. " chunks (TF-IDF)", vim.log.levels.INFO)
  elseif config.embedding_method == "ollama" then
    index.embeddings = {}
    for i, chunk in ipairs(all_chunks) do
      local embedding = get_ollama_embedding_sync(chunk.text)
      if embedding then
        index.embeddings[i] = embedding
      end
      if i % 10 == 0 then
        vim.notify("  Progress: " .. i .. "/" .. #all_chunks, vim.log.levels.INFO)
      end
    end
    vim.notify("✅ Indexed " .. #all_chunks .. " chunks (Ollama)", vim.log.levels.INFO)
  end

  local ok, json = pcall(vim.fn.json_encode, index)
  if ok then
    vim.fn.writefile({ json }, config.index_path)
    state.index = index
  else
    vim.notify("Failed to save index (Encoding Error): " .. tostring(json), vim.log.levels.ERROR)
  end
end

-- ============================================================
-- RETRIEVAL
-- ============================================================
local function load_index()
  if state.index then
    return state.index
  end
  if vim.fn.filereadable(config.index_path) == 0 then
    vim.notify("No index found. Run <leader>mI", vim.log.levels.WARN)
    return nil
  end
  local content = table.concat(vim.fn.readfile(config.index_path), "\n")
  local ok, index = pcall(vim.fn.json_decode, content)
  if ok then
    state.index = index
    return index
  end
end

local function retrieve_chunks(query, callback)
  local index = load_index()
  if not index then
    callback(nil)
    return
  end

  local function rank_and_return(query_vec)
    local similarities = {}
    if index.method == "tfidf" then
      for i, chunk_vec in ipairs(index.vectors) do
        local sim = TFIDF.cosine_similarity(query_vec, chunk_vec)
        if sim >= config.similarity_threshold then
          table.insert(similarities, { idx = i, score = sim })
        end
      end
    else
      for i, chunk_emb in ipairs(index.embeddings) do
        local dot = 0
        local m1 = 0
        local m2 = 0
        for j = 1, #query_vec do
          dot = dot + query_vec[j] * chunk_emb[j]
          m1 = m1 + query_vec[j] ^ 2
          m2 = m2 + chunk_emb[j] ^ 2
        end
        local sim = dot / (math.sqrt(m1) * math.sqrt(m2) + 1e-8)
        if sim >= config.similarity_threshold then
          table.insert(similarities, { idx = i, score = sim })
        end
      end
    end
    table.sort(similarities, function(a, b)
      return a.score > b.score
    end)
    local results = {}
    for i = 1, math.min(config.top_k, #similarities) do
      local item = similarities[i]
      local chunk = index.chunks[item.idx]
      table.insert(results, { text = chunk.text, source = chunk.source, score = item.score })
    end
    state.last_retrieved = results
    callback(results)
  end

  if index.method == "tfidf" then
    local query_vec = TFIDF.vectorize(query, index.vocab, index.doc_freq, index.num_docs)
    rank_and_return(query_vec)
  elseif index.method == "ollama" then
    get_ollama_embedding(query, function(emb)
      if emb then
        rank_and_return(emb)
      end
    end)
  end
end

-- ============================================================
-- WINDOW & BUFFER MANAGEMENT (MATCHING GEMINI.LUA)
-- ============================================================

-- 1. Buffer Helper: Gets existing or creates new
local function get_mentor_buf()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return state.buf
  end
  state.buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, state.buf, "Mentor-Response-" .. state.buf)
  vim.bo[state.buf].filetype = "markdown"
  vim.bo[state.buf].bufhidden = "hide"
  vim.bo[state.buf].swapfile = false
  return state.buf
end

-- 2. Window Helper: Gets existing or creates new with Wrap/Linebreak
local function open_mentor_window(title)
  local buf = get_mentor_buf()

  -- Check if window exists and is valid
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    if vim.api.nvim_win_get_buf(state.win) == buf then
      -- Update title if possible (Neovim 0.9+)
      pcall(vim.api.nvim_win_set_config, state.win, { title = title, title_pos = "center" })
      return state.win
    end
  end

  local width = math.floor(vim.o.columns * 0.75)
  local height = math.floor(vim.o.lines * 0.75)

  state.win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines - height) / 2),
    style = "minimal",
    border = "rounded",
    title = title or " Mentor ",
    title_pos = "center",
  })

  -- === CRITICAL SETTINGS FROM GEMINI.LUA ===
  vim.wo[state.win].wrap = true
  vim.wo[state.win].linebreak = true -- Prevents breaking words in half
  vim.wo[state.win].conceallevel = 2
  vim.wo[state.win].cursorline = true

  -- Keymaps to close
  local opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", function()
    if state.win and vim.api.nvim_win_is_valid(state.win) then
      vim.api.nvim_win_close(state.win, true)
      state.win = nil
    end
  end, opts)

  vim.keymap.set("n", "<Esc>", function()
    if state.win and vim.api.nvim_win_is_valid(state.win) then
      vim.api.nvim_win_close(state.win, true)
      state.win = nil
    end
  end, opts)

  return state.win
end

function M.show_response(text, title)
  local buf = get_mentor_buf()

  -- Set Content
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))

  -- Open/Focus Window
  local win = open_mentor_window(title)
  vim.api.nvim_set_current_win(win)

  -- Reset cursor to top
  pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
end

-- ============================================================
-- LLM LOGIC
-- ============================================================
local function query_llm(prompt, retrieved_chunks, title)
  local api_key = os.getenv("API_KEY") or os.getenv("GEMINI_API_KEY")
  if not api_key then
    vim.notify("Missing API_KEY", vim.log.levels.ERROR)
    return
  end

  local context = ""
  for _, c in ipairs(retrieved_chunks) do
    context = context .. string.format("### Source: %s\n%s\n\n", c.source, c.text)
  end

  local full_prompt = string.format("Context:\n%s\n\nUser Query:\n%s", context, prompt)
  vim.notify("🤔 Thinking...", vim.log.levels.INFO)

  curl.post(
    "https://generativelanguage.googleapis.com/v1beta/models/" .. config.model .. ":generateContent?key=" .. api_key,
    {
      body = vim.fn.json_encode({ contents = { { parts = { { text = full_prompt } } } } }),
      headers = { ["Content-Type"] = "application/json" },
      callback = vim.schedule_wrap(function(res)
        if res.status ~= 200 then
          vim.notify("API Error", vim.log.levels.ERROR)
          return
        end
        local data = vim.fn.json_decode(res.body)
        if data.candidates then
          M.show_response(data.candidates[1].content.parts[1].text, title)
        end
      end),
    }
  )
end

function M.review_buffer()
  local code = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  local ft = vim.bo.filetype
  retrieve_chunks(ft .. " " .. code:sub(1, 500), function(chunks)
    query_llm("Review this code:\n```" .. ft .. "\n" .. code .. "\n```", chunks, " Review ")
  end)
end

function M.ask_question()
  vim.ui.input({ prompt = "Mentor: " }, function(input)
    if input then
      retrieve_chunks(input, function(c)
        query_llm(input, c or {}, " Answer ")
      end)
    end
  end)
end

function M.index_info()
  local index = load_index()
  if not index then
    return
  end
  vim.notify("Index contains " .. #index.chunks .. " chunks.", vim.log.levels.INFO)
end

function M.show_retrieved()
  if not state.last_retrieved then
    vim.notify("Nothing retrieved yet", vim.log.levels.INFO)
    return
  end
  local lines = {}
  for i, c in ipairs(state.last_retrieved) do
    table.insert(lines, "# Chunk " .. i .. " (" .. c.source .. ")\n" .. c.text .. "\n---")
  end
  M.show_response(table.concat(lines, "\n"), " Retrieved Chunks ")
end

-- ============================================================
-- EXPORTS
-- ============================================================
function M.explain_diagnostics()
  local diags = vim.diagnostic.get(0)
  if #diags == 0 then
    vim.notify("No diagnostics!", vim.log.levels.INFO)
    return
  end
  local txt = ""
  for _, d in ipairs(diags) do
    txt = txt .. d.message .. "\n"
  end
  retrieve_chunks(txt, function(c)
    query_llm("Explain: " .. txt, c, " Diagnostics ")
  end)
end

function M.review_selection()
  vim.notify("Use buffer review for now", vim.log.levels.INFO)
end

return M
