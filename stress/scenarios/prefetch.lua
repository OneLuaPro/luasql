-- scenarios/prefetch.lua
-- Checks the connection option "prefetch": the number of rows the
-- client library fetches ahead in one round trip; with the backend
-- also the other integer options of the driver (optionValues) and the
-- option for the LOB data that comes with each row (lobPrefetchValues,
-- lobStmtTakesValue). A wrong prefetch
-- shows as rows that are lost or come twice at the border of a block,
-- as buffers or temporary LOBs that stay when a cursor is closed in the
-- middle of a block, or as a value that reaches the wrong query.
--
-- Cases, each runs once (a backend that declares no option prefetch but
-- has backend.integerOptions runs optionValues only):
--   optionValues     for every integer option (backend.integerOptions,
--                    else prefetch with the values of this file): the
--                    value read is an integer; valid values can be set
--                    and read back; invalid ones raise an error of
--                    LuaSQL and keep the old value; the old value is
--                    restored
--   rowsExecute      a large result through conn:execute with every
--                    value of prefetchValues: every row exactly once,
--                    in order
--   rowsPrepared     the same through a prepared statement
--   maxValue         a query with the largest value: the rows, or the
--                    error of backend.prefetchLimits (the client
--                    library cannot allocate the buffer), a limit; no
--                    temporary LOB and at most the cursor of the failed
--                    execute may stay; that cursor is passed on to the
--                    runner as accepted growth (ctx.allowedGrowth)
--   errorMidBlock    a row in the middle of the result fails: the rows
--                    before it, then an error, nothing left open; rows
--                    of the failing block that do not come are the
--                    limit backend.prefetchLimits.errorBlock, fewer
--                    than the prefetch value; without the key, or more
--                    rows lost, it fails
--   closeMidBlock    a cursor closed in the middle of a prefetched
--                    block, then the same prepared statement executed
--                    again: the full result from its first row
--   changeWhileOpen  prefetch changed while a cursor is open: the open
--                    cursor reads on unchanged and with the old value,
--                    only the next query uses the new one
--   stmtTakesValue   a prepared statement uses the value at the time
--                    of each execute
--   lobRows          CLOB and BLOB rows with every value, read to the
--                    end and closed in the middle of a block; no
--                    temporary LOB stays
--   lobPrefetchValues
--                    a table of the backend with a CLOB, an NCLOB, a
--                    BLOB and a JSON column: small values, values of 10
--                    and 12 UTF-16 units (characters outside the BMP
--                    count two), large values, empty and NULL, read
--                    with the LOB option at 0, 10, the value that
--                    switches it on and its default, by conn:execute and
--                    by a prepared statement; two rows of JSON with
--                    40000 units outside the BMP (c, n, b NULL), read
--                    through j with 0, 10, 11 and the value that
--                    switches it on: every value as written, no
--                    temporary LOB left; a read that fails with the
--                    error of backend.lobPrefetchReadLimit is a limit;
--                    with the admin connection and
--                    backend.lobPrefetchRoundTrips also the round trips
--                    of small CLOBs, of temporary CLOBs made in the
--                    query (lobPrefetchTempQuery) and, if the thresholds
--                    have it, of JSON, each with the option at 0 and
--                    switched on (without such a value: at 0 only, with
--                    a note)
--   lobStmtTakesValue
--                    one prepared statement over small CLOBs, executed
--                    with the LOB option at 0, switched on and 0: the
--                    round trips of each execute follow the value at
--                    that execute; skipped without a value that
--                    switches it on
--   lobErrorMidBlock as errorMidBlock, with a temporary CLOB in every
--                    row: the rows before the error with their number
--                    and a value, then the error, lost rows as in
--                    errorMidBlock; temporary LOBs that
--                    the failing block leaves on the server are the
--                    limit backend.prefetchLimits.lobErrorTemps, at most
--                    prefetch - 1, none with prefetch 0 and 1; those
--                    left are passed on to the runner as accepted
--                    growth (ctx.allowedGrowth)
--   blockTakesValue  as stmtTakesValue, over rows with a JSON column
--                    (a client library may fetch such results in
--                    blocks of its own)
--   wideBlockRows    2500 rows with a wide text and a JSON column and
--                    prefetch 100000: every row exactly once, in order,
--                    no counter grows (a block of wide rows may hold
--                    fewer rows than prefetch)
--
-- Which value a query uses is seen in the round trips of the test
-- session (backend.roundTripQuery, read on the admin connection): with
-- prefetch 1 every row or two need a round trip, with 1000 a whole
-- block needs one. Without the admin connection the cases check the
-- data only.
--
-- Phases:
--   fetchValues   a short result with a changing prefetch value
--   closeMidLoop  a prepared statement, closed after half of its rows
--   lobMidLoop    CLOB rows with a small prefetch, closed in the middle
--                 of a block
--
-- The value of the test connection is restored after each case and
-- phase. Skipped if the backend declares no option "prefetch" (see
-- dbutil.expectedOptions); cases and phases with a prepared statement
-- are skipped without conn:prepare.
--
-- Backend keys of the integer options: integerOptions = { [<option>] =
-- { valid = { ... }, invalid = { ... } }, ... }, all options to check,
-- prefetch included. The valid values must not stop a call between the
-- set and the restore (e.g. a call time limit of 60000 ms, never a few
-- ms).
--
-- Backend keys of the results with a LOB or JSON column:
-- prefetchLobErrorLiteral (%d the failing row, %d the rows; columns
-- the row number and a temporary CLOB); prefetchLimits.tempLobCounter
-- (label of the server counter of temporary LOBs) and
-- prefetchLimits.lobErrorTemps (reason: temporary LOBs a failing block
-- leaves; without it any growth fails); prefetchJsonRowsQuery (:1 rows:
-- the row number and a JSON value); prefetchWideRowsLiteral (%d rows:
-- the row number, a wide text and a JSON value).
--
-- Backend keys of the LOB option: lobPrefetchOption (its name, e.g.
-- "lobprefetch"); lobPrefetchOnSize (optional: the value that switches
-- it on, larger than the values of the round trip rows; without the key
-- the default of the driver if it is above 0); lobPrefetchTableCreate,
-- lobPrefetchTableDrop (columns id, c a CLOB, n an NCLOB, b a BLOB, j
-- JSON);
-- lobPrefetchInsert (id :1, c :2, n :3, b :4, j :5); lobPrefetchSelect
-- (%s the columns, rows with id from :1 to :2, by id);
-- lobPrefetchEmptyInsert (optional, id :1: empty c, n and b, NULL j);
-- lobPrefetchTempQuery (optional: :1 rows of a temporary CLOB made in
-- the query); lobPrefetchReadLimit (optional: { error = <Lua pattern>,
-- reason = <text> }, a read of the values that fails with this error is
-- a known limitation of the client library); lobPrefetchRoundTrips
-- (optional: rows = n, and per kind
-- the round trips per row as { least, most }: clob = { off = ..., on =
-- ... }, temp = { off = ..., on = ... }, json = { off = ..., on = ...,
-- overSize = <most more per row with the option below the JSON size
-- than with 0> }; temp and json may be missing; off is the option at 0,
-- on switched on). The rows with long JSON bind c, n and b as NULL and
-- j last, as one long string for a JSON column after another one fails
-- in some DBMS (Oracle ORA-40441).

