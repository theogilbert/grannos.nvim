# grannos.nvim

A Neovim database client. Communicates with an external server backend over newline-delimited JSON on stdio — see the [protocol spec](docs/protocol.md).

## Requirements

- Neovim 0.10+
- [common.nvim](../common.nvim), the UI library shared by the author's plugins (help floats, tables, the column picker), on the runtimepath
- A server backend implementing the [grannos protocol](docs/protocol.md)

[grannos-py](https://github.com/theogilbert/grannos-py) is a reference server implementation.

## Installation

Install a server backend, then install the plugin with your plugin manager:

**lazy.nvim**
```lua
{
  "you/grannos.nvim",
  config = function()
    require("grannos").setup()
  end,
}
```

Then run `:checkhealth grannos` to verify the install: it checks that the backend
command exists, starts, and answers `capabilities` with a compatible protocol
version, and reports the drivers it offers.

### Example configuration

```lua
-- plugins.lua
require("grannos").setup({
  server_cmd = "grannos --log -v"
})

-- keymaps.lua
local grannos = require("grannos")
vim.keymap.set("n", "<leader>bC", grannos.open_connections, { desc = "Data[b]ase - [c]onnections" })
vim.keymap.set("n", "<leader>ba", grannos.attach, { desc = "Data[b]ase - [a]ttach" })
vim.keymap.set("n", "<leader>bh", function() grannos.open_current_driver_help({ position = "bottom" }) end, { desc = "Data[b]ase [h]elp" })
vim.keymap.set("n", "<leader>bx", grannos.open_explorer, { desc = "Data[b]ase - open e[x]plorer" })
vim.keymap.set({"n", "v"}, "<leader>be", grannos.execute,        { desc = "Data[b]ase - [e]xecute" })
vim.keymap.set("n", "<leader>bA", grannos.cancel_query, { desc = "Data[b]ase - [a]bort current query" })
vim.keymap.set("n", "<leader>bL", grannos.query_log, { desc = "Data[b]ase - view query [L]ogs" })
vim.keymap.set({"n", "v"}, "<leader>bs", grannos.save_query, { desc = "Data[b]ase - [s]ave query" })
vim.keymap.set({"n", "v"}, "<leader>bl", grannos.load_query, { desc = "Data[b]ase - [l]oad query" })
```

## Setup

`setup()` is required. All options have defaults:

```lua
require("grannos").setup({
  -- Command used to launch the server backend.
  -- Default: "grannos" (assumes it is on $PATH).
  server_cmd = "grannos",

  -- Override the path to the connections file.
  -- Default: $XDG_CONFIG_HOME/grannos/connections.json
  --          (~/.config/grannos/connections.json on most systems)
  -- connections_file = vim.fn.expand("~/.config/grannos/connections.json"),

  -- Override the directory where saved queries are stored.
  -- Default: $XDG_DATA_HOME/grannos/queries/
  --          (~/.local/share/grannos/queries/ on most systems)
  -- queries_dir = vim.fn.expand("~/.local/share/grannos/queries"),

  -- Attach a file to the connection named by a `grannos: connection=…`
  -- comment in its first or last 5 lines when it is opened.
  auto_attach = true,

  -- In connected query buffers, highlight (GrannosStatementCursor, Normal's
  -- background with a faint green tint) what `execute` would run from the cursor.
  statement_highlight = true,

  keymaps = {
    -- Describe the symbol (or panel item) under the cursor. In the connections
    -- panel this shows the connection details / error float.
    hover_key = "K",

    -- Show execution info for the query under the cursor, in query buffers.
    query_info_key = "gK",

    -- Reveal the symbol under the cursor in the schema explorer, in query buffers.
    goto_symbol_key = "<C-]>",
  },

  -- Query log retention: the oldest entries are deleted once they are older
  -- than max_age_days or the log outgrows max_size_mb, whichever comes first.
  query_log = {
    max_age_days = 180,
    max_size_mb  = 1024,
  },

  -- Results window appearance.
  results = {
    split     = "below",  -- "below" | "right"
    height    = 15,
    page_size = 500,
    -- Intervals the results pane's `gr` offers for auto-refresh (off by default).
    auto_refresh_intervals = { "5s", "10s", "30s", "1m", "5m", "15m", "30m", "1h" },
  },
})
```

## Workflow

### 1. Manage connections

Open the connections panel with `:DbConnections`. Connections are grouped by driver and persist across sessions in `~/.config/grannos/connections.json`.

| Key | Action |
|-----|--------|
| `<CR>` | Expand/collapse a driver group, or connect to the database under the cursor |
| `b` | Jump to the buffer associated with the connection under the cursor |
| `n` | Create a new connection (guided wizard) |
| `G` | Create a new group |
| `e` | Edit the connection under the cursor |
| `c` | Clone the connection under the cursor |
| `D` | Delete the saved connection under the cursor |
| `d` | Disconnect from the database under the cursor |
| `x` | Open the explorer for the connected database under the cursor |
| `l` | List saved queries for the connection or group under the cursor |
| `K` | Show connection details or error in a float (press `K` again to enter it) |
| `?` | Show driver help |
| `R` | Refresh the panel |
| `q` | Close the panel |
| `g?` | Show keymap reference |

Status indicators next to each connection name:

| Symbol | Meaning |
|--------|---------|
| `✓` | Connected (green) |
| `✗` | Last connection attempt failed (red) — press `K` for details |
| `⠋…` | Connecting (animated spinner) |

### 2. Attach a buffer

From the buffer you want to query:

```
:DbAttach
```

A picker floats over the editor: a search box on top, every saved connection listed below as `group/name (driver)`. Connections already open come first, marked with `●`; the buffer's current one is highlighted. Type to filter, `<Down>`/`<Up>` (or `<C-n>`/`<C-p>`) to move, `<CR>` to select, `<Esc>` to clear the filter then close. Picking an open connection just links the buffer to it; picking a closed one connects (prompting for the password if needed) and then links. `[+ New connection]` at the end opens the new-connection wizard. Once linked, a "Connected to name (driver)" label appears on the right of the window's winbar, followed by the connection's session settings in parentheses when its driver has any. When the backend closes the connection after its idle timeout, the label turns into "Disconnected from name (driver) (idle timeout)" until the next request reconnects it. It replaces any winbar the window had, which comes back when the buffer is unlinked.

To have a query file attach itself when opened, put a directive comment in its first or last 5 lines, using the language's own comment leader:

```sql
-- grannos: connection=analytics/prod
```

The value is the connection's `group/name` (or just `name` when ungrouped, or when no other saved connection shares it). Opening the file starts the backend if needed, connects (prompting for the password if needed) and links the buffer; a connection already open is reused. Set `auto_attach = false` in `setup()` to turn this off.

### 3. Execute queries

Write SQL in the associated buffer and run:

| Command | What it executes |
|---------|-----------------|
| `:DbExecute` | The statement under the cursor (a `;`-terminated SQL statement, a MongoDB command object, a blank-line-separated PromQL or Lucene query), or the current line without a parser |
| `:'<,'>DbExecute` | Visual selection |
| `:%DbExecute` | Whole buffer |

The plugin sets no keymaps on your buffers — add your own as needed, e.g.:

```lua
vim.keymap.set("n", "<leader>e", ":DbExecute<CR>")
vim.keymap.set("x", "<leader>e", ":'<,'>DbExecute<CR>")
```


Results appear in a split window with aligned columns and a row count. For DML queries (`INSERT`, `UPDATE`, `DELETE`) the affected row count is shown instead of a table.

| Key | Action |
|-----|--------|
| `H` / `L` | Scroll left / right one column |
| `c` | Select which columns to display |
| `[` / `]` | Previous / next page |
| `e` | Export the results: pretty, JSON (flattened or structured), CSV or Markdown |
| `R` | Re-run the query that produced the results |
| `gr` | Auto-refresh: re-run the query every X (a listed interval or a custom one like `45s`); off by default. The last result, cursor and page stay on screen while each refresh runs, refreshes skip the query log, and it stops when the pane closes |
| `p` | Open the session parameters for the results' connection (e.g. the time range) |
| `P` | Pin the pane: keep its results and show the next query's result beside it |
| `q` | Close the results window |
| `g?` | Show keymap reference |

**Multiple queries:** if the range holds several statements — SQL separated by `;`, MongoDB command objects one after another — each is sent as a separate request and results are shown as labelled sections (`── Query 1 / 3 ──`, etc.).

### 4. Query log

Run `:DbQueryLog` (or `db.query_log()`) to open a history of all queries executed on the current buffer's connection.

The log opens as a floating four-panel UI:

- **Left top** — live search input (type to filter).
- **Left bottom** — filtered list of past queries, each showing status, time, source line, and a truncated SQL preview.
- **Right top** — full SQL of the highlighted entry.
- **Right bottom** — result of the highlighted entry (rows, row count, or error).

| Key | Action |
|-----|--------|
| (type) | Filter the list in real time |
| `<CR>` (in search) | Move focus to the list |
| `<Esc>` (in search) | Clear the filter, or close if already empty |
| `<CR>` (in list) | Close the log, jump to the source line, and restore the result in the results window |
| `/` | Return to the search input |
| `q` / `<Esc>` (in list) | Close the log |

Each entry keeps at most one results page of rows (`results.page_size`, 500 by default), so restoring a large result shows e.g. `500 returned · 10000 matched`. Entries are deleted oldest first once they pass `query_log.max_age_days` (180) or the log as a whole passes `query_log.max_size_mb` (1024), whichever comes first; pruning runs shortly after startup.

Status indicators in the list:

| Symbol | Meaning |
|--------|---------|
| (none) | Completed successfully |
| `✗` | Error (highlighted in red) |
| `…` | Still running |

### 5. Save queries


Select text in visual mode (or position the cursor on a single line), then run:

```
:'<,'>DbSaveQuery
```

Or from a Lua keymap:

```lua
vim.keymap.set({"n", "v"}, "<leader>bq", db.save_query, { desc = "Data[b]ase - save [q]uery" })
```

A preview of the selected text appears in a floating window. You are then prompted for:

1. **A name** — a short label for the query.
2. **A scope** — where the query should be saved:
   - *Driver* — available for any connection using this driver.
   - *Group* — available for all connections in the current group.
   - *Connection* — specific to the current connection only.

If the current buffer has an associated connection the scope picker lets you choose a level of that connection's hierarchy directly. Otherwise you are walked through picking a driver, group, and connection from your saved connections.

Duplicate names within the same scope are rejected with a warning and you are re-prompted for the name.

Queries are stored as plain files under `~/.local/share/grannos/queries/` and inherit the file extension of the source buffer (e.g. `.sql`, `.cypher`, `.lucene`, `.mongo`, `.esconsole`).

### 6. Load saved queries

From a buffer associated with a connection, run:

```
:DbLoadQueries
```

Or press `l` on a connection or group entry in the connections panel.

A picker (fzf-lua if available, otherwise `vim.ui.select`) lists all queries in scope — connection-specific entries appear first, then group-level, then driver-level. Searching matches both name and content simultaneously.

On `<CR>` the query opens in a new buffer (`grannos://queries/…`) associated with the connection, so `:DbExecute` works immediately. The buffer is editable — a comment at the top reminds you that edits do not update the saved query file. On `<C-d>` the selected query is deleted (with confirmation).

### 7. Explore the schema

Press `e` on a connected database in the connections panel, or run `:DbExplore`.

| Key | Action |
|-----|--------|
| `<CR>` | Expand / collapse a node |
| `zo` / `zc` | Expand / collapse a node (`zc` on a leaf collapses its parent) |
| `K` | Describe the item under the cursor |
| `f` | Find a table, column, collection, metric, … by its dotted name (`public.users.email`), matches offered as you type (fzf-lua if installed), and reveal it, expanding the tree down to it |
| `R` | Refresh the tree, bypassing the server-side schema cache |
| `g?` | Show keymap reference |

The window title bar shows the connection name and driver. A spinner is shown while a node's children are loading.

---

## Commands

| Command | Description |
|---------|-------------|
| `:DbConnections` | Toggle the connections panel |
| `:DbAttach [name]` | Connect to a saved connection by name (or open a picker) |
| `:DbNewConnection` | Open the new-connection wizard |
| `:DbDeleteConnection <name>` | Remove a saved connection |
| `:DbDisconnect [name]` | Disconnect a named connection, or the current buffer's connection |
| `:[range]DbExecute` | Execute SQL (range, selection, or current line) |
| `:[range]DbSaveQuery` | Save the selected/current-line query with a name and scope |
| `:DbLoadQueries` | Open the saved-queries picker for the current buffer's connection |
| `:DbQueryLog` | Open the query log for the current buffer's connection |
| `:DbCancelQuery` | Cancel the running query whose gutter icon is on the cursor line |
| `:DbExplore` | Open the schema explorer |
| `:DbStop` | Kill the backend process |
| `:DbRestart` | Restart the backend process (clears all state) |

---

## Connections file

Connections are stored in `~/.config/grannos/connections.json` (XDG-compliant). The file is created automatically on first save. Passwords are not stored — you are prompted at connect time.

### Write protection

By default, grannos detects write operations (DML and DDL) in SQL and Cypher buffers before executing and prompts for confirmation. The prompt offers three choices:

- **Abort** — cancel the execution
- **Execute** — run this time, keep prompting on future writes
- **Always allow writes** — run and permanently disable the prompt for this connection

The per-connection `allow_writes` flag is stored in `connections.json`. When set to `true`, no prompt is shown. This can be toggled via the edit-connection wizard in the connections panel (planned).

### File format

```json
{
  "grannos": {
    "sqlite": {
      "label": "SQLite",
      "groups": {
        "": {
          "local-sqlite": { "database": "/home/user/data.db" }
        }
      }
    },
    "sqlserver": {
      "label": "SQL Server",
      "groups": {
        "": {
          "prod-mssql": { "host": "db.example.com", "port": 1433, "database": "myapp", "user": "readonly", "allow_writes": true }
        }
      }
    }
  }
}
```

---

## Queries directory

Saved queries live under `~/.local/share/grannos/queries/` (XDG-compliant). The directory is created automatically on first save. Each query is stored as a plain text file whose extension matches the source buffer:

```
~/.local/share/grannos/queries/
  driver/<server>/<driver>/
    <name>.<ext>              ← applies to any connection using this driver
  group/<server>/<driver>/<group>/
    <name>.<ext>              ← applies to all connections in the group
  connection/<server>/<driver>/<group>/<conn>/
    <name>.<ext>              ← specific to one connection
```

Files can be edited or deleted directly from the filesystem.

---

## Lua API

```lua
local db = require("grannos")

-- Configure (call once at startup).
db.setup(opts)

-- Open the connections panel.
db.open_connections()

-- Connect via picker, or directly by name.
db.attach()
db.attach("prod-mssql")

-- Disconnect from a named connection.
db.disconnect("prod-mssql")

-- Execute: mode-aware (visual selection or current line). For Lua keymaps.
db.execute()

-- Execute lines line1..line2 from the current buffer (1-based).
db.execute_range(line1, line2)

-- Open the explorer for a specific connection by name.
db.open_explorer_for("prod-mssql")

-- Kill the backend process and clear all state.
db.stop()

-- Restart the backend process (stop + start, clears all state).
db.restart()

-- Save a query with a name and scope picker.
-- Reads the visual selection when in visual mode, otherwise the current line.
-- The file extension is taken from the current buffer.
db.save_query()

-- Open the saved-queries picker for conn_key, or the current buffer's connection if omitted.
db.load_query()
db.load_query("prod-mssql")

-- Open the query log for conn_key, or the current buffer's connection if omitted.
db.query_log()
db.query_log("prod-mssql")

-- Open the session settings form (e.g. a time range) for the current buffer's
-- connection — from a results pane, the connection its results came from —
-- or for conn_key specifically. The same form as `p` in either pane.
db.open_session_settings()
db.open_session_settings_for("prod-mssql")

-- Cancel the in-flight query whose gutter running icon sits on the cursor line.
-- Warns if the cursor is not over a running query.
db.cancel_query()
```

```lua
local conns = require("grannos.connections")

-- Load the full connections file: returns { server -> { driver -> { label, groups -> { group -> { name -> params } } } } }
conns.load_all()

-- Load connections for a specific server name.
conns.load("grannos")

-- Delete a connection by its internal key.
conns.delete(key)

-- Open the new-connection wizard (caps from ensure_backend_with_caps).
conns.create(caps, function(key, params) ... end)
```
