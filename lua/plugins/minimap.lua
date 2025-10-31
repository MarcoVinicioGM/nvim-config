-- plugins/minimap.lua
return {
  "wfxr/minimap.vim",
  build = "cargo install --locked code-minimap",
  cmd = { "Minimap", "MinimapClose", "MinimapToggle", "MinimapRefresh", "MinimapUpdateHighlight" },
  keys = {
    { "<leader>mm", "<cmd>MinimapToggle<cr>", desc = "Toggle Minimap" },
  },
}
