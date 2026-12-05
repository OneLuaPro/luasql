-- scenarios/transactions.lua
-- Checks autocommit, commit and rollback: what another session sees,
-- what an error or DDL does to an open transaction, a transaction begun
-- by SQL in autocommit mode, row counts of DML and what happens to an
-- open transaction when its connection is closed. Then runs transaction
-- loops as leak phases.
--
-- Cases, each runs once:
--   autocommitVisible    autocommit on: a row is visible to another
--                        session at once
--   manualInvisible      autocommit off: not visible before commit()
--   manualCommit         visible after commit()
--   manualRollback       gone after rollback()
--   enableAutocommit     setautocommit(true) with an open transaction
--                        rolls it back (B9 rule 4): the row is gone in
--                        the own session and in another one, and the
--                        transaction counter (backend.transactionCounter)
--                        sees none of the test session
--   autocommitNoTx       autocommit on, no transaction: commit() and
--                        rollback() return true (B9 rule 1)
--   sqlBeginCommit       autocommit on, a transaction begun by SQL
--                        (backend.txBegin): commit() commits it
--   sqlBeginRollback     and rollback() rolls it back (B9 rule 2)
--   sqlBeginTakeover     setautocommit(false) takes it over, the next
--                        commit() commits it (B9 rule 5)
--   sqlBeginAborted      an aborted one is taken over as aborted: the
--                        next commit() gives false and a message; only
--                        where an error aborts the transaction
--                        (backend.transactionLimits.errorAborts)
--   preparedFollowsMode  a prepared statement follows the autocommit
--                        mode at execute time, not at prepare time
--   errorKeepsWork       a failed statement undoes only itself; a limit
--                        if the DBMS aborts the whole transaction
--                        (backend.transactionLimits.errorAborts): then
--                        commit() must give false and a message
--   errorThenRollback    rollback() after a failed statement undoes all
--   ddlCommits           DDL with an open transaction keeps it open; a
--                        limit only with transactionLimits.ddlCommits
--                        (a DBMS that commits at DDL), else it fails
--   savepoint            rollback to a savepoint; a limit if the
--                        rollback fails with the error of
--                        backend.transactionLimits.savepoint (a client
--                        library that loses the savepoint of the user)
--   stmtAcrossCommit     a prepared statement stays usable across
--                        commit() and rollback()
--   rowCounts            row counts of INSERT, UPDATE, DELETE, also 0,
--                        through conn:execute and prepared statements
--   rowCountType         row counts are integers, from conn:execute
--                        and from a prepared statement
--   plsqlAutocommit      a PL/SQL block with DML is committed
--   closeOpen            conn:close() with an open transaction rolls it
--                        back
--   gcOpen               so does closing by the GC
--   closeVariable        and closing a to-be-closed variable
--
-- "Another session" is the admin connection; cases that need it are
-- skipped without one. closeOpen, gcOpen and closeVariable open a
-- connection of their own. Behavior of the DBMS or the driver that
-- differs from what a user would expect counts as a known limitation
-- with its reason (backend.transactionLimits). The cases of a
-- transaction begun by SQL are skipped without backend.txBegin, except
-- sqlBeginCommit, sqlBeginRollback and sqlBeginTakeover where the
-- driver leaves transaction control by SQL undefined
-- (transactionLimits.sqlTxControl, ODBC and ADO): a limit without a
-- call.
--
-- Phases:
--   insertCommit    insert, commit
--   insertRollback  insert, rollback
--   toggleAuto      autocommit on and off in turn, with inserts
--   errorRollback   failing insert, rollback
-- The insert is a prepared statement, without the bind API the literal
-- statement backend.txInsertLiteral through conn:execute.
-- Each phase checks the number of rows at its end; the open
-- transactions of the test session are an extra server counter
-- (backend.transactionCounter), unless it is one of the server counters
-- already. A precheck makes sure the counter sees an open transaction;
-- otherwise the phases fail as invalid.
--
-- Skipped if the backend has no transaction table. Without the bind API
-- (conn:prepare and luasql.type, e.g. luasql.ado) preparedFollowsMode
-- and stmtAcrossCommit are skipped, rowCounts and rowCountType check
-- conn:execute only, and the phases insert through the literal
-- statement backend.txInsertLiteral instead of a prepared one.

