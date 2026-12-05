-- dbutil.lua
-- Small helpers around LuaSQL connections.

local dbutil = {}

-- Executes a statement that returns no rows.
-- Returns true, or nil and an error message.
function dbutil.exec(conn, sql)
   local result, err = conn:execute(sql)
   if result == nil then
      return nil, tostring(err)
   end
   -- Close an unexpected cursor right away, so it does not leak.
   if type(result) ~= "number" then
      result:close()
   end
   return true
end

-- Runs a query that returns a single value.
-- Returns that value, or nil and an error message.
function dbutil.queryValue(conn, sql)
   local cur, err = conn:execute(sql)
   if not cur then
      return nil, tostring(err)
   end
   local value, fetchErr = cur:fetch()
   cur:close()
   if value == nil then
      return nil, fetchErr and tostring(fetchErr) or "query returned no rows"
   end
   return value
end

-- Runs a query and reads all its rows, each as a table by column
-- number (cur:fetch({}, "n")), so that a NULL keeps its place. For
-- small results only. Returns the list of rows, or nil and an error
-- message.
function dbutil.queryRows(conn, sql)
   local cur, err = conn:execute(sql)
   if not cur then
      return nil, (tostring(err):gsub("%s+$", ""))
   end
   if type(cur) == "number" then
      return nil, "statement returned no rows"
   end
   local rows = {}
   local row, fetchErr = cur:fetch({}, "n")
   while row do
      rows[#rows + 1] = row
      row, fetchErr = cur:fetch({}, "n")
   end
   -- The cursor has closed itself after its last row; close returns
   -- false then, which does not matter here.
   cur:close()
   if fetchErr then
      return nil, (tostring(fetchErr):gsub("%s+$", ""))
   end
   return rows
end

-- The run header line "encryption:" (backend.encryption, called once
-- by stress.lua on the test connection): the encryption of the session
-- as the DBMS names it, "none" without encryption, or nil and a
-- reason.

-- The text for TLS: "<version>, <cipher>" as the DBMS gives them, e.g.
-- "TLSv1.3, TLS_AES_256_GCM_SHA384"; "none" if version is nil or empty.
function dbutil.tlsText(version, cipher)
   if version == nil or version == "" then
      return "none"
   end
   if cipher == nil or cipher == "" then
      return version
   end
   return version .. ", " .. cipher
end

-- MariaDB (backends mysql, odbc_mariadb, ado_mariadb): the status
-- variables Ssl_version and Ssl_cipher of the session, readable by every
-- user; without TLS both are empty strings (checked with mariadb.exe
-- --skip-ssl, 26 November 2026).
local mariadbEncryptionQuery = "SELECT (SELECT VARIABLE_VALUE"
   .. " FROM information_schema.SESSION_STATUS"
   .. " WHERE VARIABLE_NAME = 'SSL_VERSION'),"
   .. " (SELECT VARIABLE_VALUE FROM information_schema.SESSION_STATUS"
   .. " WHERE VARIABLE_NAME = 'SSL_CIPHER')"

function dbutil.mariadbEncryption(conn)
   local rows, err = dbutil.queryRows(conn, mariadbEncryptionQuery)
   if not rows then
      return nil, err
   end
   if #rows ~= 1 then
      return nil, string.format("query returned %d rows", #rows)
   end
   return dbutil.tlsText(rows[1][1], rows[1][2])
end

-- PostgreSQL (backends postgres, odbc_postgres, ado_postgres): the row
-- of the own session in pg_stat_ssl, readable by every user. The query
-- builds the text, so that every driver reads text only (no boolean).
local postgresEncryptionQuery = "SELECT CASE WHEN ssl"
   .. " THEN version || ', ' || cipher ELSE 'none' END"
   .. " FROM pg_stat_ssl WHERE pid = pg_backend_pid()"

function dbutil.postgresEncryption(conn)
   local rows, err = dbutil.queryRows(conn, postgresEncryptionQuery)
   if not rows then
      return nil, err
   end
   if #rows ~= 1 then
      return nil, string.format("query returned %d rows", #rows)
   end
   if rows[1][1] == nil then
      return nil, "query returned NULL"
   end
   return rows[1][1]
end

-- Precheck of a LOB phase (see phases.lua): backend.tempLobChecks
-- [phase.name] is a query that gives 1 if the query of the phase gives
-- temporary LOBs. Returns why the phase would test nothing, or nil;
-- also nil if the backend has no check for the phase.
function dbutil.checkTempLobs(ctx, phase)
   local sql = (ctx.backend.tempLobChecks or {})[phase.name]
   if sql == nil then
      return nil
   end
   local value, err = dbutil.queryValue(ctx.testConn, sql)
   if value == nil then
      return "temporary LOB check failed: " .. tostring(err)
   end
   if tonumber(value) ~= 1 then
      return "query gives no temporary LOBs"
   end
   return nil
end

-- Why a scenario, case or phase that passes typed parameters
-- ({ value, types.int }) is skipped where the backend declares no bind
-- API (backend.driverApi.bindApi = false).
dbutil.noBindApiReason = "driver has no bind API (backend.driverApi)"

-- True if the backend expects the bind API of its driver: conn:prepare,
-- luasql.type (the type constants of the pairs { value, type }) and
-- stmt:reset. The default; a backend declares its absence with
-- driverApi = { bindApi = false }.
function dbutil.expectsBindApi(backend)
   return (backend.driverApi or {}).bindApi ~= false
end

-- True if the scenarios may use the bind API: as the backend declares
-- it (dbutil.expectsBindApi). The run checks at its start that the
-- driver matches the declaration (dbutil.checkDriverApi). ctx is the
-- context of the runner or that of a scenario; both have backend.
function dbutil.hasBindApi(ctx)
   return dbutil.expectsBindApi(ctx.backend)
end

-- The driver options the run relies on, sorted: the keys of
-- backend.integerOptions, backend.lockTimeoutOption and
-- backend.driverApi.options (an option named nowhere else, e.g.
-- numbers of oracle). Empty for a driver without options.
function dbutil.expectedOptions(backend)
   local set, list = {}, {}
   local function add(name)
      if name ~= nil and not set[name] then
         set[name] = true
         list[#list + 1] = name
      end
   end
   for _, name in ipairs((backend.driverApi or {}).options or {}) do
      add(name)
   end
   for name in pairs(backend.integerOptions or {}) do
      add(name)
   end
   add(backend.lockTimeoutOption)
   table.sort(list)
   return list
end

-- True if the backend expects the driver option name
-- (dbutil.expectedOptions).
function dbutil.expectsOption(backend, name)
   for _, expected in ipairs(dbutil.expectedOptions(backend)) do
      if expected == name then
         return true
      end
   end
   return false
end

-- Checks that the driver offers what the backend declares, in both
-- directions: the bind API (conn:prepare, luasql.type, stmt:reset on a
-- statement of backend.singleRowQuery) if expected, none of it if the
-- backend declares its absence; every expected option (getoption must
-- know it), and no setoption or getoption at all if none is expected
-- (B8 rule 2). driver is the module of the driver, conn the test
-- connection. Returns the text for the run header, or nil and the
-- reason why the driver does not match; a third value true if the
-- check itself could not run (the prepare of the query failed), which
-- is no verdict on the driver.
function dbutil.checkDriverApi(backend, driver, conn)
   local bindApi = dbutil.expectsBindApi(backend)
   if bindApi then
      if conn.prepare == nil then
         return nil, "driver has no conn:prepare, the backend expects it"
      end
      if driver.type == nil then
         return nil, "driver has no luasql.type, the backend expects it"
      end
      local stmt, err = conn:prepare(backend.singleRowQuery)
      if not stmt then
         return nil, "prepare of backend.singleRowQuery failed: "
            .. tostring(err), true
      end
      local hasReset = stmt.reset ~= nil
      stmt:close()
      if not hasReset then
         return nil, "driver has no stmt:reset, the backend expects it"
      end
   else
      if conn.prepare ~= nil then
         return nil, "the driver has conn:prepare, the backend declares"
            .. " none (driverApi.bindApi)"
      end
      if driver.type ~= nil then
         return nil, "the driver has luasql.type, the backend declares"
            .. " none (driverApi.bindApi)"
      end
   end
   local options = dbutil.expectedOptions(backend)
   if #options == 0 then
      if conn.setoption ~= nil or conn.getoption ~= nil then
         return nil, "the driver has conn:setoption or conn:getoption,"
            .. " the backend declares no options (B8 rule 2)"
      end
   else
      if conn.setoption == nil or conn.getoption == nil then
         return nil, "driver has no conn:setoption or conn:getoption,"
            .. " the backend expects the options "
            .. table.concat(options, ", ")
      end
      for _, name in ipairs(options) do
         -- getoption raises an error for an option the driver does not
         -- know.
         if not pcall(conn.getoption, conn, name) then
            return nil, "driver has no option " .. name
               .. ", the backend expects it"
         end
      end
   end
   return string.format("bind API %s, %s",
                        bindApi and "yes" or "no (declared)",
                        #options == 0 and "no options"
                           or "options " .. table.concat(options, ", "))
end

-- Overwrites the stack slots that a function which has returned used,
-- so that no stale reference there keeps an object alive for the GC.
-- Called right after that function, at the same place in the caller.
function dbutil.scrubStack()
   local a, b, c, d, e, f, g, h = false, false, false, false, false,
      false, false, false
   local i, j, k, l, m, n, o, p = false, false, false, false, false,
      false, false, false
   return a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p
end

-- True if the object in weak[1] is collected within maxCycles full GC
-- cycles; each cycle may free one more link of a chain (cursor,
-- statement, connection, environment).
function dbutil.collected(weak, maxCycles)
   for _ = 1, maxCycles do
      if weak[1] == nil then
         return true
      end
      collectgarbage("collect")
   end
   return weak[1] == nil
end

return dbutil
