local M = {}

-- Gemini pricing per 1M tokens (current as of Dec 2024)
local PRICING = {
	-- Gemini 2.5 models
	["gemini-2.5-pro"] = { input = 3.50, output = 17.50 },
	["gemini-2.5-flash"] = { input = 0.35, output = 1.75 },
	["gemini-2.5-flash-lite"] = { input = 0.075, output = 0.30 },
	-- Gemini 3.x models
	["gemini-3-flash"] = { input = 0.50, output = 3.00 },
	["gemini-3-flash-preview"] = { input = 0.50, output = 3.00 },
	["gemini-3-pro"] = { input = 1.25, output = 10.00 },
	["gemini-3-pro-preview"] = { input = 1.25, output = 10.00 },
	-- Legacy models
	["gemini-1.5-flash"] = { input = 0.075, output = 0.30 },
	["gemini-1.5-pro"] = { input = 1.25, output = 5.00 },
}

-- Fallback pricing for unknown models
local DEFAULT_PRICING = { input = 1.25, output = 5.00 }

-- Session tracking
M.session_stats = {
	total_calls = 0,
	total_tokens = 0,
	total_cost = 0,
	by_model = {},
}

-- Log file path
local log_file = vim.fn.stdpath("data") .. "/gemini-usage.log"

-- Helper to extract base model name (handles preview/experimental variants)
local function get_base_model(model_name)
	-- Try exact match first
	if PRICING[model_name] then
		return model_name
	end

	-- Try to match base model pattern
	for base_model, _ in pairs(PRICING) do
		if model_name:match(base_model) then
			return base_model
		end
	end

	return nil
end

-- Calculate cost based on token usage and model
local function calculate_cost(model, prompt_tokens, output_tokens)
	local base_model = get_base_model(model)
	local pricing = PRICING[base_model] or DEFAULT_PRICING

	local input_cost = (prompt_tokens / 1000000) * pricing.input
	local output_cost = (output_tokens / 1000000) * pricing.output
	local total_cost = input_cost + output_cost

	return total_cost, input_cost, output_cost
end

-- Log usage to file
local function log_usage(data)
	local timestamp = os.date("%Y-%m-%d %H:%M:%S")
	local log_entry = string.format(
		"[%s] Model: %s | Prompt: %d | Output: %d | Total: %d | Cost: $%.6f | Operation: %s\n",
		timestamp,
		data.model,
		data.prompt_tokens,
		data.output_tokens,
		data.total_tokens,
		data.cost,
		data.operation or "unknown"
	)

	local file = io.open(log_file, "a")
	if file then
		file:write(log_entry)
		file:close()
	end
end

-- Update session statistics
local function update_stats(model, tokens, cost)
	M.session_stats.total_calls = M.session_stats.total_calls + 1
	M.session_stats.total_tokens = M.session_stats.total_tokens + tokens
	M.session_stats.total_cost = M.session_stats.total_cost + cost

	if not M.session_stats.by_model[model] then
		M.session_stats.by_model[model] = { calls = 0, tokens = 0, cost = 0 }
	end

	M.session_stats.by_model[model].calls = M.session_stats.by_model[model].calls + 1
	M.session_stats.by_model[model].tokens = M.session_stats.by_model[model].tokens + tokens
	M.session_stats.by_model[model].cost = M.session_stats.by_model[model].cost + cost
end

-- Main function to make tracked Gemini API call
function M.call_gemini(opts)
	local api_key = os.getenv("API_KEY")
	if not api_key then
		vim.notify("API_KEY not set", vim.log.levels.ERROR)
		return
	end

	local model = opts.model or "gemini-1.5-flash"
	local prompt = opts.prompt
	local operation = opts.operation or "unknown"
	local callback = opts.callback
	local generation_config = opts.generation_config
	local tools = opts.tools
	local show_notification = opts.show_notification ~= false -- default true

	if not prompt then
		vim.notify("Prompt is required", vim.log.levels.ERROR)
		return
	end

	local url = string.format(
		"https://generativelanguage.googleapis.com/v1beta/models/%s:generateContent?key=%s",
		model,
		api_key
	)

	local body = {
		contents = { { parts = { { text = prompt } } } },
	}

	if generation_config then
		body.generationConfig = generation_config
	end

	if tools then
		body.tools = tools
	end

	require("plenary.curl").post(url, {
		body = vim.fn.json_encode(body),
		headers = { ["Content-Type"] = "application/json" },
		callback = vim.schedule_wrap(function(response)
			if response.status ~= 200 then
				vim.notify(
					string.format("Gemini API error: %d - %s", response.status, response.body),
					vim.log.levels.ERROR
				)
				if callback then
					callback(nil, response.body)
				end
				return
			end

			local ok, data = pcall(vim.fn.json_decode, response.body)
			if not ok or not data then
				vim.notify("Failed to parse Gemini response", vim.log.levels.ERROR)
				if callback then
					callback(nil, "Parse error")
				end
				return
			end

			-- Extract token usage
			local usage = data.usageMetadata or {}
			local prompt_tokens = usage.promptTokenCount or 0
			local output_tokens = usage.candidatesTokenCount or 0
			local total_tokens = usage.totalTokenCount or (prompt_tokens + output_tokens)

			-- Calculate cost
			local cost, input_cost, output_cost = calculate_cost(model, prompt_tokens, output_tokens)

			-- Update statistics
			update_stats(model, total_tokens, cost)

			-- Log to file
			log_usage({
				model = model,
				prompt_tokens = prompt_tokens,
				output_tokens = output_tokens,
				total_tokens = total_tokens,
				cost = cost,
				operation = operation,
			})

			-- Show notification
			if show_notification then
				local notification = string.format(
					"📊 %s\n💰 Cost: $%.6f\n🔢 Tokens: %d (in: %d, out: %d)\n💵 Session: $%.4f (%d calls)",
					operation,
					cost,
					total_tokens,
					prompt_tokens,
					output_tokens,
					M.session_stats.total_cost,
					M.session_stats.total_calls
				)
				vim.notify(notification, vim.log.levels.INFO, { title = "Gemini Tracker", timeout = 5000 })
			end

			-- Call the original callback with response data
			if callback then
				callback(data, nil, {
					prompt_tokens = prompt_tokens,
					output_tokens = output_tokens,
					total_tokens = total_tokens,
					cost = cost,
					input_cost = input_cost,
					output_cost = output_cost,
				})
			end
		end),
	})
end

-- View session statistics
function M.show_stats()
	local lines = { "=== Gemini Usage Statistics ===" }
	table.insert(lines, "")
	table.insert(
		lines,
		string.format(
			"Total: %d calls | %d tokens | $%.4f",
			M.session_stats.total_calls,
			M.session_stats.total_tokens,
			M.session_stats.total_cost
		)
	)
	table.insert(lines, "")
	table.insert(lines, "By Model:")

	for model, stats in pairs(M.session_stats.by_model) do
		table.insert(
			lines,
			string.format("  %s: %d calls | %d tokens | $%.4f", model, stats.calls, stats.tokens, stats.cost)
		)
	end

	table.insert(lines, "")
	table.insert(lines, string.format("Log file: %s", log_file))

	vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "Gemini Stats" })
end

-- Reset session statistics
function M.reset_stats()
	M.session_stats = {
		total_calls = 0,
		total_tokens = 0,
		total_cost = 0,
		by_model = {},
	}
	vim.notify("Session statistics reset", vim.log.levels.INFO)
end

-- View log file
function M.view_log()
	vim.cmd("split " .. log_file)
end

return M
