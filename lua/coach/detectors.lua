-- coach/detectors.lua
-- Tier 0 local detectors ($0, <5ms):
--   1. Live Roslyn/Roslynator diagnostics (vim.diagnostic.get) mapped via rules.lua
--   2. Treesitter c_sharp queries (vim.treesitter.query.parse) when parser is installed
--   3. Pure-Lua fallback scanner so offline / parser-less environments still detect habits
--   4. Optional gitsigns hunk scoping so legacy untouched lines never spam

local M = {}

local rules = require("coach.rules")

local DISPOSABLE_TYPES = {
  FileStream = true,
  StreamReader = true,
  StreamWriter = true,
  MemoryStream = true,
  BufferedStream = true,
  BinaryReader = true,
  BinaryWriter = true,
  CryptoStream = true,
  GZipStream = true,
  DeflateStream = true,
  HttpClient = true,
  HttpResponseMessage = true,
  HttpRequestMessage = true,
  SqlConnection = true,
  SqlCommand = true,
  SqlDataReader = true,
  DbConnection = true,
  DbCommand = true,
  CancellationTokenSource = true,
  SemaphoreSlim = true,
  ManualResetEventSlim = true,
  AutoResetEvent = true,
  Mutex = true,
  Timer = true,
  TcpClient = true,
  UdpClient = true,
  Socket = true,
  Process = true,
  StringReader = true,
  StringWriter = true,
}

local ts_queries_cache = nil
local ts_available_cache = nil

function M.has_treesitter_csharp()
  if ts_available_cache ~= nil then
    return ts_available_cache
  end
  if not (vim and vim.treesitter and vim.treesitter.language and vim.treesitter.language.inspect) then
    ts_available_cache = false
    return false
  end
  local ok = pcall(vim.treesitter.language.inspect, "c_sharp")
  ts_available_cache = ok
  return ok
end

