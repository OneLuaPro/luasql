-- scenarios/connectionLoss.lua
-- Kills the server session of a connection of its own (never the test
-- connection) and checks that every later call on that connection
-- fails cleanly: a message about the lost connection with nil (execute,
-- fetch) or false (commit, rollback, setautocommit), as the error
-- convention says (README, "Error convention"); no crash, no hang.
-- Closing must work afterwards and nothing may stay behind.
-- The kill is done on the admin connection (backend.killSession);
-- without it the scenario is skipped.
--
-- Cases, each with a new connection:
--   killIdle            kill, then execute twice
--   killDuringFetch     kill while a cursor over many rows is open;
--                       rows already on the client may still come
--   killDuringLobFetch  the same with a temporary CLOB per row
--   killFetchPrefetch0, killFetchPrefetch1000, killLobPrefetch0,
--   killLobPrefetch1000
--                       killDuringFetch and killDuringLobFetch with
--                       the driver option prefetch set to 0 and 1000:
--                       with 1000, hundreds of rows may still come from
--                       the client buffer before the error; skipped if
--                       the backend declares no option prefetch
--   killWithStmt        kill, then execute a prepared statement
--   killStmtCursor      with autocommit on and off in turn: a prepared
--                       statement with an open cursor over many rows,
--                       and one without a cursor; kill, fetch until the
--                       error, close the cursor, execute both
--                       statements (they must fail), close them and the
--                       connection
--   killInTransaction   autocommit off, insert, kill, commit: commit
--                       fails and the row is not on the server
--   killThenGc          kill, drop connection and cursor without
--                       closing; the GC frees them and the environment
--   killThenReconnect   a new connection on the same environment
--                       works after the kill
--   killThenAutocommit  autocommit off, insert a row, kill: commit
--                       must fail (never a limit); then
--                       setautocommit(true) must fail (the rollback it
--                       needs cannot run), a second time as well; the
--                       driver options are unchanged, rollback and
--                       commit fail, close works, the row is not on
--                       the server. A true of a call after the commit
--                       is a limit only if backend.lossLimits.endAfterKill
--                       lists the call (calls: "setautocommit",
--                       "rollback", "commit"; e.g. a client that takes
--                       the lost transaction as rolled back); a call
--                       not listed must give false and a message
--
-- Phases:
--   killLoop       connect, query, kill, failing call, close; checks
--                  memory and the sessions of the test user
--   killFetchLoop  connect, open a cursor over many rows (every second
--                  iteration one with a temporary CLOB per row, if the
--                  backend has clobRowsLiteral), fetch a few rows, kill,
--                  fetch until the error, close cursor and connection;
--                  what the client keeps for an open cursor of a lost
--                  connection must be freed. Two of four iterations
--                  run with autocommit off, so the cursor reads in a
--                  transaction of the connection; with prepare(), every
--                  third cursor over many rows comes from a prepared
--                  statement, which is executed after the kill (it
--                  must fail) and closed
--
-- A driver that reads the whole result of a query at the execute
-- (backend.resultOnClient, e.g. luasql.postgres) gives all rows of an
-- open cursor after the kill: the cursor must then end normally (fetch
-- gives nil without a message) instead of with the error.
--
-- Sessions are counted without those in status KILLED
-- (backend.liveSessionCountQuery): Oracle removes a killed session from
-- v$session only after a few seconds, independent of the client.
--
-- A kill while a statement runs on the server needs a second thread;
-- it belongs to the threads scenario.

local dbutil = require("dbutil")
local phases = require("phases")
local report = require("report")

local connectionLoss = {}

-- Iterations of the phases per tier; a logon and a kill per
-- iteration.
local iterations = {
   smoke = 20,
   standard = 200,
   nightly = 1000,
}

-- Rows read before the kill in the fetch cases.
local rowsBeforeKill = 3

-- Rows per cursor and characters added per row in killDuringLobFetch.
local lobRowCount = 50
local lobRowSize = 100

