-- scenarios/stmtLifecycle.lua
-- Prepares, executes and closes many prepared statements on the test
-- connection. Checks every result and that the server counters of the
-- test session (open cursors, temp lobs) do not grow.
--
-- Phases:
--   prepareClose  prepare, execute, fetch, close the statement
--   reuse         one statement, executed again and again
--   noParams      one statement without placeholders, executed with
--                 execute() and execute({}); every 3rd execute(nil),
--                 one variable argument too many, must give nil and a
--                 message (backend.argCountError)
--   partialFetch  one statement, fetch one of several rows, close the
--                 cursor, execute again
--   rebindNumber  one statement, binds int, number and null in turn
--   rebindString  one statement, binds strings of changing length and
--                 null in turn
--   closeRelease  one statement, its cursor closed after one row or left
--                 to the GC; with the statement still open, the server
--                 counters must be as after a cursor read to its end
--                 (with SQLite: no lock left on the file)
--   manualReuse   with autocommit off: one statement, its cursor read to
--                 its end, closed after one row or left to the GC in
--                 turn; a commit or a rollback every 10th iteration,
--                 never with an open cursor; the statement must stay
--                 valid over them
--   gcClose       prepare, execute, drop both; only the GC closes them
--   clobRead      one statement, temporary CLOBs of changing length and
--                 NULL in turn
--   clobRows      one statement, several temporary CLOBs per cursor
--   blobRead      as clobRead, with temporary BLOBs
--   blobRows      as clobRows, with temporary BLOBs
--   jsonRead      as clobRead, with JSON objects holding the CLOBs; the
--                 driver reads JSON through a CLOB define, which leaves
--                 no temporary LOBs on the server (checked: also without
--                 the driver freeing them). The phase checks that JSON
--                 fetches do not pile up temporary LOBs or client memory,
--                 not the release by the driver; so it has no precheck.
--   vectorRead    one prepared statement per entry of
--                 backend.vectorValues, a query of one row each (e.g.
--                 vectors of several formats and NULL), executed in
--                 turn; the value read must be the text of the entry
--                 (nil for NULL). The precheck runs every entry once
--                 and checks the column type the driver reports against
--                 backend.vectorColumnType, if given.
--
-- Backend keys of vectorRead: vectorValues, a list of { query = <SQL
-- without placeholders>, text = <expected text, nil for NULL> };
-- vectorColumnType (optional), e.g. "vector".
--
-- Skipped if the driver has no bind API (conn:prepare and luasql.type).
-- A phase is skipped if the backend lacks the query it needs. A LOB
-- phase fails as invalid if the backend check (backend.tempLobChecks)
-- shows that its query gives no temporary LOBs, since the phase would
-- then test nothing.

local dbutil = require("dbutil")
local phases = require("phases")
local report = require("report")

local stmtLifecycle = {}

-- Iterations per phase and tier.
local iterations = {
   smoke = 500,
   standard = 10000,
   nightly = 100000,
}

-- Full GC after this many dropped statements. A dropped statement keeps
-- its server cursor until the second GC cycle (its cursor holds it), so
-- up to about twice this number is open on the server at a time. Must
-- stay well below the server's cursor limit.
local gcEvery = 10

-- Phase closeRelease compares the server counters with its baseline
-- every this many iterations (a check takes a few queries).
local releaseCheckEvery = 25

-- Phase manualReuse ends the transaction every this many iterations,
-- with a commit and a rollback in turn.
local manualEndEvery = 10

-- Rows of the cursors of phases partialFetch, closeRelease and
-- manualReuse (backend.multiRowBindQuery).
local multiRows = 10

-- Non-ASCII text for string binds: a-umlaut, o-umlaut, u-umlaut, euro.
local utf8Text = "\u{E4}\u{F6}\u{FC}\u{20AC}"

-- Repeats of utf8Text (9 bytes each) for string binds. The byte lengths
-- cross the server's bind length steps at 32, 128 and 2000 bytes.
local stringRepeats = { 1, 3, 4, 14, 15, 222, 223, 440 }

-- CLOB lengths in characters, multiples of the 4 characters of utf8Text.
-- The larger ones need several read pieces in the driver.
local clobLengths = { 4, 1000, 4000, 8192, 40000 }

-- Rows per cursor and characters added per row in phase clobRows.
local clobRowCount = 10
local clobRowChars = 400

-- BLOB content: the bytes of blobHex, repeated.
local blobHex = "DEADBEEF"
local blobBytes = "\xDE\xAD\xBE\xEF"

