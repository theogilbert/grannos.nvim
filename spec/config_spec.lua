-- setup(): the user's table over the defaults, through common.config.
local config = require("grannos.config")

describe("grannos.config.setup", function()
  it("replaces a list whole", function()
    config.setup({ results = { auto_refresh_intervals = { "1m" } } })
    assert.same({ "1m" }, config.options.results.auto_refresh_intervals)
  end)

  it("warns about a misspelt option and leaves it out", function()
    local warned = {}
    local notify = vim.notify
    vim.notify = function(msg) table.insert(warned, msg) end
    config.setup({ results = { heigth = 3 } })
    vim.notify = notify
    assert.same({ "grannos: unknown option 'results.heigth'" }, warned)
    assert.is_nil(config.options.results.heigth)
  end)

  it("takes a path option, and fills it in when not given", function()
    config.setup({ queries_dir = "/tmp/q" })
    assert.equals("/tmp/q", config.options.queries_dir)
    assert.is_truthy(config.options.connections_file:find("connections.json", 1, true))
  end)

  it("leaves the defaults as they were", function()
    config.setup({ server_cmd = "other" })
    assert.equals("grannos", config.defaults.server_cmd)
  end)
end)
