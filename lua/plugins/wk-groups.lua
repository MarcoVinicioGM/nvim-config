return {
  -- Named groups so the <leader> menu collapses into categories instead of
  -- a flat wall of mappings.
  {
    "folke/which-key.nvim",
    opts = {
      spec = {
        { "<leader>a", group = "AI" },
        { "<leader>m", group = "Mentor / Coach" },
        { "<leader>c", group = "C#" },
        { "<leader>h", group = "Harpoon" },
        { "<leader>v", group = "View/Buffer" },
        { "<leader>t", group = "Tests" },
        { "<leader>o", group = "Tasks" },
        { "<leader>R", group = "HTTP" },
        { "<leader>D", group = "Database" },
      },
    },
  },
}
