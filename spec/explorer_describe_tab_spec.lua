-- A describe from the explorer opens its float in the explorer's tab, even
-- when the answer lands after the user moved to another tab.
-- Stubs must be installed before the explorer requires them.
local TREE = {
  [""]       = { { name = "public", type = "schema", expandable = true } },
  ["public"] = { { name = "orders", type = "table", expandable = true } },
}

--- The pending explore.describe callback, answered by the test.
local describe_cb

package.loaded["grannos.client"] = {
  request = function(method, params, cb)
    if method == "explore.describe" then
      describe_cb = cb
    else
      cb(nil, { items = TREE[table.concat(params.path or {}, "\0")] or {} })
    end
    return 1
  end,
  cancel = function() end,
  capabilities = function() return { drivers = {} } end,
}

local explorer = require("grannos.ui.explorer")
require("grannos.config").setup({})
require("grannos.hl").setup()

--- Let scheduled callbacks run.
local function settle() vim.wait(30, function() return false end) end

--- Number of floating windows in `tab`.
--- @param tab integer
--- @return integer
local function floats_in(tab)
  local n = 0
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then n = n + 1 end
  end
  return n
end

local DETAILS = {
  details = { type = "entity", name = "orders", properties = {}, references = {}, referenced_by = {} },
}

describe("explorer describe float", function()
  local explorer_tab

  before_each(function()
    describe_cb = nil
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then vim.api.nvim_win_close(w, true) end
    end
    explorer.reset()
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! %bwipeout!")
    vim.cmd("enew")
    vim.api.nvim_buf_set_name(0, "q.sql")
    settle()
    explorer.open("c", "pg", "postgres", "srv\0postgres\0g\0pg", "PostgreSQL")
    settle()
    explorer_tab = vim.api.nvim_get_current_tabpage()
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_feedkeys("K", "x", false)
    settle()
  end)

  it("should open in the current tab when the explorer is there", function()
    describe_cb(nil, DETAILS)
    settle()
    assert.equals(1, floats_in(explorer_tab))
  end)

  it("should wait for the explorer's tab when the user moved to another", function()
    vim.cmd("tabnew")
    local other = vim.api.nvim_get_current_tabpage()
    describe_cb(nil, DETAILS)
    settle()
    assert.equals(0, floats_in(other))
    assert.equals(0, floats_in(explorer_tab))

    vim.api.nvim_set_current_tabpage(explorer_tab)
    settle()
    assert.equals(1, floats_in(explorer_tab))
    assert.equals(0, floats_in(other))
  end)

  it("should drop the float when the explorer is closed before returning", function()
    local explorer_win = vim.api.nvim_get_current_win()
    vim.cmd("tabnew")
    describe_cb(nil, DETAILS)
    settle()
    vim.api.nvim_win_close(explorer_win, true)
    vim.api.nvim_set_current_tabpage(explorer_tab)
    settle()
    assert.equals(0, floats_in(explorer_tab))
  end)
end)
