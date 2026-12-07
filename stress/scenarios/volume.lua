-- scenarios/volume.lua
-- Moves large amounts of data through the driver and checks that the
-- memory stays constant, every value arrives and an exhausted
-- tablespace gives a clean error.
--
-- Phases, one row per iteration (rows per tier, see below):
--   bulkInsert     prepared INSERT, commit every 1000 rows; every 7th
--                  row has a NULL string
--   fetchExecute   all rows through conn:execute, checked one by one
--   fetchPrepared  the same through a prepared statement
--   fetchReuse     the same, reusing one result table with "na": a NULL
--                  must overwrite the value of the row before; the named
--                  key is in upper case where backend.columnNameCase is
--                  "upper" (Firebird)
--   bigRollback    as many rows in one transaction, then rollback
-- and with a tenth of the rows:
--   lobInsert      rows with a CLOB of 4000 characters
--   lobFetch       read back and checked; one CLOB is read before the
--                  phase, so the internal LOB cursor that Oracle opens
--                  on the first read does not count as a leak
-- and with its own, smaller numbers of rows (binaryRows):
--   binaryInsert   luasql.type.binary of 32767, 32768, 100000 and
--                  1048576 bytes in turn into a BLOB of a temporary
--                  table that empties itself at the commit, so the
--                  tablespace does not grow; every 10th row is read
--                  back and compared, then committed. Skipped if the
--                  backend has no such table (volBinaryTableCreate).
--                  Optional: backend.volBinaryDelete runs before each
--                  insert (DBMS without such a table: the slot of the
--                  row is emptied first), backend.volBinarySetup and
--                  backend.volBinaryFinish (each a statement or a list
--                  of them) before and after the phase; the finish runs
--                  also when the setup or the phase fails, so a setting
--                  does not stay for the phases and cases after it.
-- and with as many rows as binaryInsert (stringRows):
--   stringInsert   the same form with luasql.type.string: strings of
--                  4000, 32767, 32768 and 100000 characters in turn into
--                  a text column, the keys volString... instead of
--                  volBinary... (see below). Skipped if the backend has
--                  no such table (volStringTableCreate).
-- and with as many rows as binaryInsert (vectorRows):
--   vectorBind     the vectors of backend.volVectorValues in turn, bound
--                  as plain strings into a vector column of a temporary
--                  table that empties itself at the commit; every 10th
--                  row is read back and must be the text of its entry,
--                  then committed. Skipped if the backend has no such
--                  table (volVectorTableCreate). Optional:
--                  backend.volVectorDelete runs before each insert, as
--                  volBinaryDelete.
-- The lists of phases (the first five, the two LOB phases,
-- binaryInsert, stringInsert, vectorBind) have tables of their own and
-- run one after the other, also when a list before failed; the
-- transaction a failed phase may leave open is rolled back and
-- autocommit turned on again before the next list and the cases.
-- After the phases a line shows the throughput of each phase in rows
-- per second; it is information, not a check.
--
-- Cases, each runs once, in a small tablespace without autoextend
-- (ctx.smallTablespace, created by the prep step):
--   tablespaceFull  fill the tablespace on the server, then an insert
--                   through the driver must fail cleanly
--   fullThenUsable  the session works on after that
--   lobSegmentFull  a CLOB insert into the full tablespace fails cleanly
--   fullPrepared    a prepared insert fails, fails again, and works once
--                   there is space again
--   fullCommit      with autocommit off: after a full error, commit()
--                   gives false and a message if the DBMS has ended the
--                   transaction itself (backend.rolledBackHint), else
--                   true, and the rows written before the error stay;
--                   a row written next is gone after rollback(), a
--                   transaction is open again
--   fullKeepsTx     with autocommit off: a row written after a full
--                   error, before commit() or rollback(), is gone after
--                   rollback()
-- In both, if the DBMS ends the transaction at the error itself, the
-- message must say so (backend.rolledBackHint).
-- A DBMS without tablespaces limits the size of the database for the
-- test connection instead (backend.fullSetup and backend.fullReset).
-- Value cases, independent of the tablespace:
--   lobAfterError   a text of 40000 characters with multi-byte UTF-8
--                   (more than a driver may bind as plain text, e.g.
--                   32767 bytes in Firebird) into the LOB table: a
--                   duplicate key fails after the value went to the
--                   server, the same statement works on with another
--                   key; with autocommit off such a row is gone after
--                   rollback(); read back and compared (needs
--                   backend.volLobSelectOne and backend.volLobDelete)
--   maxLength       the longest value the DBMS takes
--                   (backend.maxValueLength) as text and as binary data,
--                   and one byte more, which gives nil and a message;
--                   needs about twice that much memory
--
-- Backend keys of vectorBind: volVectorTableCreate, volVectorTableDrop,
-- volVectorInsert (id :1, vector :2), volVectorSelect (the vector of
-- row :1), volVectorValues, a list of { bind = <text to bind>, text =
-- <text read back> }; volVectorDelete (optional, row :1).
--
-- Backend keys of stringInsert: volStringTableCreate,
-- volStringTableDrop, volStringInsert (id :1, string :2),
-- volStringSelect (the string of row :1); optional volStringDelete
-- (row :1), volStringSetup and volStringFinish (each a statement or a
-- list of them).
--
-- Skipped if the driver has no bind API (conn:prepare and luasql.type)
-- or the backend has no volume table; the tablespace cases are skipped
-- without small tablespace.

local dbutil = require("dbutil")
local phases = require("phases")
local report = require("report")

local volume = {}

-- Rows per tier; the LOB phases use a tenth of it.
local rowCounts = {
   smoke = 10000,
   standard = 100000,
   nightly = 1000000,
}

-- Rows per commit in phase bulkInsert.
local commitEvery = 1000

-- Characters of the CLOB in the LOB phases.
local lobChars = 4000