-- BLOB lengths in bytes, multiples of the 4 bytes of blobBytes; at most
-- 2000, the largest RAW in SQL.
local blobLengths = { 4, 100, 1000, 2000 }

-- Rows per cursor and bytes added per row in phase blobRows.
local blobRowCount = 10
local blobRowBytes = 200

-- Raises an error if a LuaSQL call failed, otherwise returns its result.
local function check(value, err, what)
   if value == nil or value == false then
      error(what .. ": " .. tostring(err), 0)
   end
   return value
end

local function prepare(conn, sql)
   local stmt, err = conn:prepare(sql)
   return check(stmt, err, "prepare")
end

local function execute(stmt, params)
   local cur, err = stmt:execute(params)
   return check(cur, err, "execute")
end

local function closeStatement(stmt)
   local ok, err = stmt:close()
   check(ok, err, "close statement")
end

-- Fetches the only row of a cursor and returns its first value, which
-- may be nil for NULL. The final fetch closes the cursor.
local function fetchSingle(cur)
   local row, err = cur:fetch({})
   if row == nil then
      error("expected one row, got none: " .. tostring(err), 0)
   end
   local extra
   extra, err = cur:fetch({})
   if extra ~= nil then
      error("expected one row, got more", 0)
   end
   if err ~= nil then
      error("fetch: " .. tostring(err), 0)
   end
   return row[1]
end

-- Short readable form of a value for messages; long strings are cut,
-- binary data (not valid UTF-8) is shown as hex digits.
local function describe(value)
   if type(value) == "string" and not utf8.len(value) then
      local hex = value:sub(1, 20):gsub(".", function(byte)
         return string.format("%02X", byte:byte())
      end)
      return string.format("0x%s%s (%d bytes)", hex,
                           #value > 20 and "..." or "", #value)
   end
   if type(value) == "string" and #value > 40 then
      return string.format("%q... (%d bytes)", value:sub(1, 40), #value)
   end
   return string.format("%s (%s)", tostring(value), type(value))
end

local function expectValue(actual, expected)
   if actual ~= expected then
      error(string.format("expected %s, got %s",
                          describe(expected), describe(actual)), 0)
   end
end

local function prepareBindQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.bindQuery)
end

local function prepareNumberQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.bindNumberQuery)
end

local function prepareStringQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.bindStringQuery)
end

local function prepareMultiRowQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.multiRowBindQuery)
end

local function prepareClobQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.clobQuery)
end

local function prepareClobRowsQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.clobRowsQuery)
end

local function prepareBlobQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.blobQuery)
end

local function prepareBlobRowsQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.blobRowsQuery)
end

local function prepareJsonQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.jsonQuery)
end

local function finishStatement(_, stmt)
   closeStatement(stmt)
end

local function prepareCloseStep(ctx, i)
   local stmt = prepareBindQuery(ctx)
   local cur = execute(stmt, { { i, ctx.types.int } })
   expectValue(fetchSingle(cur), i)
   closeStatement(stmt)
end

local function reuseStep(ctx, i, stmt)
   local cur = execute(stmt, { { i, ctx.types.int } })
   expectValue(fetchSingle(cur), i)
end

local function prepareSingleRowQuery(ctx)
   return prepare(ctx.testConn, ctx.backend.singleRowQuery)
end

-- The two ways to execute without parameters, and execute(nil): one
-- variable argument (NULL) for a statement without placeholders, an
-- error of the statement.
local function noParamsStep(ctx, i, stmt)
   local cur, err
   if i % 3 == 1 then
      cur, err = stmt:execute(nil)
      if cur ~= nil then
         pcall(cur.close, cur)
         error("execute(nil) without placeholders: expected nil and an"
               .. " error", 0)
      end
      local pattern = ctx.backend.argCountError
      if type(err) ~= "string" or (pattern and not err:find(pattern)) then
         error("execute(nil) without placeholders: unexpected error: "
               .. tostring(err), 0)
      end
      return
   end
   if i % 3 == 0 then
      cur, err = stmt:execute()
   else
      cur, err = stmt:execute({})
   end
   expectValue(fetchSingle(check(cur, err, "execute")), 1)
end

local function partialFetchStep(ctx, _, stmt)
   local cur = execute(stmt, { { multiRows, ctx.types.int } })
   local row, err = cur:fetch({})
   check(row, err, "fetch")
   -- The cursor is still open here, so close() has to succeed.
   local ok
   ok, err = cur:close()
   check(ok, err, "close cursor")
end

