-- The executor asks for one results page at a time, and lets go of the rows
-- a batch statement leaves on the server.
local requests = {}
-- Patched onto the loaded client, which the plugin may have required (and
-- the executor captured) before this spec ran.
local client = require("grannos.client")
--- Record a request instead of sending it.
--- @param method string
--- @param params table
--- @param cb     fun(err: string|nil, result: table|nil)
--- @return integer
client.request = function(method, params, cb)
  table.insert(requests, { method = method, params = params, cb = cb })
  return #requests
end
package.loaded["grannos.connections"] = { get = function() return { allow_writes = true } end }
package.loaded["grannos.log"] = { add = function() return "log" end, update = function() end }
local shown = {}
-- The results functions the executor hands rows to, recorded rather than drawn.
local results = require("grannos.ui.results")
for _, name in ipairs({ "show_results", "append_batch_result" }) do
  results[name] = function(...) table.insert(shown, { name = name, args = { ... } }) end
end

require("grannos.config").setup({ results = { page_size = 7 } })
local executor = require("grannos.executor")
require("grannos.ui.gutter").setup()
require("grannos.hl").setup()

local CONN = { conn_id = 1, key = "srv\0sqlite\0g\0db", driver_label = "SQLite" }

--- Settle every vim.schedule callback queued so far.
local function settle()
  vim.wait(50, function() return false end)
end

--- The first call to the results function `name`, if any.
--- @param name string
--- @return table|nil
local function call_of(name)
  for _, c in ipairs(shown) do if c.name == name then return c end end
end

describe("executor paging", function()
  local bufnr

  after_each(function()
    vim.cmd("silent! only")
  end)

  before_each(function()
    requests, shown = {}, {}
    bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(bufnr)
    vim.bo[bufnr].filetype = "sql"
  end)

  it("sends the results page size with execute", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "select 1" })
    executor.run(CONN, "select 1", bufnr, 0)
    assert.equal("execute", requests[1].method)
    assert.equal(7, requests[1].params.page_size)
  end)

  it("passes an open result to the results pane", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "select 1" })
    executor.run(CONN, "select 1", bufnr, 0)
    requests[1].cb(nil, { columns = { "n" }, rows = { { 1 } }, has_more = true, result_id = "r1" })
    settle()
    local c = call_of("show_results")
    assert.is_not_nil(c)
    assert.same({ conn_id = 1, result_id = "r1" }, c.args[7])
  end)

  it("closes the open result of a batch statement", function()
    local lines = { "select 1;", "select 2;" }
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    executor.run(CONN, table.concat(lines, "\n"), bufnr, 0)
    requests[1].cb(nil, { columns = { "n" }, rows = { { 1 } }, has_more = true, result_id = "r1" })
    settle()
    assert.equal("execute.close", requests[2].method)
    assert.same({ connection_id = 1, result_id = "r1" }, requests[2].params)
    assert.is_true(call_of("append_batch_result").args[10])
  end)
end)