local function make_anchor(rule_id, line_text, symbol)
  local trimmed = (line_text or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  local raw = rule_id .. "|" .. (symbol or "") .. "|" .. trimmed:sub(1, 80)
  if vim and vim.fn and vim.fn.sha256 then
    local ok, h = pcall(vim.fn.sha256, raw)
    if ok and type(h) == "string" then
      return h:sub(1, 16)
    end
  end
  -- Pure-Lua deterministic fallback hash (djb2)
  local hash = 5381
  for i = 1, #raw do
    hash = ((hash * 33) + raw:byte(i)) % 4294967296
  end
  return string.format("%08x", hash)
end

local function make_finding(rule_id, lnum, col, end_lnum, end_col, message, source, symbol, line_text)
  local rule = rules.get(rule_id)
  return {
    rule_id = rule_id,
    habit = rule and rule.habit or "general",
    lnum = math.max(0, lnum or 0),
    col = math.max(0, col or 0),
    end_lnum = math.max(0, end_lnum or lnum or 0),
    end_col = math.max(0, end_col or col or 0),
    message = message or (rule and rule.levels[0]) or rule_id,
    source = source or "pattern",
    symbol = symbol,
    anchor = make_anchor(rule_id, line_text or message, symbol),
  }
end

-- ==================== 1. ROSLYN / DIAGNOSTICS ====================

function M.scan_roslyn(bufnr, coach_ns)
  local findings = {}
  if not (vim and vim.diagnostic and vim.diagnostic.get) then
    return findings
  end
  local ok_lines, lines = pcall(vim.api.nvim_buf_get_lines, bufnr, 0, -1, false)
  lines = ok_lines and lines or {}

  local diags = vim.diagnostic.get(bufnr)
  for _, d in ipairs(diags or {}) do
    if not coach_ns or d.namespace ~= coach_ns then
      local rule = rules.by_roslyn_code(d.code)
      if rule then
        local line_text = lines[(d.lnum or 0) + 1] or ""
        table.insert(
          findings,
          make_finding(
            rule.id,
            d.lnum or 0,
            d.col or 0,
            d.end_lnum or d.lnum or 0,
            d.end_col or d.col or 0,
            d.message,
            "roslyn",
            type(d.code) == "string" and d.code or rule.id,
            line_text
          )
        )
      end
    end
  end
  return findings
end

-- ==================== 2. TREESITTER c_sharp ====================

local TS_QUERY_SPECS = {
  undisposed_local = [[
    (local_declaration_statement
      (variable_declaration
        (variable_declarator
          (object_creation_expression
            type: (_) @type_name))) @decl) @stmt
  ]],
  async_void = [[
    (method_declaration
      (modifier) @mod
      returns: (predefined_type) @ret
      name: (identifier) @name) @method
  ]],
  sync_over_async = [[
    (member_access_expression
      name: (identifier) @member) @access
  ]],
  broad_empty_catch = [[
    (catch_clause) @catch
  ]],
  rethrow_ex = [[
    (catch_clause
      (catch_declaration
        name: (identifier) @ex_name)
      body: (block) @body) @catch
  ]],
  null_forgiving_op = [[
    (postfix_unary_expression) @postfix
  ]],
  mutable_struct = [[
    (struct_declaration
      name: (identifier) @struct_name) @struct_decl
  ]],
  complex_method = [[
    (method_declaration
      name: (identifier) @method_name
      body: (block) @body) @method
  ]],
}

local function get_ts_queries()
  if ts_queries_cache then
    return ts_queries_cache
  end
  ts_queries_cache = {}
  if not M.has_treesitter_csharp() then
    return ts_queries_cache
  end
  for id, src in pairs(TS_QUERY_SPECS) do
    local ok, q = pcall(vim.treesitter.query.parse, "c_sharp", src)
    if ok and q then
      ts_queries_cache[id] = q
    end
  end
  return ts_queries_cache
end

local function node_text(node, source)
  if not node then
    return ""
  end
  local ok, txt = pcall(vim.treesitter.get_node_text, node, source)
  return ok and txt or ""
end

local function has_ancestor_type(node, target_type)
  local cur = node and node:parent()
  while cur do
    if cur:type() == target_type then
      return true
    end
    cur = cur:parent()
  end
  return false
end

local function scan_treesitter_root(root, source, lines)
  local findings = {}
  local queries = get_ts_queries()

  -- CA2000: undisposed local disposable
  if queries.undisposed_local then
    for _, match in queries.undisposed_local:iter_matches(root, source, 0, -1) do
      local stmt_node, type_node
      for id, node in pairs(match) do
        local name = queries.undisposed_local.captures[id]
        if name == "stmt" then
          stmt_node = node
        elseif name == "type_name" then
          type_node = node
        end
      end
      if stmt_node and type_node then
        local tname = node_text(type_node, source):match("([%w_]+)$") or ""
        local stmt_txt = node_text(stmt_node, source)
        if
          DISPOSABLE_TYPES[tname]
          and not stmt_txt:match("^%s*using%s+")
          and not stmt_txt:match("^%s*await%s+using%s+")
          and not has_ancestor_type(stmt_node, "using_statement")
        then
          local sr, sc, er, ec = stmt_node:range()
          table.insert(
            findings,
            make_finding(
              "CA2000",
              sr,
              sc,
              er,
              ec,
              string.format("Undisposed %s allocation", tname),
              "treesitter",
              tname,
              lines[sr + 1] or stmt_txt
            )
          )
        end
      end
    end
  end

  -- VSTHRD100: async void (excluding EventArgs handlers)
  if queries.async_void then
    local seen_methods = {}
    for _, match in queries.async_void:iter_matches(root, source, 0, -1) do
      local method_node, mod_node, ret_node, name_node
      for id, node in pairs(match) do
        local cname = queries.async_void.captures[id]
        if cname == "method" then
          method_node = node
        elseif cname == "mod" then
          mod_node = node
        elseif cname == "ret" then
          ret_node = node
        elseif cname == "name" then
          name_node = node
        end
      end
      if method_node and mod_node and ret_node then
        local sr, sc, er, ec = method_node:range()
        if not seen_methods[sr] and node_text(mod_node, source) == "async" and node_text(ret_node, source) == "void" then
          local mtxt = node_text(method_node, source)
          if not mtxt:find("EventArgs", 1, true) then
            seen_methods[sr] = true
            local mname = node_text(name_node, source)
            table.insert(
              findings,
              make_finding(
                "VSTHRD100",
                sr,
                sc,
                sr,
                ec,
                string.format("async void method '%s'", mname),
                "treesitter",
                mname,
                lines[sr + 1] or mtxt
              )
            )
          end
        end
      end
    end
  end

  -- CA1849: .Result / .Wait() / .GetResult()
  if queries.sync_over_async then
    for _, match in queries.sync_over_async:iter_matches(root, source, 0, -1) do
      local access_node, member_node
      for id, node in pairs(match) do
        local cname = queries.sync_over_async.captures[id]
        if cname == "access" then
          access_node = node
        elseif cname == "member" then
          member_node = node
        end
      end
      if access_node and member_node then
        local m = node_text(member_node, source)
        if m == "Result" or m == "Wait" or m == "GetResult" then
          local sr, sc, er, ec = access_node:range()
          table.insert(
            findings,
            make_finding(
              "CA1849",
              sr,
              sc,
              er,
              ec,
              string.format("Synchronous blocking via .%s", m),
              "treesitter",
              m,
              lines[sr + 1] or ""
            )
          )
        end
      end
    end
  end

  -- CA2200: throw ex; inside catch
  if queries.rethrow_ex then
    for _, match in queries.rethrow_ex:iter_matches(root, source, 0, -1) do
      local ex_node, body_node
      for id, node in pairs(match) do
        local cname = queries.rethrow_ex.captures[id]
        if cname == "ex_name" then
          ex_node = node
        elseif cname == "body" then
          body_node = node
        end
      end
      if ex_node and body_node then
        local ex_name = node_text(ex_node, source)
        local body_txt = node_text(body_node, source)
        if ex_name ~= "" and body_txt:match("throw%s+" .. vim.pesc(ex_name) .. "%s*;") then
          local sr, sc, er, ec = body_node:range()
          table.insert(
            findings,
            make_finding(
              "CA2200",
              sr,
              sc,
              er,
              ec,
              string.format("Rethrowing '%s' resets stack trace", ex_name),
              "treesitter",
              ex_name,
              lines[sr + 1] or ""
            )
          )
        end
      end
    end
  end

  -- CA1031: empty or broad swallowing catch
  if queries.broad_empty_catch then
    for _, match in queries.broad_empty_catch:iter_matches(root, source, 0, -1) do
      for _, node in pairs(match) do
        local txt = node_text(node, source)
        local body = txt:match("(%b{})%s*$") or ""
        local stripped = body:gsub("//[^\n]*", ""):gsub("/%*.-%*/", ""):gsub("[%s{}]", "")
        if stripped == "" then
          local sr, sc, er, ec = node:range()
          table.insert(
            findings,
            make_finding(
              "CA1031",
              sr,
              sc,
              er,
              ec,
              "Empty catch block swallows exceptions",
              "treesitter",
              "catch",
              lines[sr + 1] or ""
            )
          )
        end
      end
    end
  end

  -- COACH_MUTABLE_STRUCT
  if queries.mutable_struct then
    for _, match in queries.mutable_struct:iter_matches(root, source, 0, -1) do
      local snode, nnode
      for id, node in pairs(match) do
        local cname = queries.mutable_struct.captures[id]
        if cname == "struct_decl" then
          snode = node
        elseif cname == "struct_name" then
          nnode = node
        end
      end
      if snode then
        local stxt = node_text(snode, source)
        local header = stxt:match("^(.-){") or stxt
        if not header:match("%f[%w]readonly%f[%W]") and (stxt:match(";%s*set%s*;") or stxt:match("get;%s*set;")) then
          local sr, sc, er, ec = snode:range()
          local sname = node_text(nnode, source)
          table.insert(
            findings,
            make_finding(
              "COACH_MUTABLE_STRUCT",
              sr,
              sc,
              sr,
              ec,
              string.format("Mutable struct '%s'", sname),
              "treesitter",
              sname,
              lines[sr + 1] or ""
            )
          )
        end
      end
    end
  end

  -- CA1502: method length > 50 lines
  if queries.complex_method then
    for _, match in queries.complex_method:iter_matches(root, source, 0, -1) do
      local mnode, nnode
      for id, node in pairs(match) do
        local cname = queries.complex_method.captures[id]
        if cname == "method" then
          mnode = node
        elseif cname == "method_name" then
          nnode = node
        end
      end
      if mnode then
        local sr, sc, er, ec = mnode:range()
        if (er - sr + 1) > 50 then
          local mname = node_text(nnode, source)
          table.insert(
            findings,
            make_finding(
              "CA1502",
              sr,
              sc,
              sr,
              ec,
              string.format("Method '%s' spans %d lines (>50)", mname, er - sr + 1),
              "treesitter",
              mname,
              lines[sr + 1] or ""
            )
          )
        end
      end
    end
  end

  return findings
end

-- ==================== 3. PURE-LUA PATTERN SCANNER ====================
-- Deterministic fallback when Treesitter c_sharp parser is not installed,
-- and complementary coverage for rules without TS queries (e.g. CA1827, CS0108, IDE1006).

local function strip_comments_and_strings(line)
  local s = line:gsub("//.*$", "")
  s = s:gsub('"(.-)"', '""')
  return s
end

function M.scan_lines(lines)
  local findings = {}
  local in_block_comment = false
  local in_class_name = nil
  local class_implements_disposable = false
  local class_line = 0
  local class_disposable_field_flagged = false

  local in_struct = false
  local struct_readonly = false
  local struct_name = nil
  local struct_line = 0
  local struct_flagged = false
  local struct_brace_depth = 0

  local catch_ex_name = nil
  local catch_brace_depth = 0
  local brace_depth = 0

  local pending_test_attr = false

  for idx, raw_line in ipairs(lines) do
    local lnum = idx - 1
    local line = raw_line

    -- Minimal multi-line block comment handling
    if in_block_comment then
      local close_pos = line:find("*/", 1, true)
      if close_pos then
        in_block_comment = false
        line = line:sub(close_pos + 2)
      else
        line = ""
      end
    end
    line = line:gsub("/%*.-%*/", "")
    local open_pos = line:find("/*", 1, true)
    if open_pos then
      in_block_comment = true
      line = line:sub(1, open_pos - 1)
    end

    local code = strip_comments_and_strings(line)

    -- Track test attributes on preceding lines so IDE1006 skips test names like Method_WhenX_ReturnsY
    if code:match("^%s*%[%s*Fact") or code:match("^%s*%[%s*Theory") or code:match("^%s*%[%s*Test") then
      pending_test_attr = true
    elseif code:match("%S") and not code:match("^%s*%[") then
      -- Reset after evaluating current declaration line below
    end

    -- Class header tracking for CA1001
    local cname, base_list = code:match("%f[%w]class%s+([%w_]+)%s*(.*)")
    if cname then
      in_class_name = cname
      class_line = lnum
      class_implements_disposable = (base_list or ""):find("IDisposable", 1, true) ~= nil
      class_disposable_field_flagged = false
    end

    -- Struct header tracking for COACH_MUTABLE_STRUCT
    local s_prefix, sname = code:match("^(.-)%f[%w]struct%s+([%w_]+)")
    if sname then
      in_struct = true
      struct_readonly = (s_prefix or ""):match("%f[%w]readonly%f[%W]") ~= nil
      struct_name = sname
      struct_line = lnum
      struct_flagged = false
      struct_brace_depth = brace_depth
    end

    -- 1. CA2000: new <DisposableType>(...) without `using` or `return`
    for new_type in code:gmatch("new%s+([%w_]+)%s*%(") do
      if DISPOSABLE_TYPES[new_type] then
        local is_using = code:match("%f[%w]using%s+") ~= nil
        local is_return = code:match("^%s*return%s+") ~= nil
        local is_field_assign = code:match("^%s*_[%w_]+%s*=") ~= nil or code:match("^%s*this%.") ~= nil
        if not is_using and not is_return and not is_field_assign then
          local col = (raw_line:find("new%s+" .. new_type) or 1) - 1
          table.insert(
            findings,
            make_finding(
              "CA2000",
              lnum,
              col,
              lnum,
              #raw_line,
              string.format("Undisposed %s allocation", new_type),
              "pattern",
              new_type,
              raw_line
            )
          )
        end
      end
    end

    -- 2. CA1001: class owns a disposable field without implementing IDisposable
    if in_class_name and not class_implements_disposable and not class_disposable_field_flagged then
      local field_type = code:match("^%s*private%s+readonly%s+([%w_]+)%s+[%w_]+")
        or code:match("^%s*private%s+([%w_]+)%s+_[%w_]+")
      if field_type and DISPOSABLE_TYPES[field_type] then
        class_disposable_field_flagged = true
        table.insert(
          findings,
          make_finding(
            "CA1001",
            class_line,
            0,
            lnum,
            #raw_line,
            string.format("Class '%s' owns disposable field of type %s", in_class_name, field_type),
            "pattern",
            in_class_name,
            raw_line
          )
        )
      end
    end

    -- 3. VSTHRD100: async void (excluding EventArgs event handlers)
    local av_name = code:match("%f[%w]async%s+void%s+([%w_]+)%s*%(")
    if av_name and not code:find("EventArgs", 1, true) then
      local col = (raw_line:find("async") or 1) - 1
      table.insert(
        findings,
        make_finding(
          "VSTHRD100",
          lnum,
          col,
          lnum,
          #raw_line,
          string.format("async void method '%s'", av_name),
          "pattern",
          av_name,
          raw_line
        )
      )
    end

    -- 4. CA1849: .Result / .Wait() / .GetAwaiter().GetResult()
    local sync_member = code:match("%.%(?Result%)?%f[^%w_]")
      and "Result"
      or (code:match("%.Wait%s*%(") and "Wait")
      or (code:match("%.GetAwaiter%(%)%.GetResult%s*%(") and "GetResult")
    if sync_member then
      local col = (raw_line:find("%." .. sync_member) or 1) - 1
      table.insert(
        findings,
        make_finding(
          "CA1849",
          lnum,
          col,
          lnum,
          #raw_line,
          string.format("Sync-over-async blocking via .%s", sync_member),
          "pattern",
          sync_member,
          raw_line
        )
      )
    end

    -- 5. CA2200 & CA1031: catch blocks
    local c_ex = code:match("%f[%w]catch%s*%([^%)]*%s+([%w_]+)%s*%)")
    if c_ex then
      catch_ex_name = c_ex
      catch_brace_depth = brace_depth
    end
    if catch_ex_name and code:match("%f[%w]throw%s+" .. catch_ex_name .. "%s*;") then
      local col = (raw_line:find("throw") or 1) - 1
      table.insert(
        findings,
        make_finding(
          "CA2200",
          lnum,
          col,
          lnum,
          #raw_line,
          string.format("throw %s; resets stack trace", catch_ex_name),
          "pattern",
          catch_ex_name,
          raw_line
        )
      )
    end
    if code:match("%f[%w]catch%s*%(?[^%)]*%)?%s*{%s*}") then
      local col = (raw_line:find("catch") or 1) - 1
      table.insert(
        findings,
        make_finding(
          "CA1031",
          lnum,
          col,
          lnum,
          #raw_line,
          "Empty catch block swallows exceptions",
          "pattern",
          "catch",
          raw_line
        )
      )
    end

    -- 6. COACH_NULL_FORGIVING: postfix `!` suppression (avoid `!=`)
    if code:match("[%w_%)%]]!%s*[%.%;%,%)%[]") then
      local col = (raw_line:find("[%w_%)%]]!") or 1)
      table.insert(
        findings,
        make_finding(
          "COACH_NULL_FORGIVING",
          lnum,
          col,
          lnum,
          #raw_line,
          "Null-forgiving operator (!) silences flow analysis",
          "pattern",
          "!",
          raw_line
        )
      )
    end

    -- 7. CS0108: explicit `new` member hiding on public/protected member
    local vis, mname = code:match("^%s*(public)%s+new%s+[%w_<>,%[%]]+%s+([%w_]+)")
    if not vis then
      vis, mname = code:match("^%s*(protected)%s+new%s+[%w_<>,%[%]]+%s+([%w_]+)")
    end
    if vis and mname then
      local col = (raw_line:find("new") or 1) - 1
      table.insert(
        findings,
        make_finding(
          "CS0108",
          lnum,
          col,
          lnum,
          #raw_line,
          string.format("Member '%s' uses 'new' hiding instead of virtual/override", mname),
          "pattern",
          mname,
          raw_line
        )
      )
    end

    -- 8. COACH_MUTABLE_STRUCT: public setter or mutable field inside non-readonly struct
    if in_struct and not struct_readonly and not struct_flagged then
      if code:match("get%s*;%s*set%s*;") or code:match("^%s*public%s+[%w_<>,]+%s+[%w_]+%s*[;=]") then
        if not code:match("%f[%w]readonly%f[%W]") and not code:match("%f[%w]const%f[%W]") then
          struct_flagged = true
          table.insert(
            findings,
            make_finding(
              "COACH_MUTABLE_STRUCT",
              struct_line,
              0,
              lnum,
              #raw_line,
              string.format("Mutable struct '%s'", struct_name or "struct"),
              "pattern",
              struct_name,
              raw_line
            )
          )
        end
      end
    end

    -- 9. CA1827: .Count() > 0 / == 0 / != 0 / >= 1
    if
      code:match("%.Count%s*%(%s*%)%s*[><=!]+%s*0%f[^%d]")
      or code:match("%.Count%s*%(%s*%)%s*>=%s*1%f[^%d]")
      or code:match("0%s*[<>]=?%s*[%w_%.]+%.Count%s*%(%s*%)")
    then
      local col = (raw_line:find("%.Count") or 1) - 1
      table.insert(
        findings,
        make_finding(
          "CA1827",
          lnum,
          col,
          lnum,
          #raw_line,
          "Use .Any() or .Count property instead of .Count() > 0",
          "pattern",
          "Count()",
          raw_line
        )
      )
    end

    -- 10. IDE1006: public method starting with lowercase (skip test methods)
    if not pending_test_attr then
      local pub_name = code:match("^%s*public%s+[%w_<>,%?%[%]]+%s+([a-z][%w_]*)%s*%(")
      if pub_name and pub_name ~= "class" and pub_name ~= "struct" and pub_name ~= "record" then
        local col = (raw_line:find(pub_name, 1, true) or 1) - 1
        table.insert(
          findings,
          make_finding(
            "IDE1006",
            lnum,
            col,
            lnum,
            #raw_line,
            string.format("Public method '%s' should use PascalCase", pub_name),
            "pattern",
            pub_name,
            raw_line
          )
        )
      end
    end

    if code:match("%S") and not code:match("^%s*%[") then
      pending_test_attr = false
    end

    -- Update brace depth tracking
    local _, opens = code:gsub("{", "")
    local _, closes = code:gsub("}", "")
    brace_depth = math.max(0, brace_depth + opens - closes)
    if catch_ex_name and brace_depth <= catch_brace_depth and closes > 0 then
      catch_ex_name = nil
    end
    if in_struct and brace_depth <= struct_brace_depth and closes > 0 then
      in_struct = false
    end
  end

  return findings
end

-- ==================== HUNK SCOPING & MERGE ====================

function M.get_hunk_ranges(bufnr)
  local ok, gs = pcall(require, "gitsigns")
  if not ok or type(gs.get_hunks) ~= "function" then
    return nil
  end
  local ok_h, hunks = pcall(gs.get_hunks, bufnr)
  if not ok_h or type(hunks) ~= "table" or #hunks == 0 then
    return nil
  end
  local ranges = {}
  for _, h in ipairs(hunks) do
    if h.added and h.added.count and h.added.count > 0 then
      local start_l = math.max(0, (h.added.start or 1) - 1)
      local end_l = start_l + h.added.count - 1
      table.insert(ranges, { start_l = start_l, end_l = end_l })
    end
  end
  return #ranges > 0 and ranges or nil
end

local function in_hunk(lnum, ranges, pad)
  if not ranges then
    return true
  end
  pad = pad or 2
  for _, r in ipairs(ranges) do
    if lnum >= (r.start_l - pad) and lnum <= (r.end_l + pad) then
      return true
    end
  end
  return false
end

local function merge_dedup(lists)
  local out = {}
  local seen = {}
  for _, list in ipairs(lists) do
    for _, f in ipairs(list or {}) do
      local key = f.rule_id .. ":" .. tostring(f.lnum)
      if not seen[key] then
        seen[key] = true
        table.insert(out, f)
      end
    end
  end
  table.sort(out, function(a, b)
    if a.lnum ~= b.lnum then
      return a.lnum < b.lnum
    end
    return a.rule_id < b.rule_id
  end)
  return out
end

-- ==================== PUBLIC API ====================

--- Pure-function scan over C# source text (works offline & headless without plugins).
function M.scan_text(source, opts)
  opts = opts or {}
  if type(source) ~= "string" or source == "" then
    return {}
  end
  local lines = {}
  for line in (source .. "\n"):gmatch("(.-)\n") do
    table.insert(lines, line)
  end

  local ts_findings = {}
  if M.has_treesitter_csharp() and vim.treesitter.get_string_parser then
    local ok_p, parser = pcall(vim.treesitter.get_string_parser, source, "c_sharp")
    if ok_p and parser then
      local ok_t, trees = pcall(parser.parse, parser)
      if ok_t and trees and trees[1] then
        ts_findings = scan_treesitter_root(trees[1]:root(), source, lines)
      end
    end
  end

  local pat_findings = M.scan_lines(lines)
  return merge_dedup({ ts_findings, pat_findings })
end

--- Scan an open Neovim buffer: Roslyn diagnostics + Treesitter/pattern detectors,
--- optionally filtered to modified git hunks.
function M.scan_buffer(bufnr, opts)
  opts = opts or {}
  bufnr = bufnr or 0
  if not (vim and vim.api and vim.api.nvim_buf_is_valid(bufnr)) then
    return {}
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local roslyn_findings = M.scan_roslyn(bufnr, opts.coach_ns)

  local ts_findings = {}
  if M.has_treesitter_csharp() then
    local ok_p, parser = pcall(vim.treesitter.get_parser, bufnr, "c_sharp")
    if ok_p and parser then
      local ok_t, trees = pcall(parser.parse, parser)
      if ok_t and trees and trees[1] then
        ts_findings = scan_treesitter_root(trees[1]:root(), bufnr, lines)
      end
    end
  end

  local pat_findings = M.scan_lines(lines)
  local merged = merge_dedup({ roslyn_findings, ts_findings, pat_findings })

  if opts.hunk_scoped ~= false then
    local ranges = M.get_hunk_ranges(bufnr)
    if ranges then
      local filtered = {}
      for _, f in ipairs(merged) do
        f.in_hunk = in_hunk(f.lnum, ranges, opts.hunk_pad or 2)
        if f.in_hunk then
          table.insert(filtered, f)
        end
      end
      return filtered
    end
  end

  return merged
end

return M