local dbutil = require("dbutil")
local phases = require("phases")
local report = require("report")

local transactions = {}

-- Iterations per phase and tier.
local iterations = {
   smoke = 500,
   standard = 10000,
   nightly = 100000,
}

-- Count with a noun, singular for 1: "1 limit", "2 limits".
local function plural(count, noun)
   return string.format("%d %s%s", count, noun, count == 1 and "" or "s")
end

-- Raises an error if a LuaSQL call failed, otherwise returns its result.
local function check(value, err, what)
   if value == nil or value == false then
      error(what .. ": " .. tostring(err), 0)
   end
   return value
end

local function expect(condition, message)
   if not condition then
      error(message, 0)
   end
end

-- Executes SQL on a connection and returns its result (a row count for
-- DML). Raises an error on failure; a cursor is closed.
local function exec(conn, sql, what)
   local result, err = conn:execute(sql)
   check(result, err, what or sql)
   if type(result) ~= "number" then
      result:close()
   end
   return result
end

local function setAutocommit(conn, on)
   local ok, err = conn:setautocommit(on)
   check(ok, err, "setautocommit")
end

local function commit(conn)
   local ok, err = conn:commit()
   check(ok, err, "commit")
end

local function rollback(conn)
   local ok, err = conn:rollback()
   check(ok, err, "rollback")
end

local function prepare(conn, sql)
   local stmt, err = conn:prepare(sql)
   return check(stmt, err, "prepare")
end

local function closeStatement(stmt)
   local ok, err = stmt:close()
   check(ok, err, "close statement")
end

-- Inserts row id on conn; returns the row count.
local function insertRow(ctx, conn, id)
   return exec(conn, string.format(ctx.backend.txInsertLiteral, id),
               "insert")
end

local function insertParams(ctx, id)
   return { { id, ctx.types.int }, { "x", ctx.types.string } }
end

-- Executes a prepared statement; returns the row count.
local function executeStatement(stmt, params)
   local result, err = stmt:execute(params)
   return check(result, err, "execute")
end

local function countRows(conn, sql)
   local value, err = dbutil.queryValue(conn, sql)
   return math.tointeger(tonumber(check(value, err, "count")))
end

-- Rows with this id as the test session sees them (its own changes
-- included).
local function countOwn(ctx, id)
   return countRows(ctx.testConn, string.format(ctx.backend.txCount, id))
end

-- Rows with this id as another session sees them (committed only).
local function countOther(ctx, id)
   return countRows(ctx.adminConn,
                    string.format(ctx.backend.txCountOther, ctx.testUser,
                                  id))
end

local function countAll(ctx)
   return countRows(ctx.testConn, ctx.backend.txCountAll)
end

-- Case functions. Each one starts with autocommit on and an empty
-- table. Returns nothing for a pass, or "limit" and the reason; raises
-- an error on failure.

local function autocommitVisible(ctx)
   insertRow(ctx, ctx.testConn, 1)
   expect(countOther(ctx, 1) == 1, "row not visible to another session")
end

local function manualInvisible(ctx)
   setAutocommit(ctx.testConn, false)
   insertRow(ctx, ctx.testConn, 1)
   expect(countOwn(ctx, 1) == 1, "row not visible in the own session")
   expect(countOther(ctx, 1) == 0,
          "uncommitted row visible to another session")
end

local function manualCommit(ctx)
   setAutocommit(ctx.testConn, false)
   insertRow(ctx, ctx.testConn, 1)
   commit(ctx.testConn)
   expect(countOther(ctx, 1) == 1,
          "row not visible to another session after commit")
end

local function manualRollback(ctx)
   setAutocommit(ctx.testConn, false)
   insertRow(ctx, ctx.testConn, 1)
   rollback(ctx.testConn)
   expect(countOwn(ctx, 1) == 0, "row still there after rollback")
   if ctx.adminConn then
      expect(countOther(ctx, 1) == 0,
             "row visible to another session after rollback")
   end
end

