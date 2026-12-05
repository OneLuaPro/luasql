-- backend/oracle.lua
-- Oracle specific functions for the stress test runner.

local dbutil = require("dbutil")

-- Builds an EZConnect string: host:port/service
local function sourceName(settings)
   return string.format("%s:%d/%s", settings.host, settings.port, settings.name)
end

-- Case overrides: Oracle stores an empty string as NULL, also in CHAR
-- columns, and an empty RAW as well.
local emptyAsNull = {
   limitNull = true,
   limitReason = "Oracle stores an empty string as NULL",
}
local emptyRawAsNull = {
   limitNull = true,
   limitReason = "Oracle stores an empty RAW as NULL",
}
local emptyBinaryAsNull = {
   limitNull = true,
   limitReason = "Oracle stores an empty binary value as NULL",
}

-- Text of a vector of n dimensions that all hold the same value, as
-- Oracle writes it, e.g. vectorOf(3, "1.0E+000").
local function vectorOf(n, item)
   return "[" .. string.rep(item .. ",", n - 1) .. item .. "]"
end

-- The run header line "encryption:". Over tcps USERENV gives the
-- version and the cipher of TLS. Oracle gives TLS_CIPHERSUITE with a
-- zero byte at the end (Len=23 for TLS_AES_256_GCM_SHA384 in DUMP,
-- SQL*Plus, 26 November 2026); luasql.oci8 passes it on as it is, the
-- query cuts it for the display only. Otherwise the adapters of Native
-- Network Encryption from the banners of v$session_connect_info, e.g.
-- "AES256 Encryption service adapter for 64-bit Windows: ...". The
-- banners name the adapters loaded and show over tcps as well, hence
-- TLS first. Reading them needs SELECT on v$session_connect_info (e.g.
-- through SELECT_CATALOG_ROLE).
local tlsQuery = "SELECT SYS_CONTEXT('USERENV', 'TLS_VERSION'),"
   .. " RTRIM(SYS_CONTEXT('USERENV', 'TLS_CIPHERSUITE'), CHR(0))"
   .. " FROM dual"
local bannerQuery = "SELECT network_service_banner"
   .. " FROM v$session_connect_info"
   .. " WHERE sid = SYS_CONTEXT('USERENV', 'SID')"