-- Rows of phase binaryInsert per tier: up to 1 MB per row, so far fewer
-- than in the other phases. Tier smoke has as many as standard: with
-- values up to 1 MB the process memory moves in a band of about 10 MB,
-- and over 150 measured rows the trend depended on where a few jumps
-- fell (DuckDB, 2026-11-14: -3297 to +2462 KB in 10 runs with 200 rows,
-- one of them failed; -59 to +4 KB in 3 runs with 1000).
local binaryRows = {
   smoke = 1000,
   standard = 1000,
   nightly = 5000,
}

-- Bytes of the binary value of each row, in turn: both sides of 32767
-- (where luasql.oci8 changes from SQLT_BIN to SQLT_LBI), 100000 and
-- 1 MB.
local binarySizes = { 32767, 32768, 100000, 1048576 }

-- Every this many rows phases binaryInsert and stringInsert read the
-- row back, then commit.
local binaryCheckEvery = 10

-- Rows of phase stringInsert per tier: as binaryInsert, whose form it
-- has.
local stringRows = {
   smoke = 1000,
   standard = 1000,
   nightly = 5000,
}

-- Characters of the string of each row of stringInsert, in turn: the
-- size of the LOB phases, both sides of 32767 (where luasql.oci8 binds
-- otherwise, and the longest plain text Firebird binds) and 100000. No
-- value of 1 MB: with it the process memory moves in a band of about
-- 10 MB (see binaryRows).
local stringSizes = { 4000, 32767, 32768, 100000 }

-- Rows of phase vectorBind per tier: as binaryInsert, so that both
-- phases compare; the values are at most 32767 bytes of text.
local vectorRows = {
   smoke = 1000,
   standard = 1000,
   nightly = 5000,
}

-- Every this many rows phase vectorBind reads the row back, then
-- commits.
local vectorCheckEvery = 10

-- Wall clock time in seconds for the throughput, from luv if there.
local hasUv, uv = pcall(require, "luv")
local function now()
   if hasUv then
      return uv.hrtime() / 1e9
   end
   return os.time()
end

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

local function exec(conn, sql, what)
   local result, err = conn:execute(sql)
   check(result, err, what or sql)
   if type(result) ~= "number" then
      result:close()
   end
   return result
end

-- Runs a backend key that is a statement or a list of them; nil runs
-- nothing.
local function execList(conn, statements, what)
   if type(statements) == "string" then
      statements = { statements }
   end
   for _, sql in ipairs(statements or {}) do
      exec(conn, sql, what)
   end
end

local function prepare(conn, sql)
   local stmt, err = conn:prepare(sql)
   return check(stmt, err, "prepare")
end

local function closeStatement(stmt)
   local ok, err = stmt:close()
   check(ok, err, "close statement")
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

local function countRows(conn, sql)
   local value, err = dbutil.queryValue(conn, sql)
   return math.tointeger(tonumber(check(value, err, "count")))
end

-- Values of row i; the string is NULL in every 7th row.
local function numberOf(i)
   return i + 0.25
end

local function stringOf(i)
   if i % 7 == 0 then
      return nil
   end
   return string.format("row %08d %s", i, string.rep("x", 40))
end