-- Full GC cycles at most until an object is collected.
local maxGcCycles = 8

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

-- Killed connections on which a call already gave a message about the
-- lost connection (weak keys).
local lostSeen = setmetatable({}, { __mode = "k" })

-- Raises an error unless a LuaSQL call on the killed connection conn
-- failed with result 'expected' (nil, or false for commit, rollback and
-- setautocommit) and a message about the lost connection (one of
-- backend.lostConnectionErrors). Once a call on conn has matched, later
-- calls on it may give any message: the client library may then answer
-- with a text of its own, e.g. in the language of Windows.
local function expectLost(ctx, conn, what, expected, value, err)
   expect(value == expected, string.format("%s: expected %s and an error,"
          .. " got %s", what, tostring(expected), tostring(value)))
   expect(type(err) == "string" and err ~= "",
          what .. ": failed without an error message")
   if lostSeen[conn] then
      return
   end
   for _, pattern in ipairs(ctx.backend.lostConnectionErrors or {}) do
      if err:find(pattern) then
         lostSeen[conn] = true
         return
      end
   end
   error(what .. ": unexpected error: " .. err, 0)
end

local function open(ctx, env)
   local conn, err = ctx.openTestConnection(env)
   return check(conn, err, "connect")
end

local function query(ctx, conn)
   local value, err = dbutil.queryValue(conn, ctx.backend.singleRowQuery)
   check(value, err, "query")
end

local function closeObject(object, what)
   local ok, err = object:close()
   check(ok, err, "close " .. what)
end

-- Kills the server session of conn on the admin connection.
local function kill(ctx, conn)
   local backend = ctx.backend
   local value, err = dbutil.queryValue(conn, backend.sessionIdQuery)
   local sid = math.tointeger(tonumber(check(value, err, "session id")))
   value, err = dbutil.queryValue(ctx.adminConn,
                                  string.format(backend.serialQuery, sid))
   local serial = math.tointeger(tonumber(check(value, err, "serial")))
   local ok
   ok, err = dbutil.exec(ctx.adminConn,
                         string.format(backend.killSession, sid, serial))
   check(ok, err, "kill session")
end

-- Number of sessions of the test user.
local function sessionCount(ctx)
   local value, err = dbutil.queryValue(ctx.adminConn, ctx.sessionQuery)
   check(value, err, "count sessions")
   return math.tointeger(tonumber(value))
end

local function expectSessions(ctx, expected, what)
   local count = sessionCount(ctx)
   if count ~= expected then
      error(string.format("%s: %d sessions of the test user, expected %d",
                          what, count, expected), 0)
   end
end

-- Fetches from cur of the killed connection conn after the kill until
-- an error comes; rows first .. limit are left. Rows already on the
-- client may still arrive, but each must be the right one (row k is
-- expectedRow(k)); a normal end of the result is wrong, unless the
-- whole result is on the client (backend.resultOnClient): then all rows
-- must come, and the end.
local function fetchUntilLost(ctx, conn, cur, first, limit, expectedRow)
   local onClient = ctx.backend.resultOnClient
   for k = first, limit do
      local row, err = cur:fetch({})
      if row == nil then
         expect(not onClient, string.format("fetch after the kill: row %d"
                   .. " of a result on the client did not come: %s", k,
                   tostring(err)))
         expectLost(ctx, conn, "fetch after the kill", nil, row, err)
         return
      end
      expect(row[1] == expectedRow(k), string.format("fetch after the"
                .. " kill: row %d has a wrong value", k))
   end
   if onClient then
      local row, err = cur:fetch({})
      expect(row == nil and err == nil, "fetch after the kill: expected"
             .. " the end of the result after its last row, got "
             .. tostring(row) .. ", " .. tostring(err))
      return
   end
   error("fetch after the kill: all rows arrived", 0)
end

