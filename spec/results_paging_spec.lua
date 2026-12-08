-- The results pane's `]` past the rows loaded fetches the next page of the
-- open result from the server (execute.fetch).
local requests = {}
-- Patched onto the loaded client, which the plugin may have required (and
-- results.lua captured) before this spec ran.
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
package.loaded["grannos"] = { get_conn = function() return nil end }

local results = require("grannos.ui.results")
require("grannos.config").setup({ results = { page_size = 2 } })
require("grannos.hl").setup()

--- The results window in this tab.
--- @return integer|nil
local function results_win()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.api.nvim_buf_get_name(b):find("grannos://results", 1, true) then return w end
  end
end

--- The results buffer's lines.
--- @return string[]
local function lines()
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(results_win()), 0, -1, false)
end

--- Run the results buffer's own mapping for `key`, as pressing it would.
--- (Feeding the key would wait on Neovim's default `]q`-style mappings.)
--- @param key string
local function press(key)
  local buf = vim.api.nvim_win_get_buf(results_win())
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    if m.lhs == key then return m.callback() end
  end
  error("no mapping for " .. key)
end

--- Answer the last request with `result`, running its scheduled callback.
--- @param result table
local function answer(result)
  requests[#requests].cb(nil, result)
  vim.wait(100, function() return false end)
end

describe("results paging", function()
  local host

  before_each(function()
    host = vim.api.nvim_get_current_win()
    requests = {}
    results.set_conn_name("srv\0sqlite\0g\0db", "SQLite", nil)
    results.set_query("select n from t", "sql")
    results.show_results({ "n" }, { { 1 }, { 2 } }, 2, nil, 1.0, nil,
      { conn_id = "0", result_id = "r1" })
    vim.api.nvim_set_current_win(results_win())
  end)

  after_each(function()
    vim.api.nvim_set_current_win(host)
    vim.cmd("silent! only")
  end)

  it("labels a result with rows still on the server as open-ended", function()
    assert.matches("rows 1–2 of 2 loaded", lines()[1], 1, true)
    assert.matches("page 1/1+", lines()[1], 1, true)
  end)

  it("] past the loaded rows fetches the next page", function()
    press("]")
    assert.equal(1, #requests)
    assert.equal("execute.fetch", requests[1].method)
    assert.same({ connection_id = "0", result_id = "r1", count = 2 }, requests[1].params)
    answer({ columns = { "n" }, rows = { { 3 } }, has_more = false, rows_total = 3 })
    assert.matches("rows 3–3 of 3", lines()[1], 1, true)
    assert.not_matches("loaded", lines()[1], 1, true)
  end)

  it("] sends no second fetch while one is in flight", function()
    press("]"); press("]")
    assert.equal(1, #requests)
  end)

  it("] once the result is read to the end fetches nothing", function()
    press("]")
    answer({ columns = { "n" }, rows = { { 3 } }, has_more = false, rows_total = 3 })
    press("]")
    assert.equal(1, #requests)
  end)

  it("columns a later page brings are added to the table", function()
    press("]")
    answer({ columns = { "n", "extra" }, rows = { { 3, "x" } }, has_more = true })
    assert.matches("extra", table.concat(lines(), "\n"), 1, true)
    press("[")
    assert.matches("extra", table.concat(lines(), "\n"), 1, true)
  end)

  it("a failed fetch stops paging and keeps the rows loaded", function()
    press("]")
    requests[1].cb("This result is no longer open", nil)
    vim.wait(100, function() return false end)
    assert.matches("2 rows", lines()[1], 1, true)
    assert.not_matches("loaded", lines()[1], 1, true)
  end)
end)