local function lobOf(i)
   local head = string.format("lob %08d ", i)
   return head .. string.rep("y", lobChars - #head)
end

local function insertParams(ctx, i)
   local types = ctx.types
   local s = stringOf(i)
   return { { i, types.int }, { numberOf(i), types.number },
            s and { s, types.string } or types.null }
end

-- Short readable form of a value for messages; long strings are cut.
local function describe(value)
   if type(value) == "string" and #value > 30 then
      return string.format("%q... (%d bytes)", value:sub(1, 30), #value)
   end
   return string.format("%s (%s)", tostring(value), type(value))
end

-- Checks one fetched row of the volume table against row i.
local function checkRow(row, i)
   expect(row ~= nil, string.format("row %d missing", i))
   expect(row[1] == i, string.format("row %d: id is %s", i,
                                     describe(row[1])))
   expect(row[2] == numberOf(i), string.format("row %d: n is %s", i,
                                               describe(row[2])))
   expect(row[3] == stringOf(i), string.format("row %d: s is %s", i,
                                               describe(row[3])))
end

-- Records the throughput of a phase.
local function finishTiming(ctx, name, shared, rows)
   local seconds = now() - shared.started
   ctx.throughput[#ctx.throughput + 1] = { name = name, rows = rows,
                                           seconds = seconds }
end

-- Phase bulkInsert.

local function setupInsert(ctx)
   setAutocommit(ctx.testConn, false)
   return { stmt = prepare(ctx.testConn, ctx.backend.volInsert), rows = 0,
            started = now() }
end

local function insertStep(ctx, i, shared)
   check(shared.stmt:execute(insertParams(ctx, i)), nil, "insert")
   shared.rows = i
   if i % commitEvery == 0 then
      commit(ctx.testConn)
   end
end

local function finishInsert(ctx, shared)
   commit(ctx.testConn)
   closeStatement(shared.stmt)
   setAutocommit(ctx.testConn, true)
   finishTiming(ctx, "bulkInsert", shared, shared.rows)
   local rows = countRows(ctx.testConn, ctx.backend.volCount)
   expect(rows == shared.rows, string.format("%d rows in the table,"
                                                .. " expected %d", rows,
                                             shared.rows))
end

-- Fetch phases: the cursor is opened in setup, every step fetches one
-- row, finish expects the end of the result.

local function finishFetch(name)
   return function(ctx, shared)
      local row, err = shared.cur:fetch({})
      -- The driver closes the cursor at the end of the result; an
      -- explicit close afterwards may report it as closed already.
      shared.cur:close()
      if shared.stmt then
         closeStatement(shared.stmt)
      end
      expect(row == nil and err == nil,
             "more rows than inserted, or an error: " .. tostring(err))
      finishTiming(ctx, name, shared, shared.rows)
   end
end

local function setupFetchExecute(ctx)
   local cur, err = ctx.testConn:execute(ctx.backend.volSelect)
   return { cur = check(cur, err, "select"), rows = 0, started = now() }
end

local function setupFetchPrepared(ctx)
   local stmt = prepare(ctx.testConn, ctx.backend.volSelect)
   local cur, err = stmt:execute({})
   if not cur then
      closeStatement(stmt)
      error("select: " .. tostring(err), 0)
   end
   return { stmt = stmt, cur = cur, rows = 0, started = now() }
end

local function setupFetchReuse(ctx)
   local shared = setupFetchExecute(ctx)
   shared.row = {}
   return shared
end

local function fetchStep(_, i, shared)
   local row, err = shared.cur:fetch({})
   expect(row ~= nil, string.format("row %d: %s", i,
                                    tostring(err or "end of result")))
   checkRow(row, i)
   shared.rows = i
end

-- Fetches into the same table with numeric and named keys: a NULL must
-- remove the value of the row before, under both keys.
local function fetchReuseStep(ctx, i, shared)
   local row, err = shared.cur:fetch(shared.row, "na")
   expect(row ~= nil, string.format("row %d: %s", i,
                                    tostring(err or "end of result")))
   expect(row == shared.row, "fetch returned another table")
   checkRow(row, i)
   local key = ctx.backend.columnNameCase == "upper" and "S" or "s"
   expect(row[key] == row[3], string.format("row %d: named key %s is %s", i,
                                            key, describe(row[key])))
   shared.rows = i
end

-- Phase bigRollback: ids above the rows of bulkInsert, all in one
-- transaction, rolled back at the end.

local function setupRollback(ctx)
   local before = countRows(ctx.testConn, ctx.backend.volCount)
   setAutocommit(ctx.testConn, false)
   return { stmt = prepare(ctx.testConn, ctx.backend.volInsert),
            before = before, rows = 0, started = now() }
end

local function rollbackStep(ctx, i, shared)
   check(shared.stmt:execute(insertParams(ctx, ctx.rowCount + i)), nil,
         "insert")
   shared.rows = i
end

local function finishRollback(ctx, shared)
   rollback(ctx.testConn)
   closeStatement(shared.stmt)
   setAutocommit(ctx.testConn, true)
   finishTiming(ctx, "bigRollback", shared, shared.rows)
   local rows = countRows(ctx.testConn, ctx.backend.volCount)
   expect(rows == shared.before, string.format("%d rows after rollback,"
                                                  .. " expected %d", rows,
                                               shared.before))
end

-- LOB phases.

local function setupLobInsert(ctx)
   return { stmt = prepare(ctx.testConn, ctx.backend.volLobInsert),
            rows = 0, started = now() }
end

local function lobInsertStep(ctx, i, shared)
   local types = ctx.types
   check(shared.stmt:execute({ { i, types.int }, { lobOf(i), types.string } }),
         nil, "insert")
   shared.rows = i
end

local function finishLobInsert(ctx, shared)
   closeStatement(shared.stmt)
   finishTiming(ctx, "lobInsert", shared, shared.rows)
end

-- Phases binaryInsert and stringInsert. The binary value of row i: its
-- size from binarySizes, the row number at the start, all byte values
-- after it.
local binaryBlock = {}
for byte = 0, 255 do
   binaryBlock[#binaryBlock + 1] = string.char(byte)
end
binaryBlock = table.concat(binaryBlock)

local function binaryOf(i)
   local size = binarySizes[i % #binarySizes + 1]
   local head = string.pack(">I4", i)
   return head .. string.rep(binaryBlock, size // 256 + 1):sub(1,
                                                              size - #head)
end

-- The string of row i in phase stringInsert: its size from stringSizes,
-- the row number at the start, letters and digits after it.
local stringBlock = "abcdefghijklmnopqrstuvwxyz0123456789"

local function longStringOf(i)
   local size = stringSizes[i % #stringSizes + 1]
   local head = string.format("str %08d ", i)
   local body = string.rep(stringBlock, size // #stringBlock + 1)
   return head .. body:sub(1, size - #head)
end

-- Where a value read back differs from the one written.
local function valueDifference(value, data)
   if type(value) ~= "string" then
      return string.format("got %s, expected %d bytes", describe(value),
                           #data)
   end
   local at = 1
   while at <= #value and value:byte(at) == data:byte(at) do
      at = at + 1
   end
   return string.format("got %d bytes, expected %d; first difference at"
                        .. " byte %d", #value, #data, at)
end

-- Reads row id of the binary, string or vector table back; returns the
-- value.
local function readBinary(stmt, id)
   local cur, err = stmt:execute({ id })
   check(cur, err, "select")
   local row
   row, err = cur:fetch({})
   expect(row ~= nil, "select: no row " .. id .. ": " .. tostring(err))
   local extra = cur:fetch({})
   expect(extra == nil, "select: more than one row " .. id)
   return row[1]
end

-- binaryInsert and stringInsert have one form, a slot phase: each row
-- empties its slot if the backend says so (<prefix>Delete), inserts its
-- value with the type of the phase (<prefix>Insert), and every
-- binaryCheckEvery rows it is read back (<prefix>Select), compared and
-- committed; <prefix>Setup and <prefix>Finish run before and after the
-- phase. A kind names the phase, the prefix of its backend keys, the
-- name of its type in luasql.type, the value of row i, and the row of
-- the largest value.
local binaryKind = {
   name = "binaryInsert", prefix = "volBinary", typeName = "binary",
   valueOf = binaryOf, largestRow = #binarySizes - 1,
}

local stringKind = {
   name = "stringInsert", prefix = "volString", typeName = "string",
   valueOf = longStringOf, largestRow = #stringSizes - 1,
}

-- The backend key <prefix><suffix> of a slot phase.
local function slotKey(ctx, kind, suffix)
   return ctx.backend[kind.prefix .. suffix]
end

-- Precheck of a slot phase: one row is written and read before the
-- phase takes its counters, for the internal LOB cursor of the first
-- read (see primeLobRead). The row has the largest size: a value that
-- comes with its row (LOB prefetch of the client library) needs no LOB
-- read, and the cursor would open only in the phase.
local function primeSlotRead(kind)
   return function(ctx)
      local conn = ctx.testConn
      local id = kind.largestRow
      local ok, err = pcall(function()
         setAutocommit(conn, false)
         local insert = prepare(conn, slotKey(ctx, kind, "Insert"))
         local query = prepare(conn, slotKey(ctx, kind, "Select"))
         local deleteSql = slotKey(ctx, kind, "Delete")
         if deleteSql then
            local delete = prepare(conn, deleteSql)
            check(delete:execute(id), nil, "delete")
            closeStatement(delete)
         end
         check(insert:execute(id, { kind.valueOf(id),
                                    ctx.types[kind.typeName] }),
               nil, "insert")
         -- Only read here; the phase checks the values.
         readBinary(query, id)
         commit(conn)
         closeStatement(insert)
         closeStatement(query)
      end)
      pcall(rollback, conn)
      setAutocommit(conn, true)
      if not ok then
         return tostring(err)
      end
   end
end

-- Ends a failed setup or finish of a slot phase: rolls back, turns
-- autocommit on and runs <prefix>Finish, so a setting of <prefix>Setup
-- does not stay for the phases and cases after it.
local function abandonSlot(ctx, kind)
   local conn = ctx.testConn
   pcall(rollback, conn)
   pcall(setAutocommit, conn, true)
   local finish = slotKey(ctx, kind, "Finish")
   pcall(execList, conn, finish, kind.name .. " finish")
end

local function setupSlot(kind)
   return function(ctx)
      local conn = ctx.testConn
      local ok, shared = pcall(function()
         execList(conn, slotKey(ctx, kind, "Setup"), kind.name .. " setup")
         setAutocommit(conn, false)
         local deleteSql = slotKey(ctx, kind, "Delete")
         return { insert = prepare(conn, slotKey(ctx, kind, "Insert")),
                  delete = deleteSql and prepare(conn, deleteSql),
                  select = prepare(conn, slotKey(ctx, kind, "Select")),
                  rows = 0, started = now() }
      end)
      if not ok then
         abandonSlot(ctx, kind)
         error(shared, 0)
      end
      return shared
   end
end

local function slotStep(kind)
   return function(ctx, i, shared)
      local data = kind.valueOf(i)
      if shared.delete then
         check(shared.delete:execute(i), nil, "delete")
      end
      check(shared.insert:execute(i, { data, ctx.types[kind.typeName] }),
            nil, "insert")
      shared.rows = i
      if i % binaryCheckEvery == 0 then
         local value = readBinary(shared.select, i)
         if value ~= data then
            error(string.format("row %d: %s", i,
                                valueDifference(value, data)), 0)
         end
         commit(ctx.testConn)
      end
   end
end

-- Also runs after a failed step (phases.lua calls it then): all
-- statements are closed; if the commit or a close failed, abandonSlot
-- ends the phase and the first error is raised.
local function finishSlot(kind)
   return function(ctx, shared)
      local conn = ctx.testConn
      local ok, err = pcall(commit, conn)
      for _, key in ipairs({ "insert", "delete", "select" }) do
         if shared[key] then
            local closed, closeErr = pcall(closeStatement, shared[key])
            if ok and not closed then
               ok, err = false, closeErr
            end
         end
      end
      if not ok then
         abandonSlot(ctx, kind)
         error(err, 0)
      end
      setAutocommit(conn, true)
      execList(conn, slotKey(ctx, kind, "Finish"), kind.name .. " finish")
      finishTiming(ctx, kind.name, shared, shared.rows)
   end
end

local function slotPhase(kind)
   return { name = kind.name, precheck = primeSlotRead(kind),
            setup = setupSlot(kind), step = slotStep(kind),
            finish = finishSlot(kind) }
end

-- Phase vectorBind: the entry of backend.volVectorValues for row i.
local function vectorOf(ctx, i)
   local values = ctx.backend.volVectorValues
   return values[i % #values + 1]
end

-- Precheck of vectorBind: one row is written and read before the phase
-- takes its counters, as in primeSlotRead.
local function primeVectorRead(ctx)
   local backend = ctx.backend
   if #backend.volVectorValues == 0 then
      return "backend.volVectorValues is empty"
   end
   local conn = ctx.testConn
   local ok, err = pcall(function()
      setAutocommit(conn, false)
      local insert = prepare(conn, backend.volVectorInsert)
      local query = prepare(conn, backend.volVectorSelect)
      if backend.volVectorDelete then
         local delete = prepare(conn, backend.volVectorDelete)
         check(delete:execute(0), nil, "delete")
         closeStatement(delete)
      end
      check(insert:execute(0, vectorOf(ctx, 0).bind), nil, "insert")
      -- Only read here; the phase checks the values.
      readBinary(query, 0)
      commit(conn)
      closeStatement(insert)
      closeStatement(query)
   end)
   pcall(rollback, conn)
   setAutocommit(conn, true)
   if not ok then
      return tostring(err)
   end
end

local function setupVectorBind(ctx)
   local backend = ctx.backend
   setAutocommit(ctx.testConn, false)
   return { insert = prepare(ctx.testConn, backend.volVectorInsert),
            delete = backend.volVectorDelete
               and prepare(ctx.testConn, backend.volVectorDelete),
            select = prepare(ctx.testConn, backend.volVectorSelect),
            rows = 0, started = now() }
end

local function vectorBindStep(ctx, i, shared)
   local entry = vectorOf(ctx, i)
   if shared.delete then
      check(shared.delete:execute(i), nil, "delete")
   end
   check(shared.insert:execute(i, entry.bind), nil, "insert")
   shared.rows = i
   if i % vectorCheckEvery == 0 then
      local value = readBinary(shared.select, i)
      if value ~= entry.text then
         error(string.format("row %d: expected %s, got %s", i,
                             describe(entry.text), describe(value)), 0)
      end
      commit(ctx.testConn)
   end
end

local function finishVectorBind(ctx, shared)
   commit(ctx.testConn)
   closeStatement(shared.insert)
   if shared.delete then
      closeStatement(shared.delete)
   end
   closeStatement(shared.select)
   setAutocommit(ctx.testConn, true)
   finishTiming(ctx, "vectorBind", shared, shared.rows)
end

-- Precheck of lobFetch: reads one CLOB before the phase takes its
-- counters. On the first LOB read from a table Oracle opens an internal
-- cursor (table_304_11_<object id>) that stays open in the session; it
-- would otherwise count as a cursor leak of the phase.
local function primeLobRead(ctx)
   local cur, err = ctx.testConn:execute(ctx.backend.volLobSelect)
   if not cur then
      return "select: " .. tostring(err)
   end
   local row = cur:fetch({})
   cur:close()
   if not row then
      return "no rows in the LOB table"
   end
end

local function setupLobFetch(ctx)
   local cur, err = ctx.testConn:execute(ctx.backend.volLobSelect)
   return { cur = check(cur, err, "select"), rows = 0, started = now() }
end

local function lobFetchStep(_, i, shared)
   local row, err = shared.cur:fetch({})
   expect(row ~= nil, string.format("row %d: %s", i,
                                    tostring(err or "end of result")))
   expect(row[1] == i and row[2] == lobOf(i),
          string.format("row %d: got %s, %s", i, describe(row[1]),
                        describe(row[2])))
   shared.rows = i
end

local phaseList = {
   -- The insert phases cannot run a second round (phases.lua): their
   -- ids are fixed, and the fetch phases read the rows they leave.
   { name = "bulkInsert", setup = setupInsert, step = insertStep,
     finish = finishInsert, confirm = false },
   { name = "fetchExecute", setup = setupFetchExecute, step = fetchStep,
     finish = finishFetch("fetchExecute") },
   { name = "fetchPrepared", setup = setupFetchPrepared, step = fetchStep,
     finish = finishFetch("fetchPrepared") },
   { name = "fetchReuse", setup = setupFetchReuse, step = fetchReuseStep,
     finish = finishFetch("fetchReuse") },
   { name = "bigRollback", setup = setupRollback, step = rollbackStep,
     finish = finishRollback },
}

local lobPhaseList = {
   { name = "lobInsert", setup = setupLobInsert, step = lobInsertStep,
     finish = finishLobInsert, confirm = false },
   { name = "lobFetch", precheck = primeLobRead, setup = setupLobFetch,
     step = lobFetchStep, finish = finishFetch("lobFetch") },
}

local binaryPhaseList = { slotPhase(binaryKind) }

local stringPhaseList = { slotPhase(stringKind) }

local vectorPhaseList = {
   { name = "vectorBind", precheck = primeVectorRead,
     setup = setupVectorBind, step = vectorBindStep,
     finish = finishVectorBind },
}

-- Prints the throughput of the phases.
local function printThroughput(ctx)
   local parts = {}
   for _, entry in ipairs(ctx.throughput) do
      if entry.seconds > 0 then
         parts[#parts + 1] = string.format("%s %.0f rows/s", entry.name,
                                           entry.rows / entry.seconds)
      else
         parts[#parts + 1] = entry.name .. " under 1 s"
      end
   end
   if #parts > 0 then
      report.print("  throughput: ", table.concat(parts, ", "))
   end
end

-- Cases in the small tablespace. Each returns nothing for a pass;
-- raises an error on failure. They run in this order and build on each
-- other.

-- Raises an error unless the call failed with an error of a full
-- tablespace.
local function expectFull(ctx, what, result, err)
   expect(result == nil, what .. " succeeded in a full tablespace")
   expect(tostring(err):find(ctx.backend.fullErrorPattern),
          what .. ": unexpected error " .. tostring(err))
end

-- Fills the full table: big steps on the server first, then single
-- rows through the prepared statement stmt (backend.fullInsert) until
-- one fails, which must be the error of a full tablespace. A failing
-- step rolls back as a whole. Returns the id of the failing row.
local function fillUp(ctx, stmt)
   local backend = ctx.backend
   local full = false
   for _ = 1, backend.fullFillSteps do
      local result, err = ctx.testConn:execute(
         string.format(backend.fullFill, backend.fullFillRows))
      if result == nil then
         expectFull(ctx, "fill", result, err)
         full = true
         break
      end
   end
   expect(full, "tablespace not full after the fill steps")
   local text = string.rep("z", 4000)
   local result, err
   for i = 1, backend.fullFillRows do
      result, err = stmt:execute({ { i, ctx.types.int },
                                   { text, ctx.types.string } })
      if result == nil then
         expectFull(ctx, "insert", result, err)
         return i, err
      end
   end
   error("insert: no error after " .. backend.fullFillRows .. " rows", 0)
end

-- Rows of the full table with id, as the test session sees them.
local function countFull(ctx, id)
   return countRows(ctx.testConn, string.format(ctx.backend.fullCount, id))
end

local function tablespaceFull(ctx)
   local stmt = prepare(ctx.testConn, ctx.backend.fullInsert)
   local ok, err = pcall(fillUp, ctx, stmt)
   closeStatement(stmt)
   if not ok then
      error(err, 0)
   end
end

local function fullThenUsable(ctx)
   local conn = ctx.testConn
   local value, err = dbutil.queryValue(conn, ctx.backend.singleRowQuery)
   check(value, err, "query after the error")
   rollback(conn)
   expect(countRows(conn, ctx.backend.volCount) >= 0, "count failed")
end

local function lobSegmentFull(ctx)
   local result, err = ctx.testConn:execute(
      string.format(ctx.backend.fullInsertLob, lobChars * 25))
   expectFull(ctx, "CLOB insert", result, err)
end

local function fullPrepared(ctx)
   local backend = ctx.backend
   local conn = ctx.testConn
   local stmt = prepare(conn, backend.fullInsert)
   local params = { { 0, ctx.types.int },
                    { string.rep("z", 4000), ctx.types.string } }
   local ok, err = pcall(function()
      local result, execErr = stmt:execute(params)
      expectFull(ctx, "first insert", result, execErr)
      result, execErr = stmt:execute(params)
      expectFull(ctx, "second insert", result, execErr)
      exec(conn, backend.fullTruncate, "truncate")
      check(stmt:execute(params), nil, "insert after truncate")
   end)
   closeStatement(stmt)
   if not ok then
      error(err, 0)
   end
end

-- Runs fn(stmt) with autocommit off on an empty full table, with the
-- prepared insert stmt; then autocommit on again, the table empty.
local function inTransaction(ctx, fn)
   local conn = ctx.testConn
   exec(conn, ctx.backend.fullTruncate, "truncate")
   local stmt = prepare(conn, ctx.backend.fullInsert)
   setAutocommit(conn, false)
   local ok, err = pcall(fn, stmt)
   closeStatement(stmt)
   pcall(rollback, conn)
   setAutocommit(conn, true)
   exec(conn, ctx.backend.fullTruncate, "truncate")
   if not ok then
      error(err, 0)
   end
end

-- Writes row id with a short text, then rolls back: with a transaction
-- open, the row is gone. A table that is still full (the rows before
-- stay) gives the error of a full tablespace instead, which is fine.
local function expectRolledBack(ctx, stmt, id, what)
   local result, err = stmt:execute({ { id, ctx.types.int },
                                      { "x", ctx.types.string } })
   if result == nil then
      expectFull(ctx, what, result, err)
      return
   end
   rollback(ctx.testConn)
   expect(countFull(ctx, id) == 0, what .. ": the row stays after"
          .. " rollback(), it was written without a transaction")
end

-- Fills the table in a transaction. If the DBMS ends the transaction at
-- the error of a single row insert (SQLite), the driver must say so at
-- the end of the message (backend.rolledBackHint). Returns the id of the
-- failing row.
local function fillUpInTransaction(ctx, stmt)
   local failing, err = fillUp(ctx, stmt)
   local hint = ctx.backend.rolledBackHint
   if hint then
      expect(tostring(err):find(hint, 1, true) ~= nil, "insert: the message"
             .. " does not say that the transaction was rolled back: "
             .. tostring(err))
   end
   return failing
end

-- commit() after a full error in a transaction. If the DBMS has ended
-- the transaction itself (backend.rolledBackHint; SQLite rolls it back
-- after a single row insert fails), there is nothing to commit: false
-- and a message (B1a). Otherwise the transaction goes on: true, and the
-- rows written before the error are committed, so they stay after a
-- rollback (the fill steps write ids from 1 too, so at least one row
-- with the id of the last single row). With autocommit off, the driver
-- must then be in a transaction again.
local function fullCommit(ctx)
   inTransaction(ctx, function(stmt)
      local failing = fillUpInTransaction(ctx, stmt)
      local ok, err = ctx.testConn:commit()
      if ctx.backend.rolledBackHint then
         expect(ok == false and type(err) == "string" and err ~= "",
                "commit after the transaction was rolled back: expected"
                   .. " false and a message, got " .. tostring(ok) .. ", "
                   .. tostring(err))
      else
         expect(ok == true, "commit after the error: " .. tostring(ok)
                .. ", " .. tostring(err))
      end
      expectRolledBack(ctx, stmt, -1, "insert after the commit")
      if not ctx.backend.rolledBackHint and failing > 1 then
         rollback(ctx.testConn)
         expect(countFull(ctx, failing - 1) >= 1, string.format("row %d,"
                   .. " written before the error, is gone after commit()"
                   .. " and rollback()", failing - 1))
      end
   end)
end

-- A statement after a full error in a transaction, before commit() or
-- rollback(): it must still be part of a transaction.
local function fullKeepsTransaction(ctx)
   inTransaction(ctx, function(stmt)
      fillUpInTransaction(ctx, stmt)
      expectRolledBack(ctx, stmt, -2, "insert after the error")
   end)
end

local caseList = {
   { name = "tablespaceFull", run = tablespaceFull },
   { name = "fullThenUsable", run = fullThenUsable },
   { name = "lobSegmentFull", run = lobSegmentFull },
   { name = "fullPrepared", run = fullPrepared },
   { name = "fullCommit", run = fullCommit },
   { name = "fullKeepsTx", run = fullKeepsTransaction },
}

-- Value cases, independent of the full tablespace.

-- The longest value the DBMS takes (backend.maxValueLength, in bytes),
-- as text and as binary data through valueLengthQuery, which gives its
-- length; one byte more must give nil and a message. Needs about twice
-- the value in memory, the bound value is a copy.
local function maxLength(ctx)
   local backend = ctx.backend
   local types = ctx.types
   local max = backend.maxValueLength
   local stmt = prepare(ctx.testConn, backend.valueLengthQuery)
   local ok, err = pcall(function()
      local value = string.rep("a", max)
      for _, param in ipairs({ { value, types.string },
                               { value, types.binary } }) do
         local cur, execErr = stmt:execute({ param })
         check(cur, execErr, string.format("execute with %d bytes", max))
         local row = cur:fetch({})
         cur:close()
         expect(row and row[1] == max, string.format("length of %d bytes"
                   .. " read as %s", max, tostring(row and row[1])))
         -- Frees the copy of the bound value.
         stmt:reset()
      end
      -- The copy is gone, so the new value fits next to the old one.
      value = string.rep("a", max + 1)
      for _, param in ipairs({ { value, types.string },
                               { value, types.binary } }) do
         local cur, execErr = stmt:execute({ param })
         expect(cur == nil and type(execErr) == "string",
                string.format("%d bytes: expected nil and a message, got %s",
                              max + 1, tostring(cur)))
      end
      local cur, execErr = ctx.testConn:execute(backend.valueLengthQuery,
                                                value)
      expect(cur == nil and type(execErr) == "string",
             string.format("conn:execute with %d bytes: expected nil and"
                           .. " a message, got %s", max + 1, tostring(cur)))
      -- The statement works on.
      cur, execErr = stmt:execute({ { "abc", types.string } })
      local row = check(cur, execErr, "execute afterwards"):fetch({})
      cur:close()
      expect(row and row[1] == 3, "length afterwards: "
                .. tostring(row and row[1]))
   end)
   closeStatement(stmt)
   collectgarbage("collect")
   if not ok then
      error(err, 0)
   end
end

-- Text of case lobAfterError: 40000 characters, 60000 bytes.
local longText = string.rep("\u{E4}b", 20000)

-- A long text into the LOB table: the insert of a duplicate key fails
-- after the value went to the server, the statement works on, and with
-- autocommit off a rolled back row is gone. Rows -1 to -3, deleted at
-- the end.
local function lobAfterError(ctx)
   local backend = ctx.backend
   local types = ctx.types
   local conn = ctx.testConn
   local insert = prepare(conn, backend.volLobInsert)
   local select = prepare(conn, backend.volLobSelectOne)
   local delete = prepare(conn, backend.volLobDelete)
   local function read(id)
      local cur, err = select:execute({ { id, types.int } })
      check(cur, err, "select")
      local row = cur:fetch({})
      cur:close()
      return row and row[1]
   end
   local function insertRow(id)
      return insert:execute({ { id, types.int },
                              { longText, types.string } })
   end
   local ok, err = pcall(function()
      check(insertRow(-1), nil, "insert row -1")
      local result, insertErr = insertRow(-1)
      expect(result == nil and type(insertErr) == "string",
             "duplicate key: expected nil and a message, got "
                .. tostring(result))
      check(insertRow(-2), nil, "insert row -2 after the error")
      expect(read(-1) == longText, "row -1 read back wrong")
      expect(read(-2) == longText, "row -2 read back wrong")
      setAutocommit(conn, false)
      check(insertRow(-3), nil, "insert row -3")
      result, insertErr = insertRow(-3)
      expect(result == nil and type(insertErr) == "string",
             "duplicate key with autocommit off: expected nil and a"
                .. " message, got " .. tostring(result))
      rollback(conn)
      expect(read(-3) == nil, "row -3 stays after rollback()")
      setAutocommit(conn, true)
   end)
   pcall(rollback, conn)
   pcall(setAutocommit, conn, true)
   for _, id in ipairs({ -1, -2, -3 }) do
      pcall(delete.execute, delete, { { id, types.int } })
   end
   closeStatement(insert)
   closeStatement(select)
   closeStatement(delete)
   if not ok then
      error(err, 0)
   end
end

local valueCaseList = {
   { name = "lobAfterError", run = lobAfterError,
     needs = { "volLobSelectOne", "volLobDelete" } },
   { name = "maxLength", run = maxLength,
     needs = { "maxValueLength", "valueLengthQuery" } },
}

-- Runs the cases, prints failures, skips and a summary. Returns the
-- number of failed cases.
local function runCases(ctx)
   print("  cases:")
   local passed, failed, skipped = 0, 0, 0
   local backend = ctx.backend
   local reason
   if not ctx.smallTablespace then
      reason = "no small tablespace (needs the prep step)"
   elseif not backend.fullTableCreate then
      reason = "backend has no fullTableCreate"
   end
   if not reason then
      dbutil.exec(ctx.testConn, backend.fullTableDrop)
      local ok, err = dbutil.exec(ctx.testConn,
         string.format(backend.fullTableCreate, ctx.smallTablespace,
                       ctx.smallTablespace))
      if not ok then
         reason = "cannot create table: " .. err
      elseif backend.fullSetup then
         -- A DBMS without tablespaces limits the size of the database
         -- for the test connection instead (e.g. max_page_count).
         ok, err = backend.fullSetup(ctx.testConn)
         if not ok then
            reason = "cannot limit the database: " .. tostring(err)
         end
      end
   end
   for _, case in ipairs(caseList) do
      local prefix = string.format("    %-17s ", case.name)
      if reason then
         skipped = skipped + 1
         report.print(prefix, "skipped: " .. reason, "skip")
      else
         local ok, err = pcall(case.run, ctx)
         -- A failed step may leave a transaction open.
         pcall(rollback, ctx.testConn)
         if ok then
            passed = passed + 1
            if report.verbose then
               report.print(prefix, "passed", "pass")
            end
         else
            failed = failed + 1
            report.print(prefix, "FAILED: " .. tostring(err), "fail")
         end
      end
   end
   if backend.fullReset then
      local ok, err = backend.fullReset(ctx.testConn)
      if not ok then
         failed = failed + 1
         report.print("    ", "FAILED: cannot lift the limit of the"
                      .. " database: " .. tostring(err), "fail")
      end
   end
   if backend.fullTableDrop then
      dbutil.exec(ctx.testConn, backend.fullTableDrop)
   end
   for _, case in ipairs(valueCaseList) do
      local prefix = string.format("    %-17s ", case.name)
      local missing
      for _, key in ipairs(case.needs) do
         if backend[key] == nil and missing == nil then
            missing = "backend has no " .. key
         end
      end
      if missing then
         skipped = skipped + 1
         report.print(prefix, "skipped: " .. missing, "skip")
      else
         local ok, err = pcall(case.run, ctx)
         if ok then
            passed = passed + 1
            if report.verbose then
               report.print(prefix, "passed", "pass")
            end
         else
            failed = failed + 1
            report.print(prefix, "FAILED: " .. tostring(err), "fail")
         end
      end
   end
   report.print("    ", string.format("%d passed, %d failed, %d skipped",
                                    passed, failed, skipped),
                failed > 0 and "fail" or "pass")
   return failed
end

-- ctx: tier, driver, backend, testConn, adminConn (may be nil),
-- smallTablespace (may be nil)
-- Returns true, "skipped" and the reason if it skips itself, or nil
-- and an error message.
function volume.run(ctx)
   local backend = ctx.backend
   local conn = ctx.testConn
   if not dbutil.hasBindApi(ctx) then
      return "skipped", dbutil.noBindApiReason
   end
   if backend.volTableCreate == nil then
      return "skipped", "backend has no volume table"
   end
   local rowCount = rowCounts[ctx.tier]
   if not rowCount then
      return nil, "unknown tier: " .. tostring(ctx.tier)
   end

   -- The open transactions as an extra counter, unless it is one of the
   -- server counters already (Firebird).
   local counters = {}
   local listed = false
   for _, counter in ipairs(backend.serverCounters or {}) do
      counters[#counters + 1] = counter
      listed = listed or counter == backend.transactionCounter
   end
   if not listed then
      counters[#counters + 1] = backend.transactionCounter
   end

   local volCtx = {
      backend = backend,
      testConn = conn,
      adminConn = ctx.adminConn,
      types = ctx.driver.type,
      smallTablespace = ctx.smallTablespace,
      serverCounters = counters,
      rowCount = rowCount,
      throughput = {},
   }

   -- Tables left behind by an aborted run are dropped first.
   local tables = {
      { backend.volTableCreate, backend.volTableDrop },
      { backend.volLobTableCreate, backend.volLobTableDrop },
   }
   -- luasql.type raises an error for a name it does not have.
   local binarySkip
   if backend.volBinaryTableCreate == nil then
      binarySkip = "backend has no volBinaryTableCreate"
   elseif rawget(ctx.driver.type, "binary") == nil then
      binarySkip = "driver has no luasql.type.binary"
   end
   local hasBinary = binarySkip == nil
   if hasBinary then
      tables[#tables + 1] = { backend.volBinaryTableCreate,
                              backend.volBinaryTableDrop }
   end
   local hasString = backend.volStringTableCreate ~= nil
   if hasString then
      tables[#tables + 1] = { backend.volStringTableCreate,
                              backend.volStringTableDrop }
   end
   local hasVector = backend.volVectorTableCreate ~= nil
   if hasVector then
      tables[#tables + 1] = { backend.volVectorTableCreate,
                              backend.volVectorTableDrop }
   end
   local function dropTables()
      for _, statements in ipairs(tables) do
         local ok, err = dbutil.exec(conn, statements[2])
         if not ok then
            report.print("  warning: ", "cannot drop volume table: " .. err,
                         "note")
         end
      end
   end
   for _, statements in ipairs(tables) do
      dbutil.exec(conn, statements[2])
      local ok, err = dbutil.exec(conn, statements[1])
      if not ok then
         dropTables()
         return nil, "creating volume table: " .. err
      end
   end

   local problems, failedPhases = {}, {}
   -- Each list has its own table and runs also when a list before
   -- failed. A failed phase may leave a transaction open and autocommit
   -- off; both are reset before the next list and the cases. Its finish
   -- has released its statements, and that of a slot phase has run the
   -- finish statements of the backend (abandonSlot).
   local function runList(list, count)
      local ok, result, err = pcall(phases.run, volCtx, list, count)
      if ok and result then
         return
      end
      local text = ok and tostring(err) or tostring(result)
      local names = text:match("^failed phases: (.*)$")
      if names then
         failedPhases[#failedPhases + 1] = names
      else
         problems[#problems + 1] = text
      end
      pcall(rollback, conn)
      pcall(setAutocommit, conn, true)
   end
   runList(phaseList, rowCount)
   runList(lobPhaseList, rowCount // 10)
   if hasBinary then
      runList(binaryPhaseList, binaryRows[ctx.tier])
   else
      report.print("  ", "binaryInsert   skipped: " .. binarySkip, "skip")
   end
   if hasString then
      runList(stringPhaseList, stringRows[ctx.tier])
   else
      report.print("  ", "stringInsert   skipped: backend has no"
                   .. " volStringTableCreate", "skip")
   end
   if hasVector then
      runList(vectorPhaseList, vectorRows[ctx.tier])
   else
      report.print("  ", "vectorBind     skipped: backend has no"
                   .. " volVectorTableCreate", "skip")
   end
   if #failedPhases > 0 then
      table.insert(problems, 1, "failed phases: "
                      .. table.concat(failedPhases, ", "))
   end
   printThroughput(volCtx)

   local casesOk, failed = pcall(runCases, volCtx)
   if not casesOk then
      problems[#problems + 1] = tostring(failed)
   elseif failed > 0 then
      problems[#problems + 1] = plural(failed, "case") .. " failed"
   end

   pcall(setAutocommit, conn, true)
   dropTables()
   if #problems > 0 then
      return nil, table.concat(problems, "; ")
   end
   return true
end

return volume
