-- The question asked before a query that writes: one key per answer in a
-- common.confirm float, Abort first.
local requests = 0
package.loaded["grannos.client"] = {
  request = function() requests = requests + 1 return requests end,
  cancel = function() end,
}
local allowed = {}
package.loaded["grannos.connections"] = {
  get = function(key) return { allow_writes = allowed[key] } end,
  set_allow_writes = function(key) allowed[key] = true end,
}
package.loaded["grannos.log"] = { add = function() return "log" end, update = function() end }
package.loaded["grannos.ui.results"] = setmetatable({}, { __index = function() return function() end end })

require("grannos.config").setup({})
local executor = require("grannos.executor")
require("grannos.ui.gutter").setup()
local confirm  = require("common.confirm")

local CONN = { conn_id = 1, key = "srv\0sqlite\0g\0db", driver_label = "SQLite" }

local function settle()
  vim.wait(50, function() return false end)
end

local function press(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "x", false)
  settle()
end

describe("executor write confirmation", function()
  local bufnr, refused

  before_each(function()
    requests, allowed, refused = 0, {}, 0
    bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "delete from t;" })
    vim.bo[bufnr].filetype = "sql"
  end)

  after_each(function()
    if confirm.win then confirm.cancel() end
    settle()
  end)

  local function run()
    executor.run(CONN, "delete from t;", bufnr, 0, { on_refused = function() refused = refused + 1 end })
  end

  it("asks in a common.confirm float before running a write", function()
    run()
    assert.truthy(confirm.win)
    assert.equals(0, requests)
  end)

  it("enter aborts the write", function()
    run()
    press("<CR>")
    assert.equals(0, requests)
    assert.equals(1, refused)
  end)

  it("e runs the write once without allowing writes", function()
    run()
    press("e")
    assert.equals(1, requests)
    assert.is_nil(allowed[CONN.key])
  end)

  it("w runs the write and allows writes on the connection", function()
    run()
    press("w")
    assert.equals(1, requests)
    assert.is_true(allowed[CONN.key])
    run()
    assert.is_nil(confirm.win)
    assert.equals(2, requests)
  end)

  it("escape aborts the write", function()
    run()
    press("<Esc>")
    assert.equals(0, requests)
    assert.equals(1, refused)
  end)
end)