-- B9 rule 4: turning autocommit on rolls back the open transaction in
-- all drivers. The row is gone in the own session and in another one,
-- and the transaction counter sees no open transaction of the test
-- session (both only with the admin connection, the counter only where
-- the backend has one).
local function enableAutocommit(ctx)
   setAutocommit(ctx.testConn, false)
   insertRow(ctx, ctx.testConn, 1)
   setAutocommit(ctx.testConn, true)
   expect(countOwn(ctx, 1) == 0,
          "row of the open transaction still there after"
             .. " setautocommit(true)")
   if not ctx.adminConn then
      return
   end
   expect(countOther(ctx, 1) == 0,
          "row visible to another session after setautocommit(true)")
   local counter = ctx.backend.transactionCounter
   if counter then
      local open = phases.readCounter(ctx, counter, phases.sessionId(ctx))
      expect(open == 0, string.format("%s is %d after setautocommit(true),"
                .. " expected 0", counter.label, open))
   end
end

-- Inserts row id a second time, which must fail.
local function insertDuplicate(ctx, id)
   local result = ctx.testConn:execute(
      string.format(ctx.backend.txInsertLiteral, id))
   expect(result == nil, "duplicate key not rejected")
end

-- Expects true from commit(), rollback() or setautocommit().
local function expectTrue(what, ok, err)
   expect(ok == true, string.format("%s: expected true, got %s (%s)",
                                    what, tostring(ok), tostring(err)))
end

-- B9 rule 1: without a transaction commit() and rollback() in
-- autocommit mode return true.
local function autocommitNoTx(ctx)
   expectTrue("commit without a transaction", ctx.testConn:commit())
   expectTrue("rollback without a transaction", ctx.testConn:rollback())
end

-- The reason why a transaction begun by SQL is not checked: the driver
-- leaves transaction control by SQL undefined
-- (transactionLimits.sqlTxControl), else nil.
local function sqlTxControl(ctx)
   return (ctx.backend.transactionLimits or {}).sqlTxControl
end

-- Begins a transaction by SQL (backend.txBegin) in autocommit mode and
-- inserts row id in it.
local function beginBySql(ctx, id)
   exec(ctx.testConn, ctx.backend.txBegin, "begin by SQL")
   insertRow(ctx, ctx.testConn, id)
end

-- B9 rule 2: commit() commits a transaction begun by SQL.
local function sqlBeginCommit(ctx)
   if sqlTxControl(ctx) then
      return "limit", sqlTxControl(ctx)
   end
   beginBySql(ctx, 1)
   expect(countOther(ctx, 1) == 0,
          "row visible to another session before commit")
   commit(ctx.testConn)
   expect(countOther(ctx, 1) == 1,
          "row not visible to another session after commit")
end

-- B9 rule 2: rollback() rolls back a transaction begun by SQL.
local function sqlBeginRollback(ctx)
   if sqlTxControl(ctx) then
      return "limit", sqlTxControl(ctx)
   end
   beginBySql(ctx, 1)
   rollback(ctx.testConn)
   expect(countOwn(ctx, 1) == 0, "row still there after rollback")
   if ctx.adminConn then
      expect(countOther(ctx, 1) == 0,
             "row visible to another session after rollback")
   end
end

-- B9 rule 5: setautocommit(false) takes over a transaction begun by SQL
-- and begins no new one; the next commit() commits it.
local function sqlBeginTakeover(ctx)
   if sqlTxControl(ctx) then
      return "limit", sqlTxControl(ctx)
   end
   beginBySql(ctx, 1)
   setAutocommit(ctx.testConn, false)
   expect(countOwn(ctx, 1) == 1, "row lost at setautocommit(false)")
   expect(countOther(ctx, 1) == 0,
          "row visible to another session after setautocommit(false)")
   commit(ctx.testConn)
   expect(countOther(ctx, 1) == 1,
          "row not visible to another session after commit")
end

