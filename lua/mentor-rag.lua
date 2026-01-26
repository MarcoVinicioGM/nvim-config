local M = {}
local curl = require("plenary.curl")
local ai = require("config.ai")
local ui = require("utils.ui-helpers")

local config = {
  textbook_dir = vim.fn.stdpath("config") .. "/mentor-textbooks",
  index_path = vim.fn.stdpath("data") .. "/mentor-rag-index.json",
  chunk_size = 800,
  chunk_overlap = 100,
  top_k = 3,
  similarity_threshold = 0.3,
  embedding_method = "tfidf",
  model = "openai/gpt-5-nano",
}

local state = { index = nil, last_retrieved = nil }

-- ==================== TF-IDF ====================
local TFIDF = {}
function TFIDF.tokenize(text)
  local tokens = {}
  for word in text:lower():gmatch("[%w_]+") do if #word > 2 then table.insert(tokens, word) end end
  return tokens
end
function TFIDF.build_vocab(documents)
  local df, vocab, size = {}, {}, 0
  for _, doc in ipairs(documents) do
    local seen = {}
    for _, t in ipairs(TFIDF.tokenize(doc)) do
      if not seen[t] then seen[t] = true; df[t] = (df[t] or 0) + 1 end
      if not vocab[t] then size = size + 1; vocab[t] = size end
    end
  end
  return vocab, df, #documents
end
function TFIDF.vectorize(text, vocab, df, n)
  local tf, vec, mag = {}, {}, 0
  for _, t in ipairs(TFIDF.tokenize(text)) do tf[t] = (tf[t] or 0) + 1 end
  for w, f in pairs(tf) do
    if vocab[w] and df[w] then
      local val = f * math.log(n / df[w])
      vec[vocab[w]] = val; mag = mag + val * val
    end
  end
  mag = math.sqrt(mag)
  if mag > 0 then for i, v in pairs(vec) do vec[i] = v / mag end end
  return vec
end
function TFIDF.cosine_similarity(v1, v2)
  local dot = 0
  for i, v in pairs(v1) do if v2[i] then dot = dot + v * v2[i] end end
  return dot
end

-- ==================== CORE = :M ====================
function M.index_textbooks()
  local dir = config.textbook_dir
  vim.fn.mkdir(dir, "p")
  local files = vim.fn.glob(dir .. "/*", false, true)
  if #files == 0 then return vim.notify("No textbooks found", 3) end

  local all_chunks = {}
  for _, f in ipairs(files) do
    local content = table.concat(vim.fn.readfile(f), "\n"):gsub("[\128-\255]", "")
    local fname = vim.fn.fnamemodify(f, ":t")
    -- Simple chunking
    for i = 1, #content, config.chunk_size - config.chunk_overlap do
      table.insert(all_chunks, { text = content:sub(i, i + config.chunk_size), source = fname })
    end
  end

  local texts = {}
  for _, c in ipairs(all_chunks) do table.insert(texts, c.text) end
  local vocab, df, n = TFIDF.build_vocab(texts)
  local vectors = {}
  for i, c in ipairs(all_chunks) do vectors[i] = TFIDF.vectorize(c.text, vocab, df, n) end

  state.index = { chunks = all_chunks, vocab = vocab, df = df, n = n, vectors = vectors }
  vim.fn.writefile({ vim.fn.json_encode(state.index) }, config.index_path)
  vim.notify("✅ Indexed " .. #all_chunks .. " chunks")
end

local function load_index()
  if state.index then return state.index end
  if vim.fn.filereadable(config.index_path) == 0 then return nil end
  state.index = vim.fn.json_decode(table.concat(vim.fn.readfile(config.index_path), "\n"))
  return state.index
end

local function retrieve(query)
  local idx = load_index()
  if not idx then return nil end
  local qv = TFIDF.vectorize(query, idx.vocab, idx.df, idx.n)
  local sims = {}
  for i, cv in ipairs(idx.vectors) do
    local s = TFIDF.cosine_similarity(qv, cv)
    if s > config.similarity_threshold then table.insert(sims, { idx = i, score = s }) end
  end
  table.sort(sims, function(a, b) return a.score > b.score end)
  local res = {}
  for i = 1, math.min(config.top_k, #sims) do table.insert(res, idx.chunks[sims[i].idx]) end
  state.last_retrieved = res
  return res
end

function M.ask_question()
  vim.ui.input({ prompt = "Mentor: " }, function(input)
    if not input then return end
    local chunks = retrieve(input) or {}
    local ctx = ""
    for _, c in ipairs(chunks) do ctx = ctx .. "Source: " .. c.source .. "\n" .. c.text .. "\n\n" end
    
    ai.call_ai({
      prompt = "Context:\n" .. ctx .. "\n\nQuestion: " .. input,
      model = config.model,
      operation = "Mentor Question",
      callback = function(data)
        ui.create_floating_window(vim.split(data.text, "\n"), { title = " Mentor Response ", filetype = "markdown" })
      end
    })
  end)
end

return M