local function encryption(conn)
   local rows, err = dbutil.queryRows(conn, tlsQuery)
   if not rows then
      return nil, err
   end
   local version = rows[1] and rows[1][1]
   if version ~= nil and version ~= "" then
      return dbutil.tlsText(version, rows[1][2])
   end
   local banners, bannerErr = dbutil.queryRows(conn, bannerQuery)
   if not banners then
      return nil, bannerErr
   end
   local cipher, checksum
   for _, row in ipairs(banners) do
      -- One banner is NULL over tcps.
      local banner = row[1] or ""
      cipher = cipher or banner:match("^(%S+) Encryption service adapter")
      checksum = checksum
         or banner:match("^(%S+) Crypto%-checksumming service adapter")
   end
   local names = {}
   names[#names + 1] = cipher
   names[#names + 1] = checksum
   if #names == 0 then
      return "none"
   end
   return "Native Network Encryption " .. table.concat(names, ", ")
end

return {
   sourceName = sourceName,
   -- Readable by every user, no extra privileges needed.
   versionQuery = "SELECT product || ' ' || version_full"
      .. " FROM product_component_version WHERE ROWNUM = 1",
   -- The run header line "encryption:" (optional): a function of
   -- the test connection that returns the encryption of the session
   -- as text, "none" without, or nil and a reason; information
   -- only, never a failure. Without the key the header has no line
   -- (sqlite3, duckdb).
   encryption = encryption,
   -- Used by scenarios.
   singleRowQuery = "SELECT 1 FROM dual",
   multiRowQuery = "SELECT level FROM dual CONNECT BY level <= 10",
   sessionIdQuery = "SELECT SYS_CONTEXT('USERENV', 'SID') FROM dual",
   -- Read on the admin connection before and after each phase, %d is the
   -- session id of the test connection. A phase fails if one grows.
   serverCounters = {
      -- The cursors that count against open_cursors.
      {
         label = "open cursors",
         query = "SELECT s.value FROM v$sesstat s"
            .. " JOIN v$statname n ON n.statistic# = s.statistic#"
            .. " WHERE n.name = 'opened cursors current' AND s.sid = %d",
      },
      -- Temporary LOBs, e.g. CLOB results of SQL functions.
      {
         label = "temp lobs",
         query = "SELECT NVL(SUM(cache_lobs + nocache_lobs"
            .. " + abstract_lobs), 0) FROM v$temporary_lobs WHERE sid = %d",
      },
   },
   -- Used by prepared statement scenarios, :1 is the first parameter.
   bindQuery = "SELECT :1 FROM dual",
   multiRowBindQuery = "SELECT level FROM dual CONNECT BY level <= :1",
   -- The same without binds for conn:execute (prefetch), %d rows.
   prefetchRowsLiteral = "SELECT level FROM dual CONNECT BY level <= %d",
   -- A query with the largest prefetch value (prefetch): OCI allocates
   -- the buffer for that many rows, which fails with this error.
   prefetchLimits = {
      memoryError = "ORA%-01019",
      memory = "OCI allocates the prefetch buffer for the full prefetch"
         .. " value at every query, independent of the size of the"
         .. " result (ORA-01019)",
      -- After that error the server cursor stays open until the session
      -- ends; OCI no longer knows it (label of the counter it shows in).
      memoryCursor = "the server cursor of the failed execute stays open"
         .. " until the session ends",
      cursorCounter = "open cursors",
      -- A row that fails in the middle of a result (prefetch): OCI
      -- drops the prefetched rows of the block that contains it.
      rowError = "ORA%-01476",
      errorBlock = "OCI drops the prefetched rows of the block that"
         .. " contains the failing row",
      -- lobErrorMidBlock: luasql.oci8 fetches results with a LOB, JSON
      -- or VECTOR column in blocks of rows itself; when a row of a block
      -- fails, OCI reports none of its rows, so the temporary LOBs of the
      -- rows before the error stay until the session ends (SQL*Plus with
      -- ARRAYSIZE the same; decided as a limit by luasql-devel-api,
      -- 1 December 2026).
      tempLobCounter = "temp lobs",
      lobErrorTemps = "OCI returns no locator for the rows of a failing"
         .. " block; their temporary LOBs stay on the server until the"
         .. " session ends",
   },
   -- lobErrorMidBlock: rows 1 to the second %d with a temporary CLOB,
   -- the first %d fails with ORA-01476 (division by zero).
   prefetchLobErrorLiteral = "SELECT level, TO_CLOB('x' || level),"
      .. " 1 / (level - %d) FROM dual CONNECT BY level <= %d",
   -- blockTakesValue: :1 rows with a JSON value (fetched in blocks).
   prefetchJsonRowsQuery = "SELECT level, JSON('{\"a\":' || level"
      .. " || '}') FROM dual CONNECT BY level <= :1",
   -- wideBlockRows: %d rows with a VARCHAR2(4000) and a JSON value; the
   -- driver reserves 4 bytes per character, so a block of 16 MB holds
   -- about 1000 such rows, whatever prefetch.
   prefetchWideRowsLiteral = "SELECT level, RPAD('w', 4000, 'w'),"
      .. " JSON('{\"a\":' || level || '}') FROM dual"
      .. " CONNECT BY level <= %d",
   -- Rows 1, 2, 3, ... up to the second %d, the first %d fails with
   -- ORA-01476 (division by zero).
   prefetchErrorLiteral = "SELECT CASE WHEN level = %d THEN 1 / (level -"
      .. " level) ELSE level END FROM dual CONNECT BY level <= %d",
   -- Round trips between client and server of session %d so far; shows
   -- which prefetch value a query used (prefetch).
   roundTripQuery = "SELECT s.value FROM v$sesstat s"
      .. " JOIN v$statname n ON n.statistic# = s.statistic#"
      .. " WHERE n.name = 'SQL*Net roundtrips to/from client'"
      .. " AND s.sid = %d",
   -- Driver options the run relies on besides the integer options
   -- below: numbers (settings.useExactNumbers reads numbers exact).
   driverApi = { options = { "numbers" } },
   -- Integer options of luasql.oci8 (prefetch, optionValues). The valid
   -- values of calltimeout stop no call between set and restore.
   integerOptions = {
      prefetch = { valid = { 0, 1, 100, 1000, 1000000, 2147483647 },
                   invalid = { -1, 1.5, "100", 0 / 0, math.huge,
                               2147483648, 4294967295 } },
      lobprefetch = { valid = { 0, 10, 32767, 2147483647 },
                      invalid = { -1, 1.5, 2 ^ 31, "100", 0 / 0 } },
      calltimeout = { valid = { 0, 60000, 4294967295 },
                      invalid = { -1, 1.5, 4294967296, "x" } },
   },
   -- LOB prefetch of luasql.oci8 (prefetch, lobPrefetchValues and
   -- lobStmtTakesValue): the data of a CLOB, NCLOB, JSON or BLOB value
   -- that comes with its row, UTF-16 units for CLOB and NCLOB, bytes
   -- for BLOB and JSON (read as BLOB). Off by default (0) because of
   -- the defect of OCI below; 32767 switches it on for the checks.
   lobPrefetchOption = "lobprefetch",
   lobPrefetchOnSize = 32767,
   -- ORA-22831: a CLOB or NCLOB longer than the size fails if the part
   -- sent with the row ends inside a surrogate pair (client 23.26, also
   -- in SQL*Plus with SET LOBPREFETCH; found in the stress test on
   -- 29 November 2026).
   lobPrefetchReadLimit = {
      error = "ORA%-22831",
      reason = "defect of OCI: a CLOB or NCLOB longer than the size"
         .. " fails if the part sent with the row ends inside a"
         .. " surrogate pair",
   },
   lobPrefetchTableCreate = "CREATE TABLE luastress_lobpf (id NUMBER,"
      .. " c CLOB, n NCLOB, b BLOB, j JSON)",
   lobPrefetchTableDrop = "DROP TABLE IF EXISTS luastress_lobpf PURGE",
   lobPrefetchInsert = "INSERT INTO luastress_lobpf VALUES"
      .. " (:1, :2, :3, :4, :5)",
   lobPrefetchSelect = "SELECT %s FROM luastress_lobpf"
      .. " WHERE id BETWEEN :1 AND :2 ORDER BY id",
   -- A bound "" is NULL in Oracle; empty LOBs need EMPTY_CLOB/EMPTY_BLOB.
   lobPrefetchEmptyInsert = "INSERT INTO luastress_lobpf VALUES"
      .. " (:1, EMPTY_CLOB(), EMPTY_CLOB(), EMPTY_BLOB(), NULL)",
   lobPrefetchTempQuery = "SELECT RPAD(TO_CLOB('x'), 100, 'x')"
      .. " FROM dual CONNECT BY level <= :1",
   -- Round trips per row with blocks of rows (luasql.oci8 fetches
   -- results with a LOB or JSON column in blocks of prefetch rows),
   -- 200 rows, prefetch 100, probe of 1 December 2026 with Patch #1 v3
   -- of arrayfetch-oci8: a CLOB of 100 characters from a table 1.025
   -- with lobprefetch 0 and 10, 0.025 with 32767 (the value comes with
   -- its row); a temporary CLOB made in the query 2.025 with 0 and 10,
   -- 1.025 with 32767; small JSON (38 characters) 0.025 with 0 and
   -- 32767, 2.025 with 10 (below its size it is read as a LOB). No
   -- temporary LOB left. The room takes the round trips of the execute
   -- itself.
   lobPrefetchRoundTrips = {
      rows = 200,
      clob = { off = { 0.9, 1.3 }, on = { 0, 0.1 } },
      temp = { off = { 1.8, 2.3 }, on = { 0.9, 1.3 } },
      json = { off = { 0, 0.1 }, on = { 0, 0.1 }, overSize = 2.1 },
   },
   -- Fixed result types: a bind of another type is converted by the
   -- server instead of changing the type of the result column.
   bindNumberQuery = "SELECT CAST(:1 AS NUMBER) FROM dual",
   bindStringQuery = "SELECT CAST(:1 AS VARCHAR2(4000)) FROM dual",
   -- Temporary CLOBs: :1 padded with :3 to :2 characters; the rows query
   -- returns :4 rows, row k has k * :2 characters.
   clobQuery = "SELECT RPAD(TO_CLOB(:1), :2, :3) FROM dual",
   clobRowsQuery = "SELECT RPAD(TO_CLOB(:1), level * :2, :3) FROM dual"
      .. " CONNECT BY level <= :4",
   -- Temporary BLOBs: the bytes of hex text :1, padded with those of :3
   -- to :2 bytes (at most 2000); the rows query returns :4 rows, row k
   -- has k * :2 bytes.
   blobQuery = "SELECT TO_BLOB(HEXTORAW(RPAD(:1, 2 * :2, :3))) FROM dual",
   blobRowsQuery = "SELECT TO_BLOB(HEXTORAW(RPAD(:1, 2 * level * :2, :3)))"
      .. " FROM dual CONNECT BY level <= :4",
   -- The same without binds for conn:execute (cursorLifecycle): row k
   -- has k * the first %d characters 'x' or bytes 0xAB, the second %d
   -- is the number of rows.
   clobRowsLiteral = "SELECT RPAD(TO_CLOB('x'), level * %d, 'x')"
      .. " FROM dual CONNECT BY level <= %d",
   blobRowsLiteral = "SELECT TO_BLOB(HEXTORAW(RPAD('AB', 2 * level * %d,"
      .. " 'AB'))) FROM dual CONNECT BY level <= %d",
   -- Phase commitCursor of cursorLifecycle: cursors stay readable after
   -- commit, rollback and setautocommit(true) of their connection (fetch
   -- across commit, checked with prefetch 100 and 1 on 2026-11-15); the
   -- query gives the rows 1 to 2000 in order.
   cursorsSurviveEnd = true,
   commitCursorQuery = "SELECT level FROM dual CONNECT BY level <= 2000",
   -- JSON object {"t":"<clobQuery value>"}, {"t":null} for a NULL :1.
   -- Fetching it leaves no temporary LOB, so there is no tempLobChecks
   -- entry for phase jsonRead.
   jsonQuery = "SELECT JSON_OBJECT('t' VALUE RPAD(TO_CLOB(:1), :2, :3)"
      .. " RETURNING JSON) FROM dual",
   -- Phase vectorRead: one row each, read natively by luasql.oci8. The
   -- texts are those of VECTOR_SERIALIZE (SQL*Plus, 27 November 2026);
   -- fixed, since VECTOR_SERIALIZE ... RETURNING CLOB in the query would
   -- give a temporary LOB per execute.
   vectorValues = {
      { query = "SELECT TO_VECTOR('[1.5,-2,0.25]', 3, FLOAT32) FROM dual",
        text = "[1.5E+000,-2.0E+000,2.5E-001]" },
      { query = "SELECT TO_VECTOR('[0.1,-2.5,1e-300,3]', *, FLOAT64)"
           .. " FROM dual",
        text = "[1.0000000000000001E-001,-2.5E+000,1.0E-300,3.0E+000]" },
      { query = "SELECT TO_VECTOR('[1,-2,127,-128]', 4, INT8) FROM dual",
        text = "[1,-2,127,-128]" },
      { query = "SELECT TO_VECTOR('[255,1]', 16, BINARY) FROM dual",
        text = "[255,1]" },
      { query = "SELECT TO_VECTOR('[10,[1,3],[1.5,-2]]', 10, FLOAT32,"
           .. " SPARSE) FROM dual",
        text = "[10,[1,3],[1.5E+000,-2.0E+000]]" },
      { query = "SELECT TO_VECTOR(NULL, 3, FLOAT32) FROM dual" },
   },
   vectorColumnType = "vector",
   -- Checked before a LOB phase: 1 if the expression of its query gives
   -- temporary LOBs, so the phase tests their release. Keys are phase
   -- names (clobRows and blobRows in cursorLifecycle and stmtLifecycle,
   -- lobMidLoop in prefetch).
   tempLobChecks = {
      clobRead = "SELECT DBMS_LOB.ISTEMPORARY(RPAD(TO_CLOB('ab'), 8, 'cd'))"
         .. " FROM dual",
      clobRows = "SELECT DBMS_LOB.ISTEMPORARY(RPAD(TO_CLOB('ab'), 8, 'cd'))"
         .. " FROM dual",
      blobRead = "SELECT DBMS_LOB.ISTEMPORARY(TO_BLOB(HEXTORAW("
         .. "RPAD('AB', 8, 'CD')))) FROM dual",
      blobRows = "SELECT DBMS_LOB.ISTEMPORARY(TO_BLOB(HEXTORAW("
         .. "RPAD('AB', 8, 'CD')))) FROM dual",
      lobMidLoop = "SELECT DBMS_LOB.ISTEMPORARY(RPAD(TO_CLOB('ab'), 8,"
         .. " 'cd')) FROM dual",
   },
   -- Used by the error path scenario.
   invalidQuery = "SELEC 1 FROM dual",
   -- Rejected already when it is prepared (ORA-24373), before any
   -- execute.
   emptyStatement = "",
   failingBlock = "BEGIN RAISE_APPLICATION_ERROR(-20001, 'stress');"
      .. " END;",
   conditionalBlock = "BEGIN IF :1 > 0 THEN"
      .. " RAISE_APPLICATION_ERROR(-20001, 'stress'); END IF; END;",
   fetchErrorQuery = "SELECT 1 / (level - 5) FROM dual"
      .. " CONNECT BY level <= 10",
   -- A query whose open fails: Oracle reports the division by zero at
   -- the execute of luasql.oci8, with prefetch 100 (the default) and 1
   -- (probe openerrprobe.lua, 5 December 2026: ORA-01476 from
   -- conn:execute in both).
   openErrorQuery = "SELECT 1 FROM dual WHERE 1 = 1 / 0",
   -- BFILE is not supported by luasql.oci8 on purpose.
   unsupportedTypeQuery = "SELECT BFILENAME('X', 'y') FROM dual",
   -- Used by the connection scenario: sessions of the test user (%s, in
   -- the case the user gave it; Oracle keeps names in upper case), and
   -- the connects that must fail: a user that does not exist and a port
   -- without listener. change replaces test settings, error is the
   -- pattern of the error. Never a wrong password of the test user.
   sessionCountQuery = "SELECT COUNT(*) FROM v$session"
      .. " WHERE username = UPPER('%s')",
   failingConnects = {
      { name = "unknownUser", error = "ORA%-01017",
        change = { user = "LUASTRESS_NO_SUCH_USER", password = "wrong" } },
      { name = "closedPort", error = "ORA%-12541", change = { port = 1 } },
   },
   -- Used by the connection loss scenario: kill a session (sid, serial#)
   -- on the admin connection; the errors a killed session gives (seen:
   -- ORA-03113 first, then ORA-03114); a query with many rows; a table
   -- for the transaction case, %d is an id.
   killSession = "ALTER SYSTEM KILL SESSION '%d,%d' IMMEDIATE",
   -- Sessions of the test user without killed ones: a killed session
   -- stays in v$session with status KILLED for a few seconds, until
   -- Oracle has cleaned it up.
   liveSessionCountQuery = "SELECT COUNT(*) FROM v$session"
      .. " WHERE username = UPPER('%s') AND status <> 'KILLED'",
   serialQuery = "SELECT serial# FROM v$session WHERE sid = %d",
   lostConnectionErrors = { "ORA%-03113", "ORA%-03114", "ORA%-03135",
                            "ORA%-00028" },
   manyRowsQuery = "SELECT level FROM dual CONNECT BY level <= 100000",
   manyRowsCount = 100000,
   lossTableCreate = "CREATE TABLE luastress_loss (id NUMBER PRIMARY KEY)",
   lossTableDrop = "DROP TABLE IF EXISTS luastress_loss PURGE",
   lossInsert = "INSERT INTO luastress_loss (id) VALUES (%d)",
   lossCount = "SELECT COUNT(*) FROM luastress_loss WHERE id = %d",
   -- Used by the concurrency scenario: a table with concRows rows (%d
   -- in concFill), row locks on id %d (WAIT: second %d in seconds) and
   -- their errors; values %d + 1 .. %d + second %d, and the same with
   -- binds.
   concTableCreate = "CREATE TABLE luastress_conc (id NUMBER PRIMARY KEY,"
      .. " v VARCHAR2(20))",
   concTableDrop = "DROP TABLE IF EXISTS luastress_conc PURGE",
   concFill = "INSERT INTO luastress_conc (id, v)"
      .. " SELECT level, 'row ' || level FROM dual CONNECT BY level <= %d",
   concRows = 100,
   concSelectAll = "SELECT id, v FROM luastress_conc ORDER BY id",
   concCount = "SELECT COUNT(*) FROM luastress_conc",
   concDeleteAll = "DELETE FROM luastress_conc",
   concLockNowait = "SELECT id FROM luastress_conc WHERE id = %d"
      .. " FOR UPDATE NOWAIT",
   concLockWait = "SELECT id FROM luastress_conc WHERE id = %d"
      .. " FOR UPDATE WAIT %d",
   lockBusyError = "ORA%-00054",
   -- A WAIT n that runs out: ORA-30006 in older releases, ORA-00054
   -- (with ORA-40097) in 23ai.
   lockTimeoutError = { "ORA%-30006", "ORA%-00054" },
   -- Used by the threads scenario: a table with rows 1 and 2 (v = 0);
   -- set v of a row (first %d the value, second one the id; waits for a
   -- lock without limit); lock a row with WAIT (second %d in seconds);
   -- v of row %d. A deadlock gives deadlockError to the session that
   -- waited first (seen in 23ai: only its statement is rolled back, its
   -- transaction and locks stay). The PL/SQL block sleeps %d seconds on
   -- the server. Session %d: the session blocking it (0 for none), and
   -- 1 while it sleeps in that block. A kill while the session is still
   -- on its way into the call may give killMarkedError (seen in 23ai):
   -- the session is only marked and killed a little later.
   threadsTableCreate = "CREATE TABLE luastress_threads"
      .. " (id NUMBER PRIMARY KEY, v NUMBER)",
   threadsTableDrop = "DROP TABLE IF EXISTS luastress_threads PURGE",
   threadsFill = "INSERT INTO luastress_threads (id, v)"
      .. " SELECT level, 0 FROM dual CONNECT BY level <= 2",
   threadsReset = "UPDATE luastress_threads SET v = 0",
   threadsUpdate = "UPDATE luastress_threads SET v = %d WHERE id = %d",
   -- Raise v of row %d by one (parallelWriters; waits for the row lock).
   threadsIncrement = "UPDATE luastress_threads SET v = v + 1 WHERE id = %d",
   threadsLockWait = "SELECT v FROM luastress_threads WHERE id = %d"
      .. " FOR UPDATE WAIT %d",
   threadsValue = "SELECT v FROM luastress_threads WHERE id = %d",
   deadlockError = "ORA%-00060",
   sleepBlock = "BEGIN DBMS_SESSION.SLEEP(%d); END;",
   blockingSessionQuery = "SELECT NVL(blocking_session, 0) FROM v$session"
      .. " WHERE sid = %d",
   sleepingSessionQuery = "SELECT COUNT(*) FROM v$session"
      .. " WHERE sid = %d AND event = 'PL/SQL lock timer'",
   killMarkedError = "ORA%-00031",
   -- Used by the soak scenario: a table of its own; values of the date
   -- and time types of the session; the PGA memory of session %d in
   -- bytes (grows with statements the server keeps for the session).
   soakTableCreate = "CREATE TABLE luastress_soak (id NUMBER PRIMARY KEY,"
      .. " n NUMBER, s VARCHAR2(100))",
   soakTableDrop = "DROP TABLE IF EXISTS luastress_soak PURGE",
   soakInsert = "INSERT INTO luastress_soak (id, n, s) VALUES (:1, :2, :3)",
   soakUpdate = "UPDATE luastress_soak SET n = n + 1 WHERE id = :1",
   soakDelete = "DELETE FROM luastress_soak WHERE id = :1",
   soakTypesQuery = "SELECT SYSDATE, SYSTIMESTAMP,"
      .. " CAST(SYSTIMESTAMP AS TIMESTAMP WITH LOCAL TIME ZONE),"
      .. " NUMTODSINTERVAL(1.5, 'DAY') FROM dual",
   pgaQuery = "SELECT s.value FROM v$sesstat s"
      .. " JOIN v$statname n ON n.statistic# = s.statistic#"
      .. " WHERE n.name = 'session pga memory' AND s.sid = %d",
   offsetQuery = "SELECT %d + level FROM dual CONNECT BY level <= %d",
   offsetBindQuery = "SELECT :1 + level FROM dual CONNECT BY level <= :2",
   -- Used by the warnings scenario: statements that succeed with a
   -- warning (OCI_SUCCESS_WITH_INFO), and the messages that mean a
   -- warning returned as an error.
   warnProcCreate = "CREATE OR REPLACE PROCEDURE luastress_warn_proc IS"
      .. " BEGIN x; END;",
   warnProcDrop = "DROP PROCEDURE IF EXISTS luastress_warn_proc",
   warnProcStatus = "SELECT status FROM user_objects"
      .. " WHERE object_name = 'LUASTRESS_WARN_PROC'",
   nullAggregateQuery = "SELECT SUM(x) FROM (SELECT NULL x FROM dual"
      .. " UNION ALL SELECT 1 FROM dual)",
   warningErrors = { "Success with info", "ORA%-24344", "ORA%-24347",
                     "ORA%-28002", "ORA%-28098" },
   -- A user of its own whose password is in the grace period: its
   -- profile lets the password expire after a second, the first logon
   -- after that starts the grace period and gives a warning (ORA-28098
   -- in 23ai, ORA-28002 before). %s in graceUserCreate is the password.
   -- The drops may fail if there is nothing to drop.
   graceProfileCreate = "CREATE PROFILE luastress_grace LIMIT"
      .. " PASSWORD_LIFE_TIME 1/86400 PASSWORD_GRACE_TIME 1",
   graceProfileDrop = "DROP PROFILE luastress_grace CASCADE",
   graceUser = "LUASTRESS_GRACE",
   graceUserCreate = "CREATE USER luastress_grace IDENTIFIED BY \"%s\""
      .. " PROFILE luastress_grace",
   graceUserGrant = "GRANT CREATE SESSION TO luastress_grace",
   graceUserDrop = "DROP USER luastress_grace CASCADE",
   graceStatusQuery = "SELECT account_status FROM dba_users"
      .. " WHERE username = 'LUASTRESS_GRACE'",
   graceStatus = "EXPIRED(GRACE)",
   -- Used by the params scenario (and bindNumberQuery, bindStringQuery).
   paramsPairQuery = "SELECT CAST(:1 AS NUMBER), CAST(:2 AS NUMBER)"
      .. " FROM dual",
   -- A string and a timestamp, the timestamp as text in the form it is
   -- bound with (6 fractional digits).
   rebindQuery = "SELECT CAST(:1 AS VARCHAR2(4000)),"
      .. " TO_CHAR(CAST(:2 AS TIMESTAMP(6)), 'YYYY-MM-DD HH24:MI:SS.FF6')"
      .. " FROM dual",
   -- Errors of a statement executed with placeholders never bound, and
   -- with more parameters than placeholders.
   -- One named placeholder; a named key binds it with or without the
   -- colon, in any case (Oracle).
   paramsNamedQuery = "SELECT CAST(:a AS NUMBER) FROM dual",
   -- Not a query: conn:execute frees its bindings after the execute.
   -- A string that is not a number as :2 fails at the execute
   -- (ORA-06502 in PL/SQL, ORA-01722 in SQL).
   paramsDmlBlock = "DECLARE t TIMESTAMP(6) := :1; n NUMBER := :2;"
      .. " BEGIN NULL; END;",
   missingParamsError = "ORA%-01008",
   tooManyParamsError = "ORA%-01036",
   -- A boolean bound as a plain value, read back as text: luasql.oci8
   -- binds it as '1' or '0'.
   boolText = { [true] = "1", [false] = "0" },
   -- Variable arguments of the wrong number (checked by luasql.oci8).
   argCountError = "%d+ parameters?, %d+ given",
   dmlValueError = { "ORA%-06502", "ORA%-01722" },
   -- Known limitations of the params scenario, with their reasons.
   paramsLimits = {
      failedBindKeeps = "a failed execute keeps the bindings made before"
         .. " the error (OCI binds one by one)",
   },
   -- Used by the volume scenario.
   volTableCreate = "CREATE TABLE luastress_vol (id NUMBER PRIMARY KEY,"
      .. " n NUMBER, s VARCHAR2(100))",
   volTableDrop = "DROP TABLE IF EXISTS luastress_vol PURGE",
   volInsert = "INSERT INTO luastress_vol (id, n, s) VALUES (:1, :2, :3)",
   volSelect = "SELECT id, n, s FROM luastress_vol ORDER BY id",
   volCount = "SELECT COUNT(*) FROM luastress_vol",
   volLobTableCreate = "CREATE TABLE luastress_vollob"
      .. " (id NUMBER PRIMARY KEY, c CLOB)",
   volLobTableDrop = "DROP TABLE IF EXISTS luastress_vollob PURGE",
   volLobInsert = "INSERT INTO luastress_vollob (id, c) VALUES (:1, :2)",
   volLobSelect = "SELECT id, c FROM luastress_vollob ORDER BY id",
   volLobSelectOne = "SELECT c FROM luastress_vollob WHERE id = :1",
   volLobDelete = "DELETE FROM luastress_vollob WHERE id = :1",
   -- Phase binaryInsert: a temporary table whose rows go at the commit
   -- (checked in SQL*Plus: the BLOB of such a row is no temporary LOB
   -- in v$temporary_lobs, and the commit frees its temporary segments).
   volBinaryTableCreate = "CREATE GLOBAL TEMPORARY TABLE luastress_volbin"
      .. " (id NUMBER, b BLOB) ON COMMIT DELETE ROWS",
   volBinaryTableDrop = "DROP TABLE IF EXISTS luastress_volbin PURGE",
   volBinaryInsert = "INSERT INTO luastress_volbin (id, b) VALUES (:1, :2)",
   volBinarySelect = "SELECT b FROM luastress_volbin WHERE id = :1",
   -- Phase vectorBind: vectors bound as text (at most 32767 bytes in
   -- luasql.oci8) into a temporary table; the texts read back are those
   -- of VECTOR_SERIALIZE (SQL*Plus, 27 November 2026: 16383 ones as
   -- FLOAT64 are 147448 characters).
   volVectorTableCreate = "CREATE GLOBAL TEMPORARY TABLE luastress_volvec"
      .. " (id NUMBER, v VECTOR(*, FLOAT64)) ON COMMIT DELETE ROWS",
   volVectorTableDrop = "DROP TABLE IF EXISTS luastress_volvec PURGE",
   volVectorInsert = "INSERT INTO luastress_volvec (id, v) VALUES (:1, :2)",
   volVectorSelect = "SELECT v FROM luastress_volvec WHERE id = :1",
   volVectorValues = {
      { bind = "[4,5,6]", text = "[4.0E+000,5.0E+000,6.0E+000]" },
      { bind = "[0.1,-2.5,1e-300,3]",
        text = "[1.0000000000000001E-001,-2.5E+000,1.0E-300,3.0E+000]" },
      -- 32767 bytes, the longest text luasql.oci8 binds.
      { bind = vectorOf(16383, "1"), text = vectorOf(16383, "1.0E+000") },
   },
   -- Full tablespace cases; %s (twice) is the small tablespace. fullFill
   -- inserts %d rows of 4000 bytes; it runs up to fullFillSteps times.
   fullTableCreate = "CREATE TABLE luastress_full (id NUMBER,"
      .. " s VARCHAR2(4000), c CLOB) TABLESPACE %s"
      .. " LOB (c) STORE AS (TABLESPACE %s)",
   fullTableDrop = "DROP TABLE IF EXISTS luastress_full PURGE",
   fullTruncate = "TRUNCATE TABLE luastress_full",
   fullCount = "SELECT COUNT(*) FROM luastress_full WHERE id = %d",
   fullFill = "INSERT INTO luastress_full (id, s)"
      .. " SELECT level, RPAD('x', 4000, 'x') FROM dual CONNECT BY level <= %d",
   fullFillRows = 500,
   fullFillSteps = 100,
   fullInsert = "INSERT INTO luastress_full (id, s) VALUES (:1, :2)",
   -- A CLOB of %d characters, made on the server.
   fullInsertLob = "INSERT INTO luastress_full (id, c)"
      .. " VALUES (0, RPAD(TO_CLOB('x'), %d, 'x'))",
   -- Errors of a full tablespace: ORA-01653 (table), ORA-01654 (index),
   -- ORA-01691 (LOB segment) and relatives.
   fullErrorPattern = "ORA%-016",
   -- Used by the transaction scenario; %d is an id. txCountOther counts
   -- in another session, its %s is the owner of the table.
   txTableCreate = "CREATE TABLE luastress_tx (id NUMBER PRIMARY KEY,"
      .. " v VARCHAR2(100))",
   txTableDrop = "DROP TABLE IF EXISTS luastress_tx PURGE",
   txInsert = "INSERT INTO luastress_tx (id, v) VALUES (:1, :2)",
   txInsertLiteral = "INSERT INTO luastress_tx (id, v) VALUES (%d, 'x')",
   -- Rows %d + 1 to %d + second %d.
   txInsertSelect = "INSERT INTO luastress_tx (id, v)"
      .. " SELECT %d + level, 'x' FROM dual CONNECT BY level <= %d",
   txUpdateAll = "UPDATE luastress_tx SET v = 'y'",
   txUpdateNone = "UPDATE luastress_tx SET v = 'z' WHERE id < 0",
   txDeleteAbove = "DELETE FROM luastress_tx WHERE id > %d",
   txDeleteAboveBind = "DELETE FROM luastress_tx WHERE id > :1",
   txDeleteAll = "DELETE FROM luastress_tx",
   txCount = "SELECT COUNT(*) FROM luastress_tx WHERE id = %d",
   txCountAll = "SELECT COUNT(*) FROM luastress_tx",
   txCountOther = "SELECT COUNT(*) FROM %s.luastress_tx WHERE id = %d",
   txPlsqlInsert = "BEGIN INSERT INTO luastress_tx (id, v)"
      .. " VALUES (%d, 'x'); END;",
   txSavepoint = "SAVEPOINT luastress",
   txRollbackToSavepoint = "ROLLBACK TO SAVEPOINT luastress",
   -- Any DDL; txDdlUndo is DDL as well.
   txDdl = "CREATE TABLE luastress_txddl (x NUMBER)",
   txDdlUndo = "DROP TABLE IF EXISTS luastress_txddl PURGE",
   -- Open cursors of session %d by type and text; the runner lists the
   -- new ones when a server counter grew during a scenario.
   openCursorQuery = "SELECT cursor_type, sql_text FROM v$open_cursor"
      .. " WHERE sid = %d ORDER BY cursor_type, sql_text",
   -- Cursors the server opens itself in the test session; a new one that
   -- matches does not count as growth of the counter (phases.judgeGrowth).
   -- Matched against "<type>: <text>" of openCursorQuery:
   --   OPEN-RECURSIVE: internal SQL of the server, e.g. on SYS.PROPS$
   --     after the first DDL of a session, or table_1_ff_<hex>_...
   --   OPEN: table_304_11_<hex>_... (hex parts): the access of the server
   --     to the LOBs of a table, opened at the first LOB read from it
   -- A cursor the driver leaves open shows as OPEN: with its own SQL text
   -- and is never matched.
   dbmsCursors = {
      counter = "open cursors",
      patterns = { "^OPEN%-RECURSIVE:", "^OPEN: table_%x+_%x+_%x+_" },
   },
   -- Open transactions of session %d, an extra server counter of the
   -- transaction phases.
   transactionCounter = {
      label = "open tx",
      query = "SELECT COUNT(*) FROM v$transaction t"
         .. " JOIN v$session s ON s.taddr = t.addr WHERE s.sid = %d",
   },
   -- Known limitations of the transaction scenario, with their reasons.
   transactionLimits = {
      ddlCommits = "Oracle commits an open transaction implicitly at"
         .. " DDL, also with autocommit off",
   },
   -- Used by the data type scenario: test table, its columns (a case
   -- for a missing column is skipped) and statements; %s is a column
   -- name or an expression.
   typesTableCreate = "CREATE TABLE luastress_types ("
      .. "id NUMBER PRIMARY KEY, n NUMBER, s VARCHAR2(4000 BYTE),"
      .. " d DATE, ts TIMESTAMP(6), tstz TIMESTAMP(6) WITH TIME ZONE,"
      .. " tsltz TIMESTAMP(6) WITH LOCAL TIME ZONE, b BOOLEAN, c CLOB,"
      .. " ns NVARCHAR2(2000), nc NCLOB, bf BINARY_FLOAT,"
      .. " bd BINARY_DOUBLE, ch CHAR(10 CHAR), nch NCHAR(10), r UROWID,"
      .. " rw RAW(2000), bl BLOB, iym INTERVAL YEAR TO MONTH,"
      .. " ids INTERVAL DAY TO SECOND, iym4 INTERVAL YEAR(4) TO MONTH,"
      .. " ids3 INTERVAL DAY(3) TO SECOND(2), js JSON,"
      .. " v3 VECTOR(3, FLOAT32), v64 VECTOR(*, FLOAT64),"
      .. " vi8 VECTOR(4, INT8), vbin VECTOR(16, BINARY),"
      .. " vsp VECTOR(10, FLOAT32, SPARSE))",
   typesTableDrop = "DROP TABLE IF EXISTS luastress_types PURGE",
   typesColumns = {
      "n", "s", "d", "ts", "tstz", "tsltz", "b", "c", "ns", "nc",
      "bf", "bd", "ch", "nch", "r", "rw", "bl", "iym", "ids", "iym4",
      "ids3", "js", "v3", "v64", "vi8", "vbin", "vsp",
   },
   -- Column types as luasql.oci8 reports them (cur:getcoltypes()); the
   -- names are driver specific. rowid is the ROWID pseudo column.
   columnTypes = {
      n = "number", s = "string", d = "date", ts = "timestamp",
      tstz = "timestamp", tsltz = "timestamp", b = "boolean",
      c = "string", ns = "string", nc = "string", bf = "number",
      bd = "number", ch = "string", nch = "string", r = "string",
      rw = "binary", bl = "binary", iym = "interval", ids = "interval",
      iym4 = "interval", ids3 = "interval", js = "json",
      v3 = "vector", v64 = "vector", vi8 = "vector", vbin = "vector",
      vsp = "vector", rowid = "string",
   },
   -- Column types luasql.oci8 does not support on purpose: reading such
   -- a column must fail with an error matching errorPattern. Each one
   -- has its own table, created and dropped with the test table.
   unsupportedTypes = {
      long = {
         create = "CREATE TABLE luastress_long (id NUMBER PRIMARY KEY,"
            .. " l LONG)",
         drop = "DROP TABLE IF EXISTS luastress_long PURGE",
         insert = "INSERT INTO luastress_long (id, l) VALUES (:1, 'x')",
         select = "SELECT l FROM luastress_long WHERE id = :1",
         errorPattern = "unsupported column type",
         reason = "LONG is not supported by luasql.oci8 (deprecated"
            .. " type); use CLOB",
      },
      longRaw = {
         create = "CREATE TABLE luastress_longraw (id NUMBER PRIMARY KEY,"
            .. " lr LONG RAW)",
         drop = "DROP TABLE IF EXISTS luastress_longraw PURGE",
         insert = "INSERT INTO luastress_longraw (id, lr)"
            .. " VALUES (:1, HEXTORAW('00FF'))",
         select = "SELECT lr FROM luastress_longraw WHERE id = :1",
         errorPattern = "unsupported column type",
         reason = "LONG RAW is not supported by luasql.oci8 (deprecated"
            .. " type); use BLOB",
      },
   },
   typesInsert = "INSERT INTO luastress_types (id, %s) VALUES (:1, :2)",
   -- Several columns at once: first %s the column list, second one the
   -- placeholders :2, :3, ...
   typesInsertColumns = "INSERT INTO luastress_types (id, %s)"
      .. " VALUES (:1, %s)",
   -- Rows :1 to :2 in order; %s is the column list.
   typesRangeSelect = "SELECT %s FROM luastress_types"
      .. " WHERE id BETWEEN :1 AND :2 ORDER BY id",
   typesSelect = "SELECT %s FROM luastress_types WHERE id = :1",
   -- Interval binds: strings converted on the server; %s is the column.
   ymIntervalInsert = "INSERT INTO luastress_types (id, %s)"
      .. " VALUES (:1, TO_YMINTERVAL(:2))",
   dsIntervalInsert = "INSERT INTO luastress_types (id, %s)"
      .. " VALUES (:1, TO_DSINTERVAL(:2))",
   -- %s is an interval column or expression; its text on the server.
   intervalAsText = "TO_CHAR(%s)",
   -- A timestamp without zone (also LTZ, in the session time zone) as
   -- text in the form the driver reads it.
   timestampAsText = "TO_CHAR(%s, 'YYYY-MM-DD HH24:MI:SS.FF6')",
   -- %s is a RAW column; its bytes as hex digits.
   rawAsHex = "RAWTOHEX(%s)",
   -- %s is a JSON column; its compact text on the server.
   jsonAsText = "JSON_SERIALIZE(%s RETURNING CLOB)",
   -- %s is a vector column; its text on the server, as luasql.oci8
   -- reads it.
   vectorAsText = "VECTOR_SERIALIZE(%s RETURNING CLOB)",
   -- Errors of the vector cases (SQL*Plus, 27 November 2026): a wrong
   -- number of dimensions; a dimension that is no number ("[1,2,x]";
   -- ORA-51804 is text that is no vector at all, e.g. "abc"); a text
   -- bind over 32767 bytes.
   vectorDimensionError = "ORA%-51803",
   vectorSyntaxError = "ORA%-51805",
   vectorTooLongError = "ORA%-01461",
   -- ROWID cases; %s is the table. Rows of the index organized table
   -- have logical ROWIDs.
   typesTable = "luastress_types",
   rowidSelect = "SELECT ROWID FROM %s WHERE id = :1",
   rowidLookup = "SELECT id FROM %s WHERE ROWID = :1",
   iotTable = "luastress_iot",
   iotTableCreate = "CREATE TABLE luastress_iot (id NUMBER PRIMARY KEY)"
      .. " ORGANIZATION INDEX",
   iotTableDrop = "DROP TABLE IF EXISTS luastress_iot PURGE",
   iotInsert = "INSERT INTO luastress_iot (id) VALUES (:1)",
   -- Writes row :1 with a BLOB of :3 copies of the bytes of hex text :2,
   -- larger than a RAW can be. A PL/SQL block binds each name once, in
   -- the order of first use.
   blobLargeInsert = "DECLARE newId NUMBER := :1;"
      .. " piece RAW(2000) := HEXTORAW(:2); copies PLS_INTEGER := :3;"
      .. " lob BLOB; BEGIN DBMS_LOB.CREATETEMPORARY(lob, TRUE);"
      .. " FOR i IN 1 .. copies LOOP"
      .. " DBMS_LOB.WRITEAPPEND(lob, UTL_RAW.LENGTH(piece), piece);"
      .. " END LOOP;"
      .. " INSERT INTO luastress_types (id, bl) VALUES (newId, lob);"
      .. " DBMS_LOB.FREETEMPORARY(lob); END;",
   -- First %s is the column, second one an SQL literal.
   typesInsertLiteral = "INSERT INTO luastress_types (id, %s)"
      .. " VALUES (:1, %s)",
   -- SQL literals of the cases marked literal; a table also gives other
   -- fields of the case. The expected values are in the case list.
   typeLiterals = {
      litPi = "3.141592653589793",
      litSum = "0.30000000000000004",
      litE = "-2.718281828459045",
      litThird = "1/3",
      -- Largest and smallest NUMBER.
      litMax = "9.999999999999999999999999999999999999999E125",
      litTiny = "1E-130",
      bfloat = "0.1f",
      bfloatInf = "BINARY_FLOAT_INFINITY",
      bdouble = "0.1d + 0.2d",
      bdoubleHuge = "1e300d",
      bdoubleInf = "-BINARY_DOUBLE_INFINITY",
      bdoubleNan = "BINARY_DOUBLE_NAN",
      timestampFraction = "TIMESTAMP '2026-10-19 13:45:30.123456'",
      timestampTzOffset = "TIMESTAMP '2026-10-19 13:45:30.5 +05:30'",
      ltzOtherZone = "TIMESTAMP '2026-10-19 13:45:30 +02:00'",
      ltzSummer = "TIMESTAMP '2026-07-15 12:00:00 UTC'",
      ltzWinter = "TIMESTAMP '2026-01-15 12:00:00 UTC'",
      dateBcLiteral = "DATE '-0044-03-15'",
      tstzBcLiteral = "TIMESTAMP '-0044-03-15 12:00:00 +01:00'",
      ymLiteral = "INTERVAL '1-2' YEAR TO MONTH",
      dsLiteral = "INTERVAL '1 2:3:4.5' DAY TO SECOND",
      dsFetchNa = "INTERVAL '1 2:3:4.5' DAY TO SECOND",
      -- A difference of timestamps is an interval.
      dsDifference = {
         literal = "TIMESTAMP '2026-10-20 13:45:44.75'",
         readExpression = "ts - TIMESTAMP '2026-10-19 12:16:00'",
      },
      rawLiteral = "HEXTORAW('00FF4100')",
      rawLarge = "UTL_RAW.COPIES(HEXTORAW('DEADBEEF'), 500)",
      rawGuid = "SYS_GUID()",
      blobLiteral = "HEXTORAW('00FF4100')",
      blobEmpty = "EMPTY_BLOB()",
      jsonLiteral = "JSON('{\"x\" : [true, false]}')",
      jsonLarge = "JSON_OBJECT('t' VALUE RPAD(TO_CLOB('ab'), 20000,"
         .. " 'cd') RETURNING JSON)",
      -- 65535 ones as FLOAT64, 589816 characters of text (SQL*Plus,
      -- 27 November 2026).
      vecLarge = "TO_VECTOR(TO_CLOB('[') || RPAD(TO_CLOB('1'), 131069,"
         .. " ',1') || ']', 65535, FLOAT64)",
   },
   -- Oracle converts a string bound for a RAW or BLOB column from hex
   -- text (implicit HEXTORAW); the cases with hex text check that.
   hexTextBinary = true,
   -- %s is a number column; its exact value as text with a decimal
   -- point, independent of the session locale.
   numberAsText = "TO_CHAR(%s, 'TM9', 'NLS_NUMERIC_CHARACTERS = ''.,''')",
   -- Known limitations of Oracle and OCI; each text is the reason shown
   -- in the output and meant for the documentation.
   limits = {
      -- luasql.type.number binds go as SQLT_FLT; OCI converts the double
      -- to NUMBER with DBL_DIG significant digits.
      numberBindDigits = 15,
      numberBind = "number binds keep 15 significant digits (SQLT_FLT,"
         .. " DBL_DIG)",
      -- Added for integral values within the integer range.
      numberBindHint = "bind integers as luasql.type.int",
      -- Float mode, the result is the nearest double: a limit of the
      -- type double, not of OCI.
      doubleInteger = "a double cannot hold integers above 2^53;"
         .. " use numbers = \"exact\"",
      -- Float mode, the result is not the nearest double.
      floatRead = "numbers = \"float\": OCI converts NUMBER to double,"
         .. " not always correctly rounded; use numbers = \"exact\"",
   },
   -- Cases whose result differs from standard SQL or that hit a limit
   -- of the client library.
   typeCaseOverrides = {
      emptyString = emptyAsNull,
      charEmpty = emptyAsNull,
      rawEmpty = emptyRawAsNull,
      rawBinaryEmpty = emptyRawAsNull,
      blobBinaryEmpty = emptyBinaryAsNull,
      -- A difference of timestamps is an interval.
      dsDifference = { columnType = "interval" },
      jsonEmpty = emptyAsNull,
      vecEmpty = emptyAsNull,
      -- The TIMESTAMP bind has no time zone (ORA-01830).
      tsBindZone = {
         limitError = "ORA%-01830",
         limitReason = "timestamp binds have no time zone; a TIMESTAMP"
            .. " WITH TIME ZONE value as read cannot be bound back",
      },
      -- Oracle has no TIME type: the string is converted by NLS.
      timeInDate = {
         limitError = "ORA%-01843",
         limitReason = "luasql.type.time is bound as a string; Oracle has"
            .. " no TIME type and converts it with NLS_DATE_FORMAT",
      },
      -- NUMBER cannot hold NaN; the server rejects it.
      nanNumber = {
         limitError = "ORA%-03087",
         limitReason = "NUMBER has no NaN (ORA-03087)",
      },
   },
   -- Session settings the data type scenario changes and restores.
   sessionSettings = {
      timeZone = {
         query = "SELECT SESSIONTIMEZONE FROM dual",
         set = "ALTER SESSION SET TIME_ZONE = '%s'",
      },
      -- Number, date and boolean cases run once per test value.
      locale = {
         label = "NLS_TERRITORY",
         query = "SELECT value FROM nls_session_parameters"
            .. " WHERE parameter = 'NLS_TERRITORY'",
         set = "ALTER SESSION SET NLS_TERRITORY = '%s'",
         testValues = { "AMERICA", "GERMANY" },
      },
   },
}