local dbutil = require("dbutil")
local phases = require("phases")
local report = require("report")

local prefetch = {}

-- Iterations per phase and tier; fewer than in other scenarios,
-- because small prefetch values need a round trip per row or two.
local iterations = {
   smoke = 200,
   standard = 2000,
   nightly = 20000,
}

-- Values of the result cases: none, the OCI default, the driver
-- default, a large block and more rows than any result has.
local prefetchValues = { 0, 1, 100, 1000, 1000000 }

-- Largest value of the option (MINSWORDMAXVAL of OCI).
local maxPrefetch = 2147483647

-- Values setoption must reject with an error of LuaSQL (README, "Error
-- convention"); 4294967295 is the largest value of the unsigned type of
-- the OCI attribute.
local invalidValues = { -1, 1.5, "100", 0 / 0, math.huge, maxPrefetch + 1,
                        4294967295 }

-- Rows of the result cases.
local resultRows = 10000

-- Rows of closeMidBlock and phase closeMidLoop, and the rows read
-- before the cursor is closed: in the second block with prefetch 100.
local midRows = 1000
local midPhaseRows = 300
local closeAfter = 150

-- Error case: the row that fails, the rows of the query and the values
-- used; 7 does not divide the row number, so the failing row lies inside
-- a block.
local errorRow = 150
local errorRows = 300
local errorValues = { 0, 1, 7, 100, 1000 }

-- Round trip check: rows of the query, rows read before the value is
-- changed, least round trips for the rest with prefetch 1, most round
-- trips for a whole query with prefetch 1000.
local tripRows = 200
local rowsBeforeChange = 10
local slowValue, fastValue = 1, 1000
local minSlowTrips = 50
local maxFastTrips = 5

-- wideBlockRows: rows and the prefetch value, more rows than a block
-- of wide rows may hold.
local wideRows = 2500
local wideValue = 100000

-- LOB rows: row k has k * lobRowSize characters (CLOB) or bytes
-- (BLOB); a cursor of lobRows is closed after lobCloseAfter rows. BLOB
-- values are built from RAW, at most 2000 bytes.
local lobRows = 250
local lobRowSize = 8
local lobCloseAfter = 150

-- LOB option: the small value used to cross it in lobPrefetchValues
-- (10 units); the values for the long JSON rows, which also read their
-- pairs from an odd and an even unit; the first id of the round trip
-- rows.
local lobSmallSize = 10
local lobJsonSizes = { 0, 10, 11 }
local lobFirstTripId = 1001

-- Phases: rows per query and the values used in turn.
local phaseRows = 200
local phaseValues = { 0, 1, 100, 1000 }
local midPhaseValues = { 100, 1000 }
local lobPhaseRows = 20
local lobPhaseSize = 50
local lobPhaseCloseAfter = 10
local lobPhaseValues = { 3, 7 }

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

local function setPrefetch(conn, value)
   local ok, err = conn:setoption("prefetch", value)
   check(ok, err, "setoption prefetch " .. tostring(value))
end

local function closeObject(object, what)
   local ok, err = object:close()
   check(ok, err, "close " .. what)
end

-- Runs fn(value) for every value, with the value set on the test
-- connection; an error names the value.
local function forEachValue(ctx, list, fn)
   for _, value in ipairs(list) do
      setPrefetch(ctx.testConn, value)
      local ok, err = pcall(fn, value)
      if not ok then
         error(string.format("prefetch %d: %s", value, tostring(err)), 0)
      end
   end
end

-- Reads rows first .. last of a cursor over the values 1, 2, 3, ...
local function readRows(cur, first, last)
   for k = first, last do
      local row, err = cur:fetch({})
      if row == nil then
         error(string.format("row %d: %s", k,
                             tostring(err or "end of result")), 0)
      end
      if row[1] ~= k then
         error(string.format("row %d: got %s", k, tostring(row[1])), 0)
      end
   end
end

-- Reads rows first .. count, then expects the end of the result.
local function readToEnd(cur, first, count)
   readRows(cur, first, count)
   local row, err = cur:fetch({})
   expect(row == nil, string.format("more than %d rows", count))
   expect(err == nil, "fetch at the end: " .. tostring(err))
end

local function rowsQuery(ctx, count)
   return string.format(ctx.backend.prefetchRowsLiteral, count)
end

local function executeRows(ctx, count)
   return check(ctx.testConn:execute(rowsQuery(ctx, count)), nil,
                "execute")
end

local function executeStatement(ctx, stmt, count)
   return check(stmt:execute({ { count, ctx.types.int } }), nil,
                "execute")
end

-- Round trips of the test session so far, nil without admin connection.
local function roundTrips(ctx)
   if not ctx.sid then
      return nil
   end
   local value, err = dbutil.queryValue(ctx.adminConn,
      string.format(ctx.backend.roundTripQuery, ctx.sid))
   return math.tointeger(tonumber(check(value, err, "round trips")))
end

-- Checks the round trips since 'before' against the expected value.
local function expectTrips(ctx, before, what, atLeast, atMost)
   if before == nil then
      return
   end
   local trips = roundTrips(ctx) - before
   if atLeast then
      expect(trips >= atLeast, string.format("%s: %d round trips, expected"
                .. " at least %d", what, trips, atLeast))
   end
   if atMost then
      expect(trips <= atMost, string.format("%s: %d round trips, expected"
                .. " at most %d", what, trips, atMost))
   end
end

-- Server counters of the test session (e.g. temporary LOBs), nil
-- without admin connection.
local function counters(ctx)
   local snapshot = phases.snapshot(ctx)
   return snapshot and snapshot.counters
end

-- Raises an error if a server counter grew since 'before'; allowed
-- maps a counter label to the growth it may have. Returns the growth
-- per label; nothing without admin connection.
local function expectCounters(ctx, before, what, allowed)
   if before == nil then
      return {}
   end
   local after = counters(ctx)
   local growth = {}
   for i, counter in ipairs(ctx.backend.serverCounters) do
      local grown = after[i] - before[i]
      growth[counter.label] = grown
      expect(grown <= ((allowed or {})[counter.label] or 0),
             string.format("%s: %s grew from %d to %d", what, counter.label,
                           before[i], after[i]))
   end
   return growth
end

-- Passes growth of a server counter that a case accepted on to the
-- runner, which judges the counters over the whole scenario
-- (phases.judgeGrowth): the growth measured, not the allowance.
local function acceptGrowth(ctx, label, grown)
   if label and grown and grown > 0 then
      ctx.allowedGrowth[label] = (ctx.allowedGrowth[label] or 0) + grown
   end
end

-- An error message without the white space at its end.
local function trimmed(err)
   return (tostring(err):gsub("%s+$", ""))
end

-- Cases. Each returns nothing for a pass, "note" and a text for a pass
-- with a note, or "limit" and the reason; raises an error on failure.

-- The integer options and their values: backend.integerOptions, else
-- prefetch with the values of this file.
local function integerOptions(ctx)
   return ctx.backend.integerOptions or {
      prefetch = { valid = { 0, 1, 100, 1000, 1000000, maxPrefetch },
                   invalid = invalidValues },
   }
end

-- Sets option name of conn, raises an error if it fails.
local function setOption(conn, name, value)
   local ok, err = conn:setoption(name, value)
   check(ok, err, string.format("setoption %s %s", name, tostring(value)))
end

-- The checks of optionValues for one option; the old value is set again
-- at the end, also after a failure.
local function checkIntegerOption(conn, name, spec)
   local old = conn:getoption(name)
   expect(math.type(old) == "integer",
          "value read is " .. tostring(old) .. ", not an integer")
   local ok, err = pcall(function()
      for _, valid in ipairs(spec.valid or {}) do
         setOption(conn, name, valid)
         local value = conn:getoption(name)
         expect(value == valid and math.type(value) == "integer",
                string.format("set %d, read %s", valid, tostring(value)))
      end
      setOption(conn, name, old)
      for _, invalid in ipairs(spec.invalid or {}) do
         local what = string.format("%s %s", type(invalid),
                                    tostring(invalid))
         local noError, raised, message = pcall(conn.setoption, conn, name,
                                                invalid)
         if noError then
            -- B1: an invalid value is an error of the program, raised.
            expect(raised ~= nil, string.format("%s: returned nil, msg"
                      .. " instead of raising (%s)", what,
                      tostring(message)))
            expect(false, what .. ": accepted")
         end
         expect(tostring(raised):find("LuaSQL:", 1, true),
                what .. ": raised an error without \"LuaSQL:\": "
                   .. tostring(raised))
         expect(conn:getoption(name) == old,
                what .. ": value changed to "
                   .. tostring(conn:getoption(name)))
      end
   end)
   setOption(conn, name, old)
   expect(ok, tostring(err))
end

local function optionValuesCase(ctx)
   local options = integerOptions(ctx)
   local names = {}
   for name in pairs(options) do
      names[#names + 1] = name
   end
   table.sort(names)
   for _, name in ipairs(names) do
      local ok, err = pcall(checkIntegerOption, ctx.testConn, name,
                            options[name])
      expect(ok, string.format("option %s: %s", name, tostring(err)))
   end
end

local function rowsExecuteCase(ctx)
   forEachValue(ctx, prefetchValues, function()
      readToEnd(executeRows(ctx, resultRows), 1, resultRows)
   end)
end

local function rowsPreparedCase(ctx)
   local stmt = check(ctx.testConn:prepare(ctx.backend.multiRowBindQuery),
                      nil, "prepare")
   local ok, err = pcall(forEachValue, ctx, prefetchValues, function()
      readToEnd(executeStatement(ctx, stmt, resultRows), 1, resultRows)
   end)
   closeObject(stmt, "statement")
   expect(ok, tostring(err))
end

-- The largest value: correct rows, or the known error of the client
-- library (backend.prefetchLimits), which is a limit. No temporary LOB
-- may stay on the server; after the known error, one cursor may stay
-- (backend.prefetchLimits.memoryCursor), which is part of the limit.
local function maxValueCase(ctx)
   local limits = ctx.backend.prefetchLimits or {}
   local before = counters(ctx)
   setPrefetch(ctx.testConn, maxPrefetch)
   local problem
   local cur, err = ctx.testConn:execute(rowsQuery(ctx, tripRows))
   if cur == nil then
      problem = "execute: " .. trimmed(err)
   else
      local ok, readErr = pcall(readToEnd, cur, 1, tripRows)
      pcall(cur.close, cur)
      if not ok then
         problem = trimmed(readErr)
      end
   end
   setPrefetch(ctx.testConn, ctx.defaultPrefetch)
   if problem == nil then
      expectCounters(ctx, before, "after the query")
      return
   end
   if not (limits.memoryError and problem:find(limits.memoryError)) then
      expectCounters(ctx, before, problem)
      error(problem, 0)
   end
   local allowed = {}
   if limits.memoryCursor then
      allowed[limits.cursorCounter] = 1
   end
   local growth = expectCounters(ctx, before, problem, allowed)
   if limits.memoryCursor then
      acceptGrowth(ctx, limits.cursorCounter, growth[limits.cursorCounter])
   end
   if limits.memoryCursor and growth[limits.cursorCounter] == 1 then
      return "limit", limits.memory .. "; " .. limits.memoryCursor
   end
   return "limit", limits.memory
end

-- Rows lost before the error in row errorRow, after rows came with the
-- prefetch value: none is a pass (nil). Lost rows are the limit
-- prefetchLimits.errorBlock (limits) only if fewer than the prefetch
-- value, at most the block that contains the failing row; then returns
-- the text for the limit. Without the key, or more rows lost, raises.
local function lostRows(limits, rows, value)
   local lost = errorRow - 1 - rows
   if lost == 0 then
      return nil
   end
   expect(limits.errorBlock ~= nil, string.format("%d rows lost before the"
             .. " error in row %d with prefetch %d", lost, errorRow, value))
   expect(lost < value, string.format("%d rows lost before the error in"
             .. " row %d with prefetch %d, more than one block", lost,
             errorRow, value))
   return string.format("%d with prefetch %d", rows, value)
end

-- A row that fails in the middle of the result: the rows before it
-- with the right values, then an error, never a normal end. Rows lost
-- before it: see lostRows.
local function errorMidBlockCase(ctx)
   local limits = ctx.backend.prefetchLimits or {}
   local sql = string.format(ctx.backend.prefetchErrorLiteral, errorRow,
                             errorRows)
   local short = {}
   forEachValue(ctx, errorValues, function(value)
      local before = counters(ctx)
      local cur, err = ctx.testConn:execute(sql)
      local rows = 0
      if cur then
         local row
         row, err = cur:fetch({})
         while row ~= nil do
            rows = rows + 1
            expect(row[1] == rows, string.format("row %d: got %s", rows,
                                                 tostring(row[1])))
            row, err = cur:fetch({})
         end
      end
      expect(err ~= nil, string.format("normal end after %d rows, expected"
                .. " an error in row %d", rows, errorRow))
      if limits.rowError then
         expect(tostring(err):find(limits.rowError),
                "unexpected error: " .. trimmed(err))
      end
      expect(rows < errorRow, string.format("%d rows before the error in"
                .. " row %d", rows, errorRow))
      if cur then
         pcall(cur.close, cur)
      end
      expectCounters(ctx, before, "after the error")
      short[#short + 1] = lostRows(limits, rows, value)
   end)
   if #short > 0 then
      return "limit", string.format("%s; rows before the error in row %d: %s",
                                    limits.errorBlock, errorRow,
                                    table.concat(short, ", "))
   end
end

local function closeMidBlockCase(ctx)
   local stmt = check(ctx.testConn:prepare(ctx.backend.multiRowBindQuery),
                      nil, "prepare")
   local ok, err = pcall(forEachValue, ctx, prefetchValues, function()
      local cur = executeStatement(ctx, stmt, midRows)
      readRows(cur, 1, closeAfter)
      closeObject(cur, "cursor")
      readToEnd(executeStatement(ctx, stmt, midRows), 1, midRows)
   end)
   closeObject(stmt, "statement")
   expect(ok, tostring(err))
end

local function changeWhileOpenCase(ctx)
   local conn = ctx.testConn
   setPrefetch(conn, slowValue)
   local cur = executeRows(ctx, tripRows)
   readRows(cur, 1, rowsBeforeChange)
   setPrefetch(conn, fastValue)
   local before = roundTrips(ctx)
   readToEnd(cur, rowsBeforeChange + 1, tripRows)
   expectTrips(ctx, before, string.format("open cursor, rows %d to %d",
                                          rowsBeforeChange + 1, tripRows),
               minSlowTrips, nil)
   before = roundTrips(ctx)
   readToEnd(executeRows(ctx, tripRows), 1, tripRows)
   expectTrips(ctx, before, "next query", nil, maxFastTrips)
end

local function stmtTakesValueCase(ctx)
   local conn = ctx.testConn
   local stmt = check(conn:prepare(ctx.backend.multiRowBindQuery), nil,
                      "prepare")
   local ok, err = pcall(function()
      setPrefetch(conn, slowValue)
      local before = roundTrips(ctx)
      readToEnd(executeStatement(ctx, stmt, tripRows), 1, tripRows)
      expectTrips(ctx, before, "execute with prefetch " .. slowValue,
                  minSlowTrips, nil)
      setPrefetch(conn, fastValue)
      before = roundTrips(ctx)
      readToEnd(executeStatement(ctx, stmt, tripRows), 1, tripRows)
      expectTrips(ctx, before, "execute with prefetch " .. fastValue, nil,
                  maxFastTrips)
   end)
   closeObject(stmt, "statement")
   expect(ok, tostring(err))
end

-- LOB kinds of lobRows and their values: row k of literal (filled with
-- the size and the rows) is value(k * size).
local lobKinds = {
   { label = "CLOB", literal = "clobRowsLiteral",
     value = function(length) return string.rep("x", length) end },
   { label = "BLOB", literal = "blobRowsLiteral",
     value = function(length) return string.rep("\xAB", length) end },
}

-- Reads rows 1 .. last of a LOB cursor; row k must have k * size
-- characters or bytes.
local function readLobRows(cur, kind, size, last)
   for k = 1, last do
      local row, err = cur:fetch({})
      if row == nil then
         error(string.format("%s row %d: %s", kind.label, k,
                             tostring(err or "end of result")), 0)
      end
      if row[1] ~= kind.value(k * size) then
         error(string.format("%s row %d: wrong value of %s bytes",
                             kind.label, k,
                             tostring(type(row[1]) == "string"
                                         and #row[1] or row[1])), 0)
      end
   end
end

local function lobRowsCase(ctx)
   for _, kind in ipairs(lobKinds) do
      local sql = string.format(ctx.backend[kind.literal], lobRowSize,
                                lobRows)
      forEachValue(ctx, prefetchValues, function()
         local before = counters(ctx)
         local cur = check(ctx.testConn:execute(sql), nil, "execute")
         readLobRows(cur, kind, lobRowSize, lobRows)
         local row, err = cur:fetch({})
         expect(row == nil and err == nil, kind.label
                   .. ": more rows than expected, or " .. tostring(err))
         cur = check(ctx.testConn:execute(sql), nil, "execute")
         readLobRows(cur, kind, lobRowSize, lobCloseAfter)
         closeObject(cur, "cursor")
         expectCounters(ctx, before, kind.label)
      end)
   end
end

-- Cases of the LOB option.

-- A character outside the BMP: 4 bytes in UTF-8, 2 UTF-16 units.
local emoji = "\240\159\152\128"

-- The value rows of lobPrefetchValues: id and the values of c, n, b, j
-- (nil for NULL). Rows 2 and 3 lie at and above lobSmallSize units;
-- row 4 has 5000 units in 8750 bytes of text and 40000 bytes.
local lobValueRows = {
   { id = 1, c = "short \195\164", n = "short \195\164", b = "\1\2",
     j = '{"a":1}' },
   { id = 2, c = string.rep(emoji, 5), n = string.rep(emoji, 5),
     b = string.rep("\171", 10), j = '{"a":12345}' },
   { id = 3, c = string.rep(emoji, 6), n = string.rep(emoji, 6),
     b = string.rep("\171", 11), j = '{"t":"' .. string.rep("x", 20) .. '"}' },
   { id = 4, c = string.rep("a\195\164" .. emoji, 1250),
     n = string.rep("a\195\164" .. emoji, 1250),
     b = string.rep("\0\255\127A", 10000),
     j = '{"t":"' .. string.rep("x", 8000) .. '"}' },
   { id = 5 },
}
-- The row of backend.lobPrefetchEmptyInsert.
local lobEmptyRow = { id = 6, c = "", n = "", b = "" }

-- Rows of JSON only: 20000 characters outside the BMP (40000 units,
-- 80008 and 80009 bytes), the pairs on odd and on even units. The text
-- is bound, not made on the server.
local lobJsonRows = {
   { id = 7, j = '{"s":"' .. string.rep(emoji, 20000) .. '"}' },
   { id = 8, j = '{"s":"a' .. string.rep(emoji, 20000) .. '"}' },
}

-- The rows of the round trip checks: a CLOB of 100 characters, JSON of
-- 38 units (above lobSmallSize, below any default).
local lobTripClob = string.rep("x", 100)
local lobTripJson = '{"t":"' .. string.rep("y", 30) .. '"}'

local lobColumns = { "c", "n", "b", "j" }

-- Value of a LOB column for a parameter: the type for binary data,
-- NULL with its type.
local function lobParam(types, column, value)
   if value == nil then
      return types.null
   end
   if column == "b" then
      return { value, types.binary }
   end
   return value
end

local function insertLobRow(ctx, stmt, row)
   local t = ctx.types
   local params = { { row.id, t.int } }
   for _, column in ipairs(lobColumns) do
      params[#params + 1] = lobParam(t, column, row[column])
   end
   check(stmt:execute(params), nil, "insert row " .. row.id)
end

-- Creates the table of the LOB cases (drops remains first), fills it,
-- runs fn and drops the table, also after a failure. The tripCount
-- rows of the round trip checks get the ids lobFirstTripId ...
local function withLobTable(ctx, tripCount, fn)
   local conn, backend = ctx.testConn, ctx.backend
   pcall(conn.execute, conn, backend.lobPrefetchTableDrop)
   check(conn:execute(backend.lobPrefetchTableCreate), nil, "create table")
   local ok, err = pcall(function()
      local stmt = check(conn:prepare(backend.lobPrefetchInsert), nil,
                         "prepare insert")
      local filled, fillErr = pcall(function()
         for _, row in ipairs(lobValueRows) do
            insertLobRow(ctx, stmt, row)
         end
         for _, row in ipairs(lobJsonRows) do
            insertLobRow(ctx, stmt, row)
         end
         for k = 1, tripCount do
            insertLobRow(ctx, stmt, { id = lobFirstTripId + k - 1,
                                      c = lobTripClob, n = lobTripClob,
                                      b = lobTripClob, j = lobTripJson })
         end
      end)
      closeObject(stmt, "insert statement")
      expect(filled, tostring(fillErr))
      if backend.lobPrefetchEmptyInsert then
         check(conn:execute(backend.lobPrefetchEmptyInsert, lobEmptyRow.id),
               nil, "insert empty row")
      end
      fn()
   end)
   local dropped, dropErr = conn:execute(backend.lobPrefetchTableDrop)
   expect(ok, tostring(err))
   check(dropped, dropErr, "drop table")
end

-- The select of the given columns; its parameters are the first and
-- the last id.
local function lobSelect(ctx, columns)
   return string.format(ctx.backend.lobPrefetchSelect, columns)
end

-- The value rows in the order of the select: those of lobValueRows and
-- the empty row if the backend makes one.
local function lobExpectedRows(ctx)
   local rows = {}
   for _, row in ipairs(lobValueRows) do
      rows[#rows + 1] = row
   end
   if ctx.backend.lobPrefetchEmptyInsert then
      rows[#rows + 1] = lobEmptyRow
   end
   return rows
end

-- A LOB value for a message: NULL or its length.
local function describeLob(value)
   if value == nil then
      return "NULL"
   end
   if type(value) == "string" then
      return #value .. " bytes"
   end
   return type(value) .. " " .. tostring(value)
end

-- Reads the value rows of cur and compares them; columns are those of
-- the select, by default c, n, b, j.
local function checkLobValues(cur, expected, what, columns)
   for _, want in ipairs(expected) do
      local row, err = cur:fetch({}, "n")
      expect(row ~= nil, string.format("%s: row %d: %s", what, want.id,
                                       tostring(err or "end of result")))
      for k, column in ipairs(columns or lobColumns) do
         if row[k] ~= want[column] then
            error(string.format("%s: row %d, column %s: expected %s, got %s",
                                what, want.id, column,
                                describeLob(want[column]),
                                describeLob(row[k])), 0)
         end
      end
   end
   local row, err = cur:fetch({}, "n")
   expect(row == nil and err == nil,
          what .. ": more rows than expected, or " .. tostring(err))
end

-- Reads a cursor to its end; it must have count rows.
local function countRows(cur, count)
   local rows = 0
   local row, err = cur:fetch({}, "n")
   while row do
      rows = rows + 1
      row, err = cur:fetch(row, "n")
   end
   expect(err == nil, "fetch: " .. tostring(err))
   expect(rows == count, string.format("%d rows, expected %d", rows, count))
end

-- Checks round trips against { least, most } per row for count rows.
local function expectPerRow(trips, bounds, count, what)
   local least, most = bounds[1] * count, bounds[2] * count
   expect(trips >= least and trips <= most,
          string.format("%s: %d round trips for %d rows, expected %g to %g",
                        what, trips, count, least, most))
end

-- Round trips of one query over the round trip rows: the column given,
-- or the temporary CLOBs of backend.lobPrefetchTempQuery.
local function lobTrips(ctx, column, count)
   local conn = ctx.testConn
   local before = roundTrips(ctx)
   local cur
   if column then
      cur = check(conn:execute(lobSelect(ctx, column), lobFirstTripId,
                               lobFirstTripId + count - 1), nil, "execute")
   else
      cur = check(conn:execute(ctx.backend.lobPrefetchTempQuery, count), nil,
                  "execute")
   end
   countRows(cur, count)
   return roundTrips(ctx) - before
end

-- The round trip checks of lobPrefetchValues: per kind a first query
-- (parsing), then the option at 0 and at on (if there is such a value),
-- for JSON also below the size of the values (overSize).
local function lobTripChecks(ctx, option, thresholds, on)
   local conn, count = ctx.testConn, thresholds.rows
   local kinds = {
      { label = "CLOB", column = "c", bounds = thresholds.clob },
      { label = "temporary CLOB", bounds = thresholds.temp,
        skip = ctx.backend.lobPrefetchTempQuery == nil },
      { label = "JSON", column = "j", bounds = thresholds.json },
   }
   for _, kind in ipairs(kinds) do
      if kind.bounds and not kind.skip then
         local before = counters(ctx)
         setOption(conn, option, 0)
         lobTrips(ctx, kind.column, count)
         local off = lobTrips(ctx, kind.column, count)
         expectPerRow(off, kind.bounds.off, count,
                      string.format("%s, %s 0", kind.label, option))
         if on then
            setOption(conn, option, on)
            expectPerRow(lobTrips(ctx, kind.column, count), kind.bounds.on,
                         count, string.format("%s, %s %d", kind.label,
                                              option, on))
         end
         if kind.bounds.overSize then
            setOption(conn, option, lobSmallSize)
            local small = lobTrips(ctx, kind.column, count)
            expect(small - off <= kind.bounds.overSize * count,
                   string.format("%s, %s %d: %d round trips for %d rows,"
                                    .. " at most %g more than %d with 0",
                                 kind.label, option, lobSmallSize, small,
                                 count, kind.bounds.overSize * count, off))
         end
         expectCounters(ctx, before, kind.label)
      end
   end
end

-- One read of the value rows: open() returns the cursor (or nil and
-- an error); the cursor is closed in any case. Returns true, or nil if
-- the read failed with the error of backend.lobPrefetchReadLimit;
-- raises an error on any other failure.
local function readLobValues(ctx, open, expected, what, columns)
   local cur, err = open()
   local ok = cur ~= nil
   if ok then
      ok, err = pcall(checkLobValues, cur, expected, what, columns)
      pcall(cur.close, cur)
   else
      err = what .. ": execute: " .. tostring(err)
   end
   if ok then
      return true
   end
   local limit = ctx.backend.lobPrefetchReadLimit
   if limit and tostring(err):find(limit.error) then
      return nil
   end
   error(err, 0)
end

-- The value that switches the LOB option on: backend.lobPrefetchOnSize,
-- else the default if it is above 0; nil if there is none.
local function lobOnValue(ctx, default)
   local on = ctx.backend.lobPrefetchOnSize
   if on == nil and default > 0 then
      on = default
   end
   return on
end

-- The list sizes with value added if it is not nil and not in it yet.
local function withSize(sizes, value)
   local list = { table.unpack(sizes) }
   if value == nil then
      return list
   end
   for _, size in ipairs(list) do
      if size == value then
         return list
      end
   end
   list[#list + 1] = value
   return list
end

local function lobPrefetchValuesCase(ctx)
   local conn, backend = ctx.testConn, ctx.backend
   local option = backend.lobPrefetchOption
   local default = conn:getoption(option)
   local thresholds = backend.lobPrefetchRoundTrips
   local tripCount = 0
   if ctx.sid and thresholds then
      tripCount = check(thresholds.rows, "no rows",
                        "backend.lobPrefetchRoundTrips")
   end
   local on = lobOnValue(ctx, default)
   local limited = {}
   local ok, err = pcall(withLobTable, ctx, tripCount, function()
      local expected = lobExpectedRows(ctx)
      local sql = lobSelect(ctx, "c, n, b, j")
      local last = expected[#expected].id
      local function read(what)
         return readLobValues(ctx, function()
            return conn:execute(sql, 1, last)
         end, expected, what)
      end
      -- A first read before the counters: what the DBMS opens at the
      -- first LOB read of a table is no leak of the driver.
      setOption(conn, option, 0)
      read("first read")
      for _, size in ipairs(withSize(withSize({ 0, lobSmallSize }, on),
                                     default)) do
         setOption(conn, option, size)
         local what = string.format("%s %d", option, size)
         local before = counters(ctx)
         local fine = read(what)
         local stmt = check(conn:prepare(sql), nil, "prepare")
         -- pcall gives the result of readLobValues, or its error.
         local readOk, preparedFine = pcall(readLobValues, ctx, function()
            return stmt:execute(1, last)
         end, expected, what .. ", prepared")
         closeObject(stmt, "statement")
         expect(readOk, tostring(preparedFine))
         if not (fine and preparedFine) then
            limited[#limited + 1] = tostring(size)
         end
         expectCounters(ctx, before, what)
      end
      -- The long JSON through j only: with 10 and 11 the CLOB text of
      -- the value rows would cross a pair (see lobPrefetchReadLimit).
      local jsonSql = lobSelect(ctx, "j")
      local first, lastJson = lobJsonRows[1].id, lobJsonRows[#lobJsonRows].id
      for _, size in ipairs(withSize(lobJsonSizes, on)) do
         setOption(conn, option, size)
         local what = string.format("long JSON, %s %d", option, size)
         local before = counters(ctx)
         if not readLobValues(ctx, function()
            return conn:execute(jsonSql, first, lastJson)
         end, lobJsonRows, what, { "j" }) then
            limited[#limited + 1] = "JSON " .. size
         end
         expectCounters(ctx, before, what)
      end
      if tripCount > 0 then
         lobTripChecks(ctx, option, thresholds, on)
      end
   end)
   setOption(conn, option, default)
   expect(ok, tostring(err))
   if #limited > 0 then
      return "limit", string.format("%s (%s %s)",
                                    backend.lobPrefetchReadLimit.reason,
                                    option, table.concat(limited, ", "))
   end
   if tripCount > 0 and not on then
      return "note", string.format("round trips with %s 0 only: no value"
                                      .. " switches it on (default 0, no"
                                      .. " backend.lobPrefetchOnSize)",
                                   option)
   end
end

local function lobStmtTakesValueCase(ctx)
   local conn, backend = ctx.testConn, ctx.backend
   local option = backend.lobPrefetchOption
   local default = conn:getoption(option)
   local thresholds = backend.lobPrefetchRoundTrips
   local bounds = check(thresholds.clob, "no clob",
                        "backend.lobPrefetchRoundTrips")
   local count = check(thresholds.rows, "no rows",
                       "backend.lobPrefetchRoundTrips")
   local on = check(lobOnValue(ctx, default), "no value switches it on",
                    "option " .. option)
   local ok, err = pcall(withLobTable, ctx, count, function()
      local stmt = check(conn:prepare(lobSelect(ctx, "c")), nil, "prepare")
      local measured, measureErr = pcall(function()
         local function trips()
            local before = roundTrips(ctx)
            countRows(check(stmt:execute(lobFirstTripId,
                                         lobFirstTripId + count - 1), nil,
                            "execute"), count)
            return roundTrips(ctx) - before
         end
         trips()
         for _, size in ipairs({ 0, on, 0 }) do
            setOption(conn, option, size)
            expectPerRow(trips(), size == 0 and bounds.off or bounds.on,
                         count, string.format("execute with %s %d", option,
                                              size))
         end
      end)
      closeObject(stmt, "statement")
      expect(measured, tostring(measureErr))
   end)
   setOption(conn, option, default)
   expect(ok, tostring(err))
end

-- Cases of results with a LOB or JSON column, which a client library
-- may fetch in blocks of rows of its own.

-- Reads rows 1 .. count, then expects the end of the result: column 1
-- is the row number, no other column is NULL.
local function readFilledRows(cur, count)
   local columns = #cur:getcolnames()
   for k = 1, count do
      local row, err = cur:fetch({}, "n")
      if row == nil then
         error(string.format("row %d: %s", k,
                             tostring(err or "end of result")), 0)
      end
      if row[1] ~= k then
         error(string.format("row %d: got %s", k, tostring(row[1])), 0)
      end
      for i = 2, columns do
         if row[i] == nil then
            error(string.format("row %d, column %d: NULL", k, i), 0)
         end
      end
   end
   local row, err = cur:fetch({}, "n")
   expect(row == nil, string.format("more than %d rows", count))
   expect(err == nil, "fetch at the end: " .. tostring(err))
end

-- As errorMidBlock, with a temporary CLOB in every row. The temporary
-- LOBs a failing block leaves on the server (counter
-- prefetchLimits.tempLobCounter) are the limit
-- prefetchLimits.lobErrorTemps, at most prefetch - 1 per error; without
-- the key, and with prefetch 0 and 1, the counter must stay.
local function lobErrorMidBlockCase(ctx)
   local limits = ctx.backend.prefetchLimits or {}
   local tempCounter = limits.tempLobCounter
   local sql = string.format(ctx.backend.prefetchLobErrorLiteral, errorRow,
                             errorRows)
   local short, kept = {}, {}
   forEachValue(ctx, errorValues, function(value)
      local before = counters(ctx)
      local cur, err = ctx.testConn:execute(sql)
      local rows = 0
      if cur then
         local row
         row, err = cur:fetch({}, "n")
         while row ~= nil do
            rows = rows + 1
            expect(row[1] == rows, string.format("row %d: got %s", rows,
                                                 tostring(row[1])))
            expect(type(row[2]) == "string",
                   string.format("row %d: LOB value %s", rows,
                                 describeLob(row[2])))
            row, err = cur:fetch({}, "n")
         end
      end
      expect(err ~= nil, string.format("normal end after %d rows, expected"
                .. " an error in row %d", rows, errorRow))
      if limits.rowError then
         expect(tostring(err):find(limits.rowError),
                "unexpected error: " .. trimmed(err))
      end
      expect(rows < errorRow, string.format("%d rows before the error in"
                .. " row %d", rows, errorRow))
      if cur then
         pcall(cur.close, cur)
      end
      local allowed = {}
      if tempCounter and limits.lobErrorTemps and value > 1 then
         allowed[tempCounter] = value - 1
      end
      local growth = expectCounters(ctx, before, "after the error", allowed)
      local grown = tempCounter and growth[tempCounter] or 0
      if grown > 0 then
         kept[#kept + 1] = string.format("%d with prefetch %d", grown, value)
         acceptGrowth(ctx, tempCounter, grown)
      end
      short[#short + 1] = lostRows(limits, rows, value)
   end)
   local reasons = {}
   if #short > 0 then
      reasons[#reasons + 1] = string.format(
         "%s; rows before the error in row %d: %s",
         limits.errorBlock, errorRow, table.concat(short, ", "))
   end
   if #kept > 0 then
      reasons[#reasons + 1] = string.format("%s; temporary LOBs left: %s",
                                            limits.lobErrorTemps,
                                            table.concat(kept, ", "))
   end
   if #reasons > 0 then
      return "limit", table.concat(reasons, "; ")
   end
end

-- As stmtTakesValue, over rows with a JSON column.
local function blockTakesValueCase(ctx)
   local conn = ctx.testConn
   local stmt = check(conn:prepare(ctx.backend.prefetchJsonRowsQuery), nil,
                      "prepare")
   local ok, err = pcall(function()
      setPrefetch(conn, slowValue)
      local before = roundTrips(ctx)
      readFilledRows(executeStatement(ctx, stmt, tripRows), tripRows)
      expectTrips(ctx, before, "execute with prefetch " .. slowValue,
                  minSlowTrips, nil)
      setPrefetch(conn, fastValue)
      before = roundTrips(ctx)
      readFilledRows(executeStatement(ctx, stmt, tripRows), tripRows)
      expectTrips(ctx, before, "execute with prefetch " .. fastValue, nil,
                  maxFastTrips)
   end)
   closeObject(stmt, "statement")
   expect(ok, tostring(err))
end

-- Wide rows with a JSON column and a large prefetch value.
local function wideBlockRowsCase(ctx)
   local conn = ctx.testConn
   setPrefetch(conn, wideValue)
   local before = counters(ctx)
   local sql = string.format(ctx.backend.prefetchWideRowsLiteral, wideRows)
   readFilledRows(check(conn:execute(sql), nil, "execute"), wideRows)
   expectCounters(ctx, before, "after the rows")
end

local caseList = {
   { name = "optionValues", run = optionValuesCase },
   { name = "rowsExecute", run = rowsExecuteCase },
   { name = "rowsPrepared", run = rowsPreparedCase, usesPrepare = true },
   { name = "maxValue", run = maxValueCase },
   { name = "errorMidBlock", run = errorMidBlockCase,
     needs = { "prefetchErrorLiteral" } },
   { name = "closeMidBlock", run = closeMidBlockCase, usesPrepare = true },
   { name = "changeWhileOpen", run = changeWhileOpenCase },
   { name = "stmtTakesValue", run = stmtTakesValueCase,
     usesPrepare = true },
   { name = "lobRows", run = lobRowsCase,
     needs = { "clobRowsLiteral", "blobRowsLiteral" } },
   { name = "lobPrefetchValues", run = lobPrefetchValuesCase,
     usesPrepare = true,
     needs = { "lobPrefetchOption", "lobPrefetchTableCreate",
               "lobPrefetchTableDrop", "lobPrefetchInsert",
               "lobPrefetchSelect" } },
   { name = "lobStmtTakesValue", run = lobStmtTakesValueCase,
     usesPrepare = true, needsTrips = true, needsOnValue = true,
     needs = { "lobPrefetchOption", "lobPrefetchTableCreate",
               "lobPrefetchTableDrop", "lobPrefetchInsert",
               "lobPrefetchSelect", "lobPrefetchRoundTrips" } },
   { name = "lobErrorMidBlock", run = lobErrorMidBlockCase,
     needs = { "prefetchLobErrorLiteral" } },
   { name = "blockTakesValue", run = blockTakesValueCase,
     usesPrepare = true, needs = { "prefetchJsonRowsQuery" } },
   { name = "wideBlockRows", run = wideBlockRowsCase,
     needs = { "prefetchWideRowsLiteral" } },
}

-- Returns why a case or phase is skipped, or nil.
local function skipReason(ctx, entry)
   if entry.usesPrepare and not dbutil.hasBindApi(ctx) then
      return dbutil.noBindApiReason
   end
   if entry.needsTrips and not ctx.sid then
      return "round trips not checked (needs the admin connection and"
         .. " backend.roundTripQuery)"
   end
   local option = ctx.backend.lobPrefetchOption
   if entry.needsOnValue and option
      and lobOnValue(ctx, ctx.testConn:getoption(option)) == nil then
      return "no value switches " .. option .. " on (default 0, no"
         .. " backend.lobPrefetchOnSize)"
   end
   for _, key in ipairs(entry.needs or {}) do
      if ctx.backend[key] == nil then
         return "backend has no " .. key
      end
   end
   return nil
end

-- Sets the value of the test connection back to the one at the start;
-- nothing for a driver without the option.
local function restorePrefetch(ctx)
   if ctx.defaultPrefetch ~= nil then
      setPrefetch(ctx.testConn, ctx.defaultPrefetch)
   end
end

-- Runs the cases of list (default all), prints failures, limits, skips
-- and a summary. Returns the number of failed cases and of limits.
local function runCases(ctx, list)
   print("  cases:")
   local passed, limits, failed, skipped = 0, 0, 0, 0
   for _, case in ipairs(list or caseList) do
      local prefix = string.format("    %-17s ", case.name)
      local reason = skipReason(ctx, case)
      if reason then
         skipped = skipped + 1
         report.print(prefix, "skipped: " .. reason, "skip")
      else
         local ok, status, message = pcall(case.run, ctx)
         if not ok then
            status, message = "fail", status
         end
         local restoreOk, restoreErr = pcall(restorePrefetch, ctx)
         if status ~= "fail" and not restoreOk then
            status, message = "fail", tostring(restoreErr)
         end
         if status == nil then
            passed = passed + 1
            if report.verbose then
               report.print(prefix, "passed", "pass")
            end
         elseif status == "note" then
            passed = passed + 1
            report.print(prefix, "passed, note: " .. tostring(message),
                         "pass")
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

-- Phases.

local function fetchValuesStep(ctx, i)
   setPrefetch(ctx.testConn, phaseValues[i % #phaseValues + 1])
   readToEnd(executeRows(ctx, phaseRows), 1, phaseRows)
end

local function setupStatement(ctx)
   return { stmt = check(ctx.testConn:prepare(ctx.backend.multiRowBindQuery),
                         nil, "prepare") }
end

local function closeMidBlockStep(ctx, i, shared)
   setPrefetch(ctx.testConn, midPhaseValues[i % #midPhaseValues + 1])
   local cur = executeStatement(ctx, shared.stmt, midPhaseRows)
   readRows(cur, 1, closeAfter)
   closeObject(cur, "cursor")
end

local function finishStatement(ctx, shared)
   closeObject(shared.stmt, "statement")
   restorePrefetch(ctx)
end

local function lobMidBlockStep(ctx, i)
   setPrefetch(ctx.testConn, lobPhaseValues[i % #lobPhaseValues + 1])
   local sql = string.format(ctx.backend.clobRowsLiteral, lobPhaseSize,
                             lobPhaseRows)
   local cur = check(ctx.testConn:execute(sql), nil, "execute")
   readLobRows(cur, lobKinds[1], lobPhaseSize, lobPhaseCloseAfter)
   closeObject(cur, "cursor")
end

local phaseList = {
   { name = "fetchValues", step = fetchValuesStep, finish = restorePrefetch },
   { name = "closeMidLoop", setup = setupStatement,
     step = closeMidBlockStep, finish = finishStatement,
     usesPrepare = true },
   { name = "lobMidLoop", precheck = dbutil.checkTempLobs,
     step = lobMidBlockStep, finish = restorePrefetch,
     needs = { "clobRowsLiteral" } },
}

-- A backend that declares no option prefetch but other integer options
-- (backend.integerOptions): the case optionValues only.
local function runOptionsOnly(ctx)
   report.print("  note: ", "backend declares no option prefetch:"
                .. " optionValues only", "note")
   local list = {}
   for _, case in ipairs(caseList) do
      if case.name == "optionValues" then
         list[1] = case
      end
   end
   local optCtx = { backend = ctx.backend, testConn = ctx.testConn }
   local ok, failed, limits = pcall(runCases, optCtx, list)
   if not ok then
      return nil, tostring(failed)
   end
   if failed > 0 then
      return nil, plural(failed, "case") .. " failed"
   end
   if limits > 0 then
      return true, plural(limits, "known limitation")
   end
   return true
end

-- ctx: tier, driver, backend, testConn, adminConn (may be nil)
-- Returns true and optionally a note on known limitations, "skipped"
-- and the reason if it skips itself, or nil and an error message.
function prefetch.run(ctx)
   local backend = ctx.backend
   local conn = ctx.testConn
   -- What the backend declares; the run has checked at its start that
   -- the driver has these options (dbutil.checkDriverApi).
   local options = dbutil.expectedOptions(backend)
   if #options == 0 then
      return "skipped", "backend declares no options"
   end
   local hasPrefetch = false
   for _, name in ipairs(options) do
      hasPrefetch = hasPrefetch or name == "prefetch"
   end
   if not hasPrefetch then
      if backend.integerOptions then
         return runOptionsOnly(ctx)
      end
      return "skipped", "backend declares no option prefetch"
   end
   local default = conn:getoption("prefetch")
   for _, key in ipairs({ "prefetchRowsLiteral", "multiRowBindQuery" }) do
      if backend[key] == nil then
         return "skipped", "backend has no " .. key
      end
   end
   local count = iterations[ctx.tier]
   if not count then
      return nil, "unknown tier: " .. tostring(ctx.tier)
   end

   local pfCtx = {
      backend = backend,
      testConn = conn,
      adminConn = ctx.adminConn,
      types = ctx.driver.type,
      defaultPrefetch = default,
      -- Shared with the runner (acceptGrowth).
      allowedGrowth = ctx.allowedGrowth or {},
   }
   if ctx.adminConn and backend.roundTripQuery then
      local ok, sid = pcall(phases.sessionId, pfCtx)
      if not ok then
         return nil, tostring(sid)
      end
      pfCtx.sid = sid
   else
      report.print("  note: ", "round trips not checked (needs the admin"
                   .. " connection and backend.roundTripQuery)", "note")
   end

   local casesOk, failed, limits = pcall(runCases, pfCtx)
   local list = {}
   for _, phase in ipairs(phaseList) do
      local reason = skipReason(pfCtx, phase)
      if reason then
         report.print(string.format("  %-14s ", phase.name),
                      "skipped: " .. reason, "skip")
      else
         list[#list + 1] = phase
      end
   end
   local phasesOk, phasesResult, phasesErr
   if casesOk then
      phasesOk, phasesResult, phasesErr = pcall(phases.run, pfCtx, list,
                                                count)
   end
   local restoreOk, restoreErr = pcall(restorePrefetch, pfCtx)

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
   if not restoreOk then
      problems[#problems + 1] = tostring(restoreErr)
   end
   if #problems > 0 then
      return nil, table.concat(problems, "; ")
   end
   if limits > 0 then
      return true, plural(limits, "known limitation")
   end
   return true
end

return prefetch
