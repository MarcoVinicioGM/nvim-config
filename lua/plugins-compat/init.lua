-- plugins-compat/init.lua
-- Compatibility lazy.nvim spec for Neovim 0.10.4 <= version < 0.11.3.
-- Does NOT import LazyVim, nvim-treesitter, nvim-lspconfig, easy-dotnet.nvim,
-- or any external plugin with unverified 0.10.4 compatibility.
-- Reuses the authoritative local coach spec from plugins/coach.lua so there is
-- one source of truth and zero network downloads.

local coach_specs = require("plugins.coach")
local specs = {}

for _, spec in ipairs(coach_specs) do
  -- Include only local directory specs (zero external plugin references).
  if type(spec) == "table" and spec.dir ~= nil then
    table.insert(specs, spec)
  end
end

return specs
