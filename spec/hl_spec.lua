-- grannos' highlight groups: global and `default`, like every group of the
-- author's plugins, so a user's own `:hi` or a colorscheme wins over them.
local hl = require("grannos.hl")

describe("grannos.hl", function()
  it("defines its groups globally", function()
    hl.setup()
    assert.is_not_nil(vim.api.nvim_get_hl(0, { name = "GrannosNull" }).fg)
  end)

  it("keeps a user's colour over its own", function()
    vim.api.nvim_set_hl(0, "GrannosNull", { fg = 0x123456 })
    hl.setup()
    assert.equals(0x123456, vim.api.nvim_get_hl(0, { name = "GrannosNull" }).fg)
  end)

  it("puts its colours back after a colorscheme clears them", function()
    hl.setup()
    vim.cmd("hi clear")
    vim.api.nvim_exec_autocmds("ColorScheme", {})
    assert.is_not_nil(vim.api.nvim_get_hl(0, { name = "GrannosNull" }).fg)
  end)
end)