-- B9 rule 5 with an aborted transaction: taken over as aborted, the
-- next commit() gives false and a message (B1a).
local function sqlBeginAborted(ctx)
   beginBySql(ctx, 1)
   insertDuplicate(ctx, 1)
   setAutocommit(ctx.testConn, false)
   local ok, err = ctx.testConn:commit()
   expect(ok == false and type(err) == "string",
          "commit of the aborted transaction: expected false and a"
             .. " message, got " .. tostring(ok))
   expect(countOwn(ctx, 1) == 0,
          "row of the aborted transaction was committed")
end

local function preparedFollowsMode(ctx)
   local conn = ctx.testConn
   -- Prepared while autocommit is on.
   local stmt = prepare(conn, ctx.backend.txInsert)
   local ok, err = pcall(function()
      setAutocommit(conn, false)
      executeStatement(stmt, insertParams(ctx, 1))
      expect(countOther(ctx, 1) == 0,
             "committed at once after autocommit was turned off")
      rollback(conn)
      setAutocommit(conn, true)
      executeStatement(stmt, insertParams(ctx, 2))
      expect(countOther(ctx, 2) == 1,
             "not committed after autocommit was turned on")
   end)
   closeStatement(stmt)
   if not ok then
      error(err, 0)
   end
end

-- A DBMS that aborts the whole transaction at an error
-- (transactionLimits.errorAborts) rejects the statements after it; then
-- commit() must give false and a message and keep nothing.
local function errorKeepsWork(ctx)
   local conn = ctx.testConn
   setAutocommit(conn, false)
   insertRow(ctx, conn, 1)
   insertDuplicate(ctx, 1)
   local aborts = (ctx.backend.transactionLimits or {}).errorAborts
   local result, err = conn:execute(string.format(
      ctx.backend.txInsertLiteral, 2))
   if aborts and result == nil and tostring(err):find(aborts.error) then
      local ok, commitErr = conn:commit()
      expect(ok == false and type(commitErr) == "string",
             "commit of the aborted transaction: expected false and a"
                .. " message, got " .. tostring(ok))
      expect(countOwn(ctx, 1) == 0 and countOwn(ctx, 2) == 0,
             "rows of the aborted transaction were committed")
      return "limit", aborts.reason
   end
   check(result, err, "insert")
   commit(conn)
   expect(countOwn(ctx, 1) == 1, "row before the failed statement lost")
   expect(countOwn(ctx, 2) == 1, "row after the failed statement lost")
end

local function errorThenRollback(ctx)
   setAutocommit(ctx.testConn, false)
   insertRow(ctx, ctx.testConn, 1)
   insertDuplicate(ctx, 1)
   rollback(ctx.testConn)
   expect(countOwn(ctx, 1) == 0, "row still there after rollback")
end

-- DDL with an open transaction, then rollback(): the row must be gone.
-- A DBMS that commits at DDL is the limit transactionLimits.ddlCommits;
-- without the key the case fails.
local function ddlCommits(ctx)
   local conn = ctx.testConn
   setAutocommit(conn, false)
   insertRow(ctx, conn, 1)
   exec(conn, ctx.backend.txDdl, "DDL")
   rollback(conn)
   exec(conn, ctx.backend.txDdlUndo, "undo DDL")
   if countOwn(ctx, 1) == 1 then
      local reason = (ctx.backend.transactionLimits or {}).ddlCommits
      expect(reason ~= nil, "DDL committed the open transaction")
      return "limit", reason
   end
end

-- A client library that loses the savepoint of the user
-- (transactionLimits.savepoint, e.g. psqlODBC with its own savepoint
-- per statement) makes the rollback to it fail with its error: a limit.
local function savepoint(ctx)
   local conn = ctx.testConn
   setAutocommit(conn, false)
   insertRow(ctx, conn, 1)
   exec(conn, ctx.backend.txSavepoint, "savepoint")
   insertRow(ctx, conn, 2)
   local limit = (ctx.backend.transactionLimits or {}).savepoint
   local result, err = conn:execute(ctx.backend.txRollbackToSavepoint)
   if result == nil and limit and tostring(err):find(limit.error) then
      return "limit", limit.reason
   end
   check(result, err, "rollback to savepoint")
   if type(result) ~= "number" then
      result:close()
   end
   commit(conn)
   expect(countOwn(ctx, 1) == 1, "row before the savepoint lost")
   expect(countOwn(ctx, 2) == 0, "row after the savepoint kept")
