local M = {}
local ai = require("config.ai")
local ui = require("utils.ui-helpers")

local buf_mgr = ui.create_buffer_manager("Mentor")
local win_mgr = ui.create_window_manager(buf_mgr)

local config = {
  textbook_dir = vim.fs.joinpath(vim.fn.stdpath("config"), "mentor-textbooks"),
  index_path = vim.fs.joinpath(vim.fn.stdpath("data"), "mentor-rag-index.json"),
  chunk_chars = 3200, -- ~800 tokens
  overlap_chars = 400,
  top_k = 3,
  candidates = 10, -- TF-IDF prefilter width before reranking
  similarity_threshold = 0.3,
  model = "micro", -- cheap + precise is all RAG needs
}

local state = { index = nil, last_retrieved = nil }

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

-- ==================== RETRIEVAL (TF-IDF prefilter, optional Laya rerank) ====================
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

  -- Rerank candidates with the System 1 sidecar when available.
  local system1_ok, system1 = pcall(require, "utils.system1")
  if system1_ok and #candidates > 1 then
    local scored, done_count = {}, 0
    local finish = function()
      table.sort(candidates, function(a, b)
        local sa = scored[a.text] or a.score
        local sb = scored[b.text] or b.score
        return sa > sb
      end)
      callback(vim.list_slice(candidates, 1, math.min(config.top_k, #candidates)))
    end
    for _, c in ipairs(candidates) do
      local payload = string.format("Query:\n%s\n\nPassage:\n%s", query, c.text:sub(1, 900))
      system1.predict(
        payload,
        {
          relevance = {
            type = "score",
            instructions = "How relevant is this passage to the query?",
            criteria = { "irrelevant", "related", "directly answers it" },
          },
        },
        function(result)
          done_count = done_count + 1
          if result and result.answers and result.answers.relevance ~= nil then
            local rel = result.answers.relevance
            local num = tonumber(rel)
            if not num and type(rel) == "table" then
              num = tonumber(rel["directly answers it"]) or tonumber(rel.score)
            end
            if num then
              scored[c.text] = num
            end
          end
          if done_count == #candidates then
            finish()
          end
        end
      )
    end
  else
    callback(vim.list_slice(candidates, 1, math.min(config.top_k, #candidates)))
  end
end

-- ==================== LLM ====================
local function write_mentor_lines(lines, title, footer)
  local buf = buf_mgr.get()
  vim.bo[buf].modifiable = true
  buf_mgr.set_lines(lines)
  buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false
  win_mgr.show({ title = title, footer = footer })
end

local function query_llm(prompt, retrieved_chunks, title)
  local context = ""
  for _, c in ipairs(retrieved_chunks) do
    context = context .. string.format("### Source: %s\n%s\n\n", c.source, c.text)
  end
  state.last_retrieved = retrieved_chunks

  local full_prompt = context ~= "" and ("Context:\n" .. context .. "\n\nQuery:\n" .. prompt) or prompt

  ai.call_ai({
    model = config.model,
    prompt = full_prompt,
    temperature = 0.1,
    stream = false,
    operation = title,
    callback = function(data, err)
      if err then
        return vim.notify("API Error: " .. err, vim.log.levels.ERROR)
      end
      write_mentor_lines(vim.split(data.text, "\n"), title, " q close ")
    end,
  })
end

-- ==================== COMMANDS ====================
function M.ask_question()
  vim.ui.input({ prompt = "Mentor: " }, function(input)
    if not input or input == "" then
      return
    end
    retrieve(input, function(c)
      query_llm(input, c or {}, " Mentor Response ")
    end)
  end)
end

function M.review_buffer()
  local code = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  local ft = vim.bo.filetype
  retrieve(ft .. " " .. code:sub(1, 500), function(chunks)
    query_llm("Review this code:\n```" .. ft .. "\n" .. code .. "\n```", chunks, " Mentor Review ")
  end)
end

function M.explain_diagnostics()
  local diags = vim.diagnostic.get(0)
  if #diags == 0 then
    return vim.notify("No diagnostics!", vim.log.levels.INFO)
  end

  local listed = {}
  for i, d in ipairs(diags) do
    table.insert(listed, string.format("%d. [L%d] %s", i, d.lnum + 1, d.message))
  end

  -- System 1 triage when available: which diagnostics are real bugs vs noise.
  local system1_ok, system1 = pcall(require, "utils.system1")
  if system1_ok then
    local criteria, seen_lines = {}, {}
    for _, d in ipairs(diags) do
      local ln = tostring(d.lnum + 1)
      if not seen_lines[ln] then
        seen_lines[ln] = true
        table.insert(criteria, ln)
      end
    end
    if #criteria > 0 then
      system1.predict(
        table.concat(listed, "\n"),
        {
          triage = {
            type = "choice",
            instructions = "Which diagnostic should a senior engineer look at first?",
            criteria = criteria,
          },
        },
        function(result)
          local answer = result and result.answers and result.answers.triage
          if not answer then
            return
          end
          local parsed = system1.extract_choice and system1.extract_choice(answer) or nil
          if not parsed then
            if type(answer) == "table" then
              local label, conf = nil, 0
              for k, v in pairs(answer) do
                if type(v) == "number" and v > conf then
                  label, conf = k, v
                end
              end
              if label then
                parsed = { label = label, confidence = conf }
              end
            elseif type(answer) == "string" then
              parsed = { label = answer, confidence = 1.0 }
            end
          end
          if parsed and parsed.label and parsed.confidence and parsed.confidence >= 0.6 then
            vim.notify(
              string.format(
                "Triage: look at line %s first (%.0f%% local confidence)",
                parsed.label,
                parsed.confidence * 100
              ),
              vim.log.levels.INFO
            )
          end
        end
      )
    end
  end

  local txt = table.concat(listed, "\n")
  retrieve(txt, function(c)
    query_llm("Explain these diagnostics and how to fix them:\n" .. txt, c, " Mentor Diagnostics ")
  end)
end

function M.index_info()
  local idx = load_index()
  if idx then
    vim.notify("Index contains " .. #idx.chunks .. " chunks.", vim.log.levels.INFO)
  end
end

function M.show_retrieved()
  if not state.last_retrieved then
    return vim.notify("Nothing retrieved yet", vim.log.levels.INFO)
  end
  local lines = {}
  for i, c in ipairs(state.last_retrieved) do
    table.insert(lines, "# Chunk " .. i .. " (" .. c.source .. ")")
    vim.list_extend(lines, vim.split(c.text, "\n"))
    table.insert(lines, "---")
  end
  write_mentor_lines(lines, " Retrieved Chunks ", " q close ")
end

function M.toggle_window()
  win_mgr.toggle({ title = " Mentor " })
end

return M
