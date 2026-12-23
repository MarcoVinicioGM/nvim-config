-- Consumes preserved Mentor key rows from `lua/coach/keymaps.lua` (single source of truth;
-- zero double registration with Coach bindings).
-- Local deterministic retrieval only on request: zero startup indexing, zero timers,
-- zero default generation or AI fallback.
local function mentor_keys()
  local ok, km = pcall(require, "coach.keymaps")
  if ok and type(km.lazy_keys) == "function" then
    return km.lazy_keys("mentor")
  end
  return {}
end

return {
  {
    "mentor-rag",
    dir = vim.fn.stdpath("config") .. "/lua",
    name = "mentor-rag",
    dependencies = { "nvim-lua/plenary.nvim" },
    cmd = { "MentorIndex" },
    keys = mentor_keys(),
    opts = {
      -- Bounded on-request local index inside stdpath("data"); manifest lives in textbook_dir.
      card_top_k = 1,
    },
    config = function(_, opts)
      local ok, mentor = pcall(require, "mentor-rag")
      if ok and type(mentor.set_config) == "function" and type(opts) == "table" then
        mentor.set_config(opts)
      end
      vim.api.nvim_create_user_command("MentorIndex", function()
        local m = require("mentor-rag")
        local idx, err = m.index_textbooks()
        if not idx and err ~= "missing_books" then
          vim.notify("MentorIndex: " .. tostring(err), vim.log.levels.WARN, { title = "Mentor" })
        end
      end, { desc = "Rebuild Mentor local textbook TF-IDF index" })
    end,
  },
}
