-- f in the explorer offers every symbol of the connection by its dotted name
-- and reveals the one chosen. Stubs must be installed before the explorer
-- requires them.
local TREE = {
  [""]                       = { { name = "audit", type = "schema", expandable = true },
                                 { name = "public", type = "schema", expandable = true } },
  ["audit"]                  = { { name = "users", type = "table", expandable = true } },
  ["public"]                 = { { name = "orders", type = "table", expandable = true },
                                 { name = "users", type = "table", expandable = true } },
  ["public\0orders"]         = { { name = "columns", type = "group", expandable = true } },
  ["public\0orders\0columns"] = { { name = "total", type = "numeric", expandable = false } },
}

--- The symbols explore.symbols answers with, or an error string.
local SYMBOLS = {}
--- Whether the index was cut short.
local truncated = false
--- How many explore.symbols requests were sent.
local symbol_requests = 0
--- When set, explore.symbols answers are held here instead of sent at once.
local held = nil

package.loaded["grannos.client"] = {
  request = function(method, params, cb)
    if method == "explore.symbols" then
      symbol_requests = symbol_requests + 1
      if held then
        held[#held + 1] = function() cb(nil, { symbols = SYMBOLS, truncated = truncated }) end
      elseif type(SYMBOLS) == "string" then
        cb(SYMBOLS, nil)
      else
        cb(nil, { symbols = SYMBOLS, truncated = truncated })
      end
    else
      cb(nil, { items = TREE[table.concat(params.path or {}, "\0")] or {} })
    end
    return 1
  end,
  cancel = function() end,
  capabilities = function() return { drivers = {} } end,
}

--- What the last picker was offered, and the choice it makes.
local picked = { via = nil, offered = nil, choose = nil }

package.loaded["common.pick"] = {
  select = function(items, opts, cb)
    picked.via = "fzf"
    picked.offered = vim.tbl_map(function(item)
      return table.concat(vim.tbl_map(function(seg) return seg[1] end, opts.format(item)))
    end, items)
    local i = picked.choose and picked.choose(items)
    if i then cb(items[i], i) end
  end,
}

package.loaded["common.prompt"] = {
  open = function(opts, cb)
    picked.via = "prompt"
    picked.offered = vim.tbl_map(function(item) return item.word end, opts.items)
    local text = picked.choose and picked.choose(opts.items)
    if text then cb(text) end
  end,
}

local explorer = require("grannos.ui.explorer")
local notify   = require("grannos.notify")
require("grannos.config").setup({})
require("grannos.hl").setup()

--- Let scheduled renders run.
local function settle() vim.wait(30, function() return false end) end

--- The explorer's visible names, trimmed.
--- @return string[]
local function tree()
  local out = {}
  for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    out[#out + 1] = l:match("[%w%.]+")
  end
  return out
end

--- The name on the cursor line.
--- @return string|nil
local function cursor_name() return vim.api.nvim_get_current_line():match("[%w%.]+") end

--- Press f in the explorer.
local function search()
  vim.api.nvim_feedkeys("f", "x", false)
  settle()
end

--- A symbol entry.
--- @param name string
--- @param kind string
--- @param path string[]
--- @return table
local function sym(name, kind, path) return { name = name, type = kind, path = path } end

--- The busy indicator texts shown in the current buffer.
--- @return string[]
local function busy_texts()
  local ns = vim.api.nvim_get_namespaces().GrannosSymbolBusy
  if not ns then return {} end
  local out = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    for _, chunk in ipairs(mark[4].virt_text or {}) do out[#out + 1] = chunk[1] end
  end
  return out
end

--- Send every held explore.symbols answer.
local function release()
  local answers = held or {}
  held = nil
  for _, answer in ipairs(answers) do answer() end
  settle()
end

describe("explorer f", function()
  local messages

  before_each(function()
    SYMBOLS = {
      sym("audit.users", "table", { "audit", "users" }),
      sym("public.orders", "table", { "public", "orders" }),
      sym("public.users", "table", { "public", "users" }),
      sym("public.orders.total", "column", { "public", "orders", "columns", "total" }),
    }
    truncated, symbol_requests, held = false, 0, nil
    picked = { via = nil, offered = nil, choose = nil }
    package.loaded["fzf-lua"] = {}
    messages = {}
    for _, level in ipairs({ "info", "warn", "error" }) do
      notify[level] = function(msg) messages[#messages + 1] = msg end
    end
    explorer.reset()
    vim.cmd("silent! %bwipeout!")
    vim.cmd("enew")
    vim.api.nvim_buf_set_name(0, "q.sql")
    settle()
    explorer.open("c", "pg", "postgres", "srv\0postgres\0g\0pg", "PostgreSQL")
    settle()
  end)

  after_each(function() package.loaded["fzf-lua"] = nil end)

  it("should offer every symbol by its dotted name and type in fzf", function()
    search()
    assert.equals("fzf", picked.via)
    assert.same({
      "audit.users  table",
      "public.orders  table",
      "public.users  table",
      "public.orders.total  column",
    }, picked.offered)
  end)

  it("should reveal the chosen table and put the cursor on it", function()
    picked.choose = function() return 2 end
    search()
    assert.same({ "audit", "public", "orders", "users" }, tree())
    assert.equals("orders", cursor_name())
  end)

  it("should reveal a chosen column under its table", function()
    picked.choose = function() return 4 end
    search()
    assert.same({ "audit", "public", "orders", "columns", "total", "users" }, tree())
    assert.equals("total", cursor_name())
  end)

  it("should use the prompt menu when fzf-lua is not installed", function()
    package.loaded["fzf-lua"] = nil
    package.preload["fzf-lua"] = function() error("not installed") end
    picked.choose = function() return "PUBLIC.ORDERS" end
    search()
    package.preload["fzf-lua"] = nil
    assert.equals("prompt", picked.via)
    assert.same({ "audit.users", "public.orders", "public.users", "public.orders.total" }, picked.offered)
    assert.equals("orders", cursor_name())
  end)

  it("should report a typed name that matches no symbol", function()
    package.loaded["fzf-lua"] = nil
    package.preload["fzf-lua"] = function() error("not installed") end
    picked.choose = function() return "nope" end
    search()
    package.preload["fzf-lua"] = nil
    assert.same({ 'no "nope" found' }, messages)
  end)

  it("should list the symbols once until the tree is refreshed", function()
    search()
    search()
    assert.equals(1, symbol_requests)
    vim.api.nvim_feedkeys("R", "x", false)
    settle()
    search()
    assert.equals(2, symbol_requests)
  end)

  it("should list the symbols again after r refreshes a node", function()
    search()
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_feedkeys("r", "x", false)
    settle()
    search()
    assert.equals(2, symbol_requests)
  end)

  it("should show a busy indicator while the symbols are listed", function()
    held = {}
    search()
    assert.is_nil(picked.via)
    local texts = busy_texts()
    assert.equals(1, #texts)
    assert.truthy(texts[1]:find("listing symbols", 1, true))
    release()
    assert.same({}, busy_texts())
    assert.equals("fzf", picked.via)
  end)

  it("should ignore f pressed again while the symbols are listed", function()
    held = {}
    search()
    search()
    assert.equals(1, symbol_requests)
    release()
  end)

  it("should not keep symbols listed before a refresh", function()
    held = {}
    search()
    vim.api.nvim_feedkeys("R", "x", false)
    settle()
    release()
    assert.equals("fzf", picked.via)
    search()
    assert.equals(2, symbol_requests)
  end)

  it("should report the error when the listing fails", function()
    SYMBOLS = "listing failed"
    search()
    assert.same({ "listing failed" }, messages)
    assert.is_nil(picked.via)
  end)

  it("should say there is nothing to search when the listing is empty", function()
    SYMBOLS = {}
    search()
    assert.same({ "nothing to search on this connection" }, messages)
    assert.is_nil(picked.via)
  end)

  it("should warn when the listing was cut short", function()
    truncated = true
    search()
    assert.same({ "too many symbols to list them all: some are left out" }, messages)
    assert.equals("fzf", picked.via)
  end)
end)