-- int, number and null in turn; the result type stays NUMBER.
local function rebindNumberStep(ctx, i, stmt)
   local types = ctx.types
   local kind = i % 3
   local param, expected
   if kind == 0 then
      param, expected = { i, types.int }, i
   elseif kind == 1 then
      param, expected = { i + 0.5, types.number }, i + 0.5
   else
      param, expected = types.null, nil
   end
   expectValue(fetchSingle(execute(stmt, { param })), expected)
end

-- Strings of changing length and null in turn; the result type stays
-- VARCHAR2.
local function rebindStringStep(ctx, i, stmt)
   local slot = i % (#stringRepeats + 1)
   local param, expected
   if slot == 0 then
      param, expected = ctx.types.null, nil
   else
      expected = utf8Text:rep(stringRepeats[slot]) .. "-" .. i
      param = { expected, ctx.types.string }
   end
   expectValue(fetchSingle(execute(stmt, { param })), expected)
end

-- Phase closeRelease: one statement, read to its end once in setup; the
-- server counters then are the baseline. Every step closes a cursor
-- after one row, or leaves it to the GC (every 3rd); every
-- releaseCheckEvery steps, with the statement still open, the counters
-- must be back at the baseline. The counters before and after a phase
-- cannot show this, finish closes the statement first.
local function setupCloseRelease(ctx)
   local stmt = prepareMultiRowQuery(ctx)
   local cur = execute(stmt, { { multiRows, ctx.types.int } })
   local row = cur:fetch({})
   while row ~= nil do
      row = cur:fetch({})
   end
   local snapshot = phases.snapshot(ctx)
   return { stmt = stmt, baseline = snapshot and snapshot.counters }
end

-- Opens a cursor of the statement, reads one row and drops it.
local function dropCursor(ctx, stmt)
   local cur = execute(stmt, { { multiRows, ctx.types.int } })
   check(cur:fetch({}), nil, "fetch")
end

local function closeReleaseStep(ctx, i, shared)
   if i % 3 == 0 then
      dropCursor(ctx, shared.stmt)
      dbutil.scrubStack()
      collectgarbage("collect")
   else
      local cur = execute(shared.stmt, { { multiRows, ctx.types.int } })
      check(cur:fetch({}), nil, "fetch")
      local ok, err = cur:close()
      check(ok, err, "close cursor")
   end
   if shared.baseline and i % releaseCheckEvery == 0 then
      local now = phases.snapshot(ctx).counters
      for k, counter in ipairs(ctx.backend.serverCounters) do
         if now[k] > shared.baseline[k] then
            error(string.format("%s %d -> %d with the statement open and"
                                .. " its cursor %s", counter.label,
                                shared.baseline[k], now[k],
                                i % 3 == 0 and "collected" or "closed"), 0)
         end
      end
   end
end

local function finishCloseRelease(_, shared)
   closeStatement(shared.stmt)
end

-- Phase manualReuse: the statement is prepared with autocommit off, so
-- that a DBMS that prepares in the transaction of the connection
-- (Firebird) starts it there.
local function setupManualReuse(ctx)
   local ok, err = ctx.testConn:setautocommit(false)
   check(ok, err, "setautocommit(false)")
   return prepareMultiRowQuery(ctx)
end

local function manualReuseStep(ctx, i, stmt)
   local conn = ctx.testConn
   local kind = i % 3
   if kind == 0 then
      local cur = execute(stmt, { { multiRows, ctx.types.int } })
      local rows = 0
      local row, err = cur:fetch({})
      while row ~= nil do
         rows = rows + 1
         row, err = cur:fetch({})
      end
      if err ~= nil then
         error("fetch: " .. tostring(err), 0)
      end
      if rows ~= multiRows then
         error(string.format("expected %d rows, got %d", multiRows, rows), 0)
      end
   elseif kind == 1 then
      local cur = execute(stmt, { { multiRows, ctx.types.int } })
      check(cur:fetch({}), nil, "fetch")
      local ok, err = cur:close()
      check(ok, err, "close cursor")
   else
      dropCursor(ctx, stmt)
      dbutil.scrubStack()
      collectgarbage("collect")
   end
   if i % manualEndEvery == 0 then
      local ok, err
      if (i // manualEndEvery) % 2 == 0 then
         ok, err = conn:commit()
         check(ok, err, "commit")
      else
         ok, err = conn:rollback()
         check(ok, err, "rollback")
      end
   end
end

-- Closes the statement and ends the transaction, also after a failed
-- step (then the step error is what counts).
local function finishManualReuse(ctx, stmt)
   local conn = ctx.testConn
   local closed, closeErr = stmt:close()
   local committed, commitErr = conn:commit()
   local ok, err = conn:setautocommit(true)
   check(closed, closeErr, "close statement")
   check(committed, commitErr, "commit")
   check(ok, err, "setautocommit(true)")
end

local function gcCloseStep(ctx, i)
   -- Both statement and cursor are dropped right away.
   execute(prepareBindQuery(ctx), { { i, ctx.types.int } })
   if i % gcEvery == 0 then
      collectgarbage("collect")
   end
end

-- CLOBs of changing length and NULL in turn. Every result is a
-- temporary LOB on the server that has to be freed again.
local function clobReadStep(ctx, i, stmt)
   local types = ctx.types
   local pad = { utf8Text, types.string }
   local slot = i % (#clobLengths + 1)
   local params, expected
   if slot == 0 then
      params = { types.null, { 4, types.int }, pad }
   else
      local length = clobLengths[slot]
      params = { { utf8Text, types.string }, { length, types.int }, pad }
      expected = utf8Text:rep(length // 4)
   end
   expectValue(fetchSingle(execute(stmt, params)), expected)
end

-- Fetches a cursor with one temporary LOB per row, all read into the
-- same locator; row k must be expectedRow(k). Every second cursor is
-- closed after a few rows, so the driver has to free the LOB of the
-- current row when the cursor is closed.
local function fetchLobRows(cur, i, rowCount, expectedRow)
   local stopAfter = (i % 2 == 0) and rowCount or 3
   local rows = 0
   local row, err = cur:fetch({})
   while row ~= nil do
      rows = rows + 1
      expectValue(row[1], expectedRow(rows))
      if rows == stopAfter and rows < rowCount then
         local ok, closeErr = cur:close()
         check(ok, closeErr, "close cursor")
         return
      end
      row, err = cur:fetch({})
   end
   if err ~= nil then
      error("fetch: " .. tostring(err), 0)
   end
   if rows ~= rowCount then
      error(string.format("expected %d rows, got %d", rowCount, rows), 0)
   end
end

local function clobRowsStep(ctx, i, stmt)
   local types = ctx.types
   local cur = execute(stmt, {
      { utf8Text, types.string }, { clobRowChars, types.int },
      { utf8Text, types.string }, { clobRowCount, types.int },
   })
   fetchLobRows(cur, i, clobRowCount, function(rows)
      return utf8Text:rep(rows * clobRowChars // 4)
   end)
end

-- BLOBs of changing length and NULL in turn, as in clobReadStep.
local function blobReadStep(ctx, i, stmt)
   local types = ctx.types
   local pad = { blobHex, types.string }
   local slot = i % (#blobLengths + 1)
   local params, expected
   if slot == 0 then
      params = { types.null, { 4, types.int }, pad }
   else
      local length = blobLengths[slot]
      params = { { blobHex, types.string }, { length, types.int }, pad }
      expected = blobBytes:rep(length // 4)
   end
   expectValue(fetchSingle(execute(stmt, params)), expected)
end

local function blobRowsStep(ctx, i, stmt)
   local types = ctx.types
   local cur = execute(stmt, {
      { blobHex, types.string }, { blobRowBytes, types.int },
      { blobHex, types.string }, { blobRowCount, types.int },
   })
   fetchLobRows(cur, i, blobRowCount, function(rows)
      return blobBytes:rep(rows * blobRowBytes // 4)
   end)
end

-- JSON objects {"t":"..."} with the values of clobReadStep; a NULL value
-- gives {"t":null}.
local function jsonReadStep(ctx, i, stmt)
   local types = ctx.types
   local pad = { utf8Text, types.string }
   local slot = i % (#clobLengths + 1)
   local params, expected
   if slot == 0 then
      params = { types.null, { 4, types.int }, pad }
      expected = '{"t":null}'
   else
      local length = clobLengths[slot]
      params = { { utf8Text, types.string }, { length, types.int }, pad }
      expected = '{"t":"' .. utf8Text:rep(length // 4) .. '"}'
   end
   expectValue(fetchSingle(execute(stmt, params)), expected)
end

-- Phase vectorRead. Prepares one statement per entry of
-- backend.vectorValues; if one fails, those already prepared are closed.
local function setupVectorRead(ctx)
   local statements = {}
   local ok, err = pcall(function()
      for k, entry in ipairs(ctx.backend.vectorValues) do
         statements[k] = prepare(ctx.testConn, entry.query)
      end
   end)
   if not ok then
      for _, stmt in ipairs(statements) do
         stmt:close()
      end
      error(err, 0)
   end
   return statements
end

local function finishVectorRead(_, statements)
   for _, stmt in ipairs(statements) do
      closeStatement(stmt)
   end
end

-- Runs the entry of iteration i; its value must be the text of the
-- entry. A table binds nothing (execute(nil) would bind one NULL).
local function vectorReadStep(ctx, i, statements)
   local values = ctx.backend.vectorValues
   local k = i % #values + 1
   local value = fetchSingle(execute(statements[k], {}))
   if value ~= values[k].text then
      error(string.format("entry %d: expected %s, got %s", k,
                          describe(values[k].text), describe(value)), 0)
   end
end

-- Precheck of vectorRead: every entry once, with the column type
-- (backend.vectorColumnType); also before the counters are taken, for
-- cursors the DBMS may open at the first read of such a value.
local function checkVectorValues(ctx)
   local backend = ctx.backend
   if #backend.vectorValues == 0 then
      return "backend.vectorValues is empty"
   end
   for k, entry in ipairs(backend.vectorValues) do
      local ok, err = pcall(function()
         local stmt = prepare(ctx.testConn, entry.query)
         local cur = execute(stmt, {})
         local columnType = cur:getcoltypes()[1]
         fetchSingle(cur)
         closeStatement(stmt)
         local expected = backend.vectorColumnType
         if expected and columnType ~= expected then
            error(string.format("column type %s, expected %s",
                                tostring(columnType), expected), 0)
         end
      end)
      if not ok then
         return string.format("entry %d: %s", k, tostring(err))
      end
   end
end

local phaseList = {
   { name = "prepareClose", step = prepareCloseStep },
   { name = "reuse", setup = prepareBindQuery, step = reuseStep,
     finish = finishStatement },
   { name = "noParams", setup = prepareSingleRowQuery, step = noParamsStep,
     finish = finishStatement },
   { name = "partialFetch", setup = prepareMultiRowQuery,
     step = partialFetchStep, finish = finishStatement },
   { name = "rebindNumber", setup = prepareNumberQuery,
     step = rebindNumberStep, finish = finishStatement },
   { name = "rebindString", setup = prepareStringQuery,
     step = rebindStringStep, finish = finishStatement },
   { name = "closeRelease", setup = setupCloseRelease,
     step = closeReleaseStep, finish = finishCloseRelease },
   { name = "manualReuse", setup = setupManualReuse,
     step = manualReuseStep, finish = finishManualReuse },
   { name = "gcClose", step = gcCloseStep },
   { name = "clobRead", precheck = dbutil.checkTempLobs,
     setup = prepareClobQuery, step = clobReadStep,
     finish = finishStatement, needs = "clobQuery" },
   { name = "clobRows", precheck = dbutil.checkTempLobs,
     setup = prepareClobRowsQuery, step = clobRowsStep,
     finish = finishStatement, needs = "clobRowsQuery" },
   { name = "blobRead", precheck = dbutil.checkTempLobs,
     setup = prepareBlobQuery, step = blobReadStep,
     finish = finishStatement, needs = "blobQuery" },
   { name = "blobRows", precheck = dbutil.checkTempLobs,
     setup = prepareBlobRowsQuery, step = blobRowsStep,
     finish = finishStatement, needs = "blobRowsQuery" },
   { name = "jsonRead", setup = prepareJsonQuery, step = jsonReadStep,
     finish = finishStatement, needs = "jsonQuery" },
   { name = "vectorRead", precheck = checkVectorValues,
     setup = setupVectorRead, step = vectorReadStep,
     finish = finishVectorRead, needs = "vectorValues" },
}

-- ctx: tier, driver, backend, testConn, adminConn (may be nil)
-- Returns true, "skipped" and the reason if it skips itself, or nil
-- and an error message.
function stmtLifecycle.run(ctx)
   if not dbutil.hasBindApi(ctx) then
      return "skipped", dbutil.noBindApiReason
   end
   local count = iterations[ctx.tier]
   if not count then
      return nil, "unknown tier: " .. tostring(ctx.tier)
   end
   local phaseCtx = {
      backend = ctx.backend,
      testConn = ctx.testConn,
      adminConn = ctx.adminConn,
      types = ctx.driver.type,
   }
   local list = {}
   for _, phase in ipairs(phaseList) do
      if phase.needs and ctx.backend[phase.needs] == nil then
         report.print(string.format("  %-14s ", phase.name),
                      "skipped: backend has no " .. phase.needs, "skip")
      else
         list[#list + 1] = phase
      end
   end
   return phases.run(phaseCtx, list, count)
end

return stmtLifecycle
