-- f in the explorer searches the connection by name and reveals the match.
-- Stubs must be installed before the explorer requires them.
local TREE = {
  [""]           = { { name = "audit", type = "schema", expandable = true },
                     { name = "public", type = "schema", expandable = true } },
  ["audit"]      = { { name = "users", type = "table", expandable = true } },
  ["public"]     = { { name = "orders", type = "table", expandable = true },
                     { name = "users", type = "table", expandable = true } },
}

--- explore.find answers, keyed by "type\0name".
local FINDS = {}
--- explore.find requests received, in order.
local finds = {}
--- The driver's advertised search types.
local search_types = { "table" }

package.loaded["grannos.client"] = {
  request = function(method, params, cb)
    if method == "explore.find" then
      finds[#finds + 1] = params
      local answer = FINDS[params.type .. "\0" .. params.name]
      if type(answer) == "string" then cb(answer, nil) else cb(nil, { paths = answer or {} }) end
    else
      cb(nil, { items = TREE[table.concat(params.path or {}, "\0")] or {} })
    end
    return 1
  end,
  cancel = function() end,
  capabilities = function()
    return { drivers = { { driver = "postgres", label = "PostgreSQL", search_types = search_types } } }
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

--- Press f in the explorer and answer the prompt with `name`.
--- @param name string
local function search(name)
  local input = vim.ui.input
  vim.ui.input = function(_, on_confirm) on_confirm(name) end
  vim.api.nvim_feedkeys("f", "x", false)
  vim.ui.input = input
  settle()
end

describe("explorer f", function()
  local select, messages

  before_each(function()
    FINDS, finds, search_types = {}, {}, { "table" }
    select = vim.ui.select
    messages = {}
    notify.info  = function(msg) messages[#messages + 1] = msg end
    notify.error = function(msg) messages[#messages + 1] = msg end
    explorer.reset()
    vim.cmd("silent! %bwipeout!")
    vim.cmd("enew")
    vim.api.nvim_buf_set_name(0, "q.sql")
    settle()
    explorer.open("c", "pg", "postgres", "srv\0postgres\0g\0pg", "PostgreSQL")
    settle()
  end)

  after_each(function() vim.ui.select = select end)

  it("should reveal the only match and put the cursor on it", function()
    FINDS["table\0orders"] = { { "public", "orders" } }
    search("orders")
    assert.same({ "audit", "public", "orders", "users" }, tree())
    assert.equals("orders", vim.api.nvim_get_current_line():match("[%w%.]+"))
  end)

  it("should send one unscoped find per search type", function()
    search_types = { "collection", "gridfs_bucket" }
    search("orders")
    assert.same({ "collection", "gridfs_bucket" }, vim.tbl_map(function(p) return p.type end, finds))
    assert.same({}, finds[1].scope)
    assert.equals("orders", finds[1].name)
  end)

  it("should ask which match to reveal when several match", function()
    FINDS["table\0users"] = { { "public", "users" }, { "audit", "users" } }
    local offered
    vim.ui.select = function(items, opts, on_choice)
      offered = vim.tbl_map(opts.format_item, items)
      on_choice(items[2])
    end
    search("users")
    assert.same({ "audit.users", "public.users" }, offered)
    assert.equals("users", vim.api.nvim_get_current_line():match("[%w%.]+"))
    assert.same({ "audit", "public", "orders", "users" }, tree())
  end)

  it("should list a path found by two search types once", function()
    search_types = { "table", "view" }
    FINDS["table\0orders"] = { { "public", "orders" } }
    FINDS["view\0orders"]  = { { "public", "orders" } }
    vim.ui.select = function() error("should not ask") end
    search("orders")
    assert.equals("orders", vim.api.nvim_get_current_line():match("[%w%.]+"))
  end)

  it("should report a name that matches nothing", function()
    search("nope")
    assert.same({ 'no "nope" found' }, messages)
  end)

  it("should report the error when every search fails", function()
    FINDS["table\0orders"] = "search too broad"
    search("orders")
    assert.same({ "search too broad" }, messages)
  end)

  it("should do nothing when the prompt is left empty", function()
    search("  ")
    assert.same({}, finds)
  end)

  it("should say searching is unsupported when the driver offers no types", function()
    search_types = {}
    search("orders")
    assert.same({}, finds)
    assert.same({ "searching is not supported for PostgreSQL" }, messages)
  end)
end)
