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

  describe("prune", function()
    local now = os.time({ year = 2026, month = 12, day = 1, hour = 12 })

    --- Write a `size`-byte entry file under `day` with mtime `mtime`.
    --- @param day   string  YYYY-MM-DD
    --- @param name  string  file name, e.g. "a.json"
    --- @param size  integer
    --- @param mtime integer
    --- @return string  the file's path
    local function write(day, name, size, mtime)
      local dir = root .. "/" .. day .. "/conn"
      vim.fn.mkdir(dir, "p")
      local path = dir .. "/" .. name
      local f = assert(io.open(path, "w"))
      f:write(string.rep("x", size))
      f:close()
      vim.uv.fs_utime(path, mtime, mtime)
      return path
    end

    local exists = function(path) return vim.uv.fs_stat(path) ~= nil end

    it("deletes days older than max_age_days", function()
      config.setup({ query_log = { max_age_days = 30 } })
      local old   = write("2026-10-01", "a.json", 10, now)
      local fresh = write("2026-11-20", "b.json", 10, now)
      log.prune(now)
      assert.is_false(exists(old))
      assert.is_false(exists(root .. "/2026-10-01"))
      assert.is_true(exists(fresh))
    end)

    it("deletes the oldest entries until the log fits in max_size_mb", function()
      config.setup({ query_log = { max_size_mb = 1500 / (1024 * 1024) } })
      local a      = write("2026-11-28", "a.json", 1000, now)
      local a_rows = write("2026-11-28", "a.rows.json", 500, now)
      local b      = write("2026-11-29", "b.json", 1000, now - 10)
      local c      = write("2026-11-29", "c.json", 1000, now)
      log.prune(now)
      assert.is_false(exists(a))
      assert.is_false(exists(a_rows))
      assert.is_false(exists(root .. "/2026-11-28"))
      assert.is_false(exists(b))
      assert.is_true(exists(c))
    end)

    it("leaves a log within both limits alone", function()
      config.setup({})
      local a = write("2026-11-28", "a.json", 1000, now)
      log.prune(now)
      assert.is_true(exists(a))
    end)
  end)
end)
