-- backend/sqlite3.lua
-- SQLite specific functions for the stress test runner.
--
-- SQLite has no server, no sessions and no users. The test database is
-- a file (config/sqlite3.lua). What a DBMS with a server counts for a
-- session (open cursors, transactions) is seen here as a lock on the
-- file: the admin connection is a second connection to the same file
-- and serves as a probe. A cursor that still holds its statement keeps
-- a read lock; a write transaction a write lock. The probe needs the
-- rollback journal (journal_mode DELETE, the default of SQLite), which
-- prep/sqlite3.lua sets: in WAL mode readers take no lock that the
-- probe sees.
--
-- A query holds a lock only while it reads a table; a query without a
-- table (e.g. SELECT 1, or a recursive common table expression) opens no
-- read transaction at all, and the probe could not see a cursor that
-- keeps it. So rows 1 .. n come from the table luastress_rows of the
-- prep step (n = 1 .. 10000). Only plain SQLite is used, no function of
-- sqlean (generate_series, for instance, comes from sqlean).

local config = require("config.sqlite3")

-- Largest value of PRAGMA max_page_count (MAX_PAGE_COUNT, 0xfffffffe),
-- the value without a limit.
local maxPageCount = 4294967294

-- Pages the full database cases of scenario volume may add to the file;
-- less than one fill step of fullFill (500 rows of 4000 bytes).
local fullPages = 300

-- "FROM ..." that gives the rows n = 1 .. count, in order; count is SQL
-- text, e.g. "10", "?1" or "%d", at most 10000.
local function rowsUpTo(count)
   return " FROM luastress_rows WHERE n <= " .. count .. " ORDER BY n"
end

-- The text of expression text padded with the text of fill to length
-- characters (RPAD); all three are SQL text. A NULL text gives NULL.
local function padded(text, length, fill)
   return "substr(" .. text .. " || replace(printf('%.*c', " .. length
      .. ", 'x'), 'x', " .. fill .. "), 1, " .. length .. ")"
end

-- Runs a statement on conn and returns the first value of its first
-- row, or nil and an error message.
local function value(conn, sql)
   local cur, err = conn:execute(sql)
   if not cur then
      return nil, err
   end
   if type(cur) ~= "userdata" then
      return cur
   end
   local result = cur:fetch()
   cur:close()
   return result
end