end

local function stmtAcrossCommit(ctx)
   local conn = ctx.testConn
   setAutocommit(conn, false)
   local stmt = prepare(conn, ctx.backend.txInsert)
   local ok, err = pcall(function()
      executeStatement(stmt, insertParams(ctx, 1))
      commit(conn)
      executeStatement(stmt, insertParams(ctx, 2))
      rollback(conn)
      executeStatement(stmt, insertParams(ctx, 3))
      commit(conn)
   end)
   closeStatement(stmt)
   if not ok then
      error(err, 0)
   end
   expect(countOwn(ctx, 1) == 1 and countOwn(ctx, 2) == 0
          and countOwn(ctx, 3) == 1, "wrong rows after commit/rollback")
end

local function expectRows(what, actual, expected)
   expect(actual == expected, string.format("%s: %s rows, expected %d",
                                            what, tostring(actual),
                                            expected))
end

local function rowCounts(ctx)
   local backend = ctx.backend
   local conn = ctx.testConn
   expectRows("insert", insertRow(ctx, conn, 1), 1)
   expectRows("insert select",
              exec(conn, string.format(backend.txInsertSelect, 1, 5)), 5)
   expectRows("update", exec(conn, backend.txUpdateAll), 6)
   expectRows("update none", exec(conn, backend.txUpdateNone), 0)
   expectRows("delete", exec(conn, string.format(backend.txDeleteAbove, 3)),
              3)
   -- The prepared half needs the bind API.
   if not dbutil.hasBindApi(ctx) then
      return
   end
   local insert = prepare(conn, backend.txInsert)
   local delete = prepare(conn, backend.txDeleteAboveBind)
   local ok, err = pcall(function()
      local int = ctx.types.int
      expectRows("prepared insert",
                 executeStatement(insert, insertParams(ctx, 10)), 1)
      expectRows("prepared delete none",
                 executeStatement(delete, { { 100, int } }), 0)
      expectRows("prepared delete",
                 executeStatement(delete, { { 1, int } }), 3)
   end)
   closeStatement(insert)
   closeStatement(delete)
   if not ok then
      error(err, 0)
   end
end

local function rowCountType(ctx)
   local counts = { insertRow(ctx, ctx.testConn, 1) }
   -- The count of a prepared statement needs the bind API.
   if dbutil.hasBindApi(ctx) then
      local stmt = prepare(ctx.testConn, ctx.backend.txInsert)
      local ok, fromStatement = pcall(executeStatement, stmt,
                                      insertParams(ctx, 2))
      closeStatement(stmt)
      if not ok then
         error(fromStatement, 0)
      end
      counts[2] = fromStatement
   end
   for _, value in ipairs(counts) do
      expect(math.type(value) == "integer", "row count is a "
                .. (math.type(value) or type(value)))
   end
end

local function plsqlAutocommit(ctx)
   exec(ctx.testConn, string.format(ctx.backend.txPlsqlInsert, 1),
        "PL/SQL block")
   expect(countOther(ctx, 1) == 1,
          "row of the PL/SQL block not visible to another session")
end

-- Opens another test connection with an open transaction that inserted
-- row id; returns the connection.
local function openWithTransaction(ctx, id)
   local conn, err = ctx.openTestConnection()
   check(conn, err, "open connection")
   local ok, insertErr = pcall(function()
      setAutocommit(conn, false)
      insertRow(ctx, conn, id)
   end)
   if not ok then
      conn:close()
      error(insertErr, 0)
   end
   return conn
end

-- Closing a connection rolls back its open transaction, so only
-- explicitly committed changes are kept (the DBMS may commit at logoff,
-- the driver has to roll back first).
local function expectRolledBack(ctx, how)
   expect(countOther(ctx, 1) == 0,
          "open transaction committed when " .. how)
end

local function closeOpen(ctx)
   local conn = openWithTransaction(ctx, 1)
   local ok, err = conn:close()
   check(ok, err, "close connection")
   expectRolledBack(ctx, "closing the connection")
end

-- Leaves the connection to the GC; a separate function, so no stack
-- slot keeps it alive.
local function dropWithTransaction(ctx, id)
   openWithTransaction(ctx, id)