-- Value of a driver option of conn, nil if the driver does not know it
-- (getoption raises an error for an unknown option).
local function option(conn, name)
   if conn.getoption == nil then
      return nil
   end
   local ok, value = pcall(conn.getoption, conn, name)
   if ok then
      return value
   end
   return nil
end

-- Sets the driver option prefetch of conn, if a value is given.
local function setPrefetch(conn, value)
   if value then
      check(conn:setoption("prefetch", value))
   end
end

-- Phases.

local function killLoopStep(ctx)
   local conn = open(ctx)
   query(ctx, conn)
   kill(ctx, conn)
   local cur, err = conn:execute(ctx.backend.singleRowQuery)
   expectLost(ctx, conn, "execute after the kill", nil, cur, err)
   closeObject(conn, "connection")
end

-- The cursor of a lost connection: rows already on the client may
-- still come, then the error; closing the cursor and the connection
-- must free what the client kept for it.
local function killFetchLoopStep(ctx, i)
   local conn = open(ctx)
   if i % 4 >= 2 then
      check(conn:setautocommit(false), nil, "setautocommit(false)")
   end
   local stmt, cur, limit, expectedRow
   if i % 2 == 0 and ctx.backend.clobRowsLiteral then
      cur = check(conn:execute(string.format(ctx.backend.clobRowsLiteral,
                                             lobRowSize, lobRowCount)))
      limit = lobRowCount
      expectedRow = function(k) return string.rep("x", k * lobRowSize) end
   else
      if i % 3 == 0 and conn.prepare ~= nil then
         stmt = check(conn:prepare(ctx.backend.manyRowsQuery))
         cur = check(stmt:execute())
      else
         cur = check(conn:execute(ctx.backend.manyRowsQuery))
      end
      limit = ctx.backend.manyRowsCount
      expectedRow = function(k) return k end
   end
   for k = 1, rowsBeforeKill do
      check(cur:fetch({}), nil, "fetch row " .. k)
   end
   kill(ctx, conn)
   fetchUntilLost(ctx, conn, cur, rowsBeforeKill + 1, limit, expectedRow)
   -- The failed fetch may have closed the cursor already.
   pcall(cur.close, cur)
   if stmt then
      local again, err = stmt:execute()
      expectLost(ctx, conn, "execute of the statement after the kill", nil,
                 again, err)
      closeObject(stmt, "statement")
   end
   closeObject(conn, "connection")
end

local phaseList = {
   { name = "killLoop", step = killLoopStep },
   { name = "killFetchLoop", step = killFetchLoopStep },
}

-- Cases. Each returns nothing for a pass, or "limit" and the reason;
-- raises an error on failure.

local function killIdleCase(ctx)
   local base = sessionCount(ctx)
   local conn = open(ctx)
   query(ctx, conn)
   kill(ctx, conn)
   local cur, err = conn:execute(ctx.backend.singleRowQuery)
   expectLost(ctx, conn, "first execute", nil, cur, err)
   cur, err = conn:execute(ctx.backend.singleRowQuery)
   expectLost(ctx, conn, "second execute", nil, cur, err)
   closeObject(conn, "connection")
   expectSessions(ctx, base, "after closing")
end

local function killDuringFetchCase(ctx, prefetch)
   local base = sessionCount(ctx)
   local conn = open(ctx)
   setPrefetch(conn, prefetch)
   local cur = check(conn:execute(ctx.backend.manyRowsQuery))
   for k = 1, rowsBeforeKill do
      check(cur:fetch({}), nil, "fetch row " .. k)
   end
   kill(ctx, conn)
   fetchUntilLost(ctx, conn, cur, rowsBeforeKill + 1, ctx.backend.manyRowsCount,
                  function(k) return k end)
   -- The failed fetch may have closed the cursor already.
   pcall(cur.close, cur)
   closeObject(conn, "connection")
   expectSessions(ctx, base, "after closing")
end