-- Tries to start a transaction on conn (sql: "BEGIN EXCLUSIVE" or "BEGIN
-- IMMEDIATE") and ends it again. Returns 1 if another connection holds
-- a lock that prevents it, 0 if not, or nil and an error message.
local function probe(conn, sql)
   local ok, err = conn:execute(sql)
   if ok then
      local done, rollbackErr = conn:execute("ROLLBACK")
      if not done then
         return nil, rollbackErr
      end
      return 0
   end
   if tostring(err):find("database is locked", 1, true) then
      return 1
   end
   return nil, err
end

-- Locks of the test connection on the file, as the probe sees them: 1
-- if it holds any lock (an open cursor, a transaction that has read or
-- written), else 0. Reads ctx.adminConn. It cannot count beyond 1, so
-- it must be 0 before each phase (idle).
local locksCounter = {
   label = "locks",
   idle = 0,
   read = function(ctx)
      return probe(ctx.adminConn, "BEGIN EXCLUSIVE")
   end,
}

-- An open write transaction of the test connection: 1 if it holds the
-- write lock (it has changed data and not committed yet), else 0. As
-- v$transaction in Oracle, a transaction that only began does not count.
local writeCounter = {
   label = "open tx",
   idle = 0,
   read = function(ctx)
      return probe(ctx.adminConn, "BEGIN IMMEDIATE")
   end,
}

-- Limits of the size of the database for the test connection in the full
-- database cases; max_page_count holds for this connection only. It
-- limits the size of the file, and SQLite fills free pages in the file
-- first (tables dropped by earlier scenarios), so VACUUM frees them
-- before.
local function fullSetup(conn)
   local ok, err = conn:execute("VACUUM")
   if not ok then
      return nil, "VACUUM: " .. tostring(err)
   end
   local pages
   pages, err = value(conn, "PRAGMA page_count")
   if not pages then
      return nil, err
   end
   local set
   set, err = value(conn, string.format("PRAGMA max_page_count = %d",
                                        pages + fullPages))
   if not set then
      return nil, err
   end
   return true
end

local function fullReset(conn)
   local set, err = value(conn, string.format("PRAGMA max_page_count = %d",
                                              maxPageCount))
   if set ~= maxPageCount then
      return nil, err or ("max_page_count is " .. tostring(set))
   end
   return true
end

-- Error of a statement that waits in vain for a lock of another
-- connection (SQLITE_BUSY), at once or after the busy timeout.
local lockedError = "database is locked"

-- The database of the WAL cases (scenario concurrency).
local walFile = config.tempDir .. "luastress_wal.db"

-- Reasons and overrides of the data type scenario (typeCaseOverrides).
local dateText = "SQLite has no date type: luasql.sqlite3 binds dates"
   .. " and times as text, read back as bound"
local function dateAsText(text)
   return { limitValue = text, limitReason = dateText }
end
local function yearRange(kind)
   return {
      limitError = "invalid T%." .. kind .. " value",
      limitReason = "luasql.sqlite3 takes years 0000 to 9999, the range"
         .. " of the date functions of SQLite",
   }
end
local function booleanAsNumber(number)
   return {
      limitValue = number,
      limitReason = "SQLite has no boolean type: luasql.sqlite3 binds"
         .. " true and false as 1 and 0",
   }
end
local function notPadded(text)
   return {
      limitValue = text,
      limitReason = "SQLite does not pad CHAR(n) with spaces",
   }
end
local noLength = {
   limitValue = true,
   limitReason = "SQLite does not enforce the declared length of a"
      .. " column",
}
local noRangeLimit = {
   limitValue = true,
   limitReason = "SQLite stores the number as REAL; NUMERIC has no"
      .. " range limit",
}
local nanAsNull = {
   limitNull = true,
   limitReason = "SQLite stores NaN as NULL",
}

return {
   sourceName = function(values)
      return values.name
   end,
   -- env:connect(name, timeout, readonly) of luasql.sqlite3.
   connectArgs = function(values)
      return values.name, values.timeout, values.readonly
   end,
   -- Run on every connection of the suite. The page cache of a
   -- connection (2 MB by default) fills while a phase writes new pages
   -- and looks like a leak of up to its size; 256 KB stay far below the
   -- limit of the leak check (measured with --only volume: bulkInsert
   -- trend +426 KB with 2 MB, +0 KB with 256 KB). The pragma reads the
   -- schema and gets "database is locked" while another connection
   -- commits (parallelWriters), so it waits with a busy timeout; then
   -- the connection is back without one, as luasql.sqlite3 opens it.
   connectSetup = {
      "PRAGMA busy_timeout = 10000",
      "PRAGMA cache_size = -256",
      "PRAGMA busy_timeout = 0",
   },
   versionQuery = "SELECT 'SQLite ' || sqlite_version()",
   -- Reads a table, so a cursor of it holds a lock (see above).
   singleRowQuery = "SELECT n FROM luastress_rows WHERE n = 1",
   multiRowQuery = "SELECT n" .. rowsUpTo("10"),
   -- No sessions: a constant. The counters read their connections
   -- directly.
   sessionIdQuery = "SELECT 0",
   serverCounters = { locksCounter },
   transactionCounter = writeCounter,
   -- What lanes may leave behind (scenario threads): locks on the file.
   leftoverCounter = locksCounter,
   -- Used by prepared statement scenarios; ?1 is the first parameter.
   bindQuery = "SELECT ?1",
   multiRowBindQuery = "SELECT n" .. rowsUpTo("?1"),
   -- SQLite returns a parameter as it is bound; the text query turns a
   -- boolean (bound as 1 or 0) into text.
   bindNumberQuery = "SELECT ?1",
   bindStringQuery = "SELECT CAST(?1 AS TEXT)",
   -- Text: ?1 padded with ?3 to ?2 characters; the rows query returns ?4
   -- rows, row k has k * ?2 characters. Blobs: the bytes of hex text ?1,
   -- padded with those of ?3 to ?2 bytes. JSON: {"t":"<text>"}.
   clobQuery = "SELECT " .. padded("?1", "?2", "?3"),
   clobRowsQuery = "SELECT " .. padded("?1", "n * ?2", "?3")
      .. rowsUpTo("?4"),
   blobQuery = "SELECT unhex(" .. padded("?1", "2 * ?2", "?3") .. ")",
   blobRowsQuery = "SELECT unhex(" .. padded("?1", "2 * n * ?2", "?3")
      .. ")" .. rowsUpTo("?4"),
   jsonQuery = "SELECT json_object('t', " .. padded("?1", "?2", "?3")
      .. ")",
   -- The same without binds for conn:execute: row k has k * the first
   -- %d characters 'x' or bytes 0xAB, the second %d is the number of
   -- rows.
   clobRowsLiteral = "SELECT printf('%%.*c', n * %d, 'x')"
      .. rowsUpTo("%d"),
   blobRowsLiteral = "SELECT unhex(replace(printf('%%.*c', n * %d, 'x'),"
      .. " 'x', 'AB'))" .. rowsUpTo("%d"),
   -- Used by the error path scenario. The table luastress_err of the
   -- prep step has one row with n = 0 and CHECK (n <= 0).
   invalidQuery = "SELEC 1",
   -- A text without a statement is a statement without effect in
   -- luasql.sqlite3: row count 0.
   emptyStatement = "",
   emptyStatementCount = 0,
   failingBlock = "UPDATE luastress_err SET n = 1",
   conditionalBlock = "UPDATE luastress_err SET n = ?1",
   -- Row 5 fails at run time (integer overflow).
   fetchErrorQuery = "SELECT CASE WHEN n = 5 THEN"
      .. " abs(-9223372036854775807 - 1) ELSE n END" .. rowsUpTo("10"),
   -- Connects that must fail (scenario connectionLifecycle): a file in a
   -- folder that does not exist, and a file that does not exist opened
   -- read-only. change replaces test settings, error is the pattern of
   -- the error.
   failingConnects = {
      { name = "missingFolder", error = "unable to open database file",
        change = { name = config.tempDir .. "luastress_no_such_folder"
                      .. package.config:sub(1, 1) .. "x.db" } },
      { name = "readonlyMissing", error = "unable to open database file",
        change = { name = config.tempDir .. "luastress_no_such_file.db",
                   readonly = true } },
   },
   -- Used by the concurrency scenario: a table with concRows rows (%d in
   -- concFill); a lock on row %d is the write lock of the whole database,
   -- taken by an UPDATE of the row (RETURNING gives the row, as SELECT
   -- ... FOR UPDATE in Oracle). B sets the option locktimeout (the busy
   -- timeout) before its transaction starts, 0 in lockNowait and 1000 ms
   -- in lockWaitTimeout (lockTimeoutOption); concLockWait ignores its
   -- second %d. Values %d + 1 .. %d + second %d, and the same with
   -- binds.
   concTableCreate = "CREATE TABLE luastress_conc (id INTEGER PRIMARY KEY,"
      .. " v TEXT)",
   concTableDrop = "DROP TABLE IF EXISTS luastress_conc",
   concFill = "INSERT INTO luastress_conc (id, v) SELECT n, 'row ' || n"
      .. rowsUpTo("%d"),
   concRows = 100,
   concSelectAll = "SELECT id, v FROM luastress_conc ORDER BY id",
   concCount = "SELECT COUNT(*) FROM luastress_conc",
   concDeleteAll = "DELETE FROM luastress_conc",
   concLockNowait = "UPDATE luastress_conc SET v = v WHERE id = %d"
      .. " RETURNING id",
   concLockWait = "UPDATE luastress_conc SET v = v WHERE id = %d"
      .. " RETURNING id",
   -- The WAL cases: a database file of their own (test settings to
   -- replace), switched to WAL mode, with walRows rows (v = id); its
   -- files are deleted before and after. Not the test file: in WAL
   -- mode readers take no lock the probe of the counters could see.
   walChange = { name = walFile },
   walFiles = { walFile, walFile .. "-wal", walFile .. "-shm" },
   walSetup = {
      "PRAGMA journal_mode = WAL",
      "DROP TABLE IF EXISTS luastress_wal",
      "CREATE TABLE luastress_wal (id INTEGER PRIMARY KEY, v INTEGER)",
      "INSERT INTO luastress_wal (id, v) WITH RECURSIVE r(n) AS"
         .. " (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 20)"
         .. " SELECT n, n FROM r",
   },
   walRows = 20,
   walSelectAll = "SELECT v FROM luastress_wal ORDER BY id",
   walUpdateAll = "UPDATE luastress_wal SET v = v + 100",
   walUpdateRow = "UPDATE luastress_wal SET v = v + 1 WHERE id = %d",
   walValue = "SELECT v FROM luastress_wal WHERE id = 1",
   lockTimeoutOption = "locktimeout",
   lockBusyError = lockedError,
   lockTimeoutError = lockedError,
   -- Integer options of luasql.sqlite3 (prefetch, optionValues): -1
   -- waits without a limit (the largest busy timeout of SQLite,
   -- 2147483647 ms, which reads back as -1, so it is not in the list),
   -- 0 does not wait.
   integerOptions = {
      locktimeout = { valid = { -1, 0, 1, 300, 2147483646 },
                      invalid = { 1.5, -2, 2147483648, "1000", true,
                                  0 / 0, math.huge } },
   },
   concurrencyLimits = {
      readerBlocksWriter = {
         error = lockedError,
         reason = "in the rollback journal of SQLite a commit waits until"
            .. " the readers of other connections are done: an open"
            .. " cursor blocks a writer (database is locked); WAL mode"
            .. " does not",
      },
      databaseLock = {
         error = lockedError,
         reason = "SQLite locks the whole database for a write"
            .. " transaction, not single rows",
      },
   },
   -- Used by the soak scenario: a table of its own; values of the date
   -- and time functions (SQLite has no date types). No lanes: SQLite
   -- lets one connection at a time write to the file, so lanes would
   -- wait for each other or get "database is locked" (a transaction
   -- that read first does not wait), and the counters see the locks of
   -- every connection on the file, not only those of the test
   -- connection. Several writers at once are the case parallelWriters
   -- of the threads scenario.
   soakTableCreate = "CREATE TABLE luastress_soak (id INTEGER PRIMARY KEY,"
      .. " n INTEGER, s TEXT)",
   soakTableDrop = "DROP TABLE IF EXISTS luastress_soak",
   soakInsert = "INSERT INTO luastress_soak (id, n, s) VALUES (?1, ?2, ?3)",
   soakUpdate = "UPDATE luastress_soak SET n = n + 1 WHERE id = ?1",
   soakDelete = "DELETE FROM luastress_soak WHERE id = ?1",
   soakTypesQuery = "SELECT date('now'), datetime('now'),"
      .. " strftime('%Y-%m-%d %H:%M:%f', 'now'), julianday('now')",
   soakLanes = 0,
   offsetQuery = "SELECT %d + n" .. rowsUpTo("%d"),
   offsetBindQuery = "SELECT ?1 + n" .. rowsUpTo("?2"),
   -- Used by the threads scenario: a table with rows 1 and 2 (v = 0);
   -- set v of a row (first %d the value, second one the id); lock a row
   -- for lockWait (the second %d is ignored, the lane waits with its
   -- busy timeout, threadsLockSetup in milliseconds); v of row %d. No
   -- deadlock case: a second writer gets "database is locked" at once,
   -- SQLite does not wait in a deadlock. No sessions to kill.
   threadsTableCreate = "CREATE TABLE luastress_threads"
      .. " (id INTEGER PRIMARY KEY, v INTEGER)",
   threadsTableDrop = "DROP TABLE IF EXISTS luastress_threads",
   threadsFill = "INSERT INTO luastress_threads (id, v) VALUES (1, 0),"
      .. " (2, 0)",
   threadsReset = "UPDATE luastress_threads SET v = 0",
   threadsUpdate = "UPDATE luastress_threads SET v = %d WHERE id = %d",
   -- Raise v of row %d by one (parallelWriters; waits for the write
   -- lock of the file with the busy timeout of threadsLockSetup).
   threadsIncrement = "UPDATE luastress_threads SET v = v + 1 WHERE id = %d",
   threadsLockWait = "UPDATE luastress_threads SET v = v WHERE id = %d"
      .. " RETURNING v",
   threadsLockSetup = "PRAGMA busy_timeout = %d",
   threadsValue = "SELECT v FROM luastress_threads WHERE id = %d",
   -- Used by the params scenario (and bindNumberQuery, bindStringQuery).
   paramsPairQuery = "SELECT ?1, ?2",
   rebindQuery = "SELECT CAST(?1 AS TEXT), ?2",
   paramsNamedQuery = "SELECT :a",
   -- Not a query; luastress_dml of the prep step is STRICT, so a string
   -- that is not a number as ?2 fails.
   paramsDmlBlock = "UPDATE luastress_dml SET ts = ?1, n = ?2",
   dmlValueError = "cannot store TEXT value",
   tooManyParamsError = "no position %d+",
   argCountError = "%d+ parameters?, %d+ given",
   unknownNameError = "has no parameter",
   -- SQLite tells :a and :A apart.
   namesCaseSensitive = true,
   -- A boolean bound as a plain value, read back as text: 1 or 0.
   boolText = { [true] = "1", [false] = "0" },
   paramsLimits = {
      unboundIsNull = "a placeholder that never got a value is NULL in"
         .. " SQLite, also after stmt:reset(); other DBMS report an error",
   },
   -- Used by the volume scenario. The binary table keeps at most 16 rows
   -- (slot ?1 % 16 is replaced), so the file does not grow.
   volTableCreate = "CREATE TABLE luastress_vol (id INTEGER PRIMARY KEY,"
      .. " n REAL, s TEXT)",
   volTableDrop = "DROP TABLE IF EXISTS luastress_vol",
   volInsert = "INSERT INTO luastress_vol (id, n, s) VALUES (?1, ?2, ?3)",
   volSelect = "SELECT id, n, s FROM luastress_vol ORDER BY id",
   volCount = "SELECT COUNT(*) FROM luastress_vol",
   volLobTableCreate = "CREATE TABLE luastress_vollob"
      .. " (id INTEGER PRIMARY KEY, c TEXT)",
   volLobTableDrop = "DROP TABLE IF EXISTS luastress_vollob",
   volLobInsert = "INSERT INTO luastress_vollob (id, c) VALUES (?1, ?2)",
   volLobSelect = "SELECT id, c FROM luastress_vollob ORDER BY id",
   volLobSelectOne = "SELECT c FROM luastress_vollob WHERE id = ?1",
   volLobDelete = "DELETE FROM luastress_vollob WHERE id = ?1",
   volBinaryTableCreate = "CREATE TABLE luastress_volbin"
      .. " (slot INTEGER PRIMARY KEY, id INTEGER, b BLOB)",
   volBinaryTableDrop = "DROP TABLE IF EXISTS luastress_volbin",
   volBinaryInsert = "INSERT OR REPLACE INTO luastress_volbin (slot, id, b)"
      .. " VALUES (?1 % 16, ?1, ?2)",
   volBinarySelect = "SELECT b FROM luastress_volbin WHERE id = ?1",
   -- Full database cases: the test connection may add fullPages pages to
   -- the file (fullSetup, undone by fullReset); the %s of fullTableCreate
   -- are ignored. fullFill inserts %d rows of 4000 bytes.
   fullSetup = fullSetup,
   fullReset = fullReset,
   fullTableCreate = "CREATE TABLE luastress_full (id INTEGER, s TEXT,"
      .. " c TEXT)",
   fullTableDrop = "DROP TABLE IF EXISTS luastress_full",
   fullTruncate = "DELETE FROM luastress_full",
   fullCount = "SELECT COUNT(*) FROM luastress_full WHERE id = %d",
   fullFill = "INSERT INTO luastress_full (id, s) SELECT n,"
      .. " printf('%%.*c', 4000, 'x')" .. rowsUpTo("%d"),
   fullFillRows = 500,
   fullFillSteps = 100,
   fullInsert = "INSERT INTO luastress_full (id, s) VALUES (?1, ?2)",
   fullInsertLob = "INSERT INTO luastress_full (id, c)"
      .. " VALUES (0, printf('%%.*c', %d, 'x'))",
   fullErrorPattern = "database or disk is full",
   -- SQLite rolls back the whole transaction when an insert of a single
   -- row fails this way; luasql.sqlite3 then adds this to the message
   -- (plain text, not a pattern).
   rolledBackHint = "(LuaSQL: SQLite rolled back the transaction)",
   -- The longest string or blob (SQLITE_MAX_LENGTH of the build); one
   -- byte more gives "string or blob too big".
   maxValueLength = 1000000000,
   valueLengthQuery = "SELECT length(?1)",
   -- Used by the transaction scenario; %d is an id. txCountOther counts
   -- on the admin connection, its %s is the schema (config.testSchema).
   txTableCreate = "CREATE TABLE luastress_tx (id INTEGER PRIMARY KEY,"
      .. " v TEXT)",
   txTableDrop = "DROP TABLE IF EXISTS luastress_tx",
   txInsert = "INSERT INTO luastress_tx (id, v) VALUES (?1, ?2)",
   txInsertLiteral = "INSERT INTO luastress_tx (id, v) VALUES (%d, 'x')",
   -- Begins a transaction by SQL in autocommit mode (B9).
   txBegin = "BEGIN",
   txInsertSelect = "INSERT INTO luastress_tx (id, v) SELECT %d + n, 'x'"
      .. rowsUpTo("%d"),
   txUpdateAll = "UPDATE luastress_tx SET v = 'y'",
   txUpdateNone = "UPDATE luastress_tx SET v = 'z' WHERE id < 0",
   txDeleteAbove = "DELETE FROM luastress_tx WHERE id > %d",
   txDeleteAboveBind = "DELETE FROM luastress_tx WHERE id > ?1",
   txDeleteAll = "DELETE FROM luastress_tx",
   txCount = "SELECT COUNT(*) FROM luastress_tx WHERE id = %d",
   txCountAll = "SELECT COUNT(*) FROM luastress_tx",
   txCountOther = "SELECT COUNT(*) FROM %s.luastress_tx WHERE id = %d",
   txSavepoint = "SAVEPOINT luastress",
   txRollbackToSavepoint = "ROLLBACK TO SAVEPOINT luastress",
   -- DDL is part of the transaction in SQLite.
   txDdl = "CREATE TABLE luastress_txddl (x INTEGER)",
   txDdlUndo = "DROP TABLE IF EXISTS luastress_txddl",
   -- Used by the data type scenario: test table, its columns (a case
   -- for a missing column is skipped) and statements; %s is a column
   -- name or an expression. SQLite has no date, boolean, JSON or fixed
   -- length type: the declared types give the affinity (NUMERIC for n,
   -- d, ts and b) and are what cur:getcoltypes() reports. Missing:
   -- BINARY_FLOAT, time zones, intervals, stored row ids, LONG.
   typesTableCreate = "CREATE TABLE luastress_types ("
      .. "id INTEGER PRIMARY KEY, n NUMERIC, s VARCHAR(4000), d DATE,"
      .. " ts TIMESTAMP, b BOOLEAN, c CLOB, ns NVARCHAR(2000), nc NCLOB,"
      .. " bd DOUBLE, ch CHAR(10), nch NCHAR(10), rw BLOB(2000), bl BLOB,"
      .. " js TEXT CHECK (js IS NULL OR json_valid(js)))",
   typesTableDrop = "DROP TABLE IF EXISTS luastress_types",
   typesColumns = {
      "n", "s", "d", "ts", "b", "c", "ns", "nc", "bd", "ch", "nch", "rw",
      "bl", "js",
   },
   -- Floating point columns: an integral value read from them must be a
   -- float. n has NUMERIC affinity and stores an integral value as an
   -- integer; bd (REAL affinity) keeps a float.
   floatColumns = { bd = true },
   -- The declared types as luasql.sqlite3 reports them; rowid is the
   -- column id (INTEGER PRIMARY KEY).
   columnTypes = {
      n = "NUMERIC", s = "VARCHAR(4000)", d = "DATE", ts = "TIMESTAMP",
      b = "BOOLEAN", c = "CLOB", ns = "NVARCHAR(2000)", nc = "NCLOB",
      bd = "DOUBLE", ch = "CHAR(10)", nch = "NCHAR(10)",
      rw = "BLOB(2000)", bl = "BLOB", js = "TEXT", rowid = "INTEGER",
   },
   typesInsert = "INSERT INTO luastress_types (id, %s) VALUES (?1, ?2)",
   -- Several columns at once: first %s the column list, second one the
   -- placeholders :2, :3, ...
   typesInsertColumns = "INSERT INTO luastress_types (id, %s)"
      .. " VALUES (?1, %s)",
   -- Rows ?1 to ?2 in order; %s is the column list.
   typesRangeSelect = "SELECT %s FROM luastress_types"
      .. " WHERE id BETWEEN ?1 AND ?2 ORDER BY id",
   typesSelect = "SELECT %s FROM luastress_types WHERE id = ?1",
   -- First %s is the column, second one an SQL literal.
   typesInsertLiteral = "INSERT INTO luastress_types (id, %s)"
      .. " VALUES (?1, %s)",
   typeLiterals = {
      litPi = "3.141592653589793",
      litSum = "0.30000000000000004",
      litE = "-2.718281828459045",
      -- 1/3 is an integer division in SQLite.
      litThird = "1.0 / 3",
      litMax = "9.999999999999999999999999999999999999999E125",
      litTiny = "1E-130",
      bdouble = "0.1 + 0.2",
      bdoubleHuge = "1e300",
      -- Too large for a double: SQLite makes it infinity.
      bdoubleInf = "-9e999",
      timestampFraction = "'2026-10-19 13:45:30.123456'",
      rawLiteral = "X'00FF4100'",
      rawLarge = "unhex(replace(printf('%.500c', 'x'), 'x', 'DEADBEEF'))",
      rawGuid = "randomblob(16)",
      blobLiteral = "X'00FF4100'",
      blobEmpty = "X''",
      jsonLiteral = "json('{\"x\" : [true, false]}')",
      jsonLarge = "json_object('t', 'ab'"
         .. " || replace(printf('%.9999c', 'x'), 'x', 'cd'))",
   },
   -- Writes row ?1 with a BLOB of ?3 copies of the bytes of hex text ?2;
   -- %s is the column.
   blobLargeInsert = "INSERT INTO luastress_types (id, %s)"
      .. " VALUES (?1, unhex(replace(printf('%%.*c', ?3, 'x'), 'x', ?2)))",
   -- The exact value of a number column as text: a function of the
   -- column, since the expression needs it three times. A REAL goes
   -- through printf with 17 significant digits ('!' lifts the limit of
   -- 16 digits of SQLite's printf), enough to read back the same double;
   -- CAST(REAL AS TEXT) gives only 15 digits in older SQLite (e.g.
   -- 3.45). Other values (INTEGER, NULL) through CAST.
   numberAsText = function(column)
      return "CASE typeof(" .. column .. ") WHEN 'real' THEN"
         .. " printf('%!.17g', " .. column .. ") ELSE CAST("
         .. column .. " AS TEXT) END"
   end,
   -- %s is a binary column; its bytes as hex digits, NULL for NULL
   -- (hex(NULL) is an empty string).
   rawAsHex = "(SELECT hex(v) FROM (SELECT %s AS v) WHERE v IS NOT NULL)",
   -- %s is a JSON column; SQLite keeps the text as written.
   jsonAsText = "CAST(%s AS TEXT)",
   typesTable = "luastress_types",
   rowidSelect = "SELECT rowid FROM %s WHERE id = ?1",
   rowidLookup = "SELECT id FROM %s WHERE rowid = ?1",
   -- Cases whose result differs from the case list, because SQLite has
   -- no such type or does not check; each a limit with its reason.
   typeCaseOverrides = {
      floatOverflow = noRangeLimit,
      nanNumber = nanAsNull,
      bdoubleNanBind = nanAsNull,
      date = dateAsText("2026-10-19"),
      leapDay = dateAsText("2024-02-29"),
      timestamp = dateAsText("2026-10-19 13:45:30"),
      dateMin = dateAsText("0001-01-01"),
      dateOld = dateAsText("1900-03-01"),
      timeInDate = dateAsText("13:45:30"),
      dateBc = yearRange("date"),
      tsBc = yearRange("timestamp"),
      rowsTimestamp = {
         limitCells = {
            { ts = "2026-10-19 13:45:30.5" },
            nil,
            { ts = "2000-01-01 00:00:00" },
         },
         limitReason = dateText,
      },
      rowsColumnsNa = {
         limitCells = { { d = "2026-10-19" } },
         limitReason = dateText,
      },
      booleanColumn = booleanAsNumber(1),
      booleanFalse = booleanAsNumber(0),
      plainTrue = booleanAsNumber(1),
      plainFalse = booleanAsNumber(0),
      booleanFetchNa = booleanAsNumber(1),
      tooLong = noLength,
      charTooLong = noLength,
      rawBinaryTooLong = noLength,
      charPadded = notPadded("abc"),
      charEmpty = notPadded(""),
      ncharPadded = notPadded("\u{E4}"),
      jsonDuplicate = {
         limitValue = true,
         limitReason = "SQLite accepts duplicate keys in JSON"
            .. " (json_valid)",
      },
   },
}