end

local function gcOpen(ctx)
   dropWithTransaction(ctx, 1)
   collectgarbage("collect")
   collectgarbage("collect")
   expectRolledBack(ctx, "the GC closed the connection")
end

-- Leaves the scope of a to-be-closed variable holding the connection.
local function closeAtScopeEnd(ctx, id)
   local conn <close> = openWithTransaction(ctx, id)
   expect(conn ~= nil, "no connection")
end

local function closeVariable(ctx)
   closeAtScopeEnd(ctx, 1)
   expectRolledBack(ctx, "a to-be-closed variable closed the connection")
end

local caseList = {
   { name = "autocommitVisible", run = autocommitVisible,
     needsAdmin = true },
   { name = "manualInvisible", run = manualInvisible, needsAdmin = true },
   { name = "manualCommit", run = manualCommit, needsAdmin = true },
   { name = "manualRollback", run = manualRollback },
   { name = "enableAutocommit", run = enableAutocommit },
   { name = "autocommitNoTx", run = autocommitNoTx },
   { name = "sqlBeginCommit", run = sqlBeginCommit, needsAdmin = true,
     needsTxBegin = true },
   { name = "sqlBeginRollback", run = sqlBeginRollback,
     needsTxBegin = true },
   { name = "sqlBeginTakeover", run = sqlBeginTakeover, needsAdmin = true,
     needsTxBegin = true },
   { name = "sqlBeginAborted", run = sqlBeginAborted,
     needs = { "txBegin" }, needsErrorAborts = true },
   { name = "preparedFollowsMode", run = preparedFollowsMode,
     needsAdmin = true, usesBindApi = true },
   { name = "errorKeepsWork", run = errorKeepsWork },
   { name = "errorThenRollback", run = errorThenRollback },
   { name = "ddlCommits", run = ddlCommits, needs = { "txDdl" } },
   { name = "savepoint", run = savepoint, needs = { "txSavepoint" } },
   { name = "stmtAcrossCommit", run = stmtAcrossCommit, usesBindApi = true },
   { name = "rowCounts", run = rowCounts },
   { name = "rowCountType", run = rowCountType },
   { name = "plsqlAutocommit", run = plsqlAutocommit, needsAdmin = true,
     needs = { "txPlsqlInsert" } },
   { name = "closeOpen", run = closeOpen, needsAdmin = true,
     needsConnect = true },
   { name = "gcOpen", run = gcOpen, needsAdmin = true,
     needsConnect = true },
   { name = "closeVariable", run = closeVariable, needsAdmin = true,
     needsConnect = true },
}

-- Returns why a case is skipped, or nil.
local function skipReason(ctx, case)
   if case.usesBindApi and not dbutil.hasBindApi(ctx) then
      return dbutil.noBindApiReason
   end
   if case.needsAdmin and not ctx.adminConn then
      return "no admin connection"
   end
   if case.needsConnect and not ctx.openTestConnection then
      return "cannot open another connection"
   end
   for _, key in ipairs(case.needs or {}) do
      if not ctx.backend[key] then
         return "backend has no " .. key
      end
   end
   -- Without txBegin a limit if the backend gives the reason.
   if case.needsTxBegin and not ctx.backend.txBegin
      and not sqlTxControl(ctx) then
      return "backend has no txBegin"
   end
   if case.needsErrorAborts
      and not (ctx.backend.transactionLimits or {}).errorAborts then
      return "the DBMS does not abort a transaction on error"
   end
   return nil
end

-- No open transaction, autocommit on, empty table. Where the backend
-- has txBegin, ROLLBACK by SQL ends a transaction begun by SQL that a
-- driver left open; its result is ignored, as there may be none.
-- Raises an error on failure.
local function resetState(ctx)
   rollback(ctx.testConn)
   setAutocommit(ctx.testConn, true)
   if ctx.backend.txBegin then
      ctx.testConn:execute("ROLLBACK")
   end
   exec(ctx.testConn, ctx.backend.txDeleteAll, "clear table")
end

