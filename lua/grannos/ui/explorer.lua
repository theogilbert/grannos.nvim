-- Tree-style DB explorer in a sidebar buffer.
-- Navigation: <CR> expands/collapses nodes, zo/zc expand/collapse; hover_key (default K) describes the item under cursor;
-- f finds a node by name and reveals it.
local M = {}

local Buffer         = require("grannos.buffer")
local client         = require("grannos.client")
local config         = require("grannos.config")
local content_buffer = require("grannos.ui.content_buffer")
local pane           = require("grannos.ui.detail_pane")
local results        = require("grannos.ui.results")
local window         = require("grannos.ui.window")
local Spinner        = require("grannos.ui.spinner")
local notify = require("grannos.notify")
local symbol_busy = require("grannos.ui.symbol_busy")

local BUFNAME = "grannos://explorer"

--- Group-path explore.describe results (e.g. an entity's indexes) come back
--- as a bare JSON array rather than a wrapper object.
--- @param v any
--- @return boolean
local function is_array(v)
  if type(v) ~= "table" then return false end
  if vim.islist then return vim.islist(v) end
  return vim.tbl_islist(v)
end

local EXPLORER_NS = vim.api.nvim_create_namespace("GrannosExplorer")

local EXPLORER_HL = {
  database       = "GrannosExplorerDatabase",
  schema         = "GrannosExplorerSchema",
  table          = "GrannosExplorerTable",
  ["base table"] = "GrannosExplorerTable",
  view           = "GrannosExplorerView",
  collection     = "GrannosExplorerCollection",
  index          = "GrannosExplorerIndex",
  constraint     = "GrannosExplorerConstraint",
  group          = "GrannosExplorerGroup",
  document       = "GrannosExplorerDocument",
  bucket         = "GrannosExplorerDatabase",
  prefix         = "GrannosExplorerSchema",
  object         = "GrannosExplorerDocument",
  gridfs_bucket  = "GrannosExplorerCollection",
}

local TYPE_ICONS = {
  database       = "󰆼 ",
  schema         = "󱁳 ",
  table          = "󰓫 ",
  ["base table"] = "󰓫 ",
  view           = "󰈈 ",
  collection     = "󱃗 ",
  index          = "󰒻 ",
  alias          = "󰌷 ",
  constraint     = "󰌾 ",
  document       = "󰈙 ",
  bucket         = "󰆼 ",
  prefix         = "󱁳 ",
  object         = "󰈙 ",
  gridfs_bucket  = "󱃗 ",
}
local GROUP_ICON = { closed = " ", open = " " }
local FIELD_ICON = "󰠵 "

--- Return the icon glyph for `node`, based on its type and expansion state.
--- @param node ExplorerNode
--- @return string
local function node_icon(node)
  if node.type == "group" then
    return node.expanded and GROUP_ICON.open or GROUP_ICON.closed
  end
  return TYPE_ICONS[node.type] or FIELD_ICON
end

--- One explorer sidebar. Each is bound to the window it was opened from (its
--- host) and sits directly to the left of it, so every window can browse its
--- own connection independently.
--- @class ExplorerState
--- @field id                integer          distinguishes this explorer's buffer name
--- @field buffer            table|nil        Buffer instance, nil until first open
--- @field host_win          integer          window the sidebar was opened from
--- @field host_buf          integer|nil      buffer that window showed when the sidebar was last opened
--- @field tree              ExplorerNode[]
--- @field conn_id           any
--- @field conn_label        string|nil       "name (driver)" shown in the buffer name
--- @field conn_key          string|nil       storage key for results panel header
--- @field symbols           { symbols: ExplorerSymbol[], truncated: boolean }|nil  symbol index for "f", until the tree is refreshed
--- @field symbols_loading   table|nil        token of the explore.symbols request in flight, dropped by a refresh
--- @field conn_driver_label string|nil
--- @field root_loading      boolean
--- @field root_waiters      fun(err: string|nil)[]  callbacks waiting for the in-flight root load; see with_root
--- @field spinner           table

--- Every live explorer, one per host window.
--- @type ExplorerState[]
local instances = {}

--- Monotonic counter making each explorer's buffer name unique.
local next_id = 0

local render  -- forward declaration so the spinner callback can reference it

--- Redraw the explorer buffer from st.tree.
--- @param st ExplorerState
render = function(st)
  local buf = st.buffer.buf_id
  if st.root_loading then
    st.buffer:set_content({ "  " .. st.spinner:glyph() .. " Loading…" })
    vim.api.nvim_buf_clear_namespace(buf, EXPLORER_NS, 0, -1)
    return
  end

  local lines = {}
  local hls   = {}

  --- Accumulate a highlight rule for a single buffer row.
  --- @param row   integer  0-indexed
  --- @param col_s integer  byte start column
  --- @param col_e integer  byte end column
  --- @param group string   highlight group name
  local function add_hl(row, col_s, col_e, group)
    hls[#hls + 1] = { row, col_s, col_e, group }
  end

  --- Recursively append nodes at `indent` depth to `lines`/`hls`.
  --- @param nodes  table[]
  --- @param indent integer
  local function walk(nodes, indent)
    for _, node in ipairs(nodes) do
      local indent_s  = string.rep("  ", indent)
      local chevron_s = node.expandable
          and (node.expanded and "▾ " or "▸ ") or "  "
      local icon_s    = node_icon(node)
      local label     = ""
      if not node.expandable and not TYPE_ICONS[node.type] and node.type ~= "group" then
        label = "  " .. node.type
      end

      local row = #lines  -- 0-based
      local desc_s = node.describing and (" " .. st.spinner:glyph()) or ""
      lines[#lines + 1] = indent_s .. chevron_s .. icon_s .. node.name .. label .. desc_s

      -- Byte column boundaries (Lua # gives byte length).
      local c0 = #indent_s
      local c1 = c0 + #chevron_s
      local c2 = c1 + #icon_s
      local c3 = c2 + #node.name

      if node.expandable then
        add_hl(row, c0, c1, "GrannosExplorerDim")
      end
      local type_hl = EXPLORER_HL[node.type]
      if type_hl then
        add_hl(row, c1, c3, type_hl)
      end
      if label ~= "" then
        -- skip the two-space separator before the type string
        add_hl(row, c3 + 2, c3 + 2 + #node.type, "GrannosExplorerDim")
      end

      if node.loading then
        lines[#lines + 1] = string.rep("  ", indent + 1) .. "  " .. st.spinner:glyph() .. " Loading…"
      elseif node.expanded and node.children then
        walk(node.children, indent + 1)
      end
    end
  end

  walk(st.tree, 0)
  st.buffer:set_content(lines)
  vim.api.nvim_buf_clear_namespace(buf, EXPLORER_NS, 0, -1)
  for _, h in ipairs(hls) do
    vim.api.nvim_buf_add_highlight(buf, EXPLORER_NS, h[4], h[1], h[2], h[3])
  end
end

--- @class ServerItem
--- @field name       string
--- @field type       string
--- @field expandable boolean

--- Construct a tree node from a server item and its absolute path.
--- @param item ServerItem
--- @param path string[]  absolute path from the root
--- @return ExplorerNode
local function make_node(item, path)
  return {
    name       = item.name,
    type       = item.type,
    path       = path,
    expandable = item.expandable,
    expanded   = false,
    children   = nil,
  }
end

--- Walk st.tree and return the node at `path`, or nil when not found.
--- @param st ExplorerState
--- @param path string[]
--- @return table|nil
local function node_at_path(st, path)
  local nodes = st.tree
  local node
  for _, name in ipairs(path) do
    node = nil
    for _, n in ipairs(nodes) do
      if n.name == name then
        node = n
        nodes = n.children or {}
        break
      end
    end
    if not node then return nil end
  end
  return node
end

--- Return the node that occupies 1-indexed `line` in the current rendering, or nil.
--- @param st ExplorerState
--- @param line integer  1-indexed
--- @return table|nil
local function node_at_line(st, line)
  local idx = 0
  local function walk(nodes)
    for _, node in ipairs(nodes) do
      idx = idx + 1
      if idx == line then return node end
      if node.expanded and node.children then
        local found = walk(node.children)
        if found then return found end
      end
    end
  end
  return walk(st.tree)
end

--- Send an explore.list request for `node`, populate its children, and re-render.
--- `reset_cache` = true instructs the server to discard its cache.
--- @param st ExplorerState
--- @param node        ExplorerNode
--- @param reset_cache boolean|nil
--- @param on_done     fun(err: string|nil)|nil  called after the re-render, so a caller
---                    walking a path can descend into the children just loaded
local function load_children(st, node, reset_cache, on_done)
  node.loading = true
  st.spinner:start()
  render(st)
  local params = { connection_id = st.conn_id, path = node.path }
  if reset_cache then params.reset_cache = true end
  client.request("explore.list", params, function(err, result)
    node.loading = false
    st.spinner:stop()
    if err then
      vim.schedule(function()
        vim.notify("grannos explorer: " .. err, vim.log.levels.ERROR)
        render(st)
        if on_done then on_done(err) end
      end)
      return
    end
    node.children = {}
    for _, item in ipairs(result.items or {}) do
      local child_path = vim.list_extend(vim.list_slice(node.path), { item.name })
      node.children[#node.children + 1] = make_node(item, child_path)
    end
    node.expanded = true
    vim.schedule(function()
      render(st)
      if on_done then on_done(nil) end
    end)
  end)
end

--- Handle <CR>: toggle expansion of the node under the cursor.
--- @param st ExplorerState
local function on_enter(st)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local node = node_at_line(st, line)
  if not node or not node.expandable then return end
  if node.expanded then
    node.expanded = false
    render(st)
  else
    load_children(st, node)
  end
end

--- @class ExplorerSymbol  one entry of explore.symbols
--- @field path string[]  describe-path, to reveal the node
--- @field name string    dotted name without group segments, e.g. "public.users.email"
--- @field type string    node kind ("table", "column", …)

--- @class ExplorerNode
--- @field name        string
--- @field type        string
--- @field path        string[]
--- @field expandable  boolean
--- @field expanded    boolean
--- @field children    ExplorerNode[]|nil
--- @field loading     boolean|nil
--- @field describing  boolean|nil

--- @class TableColumn
--- @field name            string
--- @field type            string
--- @field nullable        boolean|nil
--- @field pk              boolean|nil
--- @field default         any
--- @field exclusive_index boolean|nil
--- @field composite_index boolean|nil

--- @class TableReference
--- @field column     string       local column participating in the relationship
--- @field table      string       name of the other table
--- @field ref_column string       column on the other table
--- @field schema     string|nil   schema of the other table, or nil for databases without schema support

--- @class TableDetails
--- @field table                string|nil
--- @field schema               string|nil
--- @field columns              TableColumn[]|nil
--- @field comment              string|nil
--- @field outgoing_references  TableReference[]|nil  foreign keys on this table referencing other tables
--- @field incoming_references  TableReference[]|nil  foreign keys on other tables referencing this table

--- @class HlRule
--- @field [1] string   highlight group name
--- @field [2] integer  0-indexed row
--- @field [3] integer  byte start column
--- @field [4] integer  byte end column (-1 for end of line)

local render_describe, calculate_win_size, present_describe_float  -- forward declarations

--- Open a floating window showing the describe details returned by the server for a node.
--- @param details TableDetails|nil
--- @param node    ExplorerNode
--- @param conn_id any|nil        connection to refetch from; with `path`, enables "r" to refresh
--- @param path    string[]|nil   leaf path `details` was described at
local function open_describe_float(details, node, conn_id, path)
  if not details or details == vim.NIL then
    notify.warn("nothing to describe for this node")
    return
  end
  local lines, hl_rules, win_title, col_rows = render_describe(details, node)
  local handle = present_describe_float(lines, hl_rules, win_title)

  -- The hover key on a row of the properties table opens that column's own
  -- detail float on top of this one — same view the explorer gives for a
  -- column node, but the FieldDescription is already in hand, so no request.
  -- Reassigned by refresh below, so the closure always reads the current rows.
  vim.keymap.set("n", config.options.keymaps.hover_key, function()
    local col = col_rows[vim.api.nvim_win_get_cursor(0)[1]]
    if col then require("grannos.ui.column").open_single(col) end
  end, { buffer = handle.buf, nowait = true, silent = true })

  if conn_id and path then
    local refreshing = false
    local base_title = " " .. handle.title .. " "
    --- Re-describe `path` with the server cache discarded, and redraw in place.
    local function refresh()
      if refreshing or not vim.api.nvim_win_is_valid(handle.win) then return end
      refreshing = true
      pcall(vim.api.nvim_win_set_config, handle.win, { title = base_title:gsub(" $", " (refreshing…) ") })
      pane.refetch(conn_id, path, function(err, new_details)
        vim.schedule(function()
          refreshing = false
          if not vim.api.nvim_win_is_valid(handle.win) then return end
          if err then
            pcall(vim.api.nvim_win_set_config, handle.win, { title = base_title })
            notify.error(err)
            return
          end
          local new_lines, new_hls, new_title, new_col_rows = render_describe(new_details, node)
          col_rows = new_col_rows
          local width, height = calculate_win_size(new_lines)
          vim.bo[handle.buf].modifiable = true
          vim.api.nvim_buf_set_lines(handle.buf, 0, -1, false, new_lines)
          vim.bo[handle.buf].modifiable = false
          vim.api.nvim_buf_clear_namespace(handle.buf, handle.ns, 0, -1)
          for _, rule in ipairs(new_hls) do
            vim.api.nvim_buf_add_highlight(handle.buf, handle.ns, rule[1], rule[2], rule[3], rule[4])
          end
          pcall(vim.api.nvim_win_set_config, handle.win, {
            title = " " .. new_title .. " ", width = width, height = height,
          })
          pcall(vim.api.nvim_win_set_cursor, handle.win, { 1, 0 })
        end)
      end)
    end
    vim.keymap.set("n", "r", refresh, { buffer = handle.buf, nowait = true, silent = true })
  end
end

--- Return display lines, highlight rules, window title, and the field each row
--- of the properties table renders, for a describe float (pure).
--- @param details TableDetails
--- @param node    ExplorerNode
--- @return string[], HlRule[], string, table<integer, table>  lines, hl_rules, win_title, col_rows
render_describe = function(details, node)
  local lines    = {}
  local hl_rules = {}
  --- 1-indexed line number → the FieldDescription rendered on it, so a cursor
  --- row in the float resolves straight back to the column it shows.
  --- @type table<integer, table>
  local col_rows = {}

  local function add_hl(group, line_idx, col_s, col_e)
    table.insert(hl_rules, { group, line_idx, col_s, col_e })
  end

  local function is_nil_val(v) return v == nil or v == vim.NIL end

  local function rpad(s, n)
    return s .. string.rep(" ", math.max(0, n - vim.fn.strdisplaywidth(s)))
  end

  local function field_type_string(col)
    local types = type(col.types) == "table" and col.types or {}
    return #types > 0 and table.concat(types, "|") or "?"
  end

  --- Flatten each field's own reference list (outgoing_references or
  --- incoming_references) into one list for the entity — EntityDescription
  --- no longer carries these itself, only its fields do.
  local function flatten_refs(properties, key)
    local refs = {}
    if type(properties) ~= "table" then return refs end
    for _, field in ipairs(properties) do
      local field_refs = field[key]
      if type(field_refs) == "table" then
        for _, r in ipairs(field_refs) do
          refs[#refs + 1] = r
        end
      end
    end
    return refs
  end

  local tname     = details.name or node.name
  local schema    = not is_nil_val(details.schema) and details.schema or nil
  local win_title = (schema and schema .. "." or "") .. tname
  local hdr_title = node_icon(node) .. win_title

  table.insert(lines, "  " .. hdr_title)
  add_hl("GrannosHeaderRow", 0, 2, 2 + #hdr_title)

  if not is_nil_val(details.comment) and details.comment ~= "" then
    for _, cline in ipairs(pane.wrap_lines(details.comment, pane.COMMENT_WRAP_WIDTH)) do
      local comment_line = "  " .. cline
      table.insert(lines, comment_line)
      add_hl("GrannosExplorerDim", #lines - 1, 0, #comment_line)
    end
  end

  table.insert(lines, "")

  local cols = details.properties
  if cols and #cols > 0 then
    -- Null/PK/Index columns are driver-dependent concepts (e.g. Prometheus
    -- fields have neither): only show them when at least one field actually
    -- carries that data, instead of always rendering an all-blank column.
    local has_nullable, has_pk, has_default, has_index = false, false, false, false
    for _, col in ipairs(cols) do
      if not is_nil_val(col.nullable) then has_nullable = true end
      if col.pk then has_pk = true end
      if not is_nil_val(col.default) then has_default = true end
      local excl = type(col.exclusive_indices) == "table" and col.exclusive_indices or {}
      local comp = type(col.composite_indices) == "table" and col.composite_indices or {}
      if #excl > 0 or #comp > 0 then has_index = true end
    end

    --- One column of the properties table.
    --- @class DescribeColumnSpec
    --- @field header string
    --- @field width  integer  set below, after scanning all fields
    --- @field value  fun(col: table): string
    --- @field hl     fun(col: table, s: string): string|nil  highlight group for the rendered value, or nil

    --- @type DescribeColumnSpec[]
    local specs = {
      {
        header = "Name",
        value  = function(col) return col.name end,
        hl     = function(col) return col.pk and "GrannosExplorerSchema" or nil end,
      },
      {
        header = "Type",
        value  = function(col) return field_type_string(col) end,
        hl     = function() return "GrannosExplorerTable" end,
      },
    }
    if has_nullable then
      specs[#specs + 1] = {
        header = "Null",
        value  = function(col) return col.nullable == true and "✓" or col.nullable == false and "✗" or "" end,
        hl     = function(_, s) return s ~= "" and "GrannosExplorerDim" or nil end,
      }
    end
    if has_pk then
      specs[#specs + 1] = {
        header = "PK",
        value  = function(col) return col.pk and "✓" or "" end,
        hl     = function(col) return col.pk and "GrannosExplorerSchema" or nil end,
      }
    end
    if has_default then
      specs[#specs + 1] = {
        header = "Default",
        value  = function(col) return not is_nil_val(col.default) and tostring(col.default) or "—" end,
        hl     = function() return nil end,
      }
    end
    if has_index then
      specs[#specs + 1] = {
        header = "Excl.",
        value  = function(col)
          return (type(col.exclusive_indices) == "table" and #col.exclusive_indices > 0) and "✓" or ""
        end,
        hl = function(_, s) return s == "✓" and "GrannosExplorerIndex" or nil end,
      }
      specs[#specs + 1] = {
        header = "Comp.",
        value  = function(col)
          return (type(col.composite_indices) == "table" and #col.composite_indices > 0) and "✓" or ""
        end,
        hl = function(_, s) return s == "✓" and "GrannosExplorerIndex" or nil end,
      }
    end

    for _, spec in ipairs(specs) do
      local w = vim.fn.strdisplaywidth(spec.header)
      for _, col in ipairs(cols) do
        w = math.max(w, vim.fn.strdisplaywidth(spec.value(col)))
      end
      spec.width = w
    end

    local GAP = "  "

    if has_index then
      local excl_off, idx_w, offset = nil, 0, 2  -- 2 = left margin
      for _, spec in ipairs(specs) do
        if spec.header == "Excl." then excl_off = offset end
        if spec.header == "Excl." or spec.header == "Comp." then
          idx_w = offset + spec.width - excl_off
        end
        offset = offset + spec.width + #GAP
      end
      local grp_lbl  = "Index"
      local grp_off  = excl_off + math.floor((idx_w - #grp_lbl) / 2)
      local grp_line = string.rep(" ", grp_off) .. grp_lbl
      table.insert(lines, grp_line)
      add_hl("GrannosHeaderRow", #lines - 1, grp_off, grp_off + #grp_lbl)
    end

    local hdr_parts = { "  " }
    for i, spec in ipairs(specs) do
      hdr_parts[#hdr_parts + 1] = rpad(spec.header, spec.width)
      if i < #specs then hdr_parts[#hdr_parts + 1] = GAP end
    end
    local hdr = table.concat(hdr_parts)
    table.insert(lines, hdr)
    add_hl("GrannosHeaderRow", #lines - 1, 0, #hdr)

    local sep = "  " .. string.rep("─", vim.fn.strdisplaywidth(hdr) - 2)
    table.insert(lines, sep)
    add_hl("GrannosBorder", #lines - 1, 0, #sep)

    for _, col in ipairs(cols) do
      local row_idx = #lines
      col_rows[row_idx + 1] = col
      local parts, pos = {}, 0
      local function seg(s, grp)
        if grp then add_hl(grp, row_idx, pos, pos + #s) end
        parts[#parts + 1] = s
        pos = pos + #s
      end

      seg("  ")
      for i, spec in ipairs(specs) do
        local v = spec.value(col)
        seg(rpad(v, spec.width), spec.hl(col, v))
        if i < #specs then seg(GAP) end
      end

      table.insert(lines, table.concat(parts))
    end
  end

  local ARROW = "  →  "

  --- Render one references section ("Foreign keys" / "Incoming references").
  --- Table names use GrannosExplorerTable; column names use GrannosExplorerColumn.
  --- `table`/`column` on a TableReference always name the FK-OWNING side and
  --- `ref_table`/`ref_column` always name the side it points at — regardless
  --- of whether it came from `outgoing_references` (owned by this entity) or
  --- `incoming_references` (owned by the other entity) — so which pair is
  --- "the other table" flips with `reverse`.
  --- @param label   string
  --- @param refs    TableReference[]
  --- @param reverse boolean  true for incoming references
  local function render_refs(label, refs, reverse)
    if type(refs) ~= "table" or #refs == 0 then return end

    table.insert(lines, "")
    local hdr = "  " .. label
    table.insert(lines, hdr)
    add_hl("GrannosHeaderRow", #lines - 1, 2, 2 + #label)

    for _, r in ipairs(refs) do
      local row_idx  = #lines
      local parts, pos = {}, 0
      local function seg(s, grp)
        if grp then add_hl(grp, row_idx, pos, pos + #s) end
        parts[#parts + 1] = s
        pos = pos + #s
      end

      seg("  ")
      if reverse then
        local other_table = (not is_nil_val(r.schema) and r.schema .. "." or "") .. r.table .. "."
        seg(other_table,  "GrannosExplorerTable")
        seg(r.column,      "GrannosExplorerColumn")
        seg(ARROW)
        seg(r.ref_column,  "GrannosExplorerColumn")
      else
        local other_table = (not is_nil_val(r.ref_schema) and r.ref_schema .. "." or "") .. r.ref_table .. "."
        seg(r.column,      "GrannosExplorerColumn")
        seg(ARROW)
        seg(other_table,  "GrannosExplorerTable")
        seg(r.ref_column, "GrannosExplorerColumn")
      end

      table.insert(lines, table.concat(parts))
    end
  end

  render_refs("Foreign keys",         flatten_refs(details.properties, "outgoing_references"), false)
  render_refs("Incoming references",  flatten_refs(details.properties, "incoming_references"), true)

  return lines, hl_rules, win_title, col_rows
end

--- Compute float dimensions for `lines` (display-width aware).
--- @param lines string[]
--- @return integer, integer  width, height
calculate_win_size = function(lines)
  local max_w = 0
  for _, l in ipairs(lines) do max_w = math.max(max_w, vim.fn.strdisplaywidth(l)) end
  return math.max(max_w + 2, 30), math.min(#lines, math.floor(vim.o.lines * 0.7))
end

--- Open a centred editor float displaying `lines` with `hl_rules` applied.
--- @param lines     string[]
--- @param hl_rules  HlRule[]
--- @param win_title string
--- @return { buf: integer, win: integer, ns: integer, title: string }
present_describe_float = function(lines, hl_rules, win_title)
  local restore_origin = pane.capture_origin()
  local width, height = calculate_win_size(lines)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden  = "wipe"

  local ns = vim.api.nvim_create_namespace("GrannosDescribeFloat")
  for _, rule in ipairs(hl_rules) do
    vim.api.nvim_buf_add_highlight(buf, ns, rule[1], rule[2], rule[3], rule[4])
  end

  local win = require("common.float").open(buf, {
    width = width,
    height = height,
    title = " " .. win_title .. " ",
  })
  vim.api.nvim_set_option_value("cursorline", true, { win = win })

  --- Close the float and put the user back where they opened it from.
  local function close()
    pcall(vim.api.nvim_win_close, win, true)
    restore_origin()
  end
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, close, { buffer = buf, silent = true, nowait = true })
  end

  return { buf = buf, win = win, ns = ns, title = win_title }
end

--- Run `fn` in the tab showing explorer `st`: at once when that is the
--- current tab, else when the user next enters it. A describe lands whenever
--- the backend answers, and its float opens in the current tab, so one
--- answered after the user moved to another tab would otherwise open there.
--- Dropped when the explorer is no longer on screen.
--- @param st ExplorerState
--- @param fn fun()
local function in_explorer_tab(st, fn)
  --- The tab showing the explorer, or nil once it is closed.
  --- @return integer|nil
  local function tab()
    if not (st.buffer and st.buffer:is_valid()) then return nil end
    local win = vim.fn.win_findbuf(st.buffer.buf_id)[1]
    return win and vim.api.nvim_win_get_tabpage(win)
  end
  local t = tab()
  if not t then return end
  if t == vim.api.nvim_get_current_tabpage() then
    fn()
    return
  end
  vim.api.nvim_create_autocmd("TabEnter", {
    group    = vim.api.nvim_create_augroup("GrannosExplorerDeferred", { clear = false }),
    callback = function()
      local now = tab()
      if not now then return true end  -- explorer closed: drop the float
      if now ~= vim.api.nvim_get_current_tabpage() then return end
      vim.schedule(fn)
      return true
    end,
  })
end

--- Handle the hover key: request explore.describe for the node under the cursor.
---
--- The "columns" group node is special: for drivers where that path no longer
--- resolves on its own (an entity's fields live on the entity's own describe
--- result instead), hovering it describes the *parent* entity path and reads
--- its `properties` list — same two-pane columns browser, sourced differently.
--- Other drivers (e.g. Neo4j's "properties" group) resolve the group path
--- directly, returning a bare array of FieldDescription; that case is handled
--- below by discriminating the array's element `type` tag, not by path name.
--- @param st ExplorerState
local function on_describe(st)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local node = node_at_line(st, line)
  if not node then return end
  node.describing = true
  st.spinner:start()
  render(st)

  local is_columns_group = node.type == "group" and node.path[#node.path] == "columns"
  local describe_path = is_columns_group
    and vim.list_slice(node.path, 1, #node.path - 1)
    or node.path

  client.request("explore.describe", { connection_id = st.conn_id, path = describe_path }, function(err, result)
    node.describing = false
    st.spinner:stop()
    if err then
      vim.schedule(function()
        notify.error(err)
        render(st)
      end)
      return
    end
    vim.schedule(function()
      render(st)
      in_explorer_tab(st, function()
        local details = result.details
        if is_columns_group then
          require("grannos.ui.column").open_group(details, node.path, st.conn_id)
        elseif is_array(details) then
          local p = node.path
          local parts = vim.list_slice(p, 1, #p - 1)
          local ctx = table.concat(parts, ".")
          -- Group-describe arrays come back as a bare list of FieldDescription,
          -- IndexDescription, or GenericRecordDescription; the element's own
          -- `type` tag says which (some drivers, e.g. Neo4j's "properties"
          -- group, resolve a fields group directly instead of requiring the
          -- parent-entity redirect above).
          if details[1] and details[1].type == "field" then
            local title = ctx ~= "" and (" Columns · " .. ctx .. " ") or " Columns "
            require("grannos.ui.column").open({ properties = details }, title, st.conn_id, node.path)
          elseif details[1] and details[1].type == "generic_record" then
            local title = ctx ~= "" and (" " .. ctx .. " ") or " Records "
            require("grannos.ui.generic_record").open(details, title, st.conn_id, node.path)
          else
            local title = ctx ~= "" and (" Indices · " .. ctx .. " ") or " Indices "
            require("grannos.ui.indices").open(details, title, st.conn_id, node.path)
          end
        elseif details and details.type == "index" then
          require("grannos.ui.indices").open_single(details, st.conn_id, describe_path)
        elseif details and details.type == "field" then
          require("grannos.ui.column").open_single(details, st.conn_id, describe_path)
        elseif details and details.type == "document" then
          require("grannos.ui.document").open_single(details, node.name, st.conn_id, describe_path)
        elseif details and details.type == "generic_record" then
          require("grannos.ui.generic_record").open_single(details, st.conn_id, describe_path)
        else
          open_describe_float(details, node, st.conn_id, describe_path)
        end
      end)
    end)
  end)
end

--- Fetch the root node list from the server and repopulate st.tree.
--- @param st ExplorerState
--- @param reset_cache boolean|nil  pass true to discard the server-side cache
local function load_root(st, reset_cache)
  --- Hand `err` to everything waiting on this load and clear the queue.
  --- @param err string|nil
  local function settle(err)
    local waiters = st.root_waiters
    st.root_waiters  = {}
    for _, cb in ipairs(waiters) do cb(err) end
  end

  local params = { connection_id = st.conn_id, path = {} }
  if reset_cache then params.reset_cache = true end
  st.root_loading = true
  st.spinner:start()
  render(st)
  client.request("explore.list", params, function(err, result)
    st.root_loading = false
    st.spinner:stop()
    if err then
      vim.schedule(function()
        vim.notify("grannos explorer: " .. err, vim.log.levels.ERROR)
        render(st)
        settle(err)
      end)
      return
    end
    st.tree = {}
    for _, item in ipairs(result.items or {}) do
      st.tree[#st.tree + 1] = make_node(item, { item.name })
    end
    vim.schedule(function()
      render(st)
      settle(nil)
    end)
  end)
end

--- Run `cb` once the root node list is populated: immediately when the tree is
--- already there, otherwise after the load finishes — joining an in-flight one
--- rather than starting a second.
--- @param st ExplorerState
--- @param cb fun(err: string|nil)
local function with_root(st, cb)
  if #st.tree > 0 then
    cb(nil)
    return
  end
  st.root_waiters[#st.root_waiters + 1] = cb
  if not st.root_loading then load_root(st) end
end

--- Return the 1-indexed line `node` occupies in the current rendering, or nil
--- when an ancestor is collapsed and it isn't on screen.
--- @param st ExplorerState
--- @param node ExplorerNode
--- @return integer|nil
local function line_of_node(st, node)
  local idx = 0
  local function walk(nodes)
    for _, n in ipairs(nodes) do
      idx = idx + 1
      if n == node then return idx end
      if n.expanded and n.children then
        local found = walk(n.children)
        if found then return found end
      end
    end
  end
  return walk(st.tree)
end

local PREVIEWABLE_TYPES  = { table = true, ["base table"] = true, view = true, collection = true, metric = true, gridfs_bucket = true }
local DIAGRAM_TYPES      = { table = true, ["base table"] = true, view = true }
local DOWNLOADABLE_TYPES = { object = true }

--- Handle the "D" keymap: request an ASCII diagram for the table under the cursor.
--- @param st ExplorerState
local function on_diagram(st)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local node = node_at_line(st, line)
  if not node or not DIAGRAM_TYPES[node.type] then return end
  require("grannos.ui.diagram").open(st.conn_id, node.path, node.name, st.conn_key)
end

--- Handle the "p" keymap: request a row preview for the node under the cursor.
--- @param st ExplorerState
local function on_preview_rows(st)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local node = node_at_line(st, line)
  if not node or not PREVIEWABLE_TYPES[node.type] then return end
  results.set_conn_name(st.conn_key, st.conn_driver_label)
  results.set_source_table(node.path)
  results.show_message("Loading…")
  client.request("explore.preview", { connection_id = st.conn_id, path = node.path },
    function(err, result)
      vim.schedule(function()
        if err then
          results.show_error(err)
          return
        end
        if type(result.columns) ~= "table" then
          results.show_error("Preview not supported for this node type")
          return
        end
        local rows = type(result.rows) == "table" and result.rows or {}
        results.show_results(result.columns, rows, #rows, result.rows_total, result.duration_ms)
      end)
    end)
end

--- Handle the "o" keymap: open the full content of the node under the
--- cursor in a scratch buffer (e.g. an S3 object). No-op for node types
--- that don't support content download.
--- @param st ExplorerState
local function on_open_in_buffer(st)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local node = node_at_line(st, line)
  if not node or not DOWNLOADABLE_TYPES[node.type] then return end
  notify.info(("downloading %q…"):format(node.name))
  client.request("explore.download", { connection_id = st.conn_id, path = node.path },
    function(err, result)
      vim.schedule(function()
        if err then
          notify.error(err)
          return
        end
        content_buffer.open(result.content_base64, result.filename, result.content_type)
      end)
    end)
end

--- Handle the "s" keymap: save the full content of the node under the cursor
--- straight to a local file (prompted), without routing it through a buffer —
--- the right choice for binary content, and for anything too large to
--- comfortably hold in a Neovim buffer.
--- @param st ExplorerState
local function on_save_to_disk(st)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local node = node_at_line(st, line)
  if not node or not DOWNLOADABLE_TYPES[node.type] then return end
  vim.ui.input({ prompt = "Save to: ", default = vim.fn.getcwd() .. "/" .. node.name, completion = "file" },
    function(path)
      if not path or path == "" then return end
      local abs_path = vim.fn.fnamemodify(path, ":p")
      notify.info(("saving %q…"):format(abs_path))
      client.request("explore.download",
        { connection_id = st.conn_id, path = node.path, dest_path = abs_path },
        function(err, result)
          vim.schedule(function()
            if err then
              notify.error(err)
              return
            end
            notify.info(("saved %d bytes to %q"):format(result.size, result.written_to))
          end)
        end)
    end)
end

--- Handle zo: expand the node under the cursor. Does nothing when it is
--- already open or cannot be expanded.
--- @param st ExplorerState
local function on_open_node(st)
  local node = node_at_line(st, vim.api.nvim_win_get_cursor(0)[1])
  if node and node.expandable and not node.expanded then load_children(st, node) end
end

--- Handle zc: collapse the node under the cursor, or — on a leaf or a node
--- already closed — the node it sits in, moving the cursor onto it, as zc
--- closes the fold around the cursor.
--- @param st ExplorerState
local function on_close_node(st)
  local node = node_at_line(st, vim.api.nvim_win_get_cursor(0)[1])
  if not node then return end
  if not node.expanded then
    if #node.path < 2 then return end
    node = node_at_path(st, vim.list_slice(node.path, 1, #node.path - 1))
    if not node then return end
  end
  node.expanded = false
  render(st)
  local line = line_of_node(st, node)
  if line then vim.api.nvim_win_set_cursor(0, { line, 0 }) end
end

--- Expand every ancestor of `path` in explorer `st` and put the cursor on the
--- node it names, focusing the explorer window. Children are loaded one level
--- at a time, so a path resolves even when nothing along it has been expanded
--- yet. Notifies when a segment names no node — the tree the backend resolved
--- the path against and the one on screen can disagree after a schema change.
--- @param st   ExplorerState
--- @param path string[]  absolute path from the root, as returned by explore.find
local function reveal_in(st, path)
  if #path == 0 or not (st.buffer and st.buffer:is_valid()) then return end

  --- Focus the explorer window with the cursor on `node`.
  --- @param node ExplorerNode
  local function focus(node)
    local line = line_of_node(st, node)
    local win  = vim.fn.bufwinid(st.buffer.buf_id)
    if not line or win == -1 then return end
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { line, 0 })
    vim.cmd("normal! zz")
  end

  --- Expand the node at `path[1..depth]`, then continue one level deeper.
  --- @param depth integer
  local function descend(depth)
    local node = node_at_path(st, vim.list_slice(path, 1, depth))
    if not node then
      notify.warn(('"%s" is not in the explorer tree'):format(table.concat(path, ".")))
      return
    end
    if depth == #path then
      focus(node)
    elseif node.children then
      node.expanded = true
      render(st)
      descend(depth + 1)
    else
      load_children(st, node, false, function(err)
        if not err then descend(depth + 1) end
      end)
    end
  end

  with_root(st, function(err)
    if not err then descend(1) end
  end)
end

--- Hand `on_done` the symbol index of explorer `st`'s connection
--- (explore.symbols): every table, collection, metric, … and, where the
--- driver lists them cheaply, their fields. Fetched once per explorer and
--- kept until the tree is refreshed, the backend caching it as well.
---
--- Listing a large catalog takes a while, so the fetch shows a spinner and
--- "listing symbols…" at the end of the cursor line, as hover does: without
--- it, pressing f looks like it did nothing. A press while a listing is
--- already in flight is ignored rather than opening a second picker.
--- @param st      ExplorerState
--- @param on_done fun(err: string|nil, index: { symbols: ExplorerSymbol[], truncated: boolean }|nil)
local function with_symbols(st, on_done)
  if st.symbols then
    on_done(nil, st.symbols)
    return
  end
  if st.symbols_loading then return end
  local loading = {}
  st.symbols_loading = loading
  local row  = vim.api.nvim_win_get_cursor(0)[1] - 1
  local busy = symbol_busy.start(st.buffer.buf_id, row, "listing symbols")
  client.request("explore.symbols", { connection_id = st.conn_id }, function(err, result)
    vim.schedule(function()
      symbol_busy.stop(busy)
      -- A refresh while this was in flight has dropped it: answer the press,
      -- but keep nothing listed before the refresh.
      local current = st.symbols_loading == loading
      if current then st.symbols_loading = nil end
      if err then
        on_done(err, nil)
        return
      end
      local index = { symbols = result.symbols or {}, truncated = result.truncated or false }
      if current then st.symbols = index end
      on_done(nil, index)
    end)
  end)
end

--- Ask for one of `symbols` by its dotted name, offering the matches as it
--- is typed: fzf-lua's fuzzy filter where it is installed, else a prompt
--- whose menu ranks the names that start with, then contain, the text.
--- @param symbols ExplorerSymbol[]
--- @param on_pick fun(symbol: ExplorerSymbol)
local function pick_symbol(symbols, on_pick)
  if pcall(require, "fzf-lua") then
    require("common.pick").select(symbols, {
      prompt = "Find",
      format = function(sym)
        return { { sym.name }, { "  " .. sym.type, "GrannosExplorerDim" } }
      end,
    }, on_pick)
    return
  end
  local by_name, items = {}, {}
  for _, sym in ipairs(symbols) do
    if not by_name[sym.name] then
      by_name[sym.name] = sym
      items[#items + 1] = { word = sym.name, kind = sym.type }
    end
  end
  require("common.prompt").open({ title = "Find", items = items }, function(text)
    if text == "" then return end
    local found = by_name[text]
    if not found then
      local lower = text:lower()
      for name, sym in pairs(by_name) do
        if name:lower() == lower then
          found = sym
          break
        end
      end
    end
    if found then
      on_pick(found)
    else
      notify.info(('no "%s" found'):format(text))
    end
  end)
end

--- Handle the "f" keymap: offer every symbol of the connection by its dotted
--- name (`public.users.email`), filtered as the user types, and reveal the
--- one chosen. The index comes from the backend, so it finds nodes not yet
--- expanded here.
--- @param st ExplorerState
local function on_search(st)
  if not st.conn_id then return end
  with_symbols(st, function(err, index)
    if err or not index then
      notify.error(err or "symbol listing failed")
      return
    end
    if #index.symbols == 0 then
      notify.info("nothing to search on this connection")
      return
    end
    if index.truncated then
      notify.warn("too many symbols to list them all: some are left out")
    end
    pick_symbol(index.symbols, function(sym)
      vim.schedule(function() reveal_in(st, sym.path) end)
    end)
  end)
end

--- Create the explorer Buffer (with keymaps) if it doesn't exist or has been wiped.
--- @param st ExplorerState
local function get_or_create_buffer(st)
  if st.buffer and st.buffer:is_valid() then return end
  st.buffer = Buffer:new(BUFNAME .. "/" .. st.id, "grannos_explorer", false, "nofile")
  st.buffer:set_keymap("n", "<CR>", function() on_enter(st) end,
    { nowait = true, silent = true, desc = "Expand / collapse node" })
  st.buffer:set_keymap("n", "zo", function() on_open_node(st) end,
    { nowait = true, silent = true, desc = "Expand node" })
  st.buffer:set_keymap("n", "zc", function() on_close_node(st) end,
    { nowait = true, silent = true, desc = "Collapse node (or its parent)" })
  st.buffer:set_keymap("n", config.options.keymaps.hover_key, function() on_describe(st) end,
    { nowait = true, silent = true, desc = "Describe item" })
  st.buffer:set_keymap("n", "r", function()
    -- Any reset drops the server's symbol index too, whatever the path.
    st.symbols, st.symbols_loading = nil, nil
    local line = vim.api.nvim_win_get_cursor(0)[1]
    local node = node_at_line(st, line)
    if node and not node.expandable then
      local parent_path = vim.list_slice(node.path, 1, #node.path - 1)
      node = #parent_path > 0 and node_at_path(st, parent_path) or nil
    end
    if node then
      node.children = nil
      load_children(st, node, true)
    else
      st.tree = {}
      load_root(st, true)
    end
  end, { nowait = true, silent = true, desc = "Refresh node" })
  st.buffer:set_keymap("n", "R", function()
    st.tree = {}
    st.symbols, st.symbols_loading = nil, nil
    load_root(st, true)
  end, { nowait = true, silent = true, desc = "Refresh explorer" })
  st.buffer:set_keymap("n", "f", function() on_search(st) end,
    { nowait = true, silent = true, desc = "Find by name" })
  st.buffer:set_keymap("n", "p", function() on_preview_rows(st) end,
    { nowait = true, silent = true, desc = "Preview rows" })
  st.buffer:set_keymap("n", "D", function() on_diagram(st) end,
    { nowait = true, silent = true, desc = "Show table diagram" })
  st.buffer:set_keymap("n", "o", function() on_open_in_buffer(st) end,
    { nowait = true, silent = true, desc = "Open content in buffer" })
  st.buffer:set_keymap("n", "s", function() on_save_to_disk(st) end,
    { nowait = true, silent = true, desc = "Save content to disk" })
  st.buffer:set_keymap("n", "q", function()
    local win = vim.fn.bufwinid(st.buffer.buf_id)
    if win ~= -1 then vim.api.nvim_win_close(win, true) end
  end, { nowait = true, silent = true, desc = "Close explorer" })
end

--- Return the explorer whose buffer `win` shows, or nil.
--- @param win integer
--- @return ExplorerState|nil
local function instance_in_win(win)
  local buf = vim.api.nvim_win_get_buf(win)
  for _, st in ipairs(instances) do
    if st.buffer and st.buffer.buf_id == buf then return st end
  end
end

--- Return the explorer bound to host window `win`, or nil.
--- @param win integer
--- @return ExplorerState|nil
local function instance_for_host(win)
  for _, st in ipairs(instances) do
    if st.host_win == win then return st end
  end
end

--- Whether `win` can host an explorer: a normal window in the current tab
--- showing something other than a grannos panel.
--- @param win integer
--- @return boolean
local function can_host(win)
  if not vim.api.nvim_win_is_valid(win)
      or vim.api.nvim_win_get_tabpage(win) ~= vim.api.nvim_get_current_tabpage()
      or vim.api.nvim_win_get_config(win).relative ~= "" then
    return false
  end
  local ft = vim.bo[vim.api.nvim_win_get_buf(win)].filetype
  return not vim.startswith(ft, "grannos_")
end

--- Pick the window an explorer opened now belongs to: the current window, or
--- when that is a grannos panel (e.g. the connections sidebar), the window
--- the user came from — failing that, any window in the tab that can host one.
--- From inside an explorer, its own host.
--- @return integer
local function resolve_host()
  local cur = vim.api.nvim_get_current_win()
  local own = instance_in_win(cur)
  if own and vim.api.nvim_win_is_valid(own.host_win) then return own.host_win end
  if can_host(cur) then return cur end
  local prev = vim.fn.win_getid(vim.fn.winnr("#"))
  if prev ~= 0 and can_host(prev) then return prev end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if can_host(win) then return win end
  end
  return cur
end

--- Tear down the explorer at `instances[idx]`: stop its spinner and wipe its
--- buffer, which closes the sidebar if it is still on screen.
--- @param idx integer
local function remove_instance(idx)
  local st = table.remove(instances, idx)
  st.spinner:reset()
  if st.buffer and st.buffer:is_valid() then
    pcall(vim.api.nvim_buf_delete, st.buffer.buf_id, { force = true })
  end
end

local augroup = vim.api.nvim_create_augroup("GrannosExplorer", { clear = true })

--- Close every explorer `matches` selects and tear it down.
--- @param matches fun(st: ExplorerState): boolean
--- @param quit    boolean  passed to window.close_panels
local function close_instances(matches, quit)
  local wins = {}
  for _, st in ipairs(instances) do
    if matches(st) and st.buffer and st.buffer:is_valid() then
      vim.list_extend(wins, vim.fn.win_findbuf(st.buffer.buf_id))
    end
  end
  window.close_panels(wins, quit)
  for i = #instances, 1, -1 do
    if matches(instances[i]) then remove_instance(i) end
  end
end

-- An explorer lives as long as its host window: closing the host takes the
-- sidebar beside it along.
vim.api.nvim_create_autocmd("WinClosed", {
  group    = augroup,
  callback = function(ev)
    local win, buf = tonumber(ev.match), ev.buf
    vim.schedule(function()
      close_instances(function(st) return st.host_win == win end, window.closed_by_quit(buf))
    end)
  end,
})

-- ...and as long as the query buffer it was opened for: deleting that buffer
-- closes the sidebar even when the window stays open — a buffer-delete plugin
-- that keeps the layout switches the window to another buffer first, so this
-- goes by the buffer remembered at open rather than the one shown now.
vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
  group    = augroup,
  callback = function(ev)
    local buf = ev.buf
    vim.schedule(function()
      close_instances(function(st) return st.host_buf == buf end, false)
    end)
  end,
})

--- Return the explorer bound to `host`, creating it when there is none.
--- @param host integer
--- @return ExplorerState
local function get_or_create_instance(host)
  local st = instance_for_host(host)
  if st then return st end
  next_id = next_id + 1
  st = {
    id           = next_id,
    host_win     = host,
    tree         = {},
    root_loading = false,
    root_waiters = {},
  }
  st.spinner = Spinner.new(function() render(st) end)
  instances[#instances + 1] = st
  return st
end

--- Open (or focus) the explorer sidebar for the given connection, directly to
--- the left of the current window. Each window gets its own explorer.
--- @param conn_id      any
--- @param conn_name    string
--- @param driver       string
--- @param conn_key     string
--- @param driver_label string
function M.open(conn_id, conn_name, driver, conn_key, driver_label)
  local host = resolve_host()
  local st   = get_or_create_instance(host)
  st.host_buf = vim.api.nvim_win_get_buf(host)
  get_or_create_buffer(st)

  -- Reset the tree when switching to a different connection.
  if conn_id ~= st.conn_id then
    st.tree             = {}
    st.conn_id          = conn_id
    st.conn_key         = conn_key
    st.symbols          = nil
    st.symbols_loading  = nil
    st.conn_driver_label = driver_label
    st.conn_label       = conn_name .. " (" .. driver .. ")"
    pcall(vim.api.nvim_buf_set_name, st.buffer.buf_id,
      BUFNAME .. "/" .. st.id .. " [" .. st.conn_label .. "]")
  end

  local win = vim.fn.bufwinid(st.buffer.buf_id)
  if win == -1 then
    win = window.open_sidebar(st.buffer.buf_id, "left", host)
  end
  vim.api.nvim_set_current_win(win)

  if st.conn_label then
    local label = require("common.bar").escape(st.conn_label)
    vim.api.nvim_set_option_value("winbar",
      "%#GrannosHeaderRow#  " .. label, { win = win, scope = "local" })
  end

  if #st.tree == 0 then
    load_root(st)
  else
    render(st)
  end
end

--- Return the host window of the explorer shown in `win`, or nil when `win`
--- is no explorer or its host has closed.
--- @param win integer
--- @return integer|nil
function M.host_of(win)
  local st = instance_in_win(win)
  if st and vim.api.nvim_win_is_valid(st.host_win) then return st.host_win end
end

--- Clear every explorer tree and stop the spinners (called on backend teardown).
function M.reset()
  for _, st in ipairs(instances) do
    st.tree         = {}
    st.root_loading = false
    st.spinner:reset()
  end
end

--- Expand every ancestor of `path` and put the cursor on the node it names,
--- focusing the explorer window. Acts on the explorer in the current window,
--- else the one bound to it (see reveal_in).
--- @param path string[]  absolute path from the root, as returned by explore.find
function M.reveal(path)
  local cur = vim.api.nvim_get_current_win()
  local st  = instance_in_win(cur) or instance_for_host(cur)
  if st then reveal_in(st, path) end
end

--- Build the display lines, highlight rules, and title for an entity describe
--- result. Exposed so other modules (e.g. the ambiguous-symbol picker) can
--- preview one without opening the explorer's own float.
--- @param details TableDetails
--- @param node    { name: string, type: string }
--- @return string[], HlRule[], string  lines, hl_rules, win_title
M.render_describe = render_describe

--- Open the table/view describe float for `details`, using `node` for its
--- display name and icon. Exposed so other modules (e.g. the diagram viewer)
--- can reuse the same renderer for paths not backed by a real ExplorerNode.
--- @param details TableDetails|nil
--- @param node    { name: string, type: string }
--- @param conn_id any|nil        connection to refetch from; with `path`, enables "r" to refresh
--- @param path    string[]|nil   leaf path `details` was described at
M.open_describe_float = open_describe_float

return M
