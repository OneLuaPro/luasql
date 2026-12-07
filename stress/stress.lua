--------------------------------------------------------------------------------
-- stress.lua
-- Stress test runner for LuaSQL drivers.
--
-- Usage: lua stress.lua <dbms> [tier] [--only <scenarios>] [--keep]
--                       [--inline] [--timeout <minutes>] [-v|--verbose]
--                       [--duration <minutes>] [--csv <file>]
--
-- Tiers smoke, standard and nightly run all scenarios, or with --only
-- the listed ones (comma separated, in the order given); tier soak runs
-- only scenarios/soak.lua, for --duration minutes (default 240), and
-- writes its samples to the --csv file if given.
--
-- <dbms> selects config/<dbms>.lua (static settings) and backend/<dbms>.lua
-- (DBMS specific functions). Connection data is read from environment
-- variables, see the header of config/<dbms>.lua.
--
-- Each scenario runs in a child process of its own (needs luv): the same
-- script with --child <scenario>, which opens its own connections. A
-- crash or a hang then ends only that scenario; the parent reports it,
-- runs the next one and the teardown at the end. With --inline, or
-- without luv, all scenarios run in this process, one after the other on
-- the same connections. For a DBMS that lets only one process at a time
-- open its database (config.exclusiveFile, e.g. DuckDB) the parent closes
-- its connections while the child processes run and opens the admin
-- connection again for the teardown.
--------------------------------------------------------------------------------

-- Make the modules next to this script loadable, independent of the current
-- working directory.
local scriptDir = arg[0]:match("^(.*[/\\])") or ""
package.path = scriptDir .. "?.lua;" .. package.path

local argparse = require("argparse")
local dbutil = require("dbutil")
local phases = require("phases")
local report = require("report")
local settings = require("settings")

local tiers = { "smoke", "standard", "nightly", "soak" }

-- Minutes a scenario may run in its child process before it is stopped,
-- per tier; --timeout overrides them. Tier soak: its run time plus
-- soakExtraMinutes.
local timeoutMinutes = { smoke = 15, standard = 60, nightly = 240 }
local soakExtraMinutes = 30

-- Run time of tier soak without --duration.
local defaultSoakMinutes = 240

local isWindows = package.config:sub(1, 1) == "\\"

-- Scenarios in the order they run, each one is scenarios/<name>.lua.
local scenarioNames = {
   "cursorLifecycle", "stmtLifecycle", "prefetch", "errorPaths",
   "warnings", "params", "connectionLifecycle", "connectionLoss",
   "concurrency", "threads", "dataTypes", "transactions", "volume",
   "soak",
}

-- The scenarios to run: only soak in tier soak, else those of --only
-- or all.
local function scenariosOf(options)
   if options.tier == "soak" then
      return { "soak" }
   end
   return options.only or scenarioNames
end

local function isScenario(name)
   for _, known in ipairs(scenarioNames) do
      if known == name then
         return true
      end
   end
   return false
end

