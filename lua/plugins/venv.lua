-- In lua/plugins/fix-python-venv.lua
return {
  {
    "linux-cultist/venv-selector.nvim",

    -- Force-enable the plugin
    enabled = true,

    -- Load for python files
    ft = "python",

    -- This is the new, more specific configuration
    opts = {
      finders = {
        Conda = {
          conda_executable = "/opt/homebrew/Caskroom/miniconda/base/bin/conda",
          conda_envs_path = "/opt/homebrew/Caskroom/miniconda/base/envs",
        },
      },
    },
  },
}
