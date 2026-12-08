local M = {}

local client      = require("grannos.client")
local config      = require("grannos.config")
local connections = require("grannos.connections")
local results     = require("grannos.ui.results")
local gutter      = require("grannos.ui.gutter")
local log         = require("grannos.log")
local ts_queries  = require("grannos.ts_queries")
local devtools    = require("grannos.devtools")
local query_params = require("grannos.query_params")
local notify = require("grannos.notify")

-- Past-tense verb shown for DML statements, keyed by leading keyword.
local DML_VERBS = {
  insert = "inserted",
  update = "updated",
  delete = "deleted",
  merge  = "merged",
}

--- Return the past-tense verb for a SQL statement (e.g. "inserted", "affected").
--- @param sql string
--- @return string
local function detect_operation(sql)
  local word = (vim.trim(sql):match("^(%a+)") or ""):lower()
  return DML_VERBS[word] or "affected"
end

--- Route a single-query result to the results panel.
--- @param result table  server execute response
--- @param sql    string  the original query text
--- @param conn   ConnSession  the connection it ran on, which holds any rows still to fetch
local function dispatch_result(result, sql, conn)
  if result.rows_affected ~= nil then
    results.show_rows_affected(result.rows_affected, detect_operation(sql), result.duration_ms, result.messages)
  else
    local rows = result.rows or {}
    local more = result.has_more and { conn_id = conn.conn_id, result_id = result.result_id } or nil
    results.show_results(result.columns or {}, rows, #rows, result.rows_total, result.duration_ms, result.messages, more)
  end
end

--- Route one statement's result to the batch results panel.
--- @param idx    integer  1-indexed position in the batch
--- @param total  integer  total statements in the batch
--- @param result table    server execute response
--- @param sql    string   the statement text
--- @param conn   ConnSession  the connection it ran on
local function dispatch_batch_result(idx, total, result, sql, conn)
  if result.rows_affected ~= nil then
    results.append_batch_rows_affected(idx, total, result.rows_affected, detect_operation(sql), result.duration_ms, sql, result.messages)
  else
    local rows = result.rows or {}
    -- A batch shows each statement's first page only: let the rest go.
    if result.has_more then
      client.request("execute.close",
        { connection_id = conn.conn_id, result_id = result.result_id }, function() end)
    end
    results.append_batch_result(idx, total, result.columns or {}, rows, #rows, result.rows_total, result.duration_ms, sql, result.messages, result.has_more)
  end
end

--- Send a single execute request to the backend and return its request id.
--- `sql`'s query parameters, if any, are bound from `values`.
--- @param conn        ConnSession
--- @param sql         string
--- @param values      table<string, string|string[]>|nil  query parameter values; see query_params
--- @param on_done     fun(err: string|nil, result: any)
--- @param on_progress fun(progress: table)|nil
--- @return integer|nil
local function execute(conn, sql, values, on_done, on_progress)
  local query, binds = sql, {}
  if values then query, binds = query_params.bind(sql, conn.driver, values) end
  return client.request(
    "execute",
    {
      connection_id = conn.conn_id,
      query         = query,
      params        = binds,
      -- One results page at a time: `]` past the last one fetches the next.
      page_size     = config.options.results.page_size,
    },
    on_done,
    on_progress)
end

local update_log_from_result  -- forward declaration; defined below run_batch / run_single

--- Run statements one after another, each appended to the batch view.
--- Each statement gets its own gutter mark and log entry created as it starts.
--- @param queries    {sql: string, line: integer}[]  statements to run
--- @param conn       ConnSession
--- @param idx        integer  1-indexed position of the current statement
--- @param bufnr      integer|nil
--- @param first_line integer|nil  0-indexed first line of the batch in bufnr
--- @param had_error  boolean      true if any earlier statement already failed
--- @param values     table<string, string|string[]>|nil  query parameter values
--- @param target     string|nil   results slot the batch renders into; see results.activate
--- @param no_log     boolean|nil  true to keep this run out of the query log
local function run_batch(queries, conn, idx, bufnr, first_line, had_error, values, target, no_log)
  local q           = queries[idx]
  local source_line = (bufnr and first_line ~= nil) and (first_line + q.line) or nil
  local log_id      = not no_log
      and log.add(conn.key, bufnr, source_line, q.sql, query_params.used_values(q.sql, values, query_params.dialect(conn))) or nil
  local gh          = (bufnr and first_line ~= nil)
      and gutter.show_running(bufnr, first_line + q.line) or nil
  local req_id = execute(conn, q.sql, values, function(err, result)
    vim.schedule(function()
      gutter.unregister_request(gh)
      results.activate(target)
      if err then
        had_error = true
        results.append_batch_error(idx, #queries, err, q.sql)
        gutter.show_error(gh)
        log.update(conn.key, log_id, { err = err })
      else
        dispatch_batch_result(idx, #queries, result, q.sql, conn)
        gutter.show_success(gh)
        update_log_from_result(conn.key, log_id, result, q.sql)
      end
      if idx < #queries then
        run_batch(queries, conn, idx + 1, bufnr, first_line, had_error, values, target, no_log)
      end
    end)
  end)
  local stmt_nlines = select(2, q.sql:gsub("\n", ""))
  local stmt_end    = (first_line ~= nil) and (first_line + q.line + stmt_nlines) or nil
  gutter.register_request(gh, req_id, stmt_end)
end

--- Persist a completed execution result into the query log.
--- @param conn_key string
--- @param log_id   string
--- @param result   table   server execute response
--- @param sql      string  original query text
update_log_from_result = function(conn_key, log_id, result, sql)
  if result.rows_affected ~= nil then
    log.update(conn_key, log_id, {
      rows_affected = result.rows_affected,
      verb          = detect_operation(sql),
      duration_ms   = result.duration_ms,
      messages      = result.messages,
    })
  else
    local rows = result.rows or {}
    log.update(conn_key, log_id, {
      columns       = result.columns or {},
      rows          = rows,
      rows_returned = #rows,
      rows_total    = result.rows_total,
      duration_ms   = result.duration_ms,
      messages      = result.messages,
    })
  end
end

--- Execute a single SQL statement, updating the results panel and gutter on completion.
--- @param conn     ConnSession
--- @param sql      string
--- @param gh       GutterHandle|nil
--- @param conn_key string
--- @param log_id   string
--- @param end_line integer|nil  0-indexed last line of the query in the source buffer
--- @param values   table<string, string|string[]>|nil  query parameter values
--- @param target   string|nil  results slot the result renders into; see results.activate
local function run_single(conn, sql, gh, conn_key, log_id, end_line, values, target)
  results.show_loading("Executing…")
  local req_id = execute(conn, sql, values,
    function(err, result)
      vim.schedule(function()
        gutter.unregister_request(gh)
        results.activate(target)
        if err then
          results.show_error(err)
          gutter.show_error(gh)
          log.update(conn_key, log_id, { err = err })
          return
        end
        gutter.show_success(gh)
        update_log_from_result(conn_key, log_id, result, sql)
        if result.rows_affected ~= nil then
          dispatch_result(result, sql, conn)
        else
          -- Response received; formatting/rendering a large row set can itself take
          -- a noticeable moment, so surface that as a distinct step from "waiting
          -- on the server". The outer vim.schedule lets this message actually paint
          -- before the (synchronous, blocking) render work below runs.
          results.show_loading("Processing…")
          vim.schedule(function()
            results.activate(target)
            dispatch_result(result, sql, conn)
          end)
        end
      end)
    end,
    function(progress)
      vim.schedule(function()
        results.activate(target)
        results.show_loading(progress.message or progress.status or "…")
      end)
    end)
  gutter.register_request(gh, req_id, end_line)
end

--- Prompt the user when the query range contains write operations and `confirm_writes`
--- is not explicitly disabled for the connection.  Calls `callback(true)` to proceed
--- or `callback(false)` to abort.  Resolves synchronously when no prompt is needed.
--- @param conn       ConnSession
--- @param bufnr      integer|nil
--- @param first_line integer|nil  0-indexed
--- @param query      string
--- @param callback   fun(proceed: boolean)
--- @param unattended boolean|nil  true to refuse, rather than prompt, when a prompt is due
local function check_confirm_writes(conn, bufnr, first_line, query, callback, unattended)
  local params = connections.get(conn.key) or {}
  if params.allow_writes then callback(true) return end
  if not bufnr or first_line == nil then callback(true) return end
  local nlines   = select(2, query:gsub("\n", ""))
  local has_write = ts_queries.has_write_statement(bufnr, first_line, first_line + nlines)
  if not has_write then callback(true) return end
  if unattended then callback(false) return end

  -- One key per answer (common.confirm), Abort first so a reflexive
  -- <CR> runs nothing.
  require("common.confirm").ask("Write operation detected: run it?", function(index)
    if index == 2 then
      callback(true)
    elseif index == 3 then
      connections.set_allow_writes(conn.key)
      callback(true)
    else
      notify.warn("execution aborted")
      callback(false)
    end
  end, { choices = { "&Abort", "&Execute", "Always allow &writes" }, title = "grannos" })
end

--- Prompt for `query`'s parameters when it has any and `conn`'s driver takes
--- them, then call `callback` with the values entered — or with nil straight
--- away when there is nothing to ask. Not called when the prompt is cancelled.
--- Declaration comments are read from the whole of `bufnr` when given, since
--- they usually sit above the statement rather than in it.
--- @param conn     ConnSession
--- @param query    string
--- @param bufnr    integer|nil
--- @param callback fun(values: table<string, string|string[]>|nil)
local function with_params(conn, query, bufnr, callback)
  local dialect = query_params.dialect(conn)
  if not dialect then callback(nil) return end
  local params, err = query_params.find(query, dialect)
  if not params then
    notify.error(err)
    return
  end
  if #params == 0 then callback(nil) return end
  local text = query
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  end
  query_params.prompt(conn.key, params, callback, query_params.declarations(text))
end

--- Execute `query` against `conn`.
--- When treesitter is available and multiple statements are found in the buffer
--- range, they are run as a labelled batch. `{{name}}` / `{{name[]}}` query
--- parameters are prompted for first and bound into every statement.
--- `opts.auto` marks an unattended re-run (the results pane's auto-refresh):
--- it renders into `opts.target`, binds `opts.values` instead of prompting,
--- stays out of the query log, and calls `opts.on_refused` instead of asking
--- to confirm a write.
--- @param conn       ConnSession
--- @param query      string
--- @param bufnr      integer|nil       source buffer (for gutter marks and splitting)
--- @param first_line integer|nil       0-indexed first line of the query in bufnr
--- @param opts       { target: string|nil, auto: boolean|nil, values: table|nil, on_refused: fun()|nil }|nil
function M.run(conn, query, bufnr, first_line, opts)
  opts = opts or {}
  check_confirm_writes(conn, bufnr, first_line, query, function(proceed)
    if not proceed then
      if opts.on_refused then opts.on_refused() end
      return
    end
    local function go(values)
      local target = results.set_conn_name(conn.key, conn.driver_label, bufnr,
        { target = opts.target, auto = opts.auto })
      local ft = (bufnr and vim.api.nvim_buf_is_valid(bufnr)) and vim.bo[bufnr].filetype or ""
      results.set_query(query, ft, bufnr, first_line, values)

      local queries
      if bufnr and first_line ~= nil then
        local nlines   = select(2, query:gsub("\n", ""))
        local end_row  = first_line + nlines
        local splitter = devtools.applies(conn) and devtools or ts_queries
        local stmts    = splitter.statements_in_range(bufnr, first_line, end_row)
        if stmts and #stmts > 1 then
          local first_s = stmts[1]
          local last_s  = stmts[#stmts]
          -- Only split when all statements are fully contained in the queried range.
          -- end_row is exclusive in treesitter, so allow off-by-one vs end_row.
          if first_s.start_row >= first_line and last_s.end_row <= end_row + 1 then
            queries = {}
            for _, s in ipairs(stmts) do
              table.insert(queries, { sql = s.text, line = s.start_row - first_line })
            end
          end
        end
      end

      if queries and #queries > 1 then
        -- Every statement is about to re-run: clear their old marks now rather
        -- than as each one's turn comes, so none shows a result from before.
        local nlines = select(2, query:gsub("\n", ""))
        gutter.clear_range(bufnr, first_line, first_line + nlines)
        results.begin_batch(#queries)
        run_batch(queries, conn, 1, bufnr, first_line, false, values, target, opts.auto)
      else
        local sql      = query
        local log_id   = not opts.auto
            and log.add(conn.key, bufnr, first_line, sql, query_params.used_values(sql, values, query_params.dialect(conn))) or nil
        local gh       = (bufnr and first_line ~= nil) and gutter.show_running(bufnr, first_line) or nil
        local nlines   = select(2, sql:gsub("\n", ""))
        local end_line = (first_line ~= nil) and (first_line + nlines) or nil
        run_single(conn, sql, gh, conn.key, log_id, end_line, values, target)
      end
    end
    if opts.auto then go(opts.values) else with_params(conn, query, bufnr, go) end
  end, opts.auto)
end

return M