-- Runs all cases, prints failures, limits, skips and a summary.
-- Returns the number of failed cases and of limits.
local function runCases(ctx)
   print("  cases:")
   local passed, limits, failed, skipped = 0, 0, 0, 0
   for _, case in ipairs(caseList) do
      local prefix = string.format("    %-19s ", case.name)
      local reason = skipReason(ctx, case)
      if reason then
         skipped = skipped + 1
         report.print(prefix, "skipped: " .. reason, "skip")
      else
         local ok, status, message = pcall(function()
            resetState(ctx)
            return case.run(ctx)
         end)
         if not ok then
            status, message = "fail", status
         end
         -- The next case starts clean, also after a failure.
         local resetOk, resetErr = pcall(resetState, ctx)
         if status ~= "fail" and not resetOk then
            status, message = "fail", "reset: " .. tostring(resetErr)
         end
         if status == nil then
            passed = passed + 1
            if report.verbose then
               report.print(prefix, "passed", "pass")
            end
         elseif status == "limit" then
            limits = limits + 1
            report.print(prefix, "limit: " .. tostring(message), "limit")
         else
            failed = failed + 1
            report.print(prefix, "FAILED: " .. tostring(message), "fail")
         end
      end
   end
   report.print("    ", string.format("%d passed, %s, %d failed, %d skipped",
                                    passed, plural(limits, "limit"), failed,
                                    skipped), failed > 0 and "fail" or "pass")
   return failed, limits
end

-- Phases. The shared state holds the insert of the phase and the number
-- of rows that must be in the table at the end.

-- The insert of a phase: with the bind API the prepared statement
-- backend.txInsert, otherwise the literal statement
-- backend.txInsertLiteral through conn:execute. try(id) returns what
-- the execute returns; close() frees the statement.
local function newInsert(ctx)
   if dbutil.hasBindApi(ctx) then
      local stmt = prepare(ctx.testConn, ctx.backend.txInsert)
      return {
         try = function(id)
            return stmt:execute(insertParams(ctx, id))
         end,
         close = function()
            closeStatement(stmt)
         end,
      }
   end
   local conn, sql = ctx.testConn, ctx.backend.txInsertLiteral
   return {
      try = function(id)
         return conn:execute(string.format(sql, id))
      end,
      close = function() end,
   }
end

-- Inserts row id with the insert of the phase; returns the row count.
local function insertWith(shared, id)
   local result, err = shared.insert.try(id)
   return check(result, err, "execute")
end

local function setupManual(ctx)
   setAutocommit(ctx.testConn, false)
   return { insert = newInsert(ctx), expected = 0 }
end

-- Row 0 is committed first; every iteration inserts it again.
local function setupError(ctx)
   local shared = { insert = newInsert(ctx), expected = 1 }
   insertWith(shared, 0)
   setAutocommit(ctx.testConn, false)
   return shared
end

local function finishPhase(ctx, shared)
   shared.insert.close()
   -- Rolls back what a failed step may have left open.
   setAutocommit(ctx.testConn, true)
   local rows = countAll(ctx)
   exec(ctx.testConn, ctx.backend.txDeleteAll, "clear table")
   expect(rows == shared.expected,
          string.format("%d rows in the table, expected %d", rows,
                        shared.expected))
end

local function insertCommitStep(ctx, i, shared)
   insertWith(shared, i)
   commit(ctx.testConn)
   shared.expected = shared.expected + 1
end

local function insertRollbackStep(ctx, i, shared)
   insertWith(shared, i)
   rollback(ctx.testConn)
end

-- Even iterations with autocommit, odd ones without; of those, every
-- second one is committed, the others rolled back.
local function toggleAutoStep(ctx, i, shared)
   local conn = ctx.testConn
   local auto = i % 2 == 0
   setAutocommit(conn, auto)
   insertWith(shared, i)
   if auto then
      shared.expected = shared.expected + 1
   elseif i % 4 == 1 then
      commit(conn)
      shared.expected = shared.expected + 1
   else
      rollback(conn)
   end
end

local function errorRollbackStep(ctx, _, shared)
   local result = shared.insert.try(0)
   expect(result == nil, "duplicate key not rejected")
   rollback(ctx.testConn)