local function killDuringLobFetchCase(ctx, prefetch)
   local base = sessionCount(ctx)
   local conn = open(ctx)
   setPrefetch(conn, prefetch)
   local sql = string.format(ctx.backend.clobRowsLiteral, lobRowSize,
                             lobRowCount)
   local cur = check(conn:execute(sql))
   for k = 1, rowsBeforeKill do
      check(cur:fetch({}), nil, "fetch row " .. k)
   end
   kill(ctx, conn)
   fetchUntilLost(ctx, conn, cur, rowsBeforeKill + 1, lobRowCount, function(k)
      return string.rep("x", k * lobRowSize)
   end)
   pcall(cur.close, cur)
   closeObject(conn, "connection")
   expectSessions(ctx, base, "after closing")
end

local function killWithStmtCase(ctx)
   local int = ctx.types.int
   local conn = open(ctx)
   local stmt = check(conn:prepare(ctx.backend.bindNumberQuery))
   local cur = check(stmt:execute({ { 1, int } }))
   check(cur:fetch({}), nil, "fetch")
   closeObject(cur, "cursor")
   kill(ctx, conn)
   local err
   cur, err = stmt:execute({ { 2, int } })
   expectLost(ctx, conn, "execute after the kill", nil, cur, err)
   closeObject(stmt, "statement")
   closeObject(conn, "connection")
end

-- A statement with an open cursor and one without, in both modes of
-- autocommit: after the kill the cursor gives the rows already on the
-- client, then the error; both statements fail at their execute and
-- close cleanly.
local function killStmtCursorCase(ctx)
   local backend = ctx.backend
   local int = ctx.types.int
   local base = sessionCount(ctx)
   for _, autocommit in ipairs({ true, false }) do
      local mode = autocommit and "autocommit on" or "autocommit off"
      local conn = open(ctx)
      check(conn:setautocommit(autocommit), nil, "setautocommit")
      local reader = check(conn:prepare(backend.manyRowsQuery))
      local number = check(conn:prepare(backend.bindNumberQuery))
      local cur = check(reader:execute())
      for k = 1, rowsBeforeKill do
         check(cur:fetch({}), nil, "fetch row " .. k)
      end
      kill(ctx, conn)
      fetchUntilLost(ctx, conn, cur, rowsBeforeKill + 1, backend.manyRowsCount,
                     function(k) return k end)
      -- The failed fetch may have closed the cursor already.
      pcall(cur.close, cur)
      local again, err = reader:execute()
      expectLost(ctx, conn, mode .. ": execute of the reader after the"
                 .. " kill", nil, again, err)
      again, err = number:execute({ { 1, int } })
      expectLost(ctx, conn, mode .. ": execute of the other statement after the"
                 .. " kill", nil, again, err)
      closeObject(reader, "statement")
      closeObject(number, "statement")
      closeObject(conn, "connection")
   end
   expectSessions(ctx, base, "after closing")
end

local function killInTransactionCase(ctx)
   local backend = ctx.backend
   local conn = open(ctx)
   check(conn:setautocommit(false))
   local id = 4711
   check(dbutil.exec(conn, string.format(backend.lossInsert, id)))
   kill(ctx, conn)
   local ok, err = conn:commit()
   expectLost(ctx, conn, "commit after the kill", false, ok, err)
   closeObject(conn, "connection")
   local count
   count, err = dbutil.queryValue(ctx.testConn,
                                  string.format(backend.lossCount, id))
   check(count, err, "count rows")
   expect(tonumber(count) == 0, "the row of the killed transaction is"
          .. " on the server")
end

local function killAndDrop(ctx, weak)
   local env = check(ctx.newEnvironment())
   local conn = open(ctx, env)
   local cur = check(conn:execute(ctx.backend.manyRowsQuery))
   check(cur:fetch({}), nil, "fetch")
   kill(ctx, conn)
   weak[1] = env
end

