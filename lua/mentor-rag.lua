local M = {}
local ai = require("config.ai")
local ui = require("utils.ui-helpers")
local policy = require("coach.policy")

local buf_mgr = ui.create_buffer_manager("Mentor")
local win_mgr = ui.create_window_manager(buf_mgr)

local config = {
  textbook_dir = vim.fs.joinpath(vim.fn.stdpath("config"), "mentor-textbooks"),
  index_path = vim.fs.joinpath(vim.fn.stdpath("data"), "mentor-rag-index.json"),
  manifest_path = nil, -- defaults to <textbook_dir>/manifest.json when nil
  chunk_chars = 3200, -- ~800 tokens
  overlap_chars = 400,
  max_file_bytes = 512 * 1024,
  max_chunks = 2000,
  max_excerpt_chars = 400,
  top_k = 3,
  card_top_k = 1,
  candidates = 10, -- TF-IDF prefilter width
  similarity_threshold = 0.08, -- tuned for normalized short queries against 3k-char chunks
  model = nil, -- auto tier via config.ai.pick_tier (explicit personal-work AI calls only; NEVER retrieval fallback)
}

local state = {
  index = nil,
  manifest = nil,
  manifest_loaded_path = nil,
  manifest_loaded_raw = nil,
  last_retrieved = nil,
  last_retrieved_origin = nil,
  last_retrieved_episode = nil,
  last_retrieved_scope_key = nil,
  last_retrieved_manifest_revision = nil,
  last_retrieved_authorized = false,
  last_retrieved_explicit_l3 = false,
  last_result_origin = nil,
  last_result_lines = nil,
  last_result_title = nil,
  last_result_surface = nil,
  last_result_scope_key = nil,
  last_result_manifest_revision = nil,
  last_result_authorized = false,
  request_id = 0,
  active_handle = nil,
  using_coach_window = false,
}

local function effective_manifest_path(override)
  if type(override) == "string" and override ~= "" then
    return override
  end
  if type(config.manifest_path) == "string" and config.manifest_path ~= "" then
    return config.manifest_path
  end
  return vim.fs.joinpath(config.textbook_dir, "manifest.json")
end

local function clear_local_buf()
  if buf_mgr.buf_id and vim.api.nvim_buf_is_valid(buf_mgr.buf_id) then
    vim.bo[buf_mgr.buf_id].modifiable = true
    vim.api.nvim_buf_set_lines(buf_mgr.buf_id, 0, -1, false, {})
    vim.bo[buf_mgr.buf_id].modifiable = false
  end
end

local function scrub_coach_surface_if_active(reason)
  if not state.using_coach_window then
    return
  end
  local coach_ui = package.loaded["coach.ui"]
  if coach_ui and type(coach_ui._get_view_kind) == "function" then
    local kind = coach_ui._get_view_kind()
    if kind == "retrieval" or kind == "mentor" then
      if type(coach_ui.clear_surface_lines) == "function" then
        coach_ui.clear_surface_lines()
      end
      if type(coach_ui.close_window) == "function" then
        coach_ui.close_window(reason or "scrubbed")
      end
    end
  end
  state.using_coach_window = false
end

local function scrub_output(reason)
  state.request_id = state.request_id + 1
  if state.active_handle and type(state.active_handle.cancel) == "function" then
    local h = state.active_handle
    state.active_handle = nil
    pcall(h.cancel, reason or "scrubbed")
  end
  state.last_retrieved = nil
  state.last_retrieved_origin = nil
  state.last_retrieved_episode = nil
  state.last_retrieved_scope_key = nil
  state.last_retrieved_manifest_revision = nil
  state.last_retrieved_authorized = false
  state.last_retrieved_explicit_l3 = false
  state.last_result_origin = nil
  state.last_result_lines = nil
  state.last_result_title = nil
  state.last_result_surface = nil
  state.last_result_scope_key = nil
  state.last_result_manifest_revision = nil
  state.last_result_authorized = false
  win_mgr.close()
  clear_local_buf()
  scrub_coach_surface_if_active(reason)
end

function M.clear_cached_output(reason)
  scrub_output(reason)
end

function M.invalidate_for_scope(scope_key, reason)
  if state.last_retrieved_scope_key and state.last_retrieved_scope_key ~= scope_key then
    scrub_output(reason or "scope_changed")
    return true
  end
  if state.last_result_scope_key and state.last_result_scope_key ~= scope_key then
    scrub_output(reason or "scope_changed")
    return true
  end
  return false
end

function M.set_textbook_dir(dir)
  if type(dir) == "string" and dir ~= "" then
    config.textbook_dir = dir
    state.manifest = nil
    state.manifest_loaded_path = nil
    state.manifest_loaded_raw = nil
  end
end

function M.set_index_path(path)
  if type(path) == "string" and path ~= "" then
    config.index_path = path
    state.index = nil
  end
end

function M.set_manifest_path(path)
  config.manifest_path = (type(path) == "string" and path ~= "") and path or nil
  state.manifest = nil
  state.manifest_loaded_path = nil
  state.manifest_loaded_raw = nil
end

function M.set_config(overrides)
  if type(overrides) ~= "table" then
    return
  end
  for k, v in pairs(overrides) do
    if config[k] ~= nil or k == "manifest_path" then
      config[k] = v
    end
  end
  if overrides.index_path ~= nil then
    state.index = nil
  end
  if overrides.manifest_path ~= nil or overrides.textbook_dir ~= nil then
    state.manifest = nil
    state.manifest_loaded_path = nil
    state.manifest_loaded_raw = nil
  end
end

function M.get_config()
  return vim.deepcopy(config)
end

function M.reset_state_for_tests()
  scrub_output("test_reset")
  state.index = nil
  state.manifest = nil
  state.manifest_loaded_path = nil
  state.manifest_loaded_raw = nil
  state.request_id = 0
  config.textbook_dir = vim.fs.joinpath(vim.fn.stdpath("config"), "mentor-textbooks")
  config.index_path = vim.fs.joinpath(vim.fn.stdpath("data"), "mentor-rag-index.json")
  config.manifest_path = nil
  config.similarity_threshold = 0.08
  config.max_excerpt_chars = 400
  config.model = nil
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
  if policy.is_plane_mode() then
    vim.notify("Mentor AI disabled in plane/offline mode.", vim.log.levels.INFO, { title = "Mentor Policy" })
    return nil, "plane_mode_blocked"
  end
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
        "Mentor request blocked by policy: " .. policy.format_denial_reason(auth.reason),
        vim.log.levels.WARN,
        { title = "Mentor Policy" }
      )
    end
    return nil, auth.reason
  end
  return auth, nil
end

local function verify_live_display(origin, opts)
  opts = opts or {}
  local float_buf = buf_mgr.buf_id
  local coach_ui = package.loaded["coach.ui"]
  if state.using_coach_window and coach_ui and type(coach_ui._get_card_buf) == "function" then
    float_buf = coach_ui._get_card_buf()
  end
  return policy.authorize_reopen(origin, {
    check_current_root = true,
    float_buf = float_buf,
    allow_study = opts.allow_study == true,
  })
end

-- ==================== UNICODE (UTF-8) HELPERS ====================

local function is_utf8_cont(b)
  return b ~= nil and b >= 128 and b <= 191
end

