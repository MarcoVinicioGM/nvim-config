-- lua/plugins/project.lua
return {
  "ahmedkhalf/project.nvim",
  config = function()
    require("project_nvim").setup({
      -- Detection methods for projects
      detection_methods = { "pattern", "lsp" },
      -- Patterns to identify project root
      patterns = { ".git", "_darcs", ".hg", ".bzr", ".svn", "pom.xml", "build.gradle" },
      -- Add a manual list of projects, if needed
      -- projects = {
      --   ["~/projects/my-java-project"] = {},
      -- },
    })

    -- Optional: Integrate with Telescope for easy project switching
    local tele_status_ok, telescope = pcall(require, "telescope")
    if tele_status_ok then
      telescope.load_extension("projects")
    end
  end,
}