local function killThenGcCase(ctx)
   local base = sessionCount(ctx)
   local weak = setmetatable({}, { __mode = "v" })
   killAndDrop(ctx, weak)
   dbutil.scrubStack()
   expect(dbutil.collected(weak, maxGcCycles),
          "environment not collected after " .. maxGcCycles .. " GC cycles")
   expectSessions(ctx, base, "after the GC")
end

local function killThenReconnectCase(ctx)
   local env = check(ctx.newEnvironment())
   local conn = open(ctx, env)
   kill(ctx, conn)
   local cur, err = conn:execute(ctx.backend.singleRowQuery)
   expectLost(ctx, conn, "execute after the kill", nil, cur, err)
   closeObject(conn, "connection")
   local again = open(ctx, env)
   query(ctx, again)
   closeObject(again, "connection")
   closeObject(env, "environment")
end

-- A commit with open work after the kill must fail. Turning autocommit
-- on rolls back the open transaction first; on a killed session that
-- rollback fails, so the call must fail too and leave the connection as
-- it was. Where the client library takes the lost transaction as rolled
-- back, a later call may return true: a limit of the backend, but only
-- for the calls that lossLimits.endAfterKill lists (calls), never for
-- the commit with open work.
local function killThenAutocommitCase(ctx)
   local backend = ctx.backend
   local endLimit = backend.lossLimits and backend.lossLimits.endAfterKill
   local allowed = {}
   for _, call in ipairs(endLimit and endLimit.calls or {}) do
      allowed[call] = true
   end
   local base = sessionCount(ctx)
   local conn = open(ctx)
   check(conn:setautocommit(false))
   local options = {}
   for _, name in ipairs({ "numbers", "prefetch" }) do
      options[name] = option(conn, name)
   end
   local id = 4712
   check(dbutil.exec(conn, string.format(backend.lossInsert, id)))
   kill(ctx, conn)
   local ok, err = conn:commit()
   expectLost(ctx, conn, "commit after the kill, with open work", false, ok,
              err)
   local limited = false
   local function afterCommit(call, what, result, message)
      if allowed[call] and result == true then
         limited = true
      else
         expectLost(ctx, conn, what, false, result, message)
      end
   end
   afterCommit("setautocommit", "setautocommit(true) after the kill",
               conn:setautocommit(true))
   afterCommit("setautocommit", "second setautocommit(true)",
               conn:setautocommit(true))
   for name, value in pairs(options) do
      expect(option(conn, name) == value, string.format("option %s is"
                .. " %s after the failed call, was %s", name,
                tostring(option(conn, name)), tostring(value)))
   end
   afterCommit("rollback", "rollback after the kill", conn:rollback())
   afterCommit("commit", "commit after the kill", conn:commit())
   closeObject(conn, "connection")
   expectSessions(ctx, base, "after closing")
   local count
   count, err = dbutil.queryValue(ctx.testConn,
                                  string.format(backend.lossCount, id))
   check(count, err, "count rows")
   expect(tonumber(count) == 0, "the row of the killed transaction is"
          .. " on the server")
   if limited then
      return "limit", endLimit.reason
   end
end

local caseList = {
   { name = "killIdle", run = killIdleCase },
   { name = "killDuringFetch", run = killDuringFetchCase },
   { name = "killDuringLobFetch", run = killDuringLobFetchCase,
     needs = "clobRowsLiteral" },
   { name = "killFetchPrefetch0", run = killDuringFetchCase, prefetch = 0 },
   { name = "killFetchPrefetch1000", run = killDuringFetchCase,
     prefetch = 1000 },
   { name = "killLobPrefetch0", run = killDuringLobFetchCase,
     needs = "clobRowsLiteral", prefetch = 0 },
   { name = "killLobPrefetch1000", run = killDuringLobFetchCase,
     needs = "clobRowsLiteral", prefetch = 1000 },
   { name = "killWithStmt", run = killWithStmtCase, usesBindApi = true },
   { name = "killStmtCursor", run = killStmtCursorCase,
     usesBindApi = true },
   { name = "killInTransaction", run = killInTransactionCase },
   { name = "killThenGc", run = killThenGcCase },
   { name = "killThenReconnect", run = killThenReconnectCase },
   { name = "killThenAutocommit", run = killThenAutocommitCase },
}