-- Splits the value of --only into a list of scenario names, in the order
-- given and without repeats. Returns the list, or nil and an error
-- message.
local function parseOnly(text)
   local list, seen = {}, {}
   for name in (text .. ","):gmatch("%s*([^,]-)%s*,") do
      if name == "" then
         return nil, "--only: empty scenario name"
      end
      if not isScenario(name) then
         return nil, "--only: unknown scenario '" .. name .. "'; known: "
            .. table.concat(scenarioNames, ", ")
      end
      if not seen[name] then
         seen[name] = true
         list[#list + 1] = name
      end
   end
   return list
end

-- Exit codes of the run. exitFailure is a verdict on the driver: a
-- scenario failed, or the driver does not offer the API its backend
-- declares. exitNoVerdict is everything else that ends a run without a
-- verdict: a usage error, a setup error (driver not loadable,
-- connection, prep step), an error that escapes a scenario, or a failed
-- cleanup (teardown of the prep step). A scenario that leaves something
-- open fails by itself (phases.judgeGrowth), so a failed cleanup says
-- nothing more about the driver; exitFailure wins over it.
local exitOk = 0
local exitFailure = 1
local exitNoVerdict = 2
-- Exit code of a child process whose scenario skipped itself; only
-- between parent and child, never the exit code of the run.
local exitChildSkipped = 10

-- Error handler of the argument parser: the usage and the message,
-- exit code exitNoVerdict (argparse itself exits with 1).
local function usageError(parser, msg)
   io.stderr:write(("%s\n\nError: %s\n"):format(parser:get_usage(), msg))
   os.exit(exitNoVerdict)
end

local function parseArguments()
   local parser = argparse("stress", "Stress test runner for LuaSQL drivers.")
   parser:help_max_width(80)
   parser.error = usageError
   parser:epilog("Exit codes: 0 passed, 1 a scenario failed or the driver"
                 .. " does not match its backend, 2 no verdict (usage,"
                 .. " setup, teardown or internal error).")
   parser:argument("dbms", "DBMS to test, selects config/<dbms>.lua and"
                   .. " backend/<dbms>.lua.")
   parser:argument("tier", "Test tier (default: smoke).")
      :choices(tiers):args("?")
   parser:option("--only", "Run only these scenarios, comma separated,"
                 .. " e.g. threads,soak."):argname("<scenarios>")
   parser:flag("--keep", "Keep the test environment after the run.")
   parser:flag("-v --verbose", "Also list the cases that passed.")
   parser:flag("--inline", "Run all scenarios in this process instead of"
               .. " one child process per scenario.")
   parser:option("--timeout", "Minutes a scenario may run in its child"
                 .. " process (default: smoke 15, standard 60, nightly"
                 .. " 240, soak its duration + 30; with soak longer than"
                 .. " the duration).")
      :argname("<minutes>"):convert(tonumber)
   parser:option("--duration", "Minutes tier soak runs (default 240).")
      :argname("<minutes>"):convert(tonumber)
   parser:option("--csv", "File for the samples of tier soak (CSV).")
      :argname("<file>")
   parser:option("--child", "Run only this scenario (used internally for"
                 .. " the child processes)."):hidden(true)
   local options = parser:parse()
   options.tier = options.tier or "smoke"
   if options.timeout and options.timeout <= 0 then
      parser:error("--timeout must be a positive number of minutes")
   end
   if options.duration and options.duration <= 0 then
      parser:error("--duration must be a positive number of minutes")
   end
   -- The child of tier soak runs for the duration and a little more.
   local duration = options.duration or defaultSoakMinutes
   if options.tier == "soak" and options.timeout
      and options.timeout <= duration then
      parser:error(string.format("--timeout (%g min) must be longer than"
                                 .. " the run time of tier soak (%g min)",
                                 options.timeout, duration))
   end
   if options.only then
      if options.tier == "soak" then
         parser:error("--only cannot be used with tier soak, which runs"
                      .. " only scenario soak")
      end
      local list, err = parseOnly(options.only)
      if not list then
         parser:error(err)
      end
      options.only = list
   end
   if options.child and not isScenario(options.child) then
      parser:error("unknown scenario '" .. options.child .. "'")
   end
   return options
end

-- Closes all handles in reverse order of opening. Errors while closing
-- are reported, but not raised.
local function closeAll(handles)
   for i = #handles, 1, -1 do
      local ok, err = pcall(handles[i].close, handles[i])
      if not ok then
         io.stderr:write("warning: close failed: ", tostring(err), "\n")
      end
   end
end

-- Runs prep/<dbms>.lua, if there is one, and registers its teardown in
-- 'cleanups', unless --keep is given; nothing in a child process.
-- admin holds the admin connection (conn) and a function that opens it
-- again (reopen): the teardown reopens it if the run has closed it
-- meanwhile (see releaseConnections). Returns true, or nil and an error.
local function runPrep(options, config, values, admin, cleanups)
   if options.child then
      return true   -- the parent process prepared the environment
   end
   local name = "prep." .. options.dbms
   if not package.searchpath(name, package.path) then
      print("prep:   nothing to prepare for this DBMS")
      return true
   end
   local prep = require(name)
   local state, err = prep.setup(admin.conn, config, values)
   if not state then
      return nil, "prep failed: " .. tostring(err)
   end
   print("prep:   " .. state.summary)
   if options.keep then
      report.print("note:   ", "--keep given, test environment stays in"
                   .. " place", "note")
      return true
   end
   cleanups[#cleanups + 1] = function()
      if not admin.conn then
         local conn, reopenErr = admin.reopen()
         if not conn then
            return nil, reopenErr
         end
         admin.conn = conn
      end
      local ok, teardownErr = prep.teardown(admin.conn, state)
      if ok then
         print("teardown: done")
      end
      return ok, teardownErr
   end
   return true
end

-- Runs the registered cleanup functions in reverse order and prints a
-- failed one as an ERROR line. Returns true if all of them succeeded.
local function runCleanups(cleanups)
   local allOk = true
   for i = #cleanups, 1, -1 do
      local ok, result, err = pcall(cleanups[i])
      if not ok or not result then
         report.print("ERROR:  ", "cleanup failed: "
                      .. tostring(ok and err or result), "fail")
         allOk = false
      end
   end
   return allOk
end

-- Runs one scenario on the connections of the session and prints its
-- result; the caller prints the "scenario <name>:" line. A scenario
-- that skips itself returns "skipped" and the reason. Returns true if
-- the scenario passed, "skipped" if it skipped itself, false if it
-- failed, and "error" if it could not be judged: an error escaped
-- scenario.run (printed with its traceback, so a driver that raises can
-- be told from a bug of the suite), or the state of the session could
-- not be read. A failure wins over an error.
local function runScenario(name, options, session)
   local scenario = require("scenarios." .. name)
   local extra = session.extra
   local ctx = {
      tier = options.tier,
      testUser = extra.testUser,
      smallTablespace = extra.smallTablespace,
      openTestConnection = extra.openTestConnection,
      newEnvironment = extra.newEnvironment,
      openFailingConnection = extra.openFailingConnection,
      openUserConnection = extra.openUserConnection,
      laneSpec = extra.laneSpec,
      -- The database allows one process at a time (config.exclusiveFile).
      exclusiveFile = session.exclusiveFile,
      soakMinutes = options.duration or defaultSoakMinutes,
      csvPath = options.csv,
      backend = session.backend,
      testConn = session.testConn,
      adminConn = session.adminConn,
      driver = session.driver,
      -- Growth of server counters the cases accepted, by counter label
      -- (phases.judgeGrowth).
      allowedGrowth = {},
   }
   -- Server counters before and after the scenario: what the scenario
   -- left open fails it, also one without leak phases.
   local snapOk, before = pcall(phases.snapshot, ctx)
   -- Key of backend.memoryLimits.
   phases.scenario = name
   local ok, result, err = xpcall(scenario.run, debug.traceback, ctx)
   phases.scenario = nil
   local leftOpen
   if snapOk and before then
      local after
      snapOk, after = pcall(phases.snapshot, ctx)
      if snapOk then
         leftOpen = phases.judgeGrowth(ctx, before, after, name)
      else
         before = after
      end
   end
   -- Without the state of the session the scenario cannot be judged.
   local noVerdict = false
   if not snapOk then
      report.print("  ERROR: ", "cannot read the session state: "
                   .. tostring(before), "fail")
      noVerdict = true
   end
   if not ok then
      report.print("  ERROR: ", "error in the scenario: " .. tostring(result),
                   "fail")
      -- What the scenario left open is a failure, which wins.
      if leftOpen then
         return false
      end
      return "error"
   end
   if result == "skipped" then
      report.print("  ", "skipped: " .. tostring(err), "skip")
      if leftOpen then
         return false
      end
      return noVerdict and "error" or "skipped"
   end
   if not result then
      report.print("  FAILED: ", err, "fail")
      return false
   end
   if leftOpen then
      return false
   end
   if noVerdict then
      return "error"
   end
   report.print("  ", "passed" .. (err and (" (" .. err .. ")") or ""),
                "pass")
   return true
end

-- The result of a run of scenarios: true, or nil, a message and the
-- exit code: exitFailure if a scenario failed, else exitNoVerdict if a
-- scenario ended with an error. The skipped scenarios are listed
-- before, as a line of their own.
local function runResult(failed, skipped, errors)
   if #skipped > 0 then
      report.print("", "skipped scenarios: " .. table.concat(skipped, ", "),
                   "skip")
   end
   local parts = {}
   if #failed > 0 then
      parts[#parts + 1] = "failed scenarios: " .. table.concat(failed, ", ")
   end
   if #errors > 0 then
      parts[#parts + 1] = "scenarios with errors: "
         .. table.concat(errors, ", ")
   end
   if #parts > 0 then
      return nil, table.concat(parts, "; "),
         #failed > 0 and exitFailure or exitNoVerdict
   end
   return true
end

-- Runs all scenarios in this process, one after the other on the
-- connections of the session. Returns what runResult returns.
local function runInline(options, session)
   local failed, skipped, errors = {}, {}, {}
   for _, name in ipairs(scenariosOf(options)) do
      print(string.format("scenario %s:", name))
      local result = runScenario(name, options, session)
      if result == "skipped" then
         skipped[#skipped + 1] = name
      elseif result == "error" then
         errors[#errors + 1] = name
      elseif not result then
         failed[#failed + 1] = name
      end
   end
   return runResult(failed, skipped, errors)
end

local function minutesText(minutes)
   return string.format("%g min", minutes)
end

-- Exit codes of a crashed process on Windows (NTSTATUS, and 3 for
-- abort), and signals that end a process elsewhere.
local crashNames = {
   [0x00000003] = "abort",
   [0xC0000005] = "access violation",
   [0xC00000FD] = "stack overflow",
   [0xC0000374] = "heap corruption",
   [0xC0000409] = "stack buffer overrun or fail fast",
}
local signalNames = {
   [6] = "SIGABRT", [9] = "SIGKILL", [11] = "SIGSEGV", [15] = "SIGTERM",
}

-- How a child process ended that neither passed nor failed.
local function describeCrash(code, signal)
   if signal and signal ~= 0 then
      local signalName = signalNames[signal]
      return "ended by signal " .. tostring(signal)
         .. (signalName and (" (" .. signalName .. ")") or "")
   end
   code = (code or 0) & 0xFFFFFFFF
   local name = crashNames[code]
   return string.format("exit code 0x%08X%s", code,
                        name and (" (" .. name .. ")") or "")
end

-- Runs one scenario in a child process: the same interpreter and script
-- with --child <name>; stdin, stdout and stderr are inherited, so the
-- child prints its results itself. Stops the child after 'seconds'.
-- Returns a table with code, signal and killed (true if stopped), or nil
-- and an error message.
local function spawnScenario(uv, options, name, seconds)
   local exe, exeErr = uv.exepath()
   if not exe then
      return nil, "cannot find the Lua interpreter: " .. tostring(exeErr)
   end
   local args = { arg[0], options.dbms, options.tier, "--child", name }
   if options.verbose then
      args[#args + 1] = "--verbose"
   end
   for _, option in ipairs({ "duration", "csv" }) do
      if options[option] then
         args[#args + 1] = "--" .. option
         args[#args + 1] = tostring(options[option])
      end
   end
   local result = {}
   local timer = uv.new_timer()
   local handle, spawnErr
   handle, spawnErr = uv.spawn(exe, { args = args, stdio = { 0, 1, 2 } },
      function(code, signal)
         result.code, result.signal = code, signal
         timer:stop()
         timer:close()
         handle:close()
      end)
   if not handle then
      timer:close()
      return nil, "cannot start a child process: " .. tostring(spawnErr)
   end
   -- The loop caches its time and updates it only while it runs; after
   -- a long time without uv.run the timer would be due at once.
   uv.update_time()
   timer:start(math.max(1, math.floor(seconds * 1000)), 0, function()
      result.killed = true
      handle:kill("sigkill")
   end)
   uv.run("default")
   return result
end

-- Evaluates how a child process ended and prints what the child could
-- not print itself. Returns nil if the scenario passed, "skipped" if it
-- skipped itself, "error" if the child ended without a verdict
-- (exitNoVerdict), otherwise the entry for the list of failed
-- scenarios.
local function childOutcome(name, result, minutes)
   if result.killed then
      report.print("  HANGING: ", string.format("no result after %s, child"
                   .. " process stopped", minutesText(minutes)), "fail")
      return name .. " (stopped)"
   end
   if result.signal == nil or result.signal == 0 then
      if result.code == exitOk then
         return nil
      elseif result.code == exitChildSkipped then
         return "skipped"
      elseif result.code == exitFailure then
         return name
      elseif result.code == exitNoVerdict then
         report.print("  ERROR: ", "no verdict on the scenario (setup or"
                      .. " internal error), see the message above", "fail")
         return "error"
      end
   end
   report.print("  CRASHED: ", describeCrash(result.code, result.signal),
                "fail")
   return name .. " (crashed)"
end

-- Runs each scenario in a child process of its own. A crash or a hang
-- ends only that scenario. Returns what runResult returns.
local function runIsolated(options, uv, minutes)
   local failed, skipped, errors = {}, {}, {}
   for _, name in ipairs(scenariosOf(options)) do
      print(string.format("scenario %s:", name))
      -- The child writes to the same stdout, so everything printed here
      -- must be out first.
      io.stdout:flush()
      local result, err = spawnScenario(uv, options, name, minutes * 60)
      local entry
      if result then
         entry = childOutcome(name, result, minutes)
      else
         report.print("  ERROR: ", err, "fail")
         entry = "error"
      end
      if entry == "skipped" then
         skipped[#skipped + 1] = name
      elseif entry == "error" then
         errors[#errors + 1] = name
      elseif entry then
         failed[#failed + 1] = entry
      end
   end
   return runResult(failed, skipped, errors)
end

-- The text of the run header line "encryption:" for the test
-- connection conn: what backend.encryption(conn) returns, or
-- "unknown (<reason>)" if it returns nil and a reason or raises an
-- error. Information only, it never stops the run.
local function encryptionText(backend, conn)
   local ok, text, reason = pcall(backend.encryption, conn)
   if not ok then
      reason, text = text, nil
   end
   if text == nil then
      reason = tostring(reason or "no reason given"):gsub("%s+$", "")
      return string.format("unknown (%s)", reason)
   end
   return tostring(text)
end

-- Loads config, backend and driver, opens the connections and runs the
-- prep step. Every opened handle is appended to 'handles', so the caller
-- can close them in any case. A child process (--child) prints nothing
-- and skips the prep step. Returns a session table, or nil, an error
-- message and the exit code: exitFailure if the driver does not match
-- its backend (a verdict on the driver), else exitNoVerdict.
local function openSession(options, handles, cleanups)
   local say = options.child and function() end or print
   local config, configErr = settings.loadModule("config", options.dbms)
   if not config then
      return nil, configErr
   end
   local backend, backendErr = settings.loadModule("backend",
                                                     options.dbms)
   if not backend then
      return nil, backendErr
   end
   local limitsOk, limitsErr = phases.checkMemoryLimits(backend)
   if not limitsOk then
      return nil, limitsErr
   end
   local values, valuesErr = settings.read(config)
   if not values then
      return nil, valuesErr
   end

   say(string.format("dbms:   %s (%s)", options.dbms, config.driverModule))
   say(string.format("tier:   %s", options.tier))
   if options.only then
      say("only:   " .. table.concat(options.only, ", "))
   end
   if not values.admin and not options.child then
      report.print("note:   ", "no admin credentials set, scenarios"
                   .. " requiring admin access will be skipped", "note")
   end

   local okDriver, driver = pcall(require, config.driverModule)
   if not okDriver then
      return nil, string.format("cannot load driver %s: %s",
                                config.driverModule, tostring(driver))
   end
   local env, envErr = driver[config.driverName]()
   if not env then
      return nil, "cannot create environment: " .. tostring(envErr)
   end
   handles[#handles + 1] = env

   local adminConn
   local admin = {}
   if values.admin then
      local adminErr
      adminConn, adminErr = settings.connect(env, backend, values.admin,
                                             "admin")
      if not adminConn then
         return nil, adminErr
      end
      handles[#handles + 1] = adminConn
      admin.conn = adminConn
      admin.reopen = function()
         local conn, reopenErr = settings.connect(env, backend, values.admin,
                                                  "admin")
         if conn then
            handles[#handles + 1] = conn
         end
         return conn, reopenErr
      end
      if values.admin.user then
         say(string.format("admin:  connected as %s", values.admin.user))
      else
         say("admin:  second connection to the test database")
      end
      local prepOk, prepErr = runPrep(options, config, values, admin,
                                      cleanups)
      if not prepOk then
         return nil, prepErr
      end
   end

   local testConn, testErr = settings.connect(env, backend, values.test,
                                              "test")
   if not testConn then
      return nil, testErr
   end
   handles[#handles + 1] = testConn
   if values.test.user then
      say(string.format("test:   connected as %s to %s", values.test.user,
                        backend.sourceName(values.test)))
   else
      say(string.format("test:   connected to %s",
                        backend.sourceName(values.test)))
   end

   -- The driver must offer what the backend declares (bind API,
   -- options); otherwise the run stops here with a verdict on the
   -- driver.
   local api, apiErr, unchecked = dbutil.checkDriverApi(backend, driver,
                                                         testConn)
   if not api and unchecked then
      return nil, "cannot check the driver API: " .. apiErr
   elseif not api then
      report.print("api:    ", "FAILED: " .. apiErr, "fail")
      return nil, "driver API: " .. apiErr, exitFailure
   end
   say("api:    " .. api)

   local numbers, numbersErr = settings.useExactNumbers(testConn)
   if not numbers then
      return nil, numbersErr
   end
   say(string.format("numbers: %s", numbers))

   local version, versionErr = dbutil.queryValue(testConn,
                                                 backend.versionQuery)
   if not version then
      return nil, "cannot query server version: " .. tostring(versionErr)
   end
   say(string.format("server: %s", version))
   -- Once, in the parent process only: a child would query for nothing.
   if backend.encryption and not options.child then
      say("encryption: " .. encryptionText(backend, testConn))
   end

   -- Lets scenarios open more test connections without handing out the
   -- credentials.
   local extra = {
      -- The owner of the test tables: the test user, or for a DBMS
      -- without users the schema of config.testSchema.
      testUser = values.test.user or config.testSchema,
      -- The small tablespace of the prep step, if it ran.
      smallTablespace = values.admin and config.tablespaceName or nil,
      -- A test connection on otherEnv, or on the environment of the run;
      -- change (optional) replaces some of the test settings, e.g. the
      -- file of a file DBMS.
      openTestConnection = function(otherEnv, change)
         local testValues = values.test
         if change then
            testValues = {}
            for key, value in pairs(values.test) do
               testValues[key] = value
            end
            for key, value in pairs(change) do
               testValues[key] = value
            end
         end
         return settings.connect(otherEnv or env, backend, testValues,
                                 "extra test")
      end,
      -- A new environment of the driver, or nil and an error message.
      newEnvironment = function()
         return driver[config.driverName]()
      end,
      -- A connect that must fail, on otherEnv or the environment of the
      -- run; returns what env:connect returns. kind is the name of an
      -- entry of backend.failingConnects, whose field change replaces
      -- some of the test settings, e.g. a user that does not exist or a
      -- port without listener. Never a wrong password of the test user:
      -- that may lock it.
      openFailingConnection = function(kind, otherEnv)
         local entry
         for _, candidate in ipairs(backend.failingConnects or {}) do
            if candidate.name == kind then
               entry = candidate
            end
         end
         if not entry then
            error("unknown kind of failing connection: " .. tostring(kind))
         end
         local failing = {}
         for key, value in pairs(values.test) do
            failing[key] = value
         end
         for key, value in pairs(entry.change) do
            failing[key] = value
         end
         return (otherEnv or env):connect(settings.connectArgs(backend,
                                                               failing))
      end,
      -- A connection to the test database as another user, e.g. one a
      -- scenario created itself, on otherEnv or the environment of the
      -- run; returns what env:connect returns.
      openUserConnection = function(user, password, otherEnv)
         local other = {}
         for key, value in pairs(values.test) do
            other[key] = value
         end
         other.user, other.password = user, password
         return (otherEnv or env):connect(settings.connectArgs(backend,
                                                               other))
      end,
      -- What a lane needs to open a test connection itself (laneconn.lua):
      -- the DBMS and the module paths, no credentials.
      laneSpec = {
         dbms = options.dbms,
         path = package.path,
         cpath = package.cpath,
      },
   }
   return {
      driver = driver,
      backend = backend,
      testConn = testConn,
      adminConn = adminConn,
      admin = admin,
      exclusiveFile = config.exclusiveFile,
      extra = extra,
   }
end

-- Closes the test and admin connection of the parent process before the
-- child processes run, for a DBMS that lets only one process at a time
-- open its database file (config.exclusiveFile, e.g. DuckDB); otherwise
-- no child process could open it. The teardown opens the admin
-- connection again (runPrep). Returns true, or nil and an error message.
local function releaseConnections(session)
   for _, conn in ipairs({ session.testConn, session.admin.conn }) do
      local ok, err = conn:close()
      if not ok then
         return nil, "cannot close a connection of this process: "
            .. tostring(err)
      end
   end
   session.testConn, session.adminConn, session.admin.conn = nil, nil, nil
   return true
end

-- Main sequence of the parent process: opens the session, then runs the
-- scenarios in child processes or in this process. Returns true, or nil,
-- an error message and the exit code (exitNoVerdict if not given).
local function run(options, handles, cleanups)
   local session, err, code = openSession(options, handles, cleanups)
   if not session then
      return nil, err, code
   end
   if options.inline then
      print("mode:   all scenarios in this process (--inline)")
      return runInline(options, session)
   end
   local hasUv, uv = pcall(require, "luv")
   if not hasUv then
      report.print("mode:   ", "all scenarios in this process, luv is not"
                   .. " available", "note")
      return runInline(options, session)
   end
   local minutes = options.timeout or timeoutMinutes[options.tier]
      or (options.duration or defaultSoakMinutes) + soakExtraMinutes
   print(string.format("mode:   one process per scenario, timeout %s",
                       minutesText(minutes)))
   if session.exclusiveFile then
      local ok, releaseErr = releaseConnections(session)
      if not ok then
         return nil, releaseErr
      end
      report.print("note:   ", "connections of this process closed while"
                   .. " the scenarios run (the database allows one process"
                   .. " at a time)", "note")
   end
   return runIsolated(options, uv, minutes)
end

-- Windows: no error dialog when the process crashes, so the parent
-- reports the crash at once instead of waiting for the timeout. Needs
-- ffi; without it nothing changes.
local function suppressCrashDialog()
   if not isWindows then
      return
   end
   local hasFfi, ffi = pcall(require, "ffi")
   if not hasFfi then
      return
   end
   pcall(ffi.cdef, "unsigned int SetErrorMode(unsigned int uMode);")
   -- SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX
   -- | SEM_NOOPENFILEERRORBOX
   pcall(function() ffi.C.SetErrorMode(0x8003) end)
end

-- Child process (--child <scenario>): opens its own connections and runs
-- the one scenario. Returns the exit code: exitOk if it passed,
-- exitChildSkipped if it skipped itself, exitFailure if it failed or
-- the driver does not match its backend, exitNoVerdict if it could not
-- be judged.
local function childMain(options)
   suppressCrashDialog()
   -- Unbuffered, so nothing printed is lost if the process crashes.
   io.stdout:setvbuf("no")
   local handles = {}
   local ok, code = pcall(function()
      local session, err, sessionCode = openSession(options, handles)
      if not session then
         io.stderr:write("error: ", tostring(err), "\n")
         return sessionCode or exitNoVerdict
      end
      local result = runScenario(options.child, options, session)
      if result == "skipped" then
         return exitChildSkipped
      elseif result == "error" then
         return exitNoVerdict
      elseif result then
         return exitOk
      end
      return exitFailure
   end)
   closeAll(handles)
   if not ok then
      io.stderr:write("internal error: ", tostring(code), "\n")
      return exitNoVerdict
   end
   return code
end

-- Prints the end time and the run time since 'started' (from os.time).
local function printEnd(started)
   local finished = os.time()
   local seconds = math.floor(os.difftime(finished, started))
   print(string.format("end:    %s, run time %d:%02d:%02d",
                       os.date("%Y-%m-%d %H:%M:%S", finished),
                       seconds // 3600, seconds % 3600 // 60, seconds % 60))
end

local function main()
   local options = parseArguments()
   report.verbose = options.verbose
   if options.child then
      os.exit(childMain(options))
   end

   local started = os.time()
   print("start:  " .. os.date("%Y-%m-%d %H:%M:%S", started))

   local handles = {}
   local cleanups = {}

   local ok, runOk, runErr, runCode = pcall(run, options, handles,
                                            cleanups)
   -- Cleanups need the open connections, so they run before closeAll.
   local cleanupOk = runCleanups(cleanups)
   closeAll(handles)

   printEnd(started)

   -- A failed cleanup gives no verdict; a failed scenario (runCode
   -- exitFailure) wins over it.
   if not ok then
      io.stderr:write("internal error: ", tostring(runOk), "\n")
      os.exit(exitNoVerdict)
   end
   if not runOk then
      io.stderr:write("error: ", tostring(runErr), "\n")
      os.exit(runCode or exitNoVerdict)
   end
   if not cleanupOk then
      os.exit(exitNoVerdict)
   end
   report.print("", "done", "pass")
   os.exit(exitOk)
end

main()
--------------------------------------------------------------------------------