--- Slice at most `max_bytes` from the end of `str` without splitting a UTF-8 codepoint.
local function utf8_safe_tail(str, max_bytes)
  if type(str) ~= "string" or #str <= max_bytes then
    return str or ""
  end
  local start_idx = math.max(1, #str - max_bytes + 1)
  while start_idx <= #str and is_utf8_cont(str:byte(start_idx)) do
    start_idx = start_idx + 1
  end
  return str:sub(start_idx)
end

--- Truncate `str` to at most `max_bytes` without splitting a UTF-8 codepoint.
local function utf8_safe_truncate(str, max_bytes)
  if type(str) ~= "string" or #str <= max_bytes then
    return str or ""
  end
  local cut = max_bytes
  -- Step back if `cut + 1` is a continuation byte (meaning `cut` is inside a multi-byte char).
  while cut > 0 and is_utf8_cont(str:byte(cut + 1)) do
    cut = cut - 1
  end
  local out = str:sub(1, cut)
  -- Trim trailing whitespace cleanly without mangling UTF-8.
  out = out:gsub("%s+$", "")
  if out ~= "" and cut < #str then
    return out .. "…"
  end
  return out
end

--- Count UTF-8 codepoints in `str`.
local function utf8_len(str)
  local count = 0
  for i = 1, #str do
    if not is_utf8_cont(str:byte(i)) then
      count = count + 1
    end
  end
  return count
end

--- Strip only unsafe ASCII control characters, preserving ALL valid UTF-8 bytes!
local function clean_text(text)
  if type(text) ~= "string" then
    return ""
  end
  text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  return text:gsub("[\1-\8\11-\31\127]", "")
end

local function slugify_heading(heading)
  if type(heading) ~= "string" then
    return "section"
  end
  local s = heading:lower():gsub("^%s+", ""):gsub("%s+$", "")
  -- Keep ASCII alnum, dashes, underscores, and UTF-8 non-ASCII bytes intact.
  s = s:gsub("[%s]+", "-")
  s = s:gsub("[!\"#$%%&'()*+,./:;<=>?@[%]\\^`{|}~]+", "")
  s = s:gsub("%-+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  return s ~= "" and s or "section"
end

local function normalize_list_to_set(val)
  if type(val) ~= "table" then
    return nil
  end
  local set = {}
  local any = false
  for k, v in pairs(val) do
    if type(k) == "number" and type(v) == "string" and v ~= "" then
      set[v] = true
      any = true
    elseif type(k) == "string" and v == true then
      set[k] = true
      any = true
    end
  end
  return any and set or nil
end

local function set_to_sorted_list(set)
  if not set then
    return {}
  end
  local out = {}
  for k, v in pairs(set) do
    if v == true then
      table.insert(out, k)
    end
  end
  table.sort(out)
  return out
end

-- ==================== TF-IDF (UTF-8 aware) ====================
local TFIDF = {}

local TOKEN_PATTERN = "[^%s!\"#$%%&'()*+,%-./:;<=>?@[%]\\^`{|}~]+"

local STOPWORDS = {
  ["the"] = true, ["and"] = true, ["for"] = true, ["are"] = true, ["but"] = true,
  ["not"] = true, ["you"] = true, ["all"] = true, ["can"] = true, ["has"] = true,
  ["had"] = true, ["was"] = true, ["were"] = true, ["one"] = true, ["our"] = true,
  ["with"] = true, ["this"] = true, ["that"] = true, ["from"] = true, ["into"] = true,
  ["when"] = true, ["what"] = true, ["which"] = true, ["will"] = true, ["does"] = true,
  ["each"] = true, ["both"] = true, ["only"] = true, ["than"] = true, ["then"] = true,
  ["them"] = true, ["they"] = true, ["its"] = true, ["out"] = true, ["any"] = true,
  ["how"] = true, ["who"] = true, ["why"] = true, ["use"] = true, ["see"] = true,
  ["may"] = true, ["also"] = true, ["more"] = true, ["very"] = true, ["here"] = true,
  ["have"] = true, ["been"] = true, ["being"] = true, ["some"] = true, ["such"] = true,
}

function TFIDF.tokenize(text)
  local tokens = {}
  if type(text) ~= "string" or text == "" then
    return tokens
  end
  -- LuaJIT :lower() folds ASCII A-Z while leaving multi-byte UTF-8 sequences untouched.
  for word in text:lower():gmatch(TOKEN_PATTERN) do
    local has_utf8 = word:find("[\128-\255]") ~= nil
    if has_utf8 then
      if utf8_len(word) >= 2 then
        table.insert(tokens, word)
      end
    elseif #word > 2 and not STOPWORDS[word] then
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

--- Light query-side normalization: splits camelCase/PascalCase and underscores while
--- keeping original tokens intact so short queries match both identifiers and prose.
local function normalize_query(query)
  if type(query) ~= "string" or query == "" then
    return ""
  end
  local q = clean_text(query)
  local expanded = q:gsub("([a-z0-9])([A-Z])", "%1 %2"):gsub("_", " ")
  if expanded ~= q then
    return q .. " " .. expanded
  end
  return q
end

--- Compute a unit-normalized sparse TF-IDF vector keyed by string term (JSON-safe)
--- plus the pre-normalization L2 norm.
function TFIDF.vectorize_map(text, vocab, df, n)
  local tf, vec, mag_sq = {}, {}, 0
  for _, t in ipairs(TFIDF.tokenize(text)) do
    tf[t] = (tf[t] or 0) + 1
  end
  for w, f in pairs(tf) do
    local doc_freq = df and df[w]
    if doc_freq and (not vocab or vocab[w]) then
      -- Smoothed IDF ensures single-chunk authorized subsets still score non-zero on exact overlap.
      local val = f * (math.log((n + 1) / (doc_freq + 1)) + 1)
      vec[w] = val
      mag_sq = mag_sq + val * val
    end
  end
  local norm = math.sqrt(mag_sq)
  if norm > 0 then
    for w, v in pairs(vec) do
      vec[w] = v / norm
    end
  end
  return vec, norm
end

function TFIDF.vectorize(text, vocab, df, n)
  local tf, vec, mag = {}, {}, 0
  for _, t in ipairs(TFIDF.tokenize(text)) do
    tf[t] = (tf[t] or 0) + 1
  end
  for w, f in pairs(tf) do
    if vocab[w] and df[w] then
      -- Smoothed IDF ensures single-chunk authorized subsets still score non-zero on exact overlap.
      local val = f * (math.log((n + 1) / (df[w] + 1)) + 1)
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
  if type(v1) ~= "table" or type(v2) ~= "table" then
    return 0
  end
  local dot = 0
  for k, v in pairs(v1) do
    local v2k = v2[k]
    if v2k then
      dot = dot + v * v2k
    end
  end
  return dot
end

-- ==================== MANIFEST & SCOPE ====================

-- Weak-keyed lookup cache for O(1) section resolution per resource_meta table.
local section_index_cache = setmetatable({}, { __mode = "k" })

local function get_section_index(resource_meta)
  if type(resource_meta) ~= "table" or type(resource_meta.sections) ~= "table" then
    return nil
  end
  local cached = section_index_cache[resource_meta]
  if cached and cached.sections_ref == resource_meta.sections then
    return cached
  end
  local by_id = {}
  local by_heading = {}
  local has_any = false
  for k, sec in pairs(resource_meta.sections) do
    if type(sec) == "table" then
      has_any = true
      local sid = sec.section_id or (type(k) == "string" and k or nil)
      if sid and by_id[sid] == nil then
        by_id[sid] = sec
      end
      if type(sec.heading) == "string" then
        local sh = sec.heading:lower():gsub("^%s+", ""):gsub("%s+$", "")
        if by_heading[sh] == nil then
          by_heading[sh] = sec
        end
      end
    end
  end
  local entry = {
    sections_ref = resource_meta.sections,
    by_id = by_id,
    by_heading = by_heading,
    has_any = has_any,
  }
  section_index_cache[resource_meta] = entry
  return entry
end

local function load_manifest(opts)
  opts = opts or {}
  if type(opts.manifest) == "table" then
    if type(opts.manifest.resources) ~= "table" then
      return nil, "invalid_manifest"
    end
    return opts.manifest, nil
  end
  local path = effective_manifest_path(opts.manifest_path)
  local fd = io.open(path, "rb")
  if not fd then
    state.manifest = nil
    state.manifest_loaded_path = nil
    state.manifest_loaded_raw = nil
    return nil, "missing_manifest"
  end
  local raw = fd:read("*a")
  fd:close()
  if type(raw) ~= "string" or raw == "" then
    return nil, "invalid_manifest"
  end
  if state.manifest and state.manifest_loaded_path == path and state.manifest_loaded_raw == raw then
    return state.manifest, nil
  end
  local ok_dec, data = pcall(vim.json.decode, raw)
  if not ok_dec or type(data) ~= "table" or type(data.resources) ~= "table" then
    return nil, "invalid_manifest"
  end
  state.manifest = data
  state.manifest_loaded_path = path
  state.manifest_loaded_raw = raw
  return data, nil
end

local function find_resource_meta(manifest, source, resource_id)
  if type(manifest) ~= "table" or type(manifest.resources) ~= "table" then
    return nil, nil
  end
  if type(source) == "string" and manifest.resources[source] then
    return manifest.resources[source], source
  end
  if type(resource_id) == "string" then
    if manifest.resources[resource_id] then
      return manifest.resources[resource_id], resource_id
    end
    for key, meta in pairs(manifest.resources) do
      if type(meta) == "table" and meta.resource_id == resource_id then
        return meta, key
      end
    end
  end
  return nil, nil
end

local function find_section_meta(resource_meta, section_id, heading)
  local idx = get_section_index(resource_meta)
  if not idx or not idx.has_any then
    return nil
  end
  if section_id and idx.by_id[section_id] then
    return idx.by_id[section_id]
  end
  if type(heading) == "string" and heading ~= "" then
    local norm_heading = heading:lower():gsub("^%s+", ""):gsub("%s+$", "")
    if idx.by_heading[norm_heading] then
      return idx.by_heading[norm_heading]
    end
    local slug_heading = slugify_heading(heading)
    if idx.by_id[slug_heading] then
      return idx.by_id[slug_heading]
    end
  end
  return nil
end

local function compute_scope_key(scope)
  if type(scope) ~= "table" then
    return "none"
  end
  local res_list = set_to_sorted_list(normalize_list_to_set(scope.allowed_resource_ids or scope.resources))
  local sec_list = set_to_sorted_list(normalize_list_to_set(scope.allowed_section_ids or scope.sections))
  local pre_list = set_to_sorted_list(normalize_list_to_set(scope.prerequisites))
  return table.concat({
    tostring(scope.track or ""),
    tostring(scope.unit_id or ""),
    tostring(scope.topic_id or ""),
    tostring(scope.stage or ""),
    tostring(scope.revision or ""),
    table.concat(res_list, ","),
    table.concat(sec_list, ","),
    table.concat(pre_list, ","),
  }, "|")
end

local function resolve_effective_scope(opts)
  opts = opts or {}
  if type(opts.scope) == "table" then
    return opts.scope, nil
  end
  -- Read cached Studio snapshot only when coach.bridge is already loaded; never trigger lazy loading
  -- or network/flush side effects from local deterministic retrieval.
  local bridge = package.loaded["coach.bridge"]
  if bridge and type(bridge.read_snapshot) == "function" then
    local snap = bridge.read_snapshot()
    if snap and snap.fresh == false then
      return { expired = true }, "scope_expired"
    end
    if snap and snap.fresh == true and type(snap.data) == "table" then
      if type(snap.data.learning) == "table" then
        local l = snap.data.learning
        return {
          track = l.track,
          unit_id = l.unit_id,
          topic_id = l.suggested_topic or (type(l.topics) == "table" and l.topics[1] or nil),
          topics = l.topics,
          stage = l.stage,
          revision = l.revision,
          prerequisites = l.prerequisites,
          allowed_resource_ids = l.allowed_resource_ids,
          allowed_section_ids = l.allowed_section_ids,
          due = l.due,
        }, nil
      end
      -- Old v1 Studio context without `learning` projection: suppress unit-specific returns.
      return nil, "no_learning_scope"
    end
  end
  return nil, "no_learning_scope"
end

local function sets_intersect(set_a, set_b)
  for k, v in pairs(set_a) do
    if v == true and set_b[k] == true then
      return true
    end
  end
  return false
end

local function list_matches_set(val, target_set)
  if type(val) ~= "table" then
    return false
  end
  for k, v in pairs(val) do
    if type(k) == "number" then
      if type(v) == "string" and target_set[v] == true then
        return true
      end
    elseif v == true and target_set[k] == true then
      return true
    end
  end
  return false
end

local function prepare_scope_sets(scope)
  if type(scope) ~= "table" then
    return nil
  end
  local ok_units = nil
  if scope.unit_id and scope.unit_id ~= "" then
    ok_units = { [scope.unit_id] = true }
    local prereqs = normalize_list_to_set(scope.prerequisites)
    if prereqs then
      for u, _ in pairs(prereqs) do
        ok_units[u] = true
      end
    end
  end
  local wanted_topics = normalize_list_to_set(scope.topics)
  if scope.topic_id and scope.topic_id ~= "" then
    wanted_topics = wanted_topics or {}
    wanted_topics[scope.topic_id] = true
  end
  return {
    allowed_res = normalize_list_to_set(scope.allowed_resource_ids or scope.resources),
    allowed_sec = normalize_list_to_set(scope.allowed_section_ids or scope.sections),
    ok_units = ok_units,
    wanted_topics = wanted_topics,
  }
end

--- Authorize a single chunk BEFORE TF-IDF scoring.
--- Returns (true, enriched_chunk) or (false, reason).
local function authorize_chunk(chunk, scope, manifest, opts, pre_sets)
  opts = opts or {}
  if type(chunk) ~= "table" or type(chunk.text) ~= "string" or chunk.text == "" then
    return false, "invalid_chunk"
  end

  -- Locked chunks NEVER enter TF-IDF under any circumstance.
  if chunk.locked == true or chunk.spoiler_safe == false then
    return false, "locked_section"
  end

  local require_manifest = (opts.require_manifest ~= false)
  if not manifest then
    if require_manifest then
      return false, "missing_manifest"
    end
    -- Legacy personal-work non-card retrieval fallback when no manifest exists.
    return true, chunk
  end

  if type(scope) == "table" then
    if scope.expired == true then
      return false, "scope_expired"
    end
    if scope.curriculum_inconsistent == true then
      return false, "inconsistent_curriculum"
    end
    if scope.stage == "prove" then
      return false, "prove_stage_studio_only"
    end
  end

  local res_meta, res_key = find_resource_meta(manifest, chunk.source, chunk.resource_id)
  if not res_meta then
    return false, "unauthorized_resource"
  end
  if res_meta.locked == true or res_meta.spoiler_safe == false then
    return false, "locked_resource"
  end

  local sec_idx = get_section_index(res_meta)
  local sec_meta = find_section_meta(res_meta, chunk.section_id, chunk.heading)
  -- Fail-closed: if the manifest enumerates sections for a resource, unlisted headings are denied.
  if sec_idx and sec_idx.has_any then
    if not sec_meta then
      return false, "unauthorized_section"
    end
    if sec_meta.locked == true or sec_meta.spoiler_safe == false then
      return false, "locked_section"
    end
  end

  local eff_resource_id = res_meta.resource_id or chunk.resource_id or res_key or chunk.source
  local eff_section_id = (sec_meta and sec_meta.section_id) or chunk.section_id or slugify_heading(chunk.heading)
  local eff_heading = (sec_meta and sec_meta.heading) or chunk.heading or eff_section_id
  local eff_rev = (sec_meta and sec_meta.revision) or res_meta.revision or manifest.revision or chunk.revision
  local raw_units = (sec_meta and sec_meta.unit_ids) or res_meta.unit_ids or chunk.unit_ids
  local raw_topics = (sec_meta and sec_meta.topic_ids) or res_meta.topic_ids or chunk.topic_ids
  local eff_doc_url = (sec_meta and sec_meta.doc_url) or res_meta.doc_url or chunk.doc_url

  if type(scope) == "table" then
    local sets = pre_sets or prepare_scope_sets(scope)
    -- Revision pinning: discard stale results on scope or manifest revision change.
    if scope.revision and scope.revision ~= "" then
      if eff_rev and eff_rev ~= scope.revision then
        return false, "stale_revision"
      end
      if manifest.revision and manifest.revision ~= scope.revision then
        return false, "stale_revision"
      end
    end

    -- Explicit allowed resource IDs allowlist.
    if sets.allowed_res and not sets.allowed_res[eff_resource_id] and not sets.allowed_res[chunk.source] then
      return false, "resource_out_of_scope"
    end

    -- Explicit allowed section IDs allowlist.
    if sets.allowed_sec and not sets.allowed_sec[eff_section_id] then
      return false, "section_out_of_scope"
    end

    -- Unit + approved prerequisites intersection.
    if sets.ok_units then
      if not list_matches_set(raw_units, sets.ok_units) then
        return false, "unit_out_of_scope"
      end
    end

    -- Topic intersection (when chunk/section restricts topics, or caller requires explicit topic match).
    if sets.wanted_topics then
      if type(raw_topics) == "table" and next(raw_topics) ~= nil then
        if not list_matches_set(raw_topics, sets.wanted_topics) then
          return false, "topic_out_of_scope"
        end
      elseif scope.require_topic == true then
        return false, "topic_missing"
      end
    end
  end

  local enriched = {
    text = chunk.text,
    source = chunk.source,
    heading = eff_heading,
    section_id = eff_section_id,
    resource_id = eff_resource_id,
    revision = eff_rev,
    unit_ids = raw_units,
    topic_ids = raw_topics,
    doc_url = eff_doc_url,
    vec = chunk.vec,
    norm = chunk.norm,
    _src_chunk = chunk,
    locked = false,
    spoiler_safe = true,
  }
  return true, enriched
end

local function filter_authorized_chunks(chunks, scope, manifest, opts)
  local authorized = {}
  local filtered_out = 0
  local deny_counts = {}
  local pre_sets = prepare_scope_sets(scope)
  for _, c in ipairs(chunks or {}) do
    local ok, res = authorize_chunk(c, scope, manifest, opts, pre_sets)
    if ok then
      table.insert(authorized, res)
    else
      filtered_out = filtered_out + 1
      deny_counts[res] = (deny_counts[res] or 0) + 1
    end
  end
  return authorized, filtered_out, deny_counts
end

-- ==================== CHUNKING (UTF-8 safe, heading-boundary aware) ====================

local function split_into_sections(text)
  local sections = {}
  local cur_heading = nil
  local cur_lines = {}

  local function flush_section()
    local body = table.concat(cur_lines, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
    if body ~= "" then
      table.insert(sections, {
        heading = cur_heading or "Overview",
        section_id = slugify_heading(cur_heading or "Overview"),
        text = body,
      })
    end
    cur_lines = {}
  end

  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local h = line:match("^#+%s+(.-)%s*$")
    if h and h ~= "" then
      flush_section()
      cur_heading = h
    else
      table.insert(cur_lines, line)
    end
  end
  flush_section()
  return sections
end

local function chunk_section(sec_text, meta)
  local chunks = {}
  local paragraphs = {}
  for para in (sec_text .. "\n\n"):gmatch("(.-)\n%s*\n") do
    local trimmed = para:gsub("^%s+", ""):gsub("%s+$", "")
    if #trimmed > 10 then
      table.insert(paragraphs, trimmed)
    end
  end

  local current = ""
  local function emit(txt)
    local t = txt:gsub("^%s+", ""):gsub("%s+$", "")
    if #t > 10 then
      local c = vim.deepcopy(meta)
      c.text = t
      table.insert(chunks, c)
    end
  end

  for _, para in ipairs(paragraphs) do
    if current ~= "" and (#current + #para + 2 > config.chunk_chars) then
      emit(current)
      local tail = utf8_safe_tail(current, config.overlap_chars)
      current = (tail ~= "" and (tail .. "\n\n" .. para) or para)
    else
      current = (current == "") and para or (current .. "\n\n" .. para)
    end
  end
  if current ~= "" then
    emit(current)
  end
  return chunks
end

local function chunk_text(text, source_file, manifest, opts)
  opts = opts or {}
  local res_meta, res_key = find_resource_meta(manifest, source_file, nil)
  local sections = split_into_sections(text)
  local chunks = {}
  local max_chunks = opts.max_chunks or config.max_chunks

  for _, sec in ipairs(sections) do
    local sec_meta = res_meta and find_section_meta(res_meta, sec.section_id, sec.heading) or nil
    local locked = false
    if res_meta then
      if res_meta.locked == true or res_meta.spoiler_safe == false then
        locked = true
      elseif type(res_meta.sections) == "table" and next(res_meta.sections) ~= nil then
        if not sec_meta or sec_meta.locked == true or sec_meta.spoiler_safe == false then
          locked = true
        end
      end
    end
    local meta = {
      source = source_file,
      heading = (sec_meta and sec_meta.heading) or sec.heading,
      section_id = (sec_meta and sec_meta.section_id) or sec.section_id,
      resource_id = (res_meta and res_meta.resource_id) or res_key or source_file,
      revision = (sec_meta and sec_meta.revision) or (res_meta and res_meta.revision) or (manifest and manifest.revision) or nil,
      unit_ids = (sec_meta and sec_meta.unit_ids) or (res_meta and res_meta.unit_ids) or nil,
      topic_ids = (sec_meta and sec_meta.topic_ids) or (res_meta and res_meta.topic_ids) or nil,
      doc_url = (sec_meta and sec_meta.doc_url) or (res_meta and res_meta.doc_url) or nil,
      locked = locked,
      spoiler_safe = not locked,
    }
    local sec_chunks = chunk_section(sec.text, meta)
    for _, c in ipairs(sec_chunks) do
      if #chunks >= max_chunks then
        return chunks
      end
      table.insert(chunks, c)
    end
  end
  return chunks
end

-- ==================== INDEX (on request only, bounded, UTF-8 safe) ====================
function M.index_textbooks(opts)
  opts = opts or {}
  local dir = opts.textbook_dir or config.textbook_dir
  if vim.fn.isdirectory(dir) == 0 then
    vim.notify("No textbooks directory found", vim.log.levels.INFO)
    return nil, "missing_books"
  end

  local manifest = load_manifest({ manifest = opts.manifest, manifest_path = opts.manifest_path })
  local files = vim.fn.glob(vim.fs.joinpath(dir, "*"), false, true)
  local book_files = {}
  for _, f in ipairs(files or {}) do
    local ext = vim.fn.fnamemodify(f, ":e"):lower()
    if ext == "md" or ext == "txt" or ext == "html" then
      table.insert(book_files, f)
    end
  end
  table.sort(book_files)

  if #book_files == 0 then
    vim.notify("No textbooks found", vim.log.levels.INFO)
    return nil, "missing_books"
  end

  local all_chunks = {}
  local max_chunks = opts.max_chunks or config.max_chunks
  for _, f in ipairs(book_files) do
    if #all_chunks >= max_chunks then
      break
    end
    local ext = vim.fn.fnamemodify(f, ":e"):lower()
    local stat = vim.uv.fs_stat(f)
    if stat and stat.size <= (opts.max_file_bytes or config.max_file_bytes) then
      local content = clean_text(table.concat(vim.fn.readfile(f), "\n"))
      if ext == "html" then
        content = content:gsub("<[^>]+>", " ")
      end
      local fname = vim.fn.fnamemodify(f, ":t")
      local chunks = chunk_text(content, fname, manifest, { max_chunks = max_chunks - #all_chunks })
      for _, c in ipairs(chunks) do
        table.insert(all_chunks, c)
      end
    end
  end

  -- Build vocab/DF stats and precompute JSON-safe sparse TF-IDF vectors (term -> weight + norm)
  -- strictly for unlocked chunks (locked chunks NEVER enter vocab or get vectors).
  local texts = {}
  for _, c in ipairs(all_chunks) do
    table.insert(texts, (c.locked or c.spoiler_safe == false) and "" or c.text)
  end
  local vocab, df, n = TFIDF.build_vocab(texts)
  for _, c in ipairs(all_chunks) do
    if c.locked or c.spoiler_safe == false then
      c.vec = nil
      c.norm = nil
    else
      local vec, norm = TFIDF.vectorize_map(c.text, vocab, df, n)
      c.vec = vec
      c.norm = norm
    end
  end

  state.index = {
    schema_version = 3,
    manifest_revision = manifest and manifest.revision or nil,
    has_manifest = (manifest ~= nil),
    chunks = all_chunks,
    vocab = vocab,
    df = df,
    n = n,
  }
  local out_path = opts.index_path or config.index_path
  vim.fn.mkdir(vim.fn.fnamemodify(out_path, ":h"), "p")
  vim.fn.writefile({ vim.json.encode(state.index) }, out_path)
  vim.notify("Indexed " .. #all_chunks .. " chunks", vim.log.levels.INFO)
  return state.index, nil
end

local function load_index(opts)
  opts = opts or {}
  if type(opts.index) == "table" then
    return opts.index, nil
  end
  if state.index then
    return state.index, nil
  end
  local path = opts.index_path or config.index_path
  if vim.fn.filereadable(path) == 0 then
    if vim.fn.isdirectory(config.textbook_dir) == 0 then
      return nil, "missing_books"
    end
    return nil, "missing_index"
  end
  local ok_read, lines = pcall(vim.fn.readfile, path)
  if not ok_read or type(lines) ~= "table" then
    return nil, "missing_index"
  end
  local ok_dec, decoded = pcall(vim.json.decode, table.concat(lines, "\n"))
  if not ok_dec or type(decoded) ~= "table" or type(decoded.chunks) ~= "table" then
    return nil, "invalid_index"
  end
  state.index = decoded
  return state.index, nil
end

-- ==================== PRE-FILTERED TF-IDF SCORING ====================

local function ensure_index_stats(idx, authorized_chunks)
  if type(idx) == "table" and type(idx.vocab) == "table" and type(idx.df) == "table" and type(idx.n) == "number" and idx.n > 0 then
    return idx.vocab, idx.df, idx.n
  end
  -- Backward compatibility for legacy v1/v2 or partial in-memory indexes lacking vocab/df/n.
  local texts = {}
  local src = (type(idx) == "table" and type(idx.chunks) == "table" and #idx.chunks > 0) and idx.chunks or authorized_chunks
  for _, c in ipairs(src or {}) do
    if type(c) == "table" and not c.locked and c.spoiler_safe ~= false and type(c.text) == "string" then
      table.insert(texts, c.text)
    else
      table.insert(texts, "")
    end
  end
  local vocab, df, n = TFIDF.build_vocab(texts)
  if type(idx) == "table" then
    idx.vocab = vocab
    idx.df = df
    idx.n = n
  end
  return vocab, df, n
end

local function score_authorized_chunks(query, authorized_chunks, k, threshold, idx)
  if not authorized_chunks or #authorized_chunks == 0 then
    return {}
  end
  local vocab, df, n = ensure_index_stats(idx, authorized_chunks)
  local qv = TFIDF.vectorize_map(normalize_query(query), vocab, df, n)
  if next(qv) == nil then
    return {}
  end

  local min_score = (threshold ~= nil) and threshold or config.similarity_threshold
  local sims = {}
  for i, c in ipairs(authorized_chunks) do
    local cv = c.vec
    if type(cv) ~= "table" then
      -- Lazy backward-compatible vectorization for v1/v2 indexes (strictly on authorized chunks only).
      local norm
      cv, norm = TFIDF.vectorize_map(c.text, vocab, df, n)
      c.vec = cv
      c.norm = norm
      if type(c._src_chunk) == "table" then
        c._src_chunk.vec = cv
        c._src_chunk.norm = norm
      end
    end
    local s = 0
    for term, qw in pairs(qv) do
      local cw = cv[term]
      if cw then
        s = s + qw * cw
      end
    end
    if s > 0 and s >= min_score then
      table.insert(sims, { idx = i, score = s })
    end
  end
  table.sort(sims, function(a, b)
    if a.score ~= b.score then
      return a.score > b.score
    end
    local ca = authorized_chunks[a.idx]
    local cb = authorized_chunks[b.idx]
    return tostring(ca.section_id or ca.source or "") < tostring(cb.section_id or cb.source or "")
  end)
  local res = {}
  local limit = math.min(k or 1, #sims)
  for i = 1, limit do
    local c = authorized_chunks[sims[i].idx]
    table.insert(res, {
      text = c.text,
      source = c.source,
      heading = c.heading,
      section_id = c.section_id,
      resource_id = c.resource_id,
      revision = c.revision,
      unit_ids = c.unit_ids,
      topic_ids = c.topic_ids,
      doc_url = c.doc_url,
      score = sims[i].score,
    })
  end
  return res
end

local function verify_doc_url(url, origin)
  if type(url) ~= "string" or url == "" then
    return nil
  end
  local ok_r, rules = pcall(require, "coach.rules")
  if ok_r and rules and type(rules.is_verified_url) == "function" then
    if not rules.is_verified_url(url) then
      return nil
    end
  end
  -- Note: offline/plane mode blocks opening URLs externally; still allow displaying verified static URL metadata.
  if policy.is_plane_mode() then
    return (ok_r and rules and rules.is_verified_url(url)) and url or nil
  end
  local auth = policy.authorize_open_url(url, { origin = origin })
  return auth.allowed and auth.url or nil
end

--- Filter strictly by authorized manifest section BEFORE building TF-IDF vectors.
--- Pure local deterministic, ZERO AI calls, ZERO HTTP calls, ZERO timers.
function M.retrieve_authorized(query, scope, opts)
  opts = opts or {}
  if type(query) ~= "string" or query:gsub("%s+", "") == "" then
    return { ok = false, chunk = nil, chunks = {}, static_only = true, reason = "empty_query" }
  end

  local eff_scope = scope
  if eff_scope == nil then
    local s, serr = resolve_effective_scope(opts)
    if not s then
      return {
        ok = false,
        chunk = nil,
        chunks = {},
        static_only = true,
        reason = serr or "no_learning_scope",
      }
    end
    eff_scope = s
  end

  if eff_scope.expired == true then
    return { ok = false, chunk = nil, chunks = {}, static_only = true, reason = "scope_expired" }
  end
  if eff_scope.curriculum_inconsistent == true then
    return { ok = false, chunk = nil, chunks = {}, static_only = true, reason = "inconsistent_curriculum" }
  end
  if eff_scope.stage == "prove" then
    return { ok = false, chunk = nil, chunks = {}, static_only = true, reason = "prove_stage_studio_only" }
  end

  local manifest, man_err = load_manifest(opts)
  if not manifest then
    return {
      ok = false,
      chunk = nil,
      chunks = {},
      static_only = true,
      reason = man_err or "missing_manifest",
    }
  end

  if eff_scope.revision and manifest.revision and manifest.revision ~= eff_scope.revision then
    return { ok = false, chunk = nil, chunks = {}, static_only = true, reason = "stale_revision" }
  end

  local idx, idx_err = load_index(opts)
  if not idx then
    return {
      ok = false,
      chunk = nil,
      chunks = {},
      static_only = true,
      reason = idx_err or "missing_books",
    }
  end

  -- Discard stale index results if index revision disagrees with current manifest revision.
  if manifest.revision and idx.manifest_revision and idx.manifest_revision ~= manifest.revision then
    return {
      ok = false,
      chunk = nil,
      chunks = {},
      static_only = true,
      reason = "stale_index_revision",
    }
  end

  local authorized, filtered_out, deny_counts = filter_authorized_chunks(idx.chunks, eff_scope, manifest, {
    require_manifest = true,
  })
  if #authorized == 0 then
    return {
      ok = false,
      chunk = nil,
      chunks = {},
      static_only = true,
      reason = "no_authorized_sections",
      authorized_count = 0,
      filtered_out_count = filtered_out,
      deny_counts = deny_counts,
      scope_key = compute_scope_key(eff_scope),
      manifest_revision = manifest.revision,
    }
  end

  local top_k = opts.top_k or config.card_top_k
  local scored = score_authorized_chunks(query, authorized, top_k, opts.similarity_threshold, idx)
  if #scored == 0 then
    return {
      ok = false,
      chunk = nil,
      chunks = {},
      static_only = true,
      reason = "zero_matches",
      authorized_count = #authorized,
      filtered_out_count = filtered_out,
      scope_key = compute_scope_key(eff_scope),
      manifest_revision = manifest.revision,
    }
  end

  local max_bytes = opts.max_excerpt_chars or config.max_excerpt_chars
  local out_chunks = {}
  for _, item in ipairs(scored) do
    local c = vim.deepcopy(item)
    c.text = utf8_safe_truncate(c.text, max_bytes)
    c.doc_url = verify_doc_url(c.doc_url, opts.origin)
    table.insert(out_chunks, c)
  end

  return {
    ok = true,
    chunk = out_chunks[1],
    chunks = out_chunks,
    static_only = false,
    reason = nil,
    authorized_count = #authorized,
    filtered_out_count = filtered_out,
    scope_key = compute_scope_key(eff_scope),
    manifest_revision = manifest.revision,
  }
end

local function episode_has_attempt_or_skip(ep)
  if type(ep) ~= "table" then
    return false
  end
  if ep.first_attempt ~= nil then
    return true
  end
  if (ep.attempt_count or ep.attempts or 0) > 0 then
    return true
  end
  if ep.skipped == true or ep.attempt_state == "skipped" then
    return true
  end
  return false
end

local function gate_passage_disclosure(ep, origin, opts)
  opts = opts or {}
  if type(ep) ~= "table" then
    return false, "no_episode"
  end

  if origin ~= nil then
    local live = policy.authorize_reopen(origin, {
      check_current_root = true,
      allow_study = true,
    })
    if not live.allowed then
      return false, live.reason or "origin_drift"
    end
  end

  if not episode_has_attempt_or_skip(ep) then
    return false, "requires_attempt_or_skip"
  end

  local at_l3 = (opts.explicit_l3 == true)
    or ((tonumber(ep.view_level) or 0) >= 3)
    or ((tonumber(ep.max_level_viewed) or 0) >= 3)
  if not at_l3 then
    return false, "requires_explicit_l3"
  end

  if opts.record_disclosure ~= false then
    local ok_lad, ladder = pcall(require, "coach.ladder")
    if ok_lad and ladder and type(ladder.reduce) == "function" then
      local mode = (origin and origin.mode) or ep.mode or policy.resolve_mode({ bufnr = ep.bufnr, path = ep.project_root })
      local r = ladder.reduce(ep, {
        type = "disclose_passage",
        origin = origin,
        mode = mode,
      })
      if r and r.denied then
        return false, r.reason or "denied_by_ladder"
      end
    end
  end

  return true, nil
end

--- Retrieve at most ONE eligible source + excerpt for a Coach card at explicit L3 after an attempt.
--- Never makes AI/HTTP calls. Falls back gracefully to static_only = true on missing manifest,
--- missing books, zero matches, stale revision, or offline mode without books.
function M.retrieve_for_card(opts)
  opts = opts or {}
  local ep = opts.episode
  local rule = opts.rule
  local origin = opts.origin

  if origin ~= nil then
    local ok_o, oerr = policy.verify_origin(origin, { check_tick = false })
    if not ok_o then
      return { ok = false, chunk = nil, static_only = true, reason = oerr or "origin_drift" }
    end
  end

  if ep ~= nil then
    if not episode_has_attempt_or_skip(ep) then
      return { ok = false, chunk = nil, static_only = true, reason = "requires_attempt_or_skip" }
    end
    local at_l3 = (opts.explicit_l3 == true)
      or ((tonumber(ep.view_level) or 0) >= 3)
      or ((tonumber(ep.max_level_viewed) or 0) >= 3)
    if not at_l3 then
      return { ok = false, chunk = nil, static_only = true, reason = "requires_explicit_l3" }
    end
  elseif opts.explicit_l3 ~= true then
    return { ok = false, chunk = nil, static_only = true, reason = "requires_explicit_l3" }
  end

  -- Build scope from explicit override, Studio snapshot `learning` projection, or fail closed.
  local scope = opts.scope
  local scope_err = nil
  if scope == nil then
    scope, scope_err = resolve_effective_scope(opts)
  end
  if not scope then
    return { ok = false, chunk = nil, static_only = true, reason = scope_err or "no_learning_scope" }
  end

  -- Build deterministic query from rule metadata if not explicitly provided.
  local query = opts.query
  if type(query) ~= "string" or query:gsub("%s+", "") == "" then
    local parts = {}
    if type(rule) == "table" then
      if rule.topic_id then
        local t = tostring(rule.topic_id):gsub("%-", " ")
        table.insert(parts, t)
      end
      if rule.title then
        table.insert(parts, tostring(rule.title))
      end
      if rule.curriculum_ref and rule.curriculum_ref.topic then
        table.insert(parts, tostring(rule.curriculum_ref.topic))
      end
      if rule.id then
        table.insert(parts, tostring(rule.id))
      end
    end
    if ep and ep.topic_id then
      local et = tostring(ep.topic_id):gsub("%-", " ")
      table.insert(parts, et)
    end
    if scope.topic_id then
      local st = tostring(scope.topic_id):gsub("%-", " ")
      table.insert(parts, st)
    end
    query = table.concat(parts, " ")
  end

  local res = M.retrieve_authorized(query, scope, {
    manifest = opts.manifest,
    manifest_path = opts.manifest_path,
    index = opts.index,
    index_path = opts.index_path,
    origin = origin,
    top_k = 1,
    similarity_threshold = opts.similarity_threshold,
    max_excerpt_chars = opts.max_excerpt_chars,
  })

  if not res.ok or not res.chunk then
    return res
  end

  local doc_url = res.chunk.doc_url
  if not doc_url and type(rule) == "table" and rule.doc_url then
    doc_url = verify_doc_url(rule.doc_url, origin)
  end

  -- Route passage disclosure through the shared ladder reducer BEFORE returning/caching.
  if ep ~= nil then
    local allowed, gerr = gate_passage_disclosure(ep, origin, {
      explicit_l3 = true,
      record_disclosure = opts.record_disclosure,
    })
    if not allowed then
      return { ok = false, chunk = nil, static_only = true, reason = gerr }
    end
  end

  state.last_retrieved = { res.chunk }
  state.last_retrieved_origin = origin
  state.last_retrieved_episode = ep
  state.last_retrieved_scope_key = res.scope_key
  state.last_retrieved_manifest_revision = res.manifest_revision
  state.last_retrieved_authorized = true
  state.last_retrieved_explicit_l3 = true

  return {
    ok = true,
    chunk = res.chunk,
    chunks = { res.chunk },
    doc_url = doc_url,
    static_only = false,
    reason = nil,
    authorized_count = res.authorized_count,
    filtered_out_count = res.filtered_out_count,
    scope_key = res.scope_key,
    manifest_revision = res.manifest_revision,
  }
end

-- Legacy internal retrieval for explicit personal-work AI commands (ask_question / explain_diagnostics / review_buffer).
-- Always excludes locked chunks and enforces manifest when present.
local function retrieve(query, callback)
  local idx = load_index()
  if not idx then
    return callback({})
  end

  local manifest = load_manifest()
  local scope = manifest and select(1, resolve_effective_scope({})) or nil
  local authorized = filter_authorized_chunks(idx.chunks, scope, manifest, {
    require_manifest = (manifest ~= nil),
  })
  local candidates = score_authorized_chunks(query, authorized, config.candidates, config.similarity_threshold, idx)
  local top = vim.list_slice(candidates, 1, math.min(config.top_k, #candidates))
  callback(top)
end

-- ==================== SINGLE-WINDOW RENDERING ====================

local function write_mentor_lines(lines, title, footer, origin, opts)
  opts = opts or {}
  local surface = opts.surface or "mentor"
  if origin ~= nil then
    local live = verify_live_display(origin, {
      allow_study = (surface == "retrieval" and opts.authorized == true),
    })
    if not live.allowed then
      scrub_output(live.reason)
      vim.notify(
        "Mentor display blocked by policy: " .. policy.format_denial_reason(live.reason),
        vim.log.levels.WARN,
        { title = "Mentor Policy" }
      )
      return false, live.reason
    end
  end

  state.last_result_origin = origin
  state.last_result_lines = lines
  state.last_result_title = title
  state.last_result_surface = surface
  state.last_result_scope_key = opts.scope_key
  state.last_result_manifest_revision = opts.manifest_revision
  state.last_result_authorized = opts.authorized == true

  -- Prefer the single reusable Coach window (no duplicate Mentor float).
  local ok_ui, coach_ui = pcall(require, "coach.ui")
  if ok_ui and type(coach_ui.show_view) == "function" then
    local handlers = vim.tbl_extend("force", {}, opts.handlers or {})
    if handlers.q == nil then
      handlers.q = function()
        coach_ui.close_window("user_closed")
      end
    end
    state.using_coach_window = true
    coach_ui.show_view({
      surface = surface,
      title = title,
      footer = footer,
      filetype = "markdown",
      lines = lines,
      handlers = handlers,
      include_keys = opts.include_keys,
      on_close = function(reason)
        state.using_coach_window = false
        coach_ui.close_window(reason or "user_closed")
      end,
    })
    return true, nil
  end

  state.using_coach_window = false
  local buf = buf_mgr.get()
  vim.bo[buf].modifiable = true
  buf_mgr.set_lines(lines)
  buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false
  win_mgr.show({ title = title, footer = footer })
  return true, nil
end

-- ==================== LLM (explicit personal work mode ONLY; zero default generation) ====================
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

      -- Store chunks only as non-authorized LLM prompt context; mR cannot freely reveal them.
      state.last_retrieved = retrieved_chunks
      state.last_retrieved_origin = origin
      state.last_retrieved_episode = nil
      state.last_retrieved_scope_key = nil
      state.last_retrieved_manifest_revision = nil
      state.last_retrieved_authorized = false
      state.last_retrieved_explicit_l3 = false
      write_mentor_lines(
        vim.split((data and data.text) or "", "\n"),
        title,
        " [r] retrieve | [q] close ",
        origin,
        {
          surface = "mentor",
          include_keys = { r = true, q = true, ["<Esc>"] = true },
          handlers = {
            r = function()
              M.show_retrieved()
            end,
          },
        }
      )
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
  local idx, idx_err = load_index()
  local manifest, man_err = load_manifest()
  local chunk_count = (idx and idx.chunks) and #idx.chunks or 0
  local lines = {
    "# Mentor Local Index",
    "",
    string.format("- **Books directory:** `%s`", config.textbook_dir),
    string.format("- **Index status:** `%s` (%d chunks)", idx and "ready" or tostring(idx_err or "missing"), chunk_count),
    string.format(
      "- **Manifest:** `%s` (revision: `%s`)",
      manifest and "loaded" or tostring(man_err or "missing"),
      manifest and tostring(manifest.revision or "none") or "none"
    ),
    string.format("- **Plane / offline mode:** `%s`", policy.is_plane_mode() and "on" or "off"),
    "",
    "---",
    "**Keys:** `[b]` Rebuild index | `[q]` Close",
  }

  if #vim.api.nvim_list_uis() == 0 then
    vim.notify(
      idx and ("Index contains " .. chunk_count .. " chunks.") or ("Mentor index unavailable: " .. tostring(idx_err)),
      vim.log.levels.INFO
    )
    return true, nil
  end

  return write_mentor_lines(lines, " Mentor Index ", " [b] rebuild | [q] close ", nil, {
    surface = "mentor",
    include_keys = { b = true, q = true, ["<Esc>"] = true },
    handlers = {
      b = function()
        M.index_textbooks()
        M.index_info()
      end,
    },
  })
end

--- Show ONE authorized retrieved source ONLY after passing policy, manifest revision,
--- scope freshness, and ladder disclosure gates (attempt/skip + explicit L3).
--- Zero free reveals via mR, stale cache, or reopen.
function M.show_retrieved(opts)
  opts = opts or {}
  if not state.last_retrieved or #state.last_retrieved == 0 or not state.last_retrieved_origin then
    vim.notify("Nothing retrieved yet", vim.log.levels.INFO)
    return false, "nothing_retrieved"
  end

  local live = verify_live_display(state.last_retrieved_origin, {
    allow_study = (state.last_retrieved_authorized == true and state.last_retrieved_explicit_l3 == true),
  })
  if not live.allowed then
    scrub_output(live.reason)
    vim.notify(
      "Mentor retrieved chunks blocked by policy: " .. policy.format_denial_reason(live.reason),
      vim.log.levels.WARN,
      { title = "Mentor Policy" }
    )
    return false, live.reason
  end

  -- Refuse free reveal of raw/unscoped chunks collected from legacy LLM prompts.
  if state.last_retrieved_authorized ~= true then
    vim.notify(
      "Mentor: direct mR reveal disabled without scoped L3 authorization.",
      vim.log.levels.WARN,
      { title = "Mentor Policy" }
    )
    return false, "requires_authorized_retrieval"
  end

  -- Verify manifest is still present and revision matches (reject stale cache).
  local manifest, man_err = load_manifest(opts)
  if not manifest then
    scrub_output(man_err or "missing_manifest")
    return false, man_err or "missing_manifest"
  end
  if state.last_retrieved_manifest_revision and manifest.revision ~= state.last_retrieved_manifest_revision then
    scrub_output("stale_cache")
    return false, "stale_cache"
  end

  -- Verify scope hasn't changed or expired.
  local cur_scope = opts.scope
  if cur_scope == nil then
    cur_scope = select(1, resolve_effective_scope(opts))
  end
  if cur_scope then
    if cur_scope.expired == true then
      scrub_output("scope_expired")
      return false, "scope_expired"
    end
    if cur_scope.stage == "prove" then
      scrub_output("prove_stage_studio_only")
      return false, "prove_stage_studio_only"
    end
    if state.last_retrieved_scope_key and compute_scope_key(cur_scope) ~= state.last_retrieved_scope_key then
      scrub_output("scope_mismatch")
      return false, "scope_mismatch"
    end
  end

  -- Route through shared Coach episode ladder whenever an episode is bound or at cursor.
  local ep = opts.episode or state.last_retrieved_episode
  if not ep and state.last_retrieved_origin.bufnr and vim.api.nvim_buf_is_valid(state.last_retrieved_origin.bufnr) then
    local ok_lad, ladder = pcall(require, "coach.ladder")
    if ok_lad and type(ladder.find_episode_at) == "function" then
      local lnum = 0
      if vim.api.nvim_get_current_buf() == state.last_retrieved_origin.bufnr then
        lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
      end
      ep = ladder.find_episode_at(state.last_retrieved_origin.bufnr, lnum, 1)
    end
  end

  if ep then
    local allowed, gerr = gate_passage_disclosure(ep, state.last_retrieved_origin, {
      explicit_l3 = opts.explicit_l3,
      record_disclosure = opts.record_disclosure,
    })
    if not allowed then
      return false, gerr
    end
  else
    if state.last_retrieved_origin.mode == "study" then
      return false, "denied_study_mode"
    end
    if opts.explicit_l3 ~= true and state.last_retrieved_explicit_l3 ~= true then
      return false, "requires_explicit_l3"
    end
  end

  -- Re-check chunk lock bit and display AT MOST ONE eligible source.
  local first = state.last_retrieved[1]
  if not first or first.locked == true or first.spoiler_safe == false then
    scrub_output("locked_section")
    return false, "locked_section"
  end

  local lines = {
    "# Source Excerpt",
    "",
    string.format(
      "**Source:** `%s` · **Section:** `%s` (`%s`%s)",
      tostring(first.source or first.resource_id or "unknown"),
      tostring(first.heading or first.section_id or "section"),
      tostring(first.section_id or "section"),
      first.revision and (", `" .. tostring(first.revision) .. "`") or ""
    ),
    "",
  }
  for _, l in ipairs(vim.split(first.text or "", "\n")) do
    table.insert(lines, "> " .. l)
  end
  local verified_url = verify_doc_url(first.doc_url, state.last_retrieved_origin)
  if verified_url then
    table.insert(lines, "")
    table.insert(lines, string.format("**Official Doc:** [%s](%s)", verified_url, verified_url))
  end

  return write_mentor_lines(lines, " Retrieved Source ", " [q] close ", state.last_retrieved_origin, {
    surface = "retrieval",
    scope_key = state.last_retrieved_scope_key,
    manifest_revision = state.last_retrieved_manifest_revision,
    authorized = true,
    include_keys = { q = true, ["<Esc>"] = true },
  })
end

function M.toggle_window()
  local coach_ui = package.loaded["coach.ui"]
  if state.using_coach_window and coach_ui and type(coach_ui.is_window_open) == "function" then
    if coach_ui.is_window_open("retrieval") or coach_ui.is_window_open("mentor") then
      coach_ui.close_window("user_closed")
      state.using_coach_window = false
      return true, nil
    end
  end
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
  local live = verify_live_display(state.last_result_origin, {
    allow_study = (state.last_result_surface == "retrieval" and state.last_result_authorized == true),
  })
  if not live.allowed then
    scrub_output(live.reason)
    vim.notify(
      "Mentor reopen blocked by policy: " .. policy.format_denial_reason(live.reason),
      vim.log.levels.WARN,
      { title = "Mentor Policy" }
    )
    return false, live.reason
  end

  -- Re-verify freshness & authorization when reopening retrieval views (zero stale cache reopen!).
  if state.last_result_surface == "retrieval" then
    if state.last_result_authorized ~= true then
      scrub_output("requires_authorized_retrieval")
      return false, "requires_authorized_retrieval"
    end
    local manifest, man_err = load_manifest()
    if not manifest then
      scrub_output(man_err or "missing_manifest")
      return false, man_err or "missing_manifest"
    end
    if state.last_result_manifest_revision and manifest.revision ~= state.last_result_manifest_revision then
      scrub_output("stale_cache")
      return false, "stale_cache"
    end
    local cur_scope = select(1, resolve_effective_scope({}))
    if cur_scope and state.last_result_scope_key and compute_scope_key(cur_scope) ~= state.last_result_scope_key then
      scrub_output("scope_mismatch")
      return false, "scope_mismatch"
    end
  end

  return write_mentor_lines(
    state.last_result_lines,
    state.last_result_title or " Mentor ",
    " [q] close ",
    state.last_result_origin,
    {
      surface = state.last_result_surface or "mentor",
      scope_key = state.last_result_scope_key,
      manifest_revision = state.last_result_manifest_revision,
      authorized = state.last_result_authorized,
    }
  )
end

function M._get_buffer_lines()
  local coach_ui = package.loaded["coach.ui"]
  if state.using_coach_window and coach_ui and type(coach_ui._get_card_lines) == "function" then
    local kind = coach_ui._get_view_kind and coach_ui._get_view_kind() or nil
    if kind == "retrieval" or kind == "mentor" then
      return coach_ui._get_card_lines()
    end
  end
  if not (buf_mgr.buf_id and vim.api.nvim_buf_is_valid(buf_mgr.buf_id)) then
    return {}
  end
  return vim.api.nvim_buf_get_lines(buf_mgr.buf_id, 0, -1, false)
end

function M._is_window_open()
  local coach_ui = package.loaded["coach.ui"]
  if state.using_coach_window and coach_ui and type(coach_ui.is_window_open) == "function" then
    return coach_ui.is_window_open("retrieval") or coach_ui.is_window_open("mentor")
  end
  return win_mgr.get() ~= nil
end

-- Expose internal helpers strictly for deterministic offline unit tests.
M._tokenize = TFIDF.tokenize
M._clean_text = clean_text
M._chunk_text = chunk_text
M._load_manifest = load_manifest
M._filter_authorized_chunks = filter_authorized_chunks

return M
