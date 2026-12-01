-- The query log's on-disk entries: how much of a result they keep.
local config = require("grannos.config")
local log    = require("grannos.log")

--- Build `n` single-column rows.
--- @param n integer
--- @return table[]
local function rows(n)
  local out = {}
  for i = 1, n do out[i] = { i } end
  return out
end

describe("grannos.log", function()
  local root

  before_each(function()
    root = vim.fn.tempname()
    log._set_root(root)
    config.setup({ results = { page_size = 5 } })
  end)

  after_each(function()
    log._set_root(nil)
    vim.fn.delete(root, "rf")
  end)

  it("logs at most one results page of rows", function()
    local id = log.add("k", nil, 0, "select 1")
    log.update("k", id, { columns = { "n" }, rows = rows(8), rows_returned = 8, rows_total = 8 })
    local e = log.entries("k")[1]
    assert.same(rows(5), log.load_rows(e))
    assert.equals(5, e.rows_returned)
    assert.equals(8, e.rows_total)
  end)

  it("keeps the matched count of a result already capped by the server", function()
    local id = log.add("k", nil, 0, "select 1")
    log.update("k", id, { columns = { "n" }, rows = rows(8), rows_returned = 8, rows_total = 100 })
    local e = log.entries("k")[1]
    assert.equals(5, e.rows_returned)
    assert.equals(100, e.rows_total)
  end)

  it("logs a result within one page unchanged", function()
    local id = log.add("k", nil, 0, "select 1")
    log.update("k", id, { columns = { "n" }, rows = rows(3), rows_returned = 3, rows_total = 3 })
    local e = log.entries("k")[1]
    assert.same(rows(3), log.load_rows(e))
    assert.equals(3, e.rows_returned)
    assert.equals(3, e.rows_total)
  end)
end)
