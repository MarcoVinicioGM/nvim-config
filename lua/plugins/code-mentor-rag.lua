-- code-mentor-rag.lua
-- AI Code Mentor with RAG (Retrieval Augmented Generation)
-- Indexes textbooks offline, retrieves only relevant chunks at query time

return {
  {
    name = "code-mentor-rag",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      -- Indexing
      { "<leader>mI", function() require("code-mentor-rag").index_textbooks() end, desc = "Mentor: Index Textbooks (Run Once)" },
      
      -- Queries
      { "<leader>mr", function() require("code-mentor-rag").review_buffer() end, desc = "Mentor: Review Buffer" },
      { "<leader>ms", function() require("code-mentor-rag").review_selection() end, mode = "v", desc = "Mentor: Review Selection" },
      { "<leader>mq", function() require("code-mentor-rag").ask_question() end, desc = "Mentor: Ask Question" },
      { "<leader>md", function() require("code-mentor-rag").explain_diagnostics() end, desc = "Mentor: Explain Diagnostics" },
      { "<leader>mp", function() require("code-mentor-rag").show_retrieved() end, desc = "Mentor: Show Last Retrieved Chunks" },
      
      -- Info
      { "<leader>mi", function() require("code-mentor-rag").index_info() end, desc = "Mentor: Index Info" },
    },
    config = function()
      local M = {}
      local curl = require("plenary.curl")

      -- ============================================================
      -- CONFIGURATION
      -- ============================================================
      local config = {
        -- Paths
        textbook_dir = vim.fn.stdpath("config") .. "/mentor-textbooks",
        index_path = vim.fn.stdpath("data") .. "/mentor-rag-index.json",
        
        -- Chunking
        chunk_size = 800,        -- tokens per chunk (~3200 chars)
        chunk_overlap = 100,     -- overlap between chunks
        
        -- Retrieval
        top_k = 3,               -- number of chunks to retrieve
        similarity_threshold = 0.3,  -- minimum similarity score
        
        -- Embedding method: "ollama", "gemini", or "tfidf"
        embedding_method = "tfidf",  -- Start with zero-dependency option
        ollama_model = "nomic-embed-text",
        
        -- LLM
        model = "gemini-2.5-flash",
        
        -- UI
        window_width = 0.8,
        window_height = 0.8,
      }

      local state = {
        index = nil,          -- Loaded index
        last_retrieved = nil, -- For debugging
        buf = nil,
        win = nil,
      }

      -- ============================================================
      -- TF-IDF IMPLEMENTATION (Zero Dependencies)
      -- ============================================================
      local TFIDF = {}

      -- Tokenize text into words
      function TFIDF.tokenize(text)
        local tokens = {}
        -- Lowercase, split on non-alphanumeric, filter short words
        for word in text:lower():gmatch("[%w_]+") do
          if #word > 2 then
            table.insert(tokens, word)
          end
        end
        return tokens
      end

      -- Build vocabulary and document frequencies
      function TFIDF.build_vocab(documents)
        local doc_freq = {}  -- word -> number of docs containing it
        local vocab = {}     -- word -> index
        local vocab_size = 0
        
        for _, doc in ipairs(documents) do
          local seen = {}
          local tokens = TFIDF.tokenize(doc)
          for _, token in ipairs(tokens) do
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

      -- Compute TF-IDF vector for a document
      function TFIDF.vectorize(text, vocab, doc_freq, num_docs)
        local tokens = TFIDF.tokenize(text)
        local tf = {}
        local vec = {}
        
        -- Term frequency
        for _, token in ipairs(tokens) do
          tf[token] = (tf[token] or 0) + 1
        end
        
        -- TF-IDF with normalization
        local magnitude = 0
        for word, freq in pairs(tf) do
          if vocab[word] and doc_freq[word] then
            local tfidf = freq * math.log(num_docs / doc_freq[word])
            vec[vocab[word]] = tfidf
            magnitude = magnitude + tfidf * tfidf
          end
        end
        
        -- Normalize
        magnitude = math.sqrt(magnitude)
        if magnitude > 0 then
          for idx, val in pairs(vec) do
            vec[idx] = val / magnitude
          end
        end
        
        return vec
      end

      -- Cosine similarity between sparse vectors
      function TFIDF.cosine_similarity(vec1, vec2)
        local dot = 0
        for idx, val in pairs(vec1) do
          if vec2[idx] then
            dot = dot + val * vec2[idx]
          end
        end
        return dot  -- Already normalized, so dot product = cosine
      end

      -- ============================================================
      -- OLLAMA EMBEDDINGS
      -- ============================================================
      local function get_ollama_embedding(text, callback)
        curl.post("http://localhost:11434/api/embeddings", {
          body = vim.fn.json_encode({
            model = config.ollama_model,
            prompt = text,
          }),
          headers = { ["Content-Type"] = "application/json" },
          callback = vim.schedule_wrap(function(response)
            if response.status ~= 200 then
              callback(nil, "Ollama error: " .. (response.body or ""))
              return
            end
            local ok, data = pcall(vim.fn.json_decode, response.body)
            if ok and data.embedding then
              callback(data.embedding)
            else
              callback(nil, "Failed to parse Ollama response")
            end
          end),
        })
      end

      -- Synchronous version for indexing
      local function get_ollama_embedding_sync(text)
        local result = nil
        local done = false
        
        get_ollama_embedding(text, function(embedding, err)
          result = embedding
          done = true
        end)
        
        -- Wait with timeout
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
        local chars_per_token = 4
        local chunk_chars = config.chunk_size * chars_per_token
        local overlap_chars = config.chunk_overlap * chars_per_token
        
        -- Split into paragraphs first for better boundaries
        local paragraphs = {}
        for para in (text .. "\n\n"):gmatch("(.-)\n%s*\n") do
          if #para > 10 then
            table.insert(paragraphs, para)
          end
        end
        
        local current_chunk = ""
        local chunk_start_para = 1
        
        for i, para in ipairs(paragraphs) do
          if #current_chunk + #para > chunk_chars then
            -- Save current chunk
            if #current_chunk > 100 then
              table.insert(chunks, {
                text = current_chunk,
                source = source_file,
                para_range = { chunk_start_para, i - 1 },
              })
            end
            -- Start new chunk with overlap
            local overlap_start = math.max(1, #current_chunk - overlap_chars)
            current_chunk = current_chunk:sub(overlap_start) .. "\n\n" .. para
            chunk_start_para = i
          else
            current_chunk = current_chunk .. "\n\n" .. para
          end
        end
        
        -- Don't forget the last chunk
        if #current_chunk > 100 then
          table.insert(chunks, {
            text = current_chunk,
            source = source_file,
            para_range = { chunk_start_para, #paragraphs },
          })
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
          vim.notify("No textbooks found in " .. dir, vim.log.levels.WARN)
          return
        end
        
        vim.notify("📚 Indexing textbooks...", vim.log.levels.INFO)
        
        -- Collect all chunks
        local all_chunks = {}
        for _, file in ipairs(files) do
          local ext = vim.fn.fnamemodify(file, ":e")
          if ext == "md" or ext == "txt" or ext == "html" then
            local content = table.concat(vim.fn.readfile(file), "\n")
            
            -- Strip HTML if needed
            if ext == "html" then
              content = content:gsub("<script.-</script>", "")
              content = content:gsub("<style.-</style>", "")
              content = content:gsub("<[^>]+>", " ")
              content = content:gsub("&nbsp;", " ")
              content = content:gsub("&[%w]+;", " ")
              content = content:gsub("%s+", " ")
            end
            
            local filename = vim.fn.fnamemodify(file, ":t")
            local chunks = chunk_text(content, filename)
            
            for _, chunk in ipairs(chunks) do
              table.insert(all_chunks, chunk)
            end
            
            vim.notify("  📄 " .. filename .. ": " .. #chunks .. " chunks", vim.log.levels.INFO)
          end
        end
        
        if #all_chunks == 0 then
          vim.notify("No content found to index", vim.log.levels.WARN)
          return
        end
        
        -- Build index based on method
        local index = {
          method = config.embedding_method,
          created_at = os.date("%Y-%m-%d %H:%M:%S"),
          chunks = all_chunks,
        }
        
        if config.embedding_method == "tfidf" then
          -- Build TF-IDF index
          local texts = {}
          for _, chunk in ipairs(all_chunks) do
            table.insert(texts, chunk.text)
          end
          
          local vocab, doc_freq, num_docs = TFIDF.build_vocab(texts)
          index.vocab = vocab
          index.doc_freq = doc_freq
          index.num_docs = num_docs
          
          -- Pre-compute vectors for all chunks
          index.vectors = {}
          for i, chunk in ipairs(all_chunks) do
            index.vectors[i] = TFIDF.vectorize(chunk.text, vocab, doc_freq, num_docs)
          end
          
          vim.notify(string.format(
            "✅ Indexed %d chunks using TF-IDF\n   Vocabulary: %d terms\n   Saved to: %s",
            #all_chunks,
            vim.tbl_count(vocab),
            config.index_path
          ), vim.log.levels.INFO)
          
        elseif config.embedding_method == "ollama" then
          -- Check if Ollama is running
          vim.notify("  🔄 Generating embeddings with Ollama...", vim.log.levels.INFO)
          
          index.embeddings = {}
          for i, chunk in ipairs(all_chunks) do
            local embedding = get_ollama_embedding_sync(chunk.text)
            if embedding then
              index.embeddings[i] = embedding
              if i % 10 == 0 then
                vim.notify(string.format("  Progress: %d/%d", i, #all_chunks), vim.log.levels.INFO)
              end
            else
              vim.notify("Failed to get embedding for chunk " .. i, vim.log.levels.WARN)
            end
          end
          
          vim.notify(string.format(
            "✅ Indexed %d chunks using Ollama embeddings",
            #all_chunks
          ), vim.log.levels.INFO)
        end
        
        -- Save index
        local ok, json = pcall(vim.fn.json_encode, index)
        if ok then
          vim.fn.writefile({ json }, config.index_path)
        else
          vim.notify("Failed to save index: " .. tostring(json), vim.log.levels.ERROR)
        end
        
        state.index = index
      end

      -- ============================================================
      -- RETRIEVAL
      -- ============================================================
      local function load_index()
        if state.index then
          return state.index
        end
        
        if vim.fn.filereadable(config.index_path) == 0 then
          vim.notify("No index found. Run <leader>mI first.", vim.log.levels.WARN)
          return nil
        end
        
        local content = table.concat(vim.fn.readfile(config.index_path), "\n")
        local ok, index = pcall(vim.fn.json_decode, content)
        if not ok then
          vim.notify("Failed to load index", vim.log.levels.ERROR)
          return nil
        end
        
        state.index = index
        return index
      end

      local function retrieve_chunks(query, callback)
        local index = load_index()
        if not index then
          callback(nil)
          return
        end
        
        local function rank_and_return(query_vec)
          -- Calculate similarities
          local similarities = {}
          
          if index.method == "tfidf" then
            for i, chunk_vec in ipairs(index.vectors) do
              local sim = TFIDF.cosine_similarity(query_vec, chunk_vec)
              if sim >= config.similarity_threshold then
                table.insert(similarities, { idx = i, score = sim })
              end
            end
          else
            -- Cosine similarity for dense vectors (Ollama)
            for i, chunk_emb in ipairs(index.embeddings) do
              local dot = 0
              local mag1, mag2 = 0, 0
              for j = 1, #query_vec do
                dot = dot + query_vec[j] * chunk_emb[j]
                mag1 = mag1 + query_vec[j] * query_vec[j]
                mag2 = mag2 + chunk_emb[j] * chunk_emb[j]
              end
              local sim = dot / (math.sqrt(mag1) * math.sqrt(mag2) + 1e-8)
              if sim >= config.similarity_threshold then
                table.insert(similarities, { idx = i, score = sim })
              end
            end
          end
          
          -- Sort by similarity (descending)
          table.sort(similarities, function(a, b) return a.score > b.score end)
          
          -- Get top-k chunks
          local results = {}
          for i = 1, math.min(config.top_k, #similarities) do
            local item = similarities[i]
            local chunk = index.chunks[item.idx]
            table.insert(results, {
              text = chunk.text,
              source = chunk.source,
              score = item.score,
            })
          end
          
          state.last_retrieved = results
          callback(results)
        end
        
        if index.method == "tfidf" then
          local query_vec = TFIDF.vectorize(query, index.vocab, index.doc_freq, index.num_docs)
          rank_and_return(query_vec)
        elseif index.method == "ollama" then
          get_ollama_embedding(query, function(embedding, err)
            if err then
              vim.notify(err, vim.log.levels.ERROR)
              callback(nil)
              return
            end
            rank_and_return(embedding)
          end)
        end
      end

      -- ============================================================
      -- LLM QUERY
      -- ============================================================
      local function query_llm(prompt, retrieved_chunks, title)
        local api_key = os.getenv("API_KEY") or os.getenv("GEMINI_API_KEY")
        if not api_key then
          vim.notify("Missing API_KEY", vim.log.levels.ERROR)
          return
        end
        
        -- Build context from retrieved chunks
        local context = "## Relevant Knowledge Base Excerpts:\n\n"
        for i, chunk in ipairs(retrieved_chunks) do
          context = context .. string.format(
            "### [Source: %s, Relevance: %.0f%%]\n%s\n\n---\n\n",
            chunk.source,
            chunk.score * 100,
            chunk.text
          )
        end
        
        local full_prompt = string.format([[
You are a Senior Code Mentor. Use the following excerpts from professional coding textbooks to inform your review.
Always cite which source/principle you're referencing.

%s

---

%s
]], context, prompt)

        vim.notify("🤔 Thinking...", vim.log.levels.INFO)
        
        local url = "https://generativelanguage.googleapis.com/v1beta/models/"
          .. config.model
          .. ":generateContent?key="
          .. api_key

        curl.post(url, {
          body = vim.fn.json_encode({
            contents = { { parts = { { text = full_prompt } } } },
            generationConfig = { maxOutputTokens = 4096 },
          }),
          headers = { ["Content-Type"] = "application/json" },
          callback = vim.schedule_wrap(function(response)
            if response.status ~= 200 then
              vim.notify("API Error: " .. (response.body or ""), vim.log.levels.ERROR)
              return
            end

            local ok, data = pcall(vim.fn.json_decode, response.body)
            if not ok or not data.candidates then
              vim.notify("Failed to parse response", vim.log.levels.ERROR)
              return
            end

            -- Show token usage
            if data.usageMetadata then
              local input = data.usageMetadata.promptTokenCount or 0
              local output = data.usageMetadata.candidatesTokenCount or 0
              local cost = (input * 0.30 + output * 2.50) / 1000000
              vim.notify(string.format(
                "📊 Tokens: %d in, %d out | Cost: $%.4f",
                input, output, cost
              ), vim.log.levels.INFO)
            end

            local text = data.candidates[1].content.parts[1].text
            M.show_response(text, title)
          end),
        })
      end

      -- ============================================================
      -- UI
      -- ============================================================
      local function close_window()
        if state.win and vim.api.nvim_win_is_valid(state.win) then
          vim.api.nvim_win_close(state.win, true)
          state.win = nil
        end
      end

      function M.show_response(text, title)
        close_window()
        
        state.buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, vim.split(text, "\n"))
        vim.bo[state.buf].filetype = "markdown"
        vim.bo[state.buf].modifiable = false
        vim.bo[state.buf].bufhidden = "wipe"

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
          title = title or " Code Mentor ",
          title_pos = "center",
        })

        vim.wo[state.win].wrap = true
        vim.wo[state.win].conceallevel = 2
        vim.wo[state.win].cursorline = true

        local opts = { buffer = state.buf, silent = true, nowait = true }
        vim.keymap.set("n", "q", close_window, opts)
        vim.keymap.set("n", "<Esc>", close_window, opts)
      end

      -- ============================================================
      -- PUBLIC API
      -- ============================================================
      
      function M.review_buffer()
        local code = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
        local ft = vim.bo.filetype
        local fname = vim.fn.expand("%:t")
        
        -- Get diagnostics
        local diags = vim.diagnostic.get(0)
        local diag_text = ""
        for _, d in ipairs(diags) do
          diag_text = diag_text .. string.format("[Line %d] %s\n", d.lnum + 1, d.message)
        end
        
        -- Build search query from code keywords + diagnostics
        local search_query = ft .. " " .. fname .. " " .. diag_text .. " " .. code:sub(1, 500)
        
        retrieve_chunks(search_query, function(chunks)
          if not chunks or #chunks == 0 then
            vim.notify("No relevant knowledge found. Try adding more textbooks.", vim.log.levels.WARN)
            return
          end
          
          local prompt = string.format([[
Review this %s code from "%s".

## Diagnostics:
%s

## Code:
```%s
%s
```

Using the knowledge base excerpts provided:
1. **Violations**: What principles from the textbooks does this code violate?
2. **Fixes**: Show corrected code with citations
3. **Key Lesson**: What's the #1 thing to learn here?
]], ft, fname, diag_text ~= "" and diag_text or "None", ft, code)

          query_llm(prompt, chunks, " 🎓 Buffer Review ")
        end)
      end

      function M.review_selection()
        local start_pos = vim.fn.getpos("'<")
        local end_pos = vim.fn.getpos("'>")
        local lines = vim.api.nvim_buf_get_lines(0, start_pos[2] - 1, end_pos[2], false)
        local code = table.concat(lines, "\n")
        local ft = vim.bo.filetype

        vim.api.nvim_input("<Esc>")
        
        retrieve_chunks(ft .. " " .. code, function(chunks)
          if not chunks or #chunks == 0 then
            chunks = {}  -- Proceed anyway
          end
          
          local prompt = string.format([[
Review this %s code selection:

```%s
%s
```

Be concise:
1. What principle does this violate? (cite source)
2. Professional version (show code)
3. One sentence on why it matters
]], ft, ft, code)

          query_llm(prompt, chunks, " 🎓 Selection Review ")
        end)
      end

      function M.ask_question()
        vim.ui.input({ prompt = "Ask your mentor: " }, function(input)
          if not input or input == "" then return end
          
          local ft = vim.bo.filetype
          local line = vim.api.nvim_get_current_line()
          
          retrieve_chunks(input .. " " .. ft, function(chunks)
            if not chunks then chunks = {} end
            
            local prompt = string.format([[
Question: %s

Context (current %s code): `%s`

Answer using the knowledge base. Cite your sources.
]], input, ft, line)

            query_llm(prompt, chunks, " 🎓 Mentor Response ")
          end)
        end)
      end

      function M.explain_diagnostics()
        local diags = vim.diagnostic.get(0)
        if #diags == 0 then
          vim.notify("No diagnostics!", vim.log.levels.INFO)
          return
        end

        local diag_text = ""
        local search_terms = vim.bo.filetype
        for _, d in ipairs(diags) do
          local line = vim.api.nvim_buf_get_lines(0, d.lnum, d.lnum + 1, false)[1] or ""
          diag_text = diag_text .. string.format(
            "Line %d: %s\nCode: `%s`\n\n",
            d.lnum + 1, d.message, line
          )
          search_terms = search_terms .. " " .. d.message
        end

        retrieve_chunks(search_terms, function(chunks)
          if not chunks then chunks = {} end
          
          local prompt = string.format([[
Explain these diagnostics using textbook principles:

%s

For each:
1. Plain English explanation
2. Which principle it relates to (cite source)
3. How to fix it (show code)
4. Prevention habit
]], diag_text)

          query_llm(prompt, chunks, " 🎓 Diagnostic Explanations ")
        end)
      end

      function M.show_retrieved()
        if not state.last_retrieved or #state.last_retrieved == 0 then
          vim.notify("No chunks retrieved yet. Run a query first.", vim.log.levels.INFO)
          return
        end

        local lines = { "# Last Retrieved Chunks", "" }
        for i, chunk in ipairs(state.last_retrieved) do
          table.insert(lines, string.format("## Chunk %d [%s, Score: %.0f%%]", i, chunk.source, chunk.score * 100))
          table.insert(lines, "")
          for _, line in ipairs(vim.split(chunk.text, "\n")) do
            table.insert(lines, line)
          end
          table.insert(lines, "")
          table.insert(lines, "---")
          table.insert(lines, "")
        end

        M.show_response(table.concat(lines, "\n"), " 📚 Retrieved Knowledge ")
      end

      function M.index_info()
        local index = load_index()
        if not index then
          vim.notify("No index loaded. Run <leader>mI to create one.", vim.log.levels.INFO)
          return
        end

        local chunk_tokens = 0
        for _, chunk in ipairs(index.chunks) do
          chunk_tokens = chunk_tokens + math.floor(#chunk.text / 4)
        end

        vim.notify(string.format([[
📊 RAG Index Info:
   Method: %s
   Created: %s
   Chunks: %d
   Est. tokens: ~%dk
   Top-k retrieval: %d
   
💰 Cost per query: ~$%.4f
   (vs $%.4f with full context)
]],
          index.method,
          index.created_at,
          #index.chunks,
          math.floor(chunk_tokens / 1000),
          config.top_k,
          (3000 * 0.30 + 1000 * 2.50) / 1000000,
          (chunk_tokens * 0.30 + 1000 * 2.50) / 1000000
        ), vim.log.levels.INFO)
      end

      -- ============================================================
      -- EXPOSE MODULE
      -- ============================================================
      _G["code-mentor-rag"] = M
      package.loaded["code-mentor-rag"] = M

      return M
    end,
  },
}