-- True if the backend declares the driver option prefetch; the run
-- checks at its start that the driver has it (dbutil.checkDriverApi).
local function hasPrefetch(ctx)
   return dbutil.expectsOption(ctx.backend, "prefetch")
end

-- Runs all cases, prints failures, limits, skips and a summary.
-- Returns the number of failed cases and of limits.
local function runCases(ctx)
   print("  cases:")
   local passed, limits, failed, skipped = 0, 0, 0, 0
   for _, case in ipairs(caseList) do
      local prefix = string.format("    %-21s ", case.name)
      local reason
      if case.usesBindApi and not dbutil.hasBindApi(ctx) then
         reason = dbutil.noBindApiReason
      elseif case.prefetch and not hasPrefetch(ctx) then
         reason = "backend declares no option prefetch"
      elseif case.needs and ctx.backend[case.needs] == nil then
         reason = "backend has no " .. case.needs
      end
      if reason then
         skipped = skipped + 1
         report.print(prefix, "skipped: " .. reason, "skip")
      else
         local ok, status, message = pcall(case.run, ctx, case.prefetch)
         if not ok then
            status, message = "fail", status
         end
         -- Connections of a failed case are closed by the GC.
         collectgarbage("collect")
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

-- ctx: tier, driver, backend, testConn, adminConn, testUser,
-- openTestConnection, newEnvironment
-- Returns true and optionally a note on known limitations, "skipped"
-- and the reason if it skips itself, or nil and an error message.
function connectionLoss.run(ctx)
   local backend = ctx.backend
   if not ctx.adminConn then
      return "skipped", "needs the admin connection"
   end
   for _, key in ipairs({ "killSession", "serialQuery",
                          "lostConnectionErrors", "liveSessionCountQuery",
                          "manyRowsQuery", "lossTableCreate" }) do
      if backend[key] == nil then
         return "skipped", "backend has no " .. key
      end
   end
   if not (ctx.openTestConnection and ctx.newEnvironment) then
      return "skipped", "runner gives no connection functions"
   end
   local count = iterations[ctx.tier]
   if not count then
      return nil, "unknown tier: " .. tostring(ctx.tier)
   end

   local sessionQuery = string.format(backend.liveSessionCountQuery,
                                      (ctx.testUser:gsub("'", "''")))
   local counters = {}
   for _, counter in ipairs(backend.serverCounters or {}) do
      counters[#counters + 1] = counter
   end
   counters[#counters + 1] = { label = "sessions", query = sessionQuery }

   local lossCtx = {
      backend = backend,
      testConn = ctx.testConn,
      adminConn = ctx.adminConn,
      types = ctx.driver.type,
      openTestConnection = ctx.openTestConnection,
      newEnvironment = ctx.newEnvironment,
      serverCounters = counters,
      sessionQuery = sessionQuery,
   }

   -- A table left behind by an aborted run is dropped first.
   dbutil.exec(ctx.testConn, backend.lossTableDrop)
   local ok, err = dbutil.exec(ctx.testConn, backend.lossTableCreate)
   if not ok then
      return nil, "creating loss table: " .. err
   end

   local casesOk, failed, limits = pcall(runCases, lossCtx)
   local phasesOk, phasesResult, phasesErr
   if casesOk then
      phasesOk, phasesResult, phasesErr = pcall(phases.run, lossCtx,
                                                phaseList, count)
   end

   ok, err = dbutil.exec(ctx.testConn, backend.lossTableDrop)
   if not ok then
      report.print("  warning: ", "cannot drop loss table: " .. err, "note")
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

return connectionLoss