end

-- Precheck of the phases: the transaction counter must see an open
-- transaction of the test session, or "open tx 0 -> 0" would test
-- nothing. Returns why, or nil; also nil without admin connection or
-- counter.
local function checkTransactionCounter(ctx)
   local counter = ctx.backend.transactionCounter
   if not ctx.adminConn or not counter then
      return nil
   end
   local conn = ctx.testConn
   local ok, result = pcall(function()
      local sid = phases.sessionId(ctx)
      setAutocommit(conn, false)
      insertRow(ctx, conn, -1)
      local open = phases.readCounter(ctx, counter, sid)
      rollback(conn)
      local closed = phases.readCounter(ctx, counter, sid)
      return open == 1 and closed == 0
   end)
   pcall(rollback, conn)
   pcall(setAutocommit, conn, true)
   if not ok then
      return "transaction counter check failed: " .. tostring(result)
   end
   if not result then
      return "transaction counter does not see open transactions"
   end
   return nil
end

local phaseList = {
   { name = "insertCommit", precheck = checkTransactionCounter,
     setup = setupManual, step = insertCommitStep, finish = finishPhase },
   { name = "insertRollback", precheck = checkTransactionCounter,
     setup = setupManual, step = insertRollbackStep,
     finish = finishPhase },
   { name = "toggleAuto", precheck = checkTransactionCounter,
     setup = setupManual, step = toggleAutoStep, finish = finishPhase },
   { name = "errorRollback", precheck = checkTransactionCounter,
     setup = setupError, step = errorRollbackStep, finish = finishPhase },
}

-- ctx: tier, driver, backend, testConn, adminConn (may be nil),
-- testUser, openTestConnection (may be nil)
-- Returns true and optionally a note on known limitations, "skipped"
-- and the reason if it skips itself, or nil and an error message.
function transactions.run(ctx)
   local backend = ctx.backend
   local conn = ctx.testConn
   if backend.txTableCreate == nil then
      return "skipped", "backend has no transaction table"
   end
   local count = iterations[ctx.tier]
   if not count then
      return nil, "unknown tier: " .. tostring(ctx.tier)
   end

   -- The open transactions of the test session as extra counter, unless
   -- it is one of the server counters already (Firebird).
   local counters = {}
   local listed = false
   for _, counter in ipairs(backend.serverCounters or {}) do
      counters[#counters + 1] = counter
      listed = listed or counter == backend.transactionCounter
   end
   if not listed then
      counters[#counters + 1] = backend.transactionCounter
   end

   local txCtx = {
      backend = backend,
      testConn = conn,
      adminConn = ctx.adminConn,
      types = ctx.driver.type,
      testUser = ctx.testUser,
      openTestConnection = ctx.openTestConnection,
      serverCounters = counters,
   }

   -- Tables left behind by an aborted run are dropped first.
   dbutil.exec(conn, backend.txTableDrop)
   if backend.txDdlUndo then
      dbutil.exec(conn, backend.txDdlUndo)
   end
   local ok, err = dbutil.exec(conn, backend.txTableCreate)
   if not ok then
      return nil, "creating transaction table: " .. err
   end

   local casesOk, failed, limits = pcall(runCases, txCtx)
   local phasesOk, phasesResult, phasesErr
   if casesOk then
      phasesOk, phasesResult, phasesErr = pcall(phases.run, txCtx,
                                                phaseList, count)
   end

   pcall(resetState, txCtx)
   ok, err = dbutil.exec(conn, backend.txTableDrop)
   if not ok then
      report.print("  warning: ", "cannot drop transaction table: "
                   .. err, "note")
   end

   if not casesOk then
      return nil, tostring(failed)
   end
   if not phasesOk then
      return nil, tostring(phasesResult)
   end
   local problems = {}
   if failed > 0 then
      problems[#problems + 1] = plural(failed, "case") .. " failed"
   end
   if not phasesResult then
      problems[#problems + 1] = phasesErr
   end
   if #problems > 0 then
      return nil, table.concat(problems, "; ")
   end
   if limits > 0 then
      return true, plural(limits, "known limitation")
   end
   return true
end

return transactions
