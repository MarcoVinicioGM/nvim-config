-- Consumes preserved Mentor key rows from `lua/coach/keymaps.lua` (single source of truth;
-- zero double registration with Coach bindings).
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
    keys = mentor_keys(),
  },
}
