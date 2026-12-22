-- Named groups so the <leader> menu collapses into categories instead of
-- a flat wall of mappings. Group metadata is pulled from `coach.keymaps`
-- (group headers only — zero duplicate mapping owners).
local function group_specs()
  local ok, km = pcall(require, "coach.keymaps")
  if ok and type(km.wk_specs) == "function" then
    return km.wk_specs()
  end
  return {
    { "<leader>a", group = "AI" },
    { "<leader>m", group = "Mentor / Coach" },
    { "<leader>c", group = "C#" },
    { "<leader>h", group = "Harpoon" },
    { "<leader>v", group = "View/Buffer" },
    { "<leader>t", group = "Tests" },
    { "<leader>o", group = "Tasks" },
    { "<leader>R", group = "HTTP" },
    { "<leader>D", group = "Database" },
  }
end

return {
  {
    "folke/which-key.nvim",
    opts = {
      spec = group_specs(),
    },
  },
}
