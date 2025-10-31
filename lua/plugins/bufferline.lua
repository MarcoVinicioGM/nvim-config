-- plugins/bufferline.lua
return {
  "akinsho/bufferline.nvim",
  dependencies = "nvim-tree/nvim-web-devicons",
  opts = {
    options = {
      mode = "buffers",
      diagnostics = "nvim_lsp",
      separator_style = "thin",
      show_buffer_close_icons = true,
      show_close_icon = true,
    },
  },
}
