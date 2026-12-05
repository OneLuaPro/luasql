-- scenarios/threads.lua
-- Uses the driver from several threads at the same time, with Lua Lanes.
-- Each lane is a Lua state of its own with its own environment and
-- connection (laneconn.lua); LuaSQL objects cannot be passed between
-- lanes. The tasks of the lanes are in scenarios/threadsLane.lua.
-- Checks what only real threads can show: OCI calls from several
-- threads at once, one thread blocked in a call while others go on, and
-- the release of everything a lane left open when its Lua state ends.
--
-- Cases:
--   parallelQueries   N lanes query at the same time (conn:execute);
--                     sums and integer types must be right
--   parallelPrepared  the same with prepared statements and binds, and
--                     cursors with temporary CLOBs; no temporary LOB
--                     may stay in an open session; skipped without the
--                     bind API (conn:prepare and luasql.type)
--   parallelConnect   N lanes connect and close in a loop at the same
--                     time; the sessions must be gone afterwards
--   parallelWriters   N lanes raise the value of the same row by one at
--                     the same time, each in transactions that begin
--                     with the update (every second one is rolled
--                     back); they wait for the lock of the row (or of
--                     the file, with backend.threadsLockSetup); no lane
--                     may fail, and the value must be the number of
--                     commits
--   lockWait          lane A locks a row, lane B waits for it (FOR
--                     UPDATE WAIT), lane C queries meanwhile; C must
--                     finish while B waits, B gets the row after A's
--                     commit
--   deadlock          two lanes lock two rows in opposite order: one
--                     gets backend.deadlockError, its session works on
--                     and its first update stays (only the statement is
--                     rolled back); the other one waits until the victim
--                     rolls back, then goes on. Where the DBMS ends the
--                     whole transaction of the victim
--                     (backend.deadlockAborts), checked in full and
--                     reported as a limit: the victim gets
--                     deadlockError, the survivor commits, the commit of
--                     the victim gives what the key says (commit, and
--                     the message commitError), and the server holds
--                     the survivor's values only
--   killDuringCall    the session of a lane that sleeps on the server
--                     is killed: the call must come back with a lost
--                     connection error at once, close must work
--   laneErrorCleanup  a lane raises an error with a connection, a
--                     statement and a cursor open: they must be released
--                     when its Lua state ends (no session left); without
--                     the bind API without the statement
--   laneEndCleanup    the same for a lane that ends normally
--   envNotSendable    sending an environment through a linda must fail
--                     cleanly; the environment works on (checked also
--                     when the send worked, before the case fails)
--
-- Phase:
--   laneLoop  a pool of N lanes; per iteration each connects, queries
--             and closes;
--             checks memory of the process (the lanes are part of it)
--             and the sessions of the test user
--
-- Cancelling a lane does not interrupt a call inside the driver: Lanes
-- can only stop a lane between Lua instructions. Not tested here.
--
-- For a DBMS without sessions (e.g. SQLite) the cases that count
-- sessions count backend.leftoverCounter instead, e.g. the locks other
-- connections hold on the file. With backend.threadsLockSetup the lanes
-- of lockWait set their wait time for locks first (a busy timeout).
--
-- A case that fails with the error of backend.threadsLimits[<case>]
-- (a Lua pattern in field error) is a limit with its reason: e.g. in
-- Firebird with SNAPSHOT a transaction that waited for a row lock
-- cannot change the row after the holder committed.
--
-- Skipped without Lanes, without ctx.laneSpec or without the queries
-- of the backend (offsetQuery, multiRowQuery; with the bind API also
-- offsetBindQuery and clobRowsQuery); lockWait and deadlock are
-- skipped without the threads table. Cases that count sessions or kill
-- one need the admin connection. A driver without the bind API (e.g.
-- luasql.ado) runs every case except parallelPrepared, and the phase.

local dbutil = require("dbutil")
local phases = require("phases")
local report = require("report")

local threads = {}

-- Lanes per case and per iteration of the phase, per tier.
local laneCounts = { smoke = 2, standard = 4, nightly = 8 }

-- Queries per lane in parallelQueries and parallelPrepared.
local queryRounds = { smoke = 50, standard = 200, nightly = 1000 }

-- Connects per lane in parallelConnect.
local connectRounds = { smoke = 5, standard = 20, nightly = 50 }

-- Transactions per lane in parallelWriters; few, because with SQLite
-- each commit writes the file (with Oracle the waits for the row lock
-- are short).
local writerRounds = { smoke = 20, standard = 100, nightly = 250 }

-- Iterations of phase laneLoop, and queries per lane and iteration.
local iterations = { smoke = 20, standard = 200, nightly = 1000 }
local loopRounds = 5

-- Rows per query of the query tasks (as in threadsLane.lua).
local rowsPerQuery = 3

-- CLOB cursors of parallelPrepared: rows, characters added per row.
local clobRows, clobSize = 5, 100

-- Seconds: a lane for its work, a message of a lane, the WAIT of the
-- waiting lane, until a deadlock must be detected, how long the
-- survivor must still wait after it, the sleep killDuringCall
-- interrupts, until the sessions of ended lanes must be gone.
local laneSeconds = 300
local messageSeconds = 30
-- The longest wait of a writer in parallelWriters for a lock.
local writerWaitSeconds = 60
local lockWaitSeconds = 30
local deadlockSeconds = 60
local stillWaitingSeconds = 1
local sleepSeconds = 20
local releaseSeconds = 15

-- Lane states that have ended.
local ended = { done = true, error = true, cancelled = true, killed = true }

-- Wall clock time in seconds, from luv if there.
local hasUv, uv = pcall(require, "luv")
local function now()
   if hasUv then
      return uv.hrtime() / 1e9
   end
   return os.time()
end

-- The configured Lanes module and the lane generator, set by loadLanes.
local lanes, laneGen

-- Runs a task of scenarios/threadsLane.lua. Lanes copies this function
-- into each lane, so it uses no upvalues.
local function laneBody(spec, task, ...)
   package.path, package.cpath = spec.path, spec.cpath
   return require("scenarios.threadsLane")[task](spec, ...)
end

-- Loads and configures Lanes once. Returns true, or nil and why not.
local function loadLanes()
   if lanes then
      return true
   end
   local ok, module = pcall(require, "lanes")
   if not ok then
      return nil, "Lanes is not available"
   end
   local configured = module
   if type(module.configure) == "function" then
      ok, configured = pcall(module.configure)
      if not ok then
         return nil, "lanes.configure() failed: " .. tostring(configured)
      end
   end
   lanes = configured
   laneGen = lanes.gen("*", laneBody)
   return true
end

-- Count with a noun, singular for 1: "1 limit", "2 limits".
local function plural(count, noun)
   return string.format("%d %s%s", count, noun, count == 1 and "" or "s")
end

-- Raises an error if a LuaSQL call failed, otherwise returns its result;
-- what names the call in the message.
local function check(what, value, err)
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

-- Raises an error unless err is a lost connection error.
local function expectLost(ctx, what, err)
   for _, pattern in ipairs(ctx.backend.lostConnectionErrors or {}) do
      if tostring(err):find(pattern) then
         return
      end
   end
   error(what .. ": unexpected error: " .. tostring(err), 0)
end

-- Sum of the values of the query tasks of lane 'tag' over 'rounds'.
local function expectedSum(tag, rounds)
   local base = tag * 1000000
   return rowsPerQuery * (base * rounds + rounds * (rounds + 1) // 2)
      + rounds * rowsPerQuery * (rowsPerQuery + 1) // 2
end

-- Starts a task in a new lane, not tracked (see start).
local function spawn(ctx, task, ...)
   return laneGen(ctx.laneSpec, task, ...)
end

-- Starts a task in a new lane; the lane is kept in ctx.lanes, so cleanUp
-- can wait for it.
local function start(ctx, task, ...)
   local handle = spawn(ctx, task, ...)
   ctx.lanes[#ctx.lanes + 1] = handle
   return handle
end

-- Waits for a lane to end and returns its results. Raises an error if it
-- failed or did not end within 'seconds'.
local function join(handle, seconds, what)
   local result = table.pack(handle:join(seconds))
   if result[1] == nil then
      if result[2] == "timeout" then
         error(string.format("%s: no result after %d s", what, seconds), 0)
      end
      error(what .. ": " .. tostring(result[2]), 0)
   end
   return table.unpack(result, 2, result.n)
end

-- Waits for message 'key' of a lane of the case and returns its value.
-- Raises an error if none comes within 'seconds' or a lane of the case
-- fails meanwhile.
local function waitMessage(ctx, key, seconds, what)
   local deadline = now() + seconds
   repeat
      local gotKey, value = ctx.linda:receive(0.2, key)
      if gotKey ~= nil then
         return value
      end
      for _, handle in ipairs(ctx.lanes) do
         if handle.status == "error" then
            local _, err = handle:join(0)
            error(string.format("%s: a lane failed: %s", what,
                                tostring(err)), 0)
         end
      end
   until now() >= deadline
   error(string.format("%s: no message after %d s", what, seconds), 0)
end

-- A session id a lane sent; kept so cleanUp can kill the session of a
-- lane that hangs.
local function track(ctx, sid)
   ctx.sids[#ctx.sids + 1] = sid
   return sid
end

local function adminValue(ctx, sql, what)
   local value, err = dbutil.queryValue(ctx.adminConn, sql)
   return math.tointeger(tonumber(check(what, value, err)))
end

-- What lanes may leave behind: the live sessions of the test user
-- (without killed ones), or for a DBMS without sessions the counter
-- backend.leftoverCounter (e.g. locks of other connections on a file).
local function liveSessions(ctx)
   if ctx.sessionQuery then
      return adminValue(ctx, ctx.sessionQuery, "count sessions")
   end
   return phases.readCounter(ctx, ctx.backend.leftoverCounter)
end

-- What liveSessions must be back at after a case: its value now, or the
-- idle value of a counter that only says whether something is held
-- (e.g. a lock), so that something left by an earlier case counts too.
local function baseSessions(ctx)
   local counter = ctx.backend.leftoverCounter
   if not ctx.sessionQuery and counter.idle then
      return counter.idle
   end
   return liveSessions(ctx)
end

-- Name of what liveSessions counts, for messages.
local function leftoverLabel(ctx)
   if ctx.sessionQuery then
      return "sessions of the test user"
   end
   return ctx.backend.leftoverCounter.label
end

-- Waits until the live sessions of the test user are back at 'base',
-- with a full GC per try: the Lua state of an ended lane may be closed
-- only when its handle is collected. Raises an error if they are not.
local function expectSessionsBack(ctx, base, what)
   local deadline = now() + releaseSeconds
   local count = liveSessions(ctx)
   while count > base and now() < deadline do
      collectgarbage("collect")
      lanes.sleep(0.2)
      count = liveSessions(ctx)
   end
   expect(count <= base, string.format("%s: %d %s after %d s, expected %d",
                                       what, count, leftoverLabel(ctx),
                                       releaseSeconds, base))
end

-- Waits until session sid of lane 'handle' waits for a lock of session
-- 'blocker'. Without the admin connection it waits a second instead.
local function waitBlocked(ctx, handle, sid, blocker, what)
   local query = ctx.backend.blockingSessionQuery
   if not ctx.adminConn or not query then
      lanes.sleep(1)
      return
   end
   local deadline = now() + messageSeconds
   while adminValue(ctx, string.format(query, sid), "blocking session")
         ~= blocker do
      expect(not ended[handle.status], string.format("%s: the lane ended"
             .. " (%s) without waiting for session %d", what,
             tostring(handle.status), blocker))
      expect(now() < deadline, string.format("%s: not blocked by session"
                                             .. " %d after %d s", what,
                                             blocker, messageSeconds))
      lanes.sleep(0.1)
   end
end

-- Waits until session sid sleeps on the server (sleepBlock).
local function waitSleeping(ctx, sid, what)
   local query = string.format(ctx.backend.sleepingSessionQuery, sid)
   local deadline = now() + messageSeconds
   while adminValue(ctx, query, "session event") ~= 1 do
      expect(now() < deadline, string.format("%s: session not sleeping"
                                             .. " after %d s", what,
                                             messageSeconds))
      lanes.sleep(0.1)
   end
end

-- Kills session sid on the admin connection. Returns true, or nil and an
-- error message.
local function kill(ctx, sid)
   local backend = ctx.backend
   local serial, err = dbutil.queryValue(ctx.adminConn,
                                         string.format(backend.serialQuery,
                                                       sid))
   if not serial then
      return nil, err
   end
   return dbutil.exec(ctx.adminConn, string.format(backend.killSession, sid,
                                                   tonumber(serial)))
end

-- Makes v = 0 in both rows of the threads table again.
local function resetTable(ctx)
   check("reset table", dbutil.exec(ctx.testConn, ctx.backend.threadsReset))
end

-- Cases. Each returns nothing for a pass, or "limit" and the reason;
-- raises an error on failure.

local function parallelQueriesCase(ctx)
   local handles = {}
   for tag = 1, ctx.laneCount do
      handles[tag] = start(ctx, "queries", tag, ctx.queryRounds)
   end
   for tag, handle in ipairs(handles) do
      local sum, rows = join(handle, laneSeconds, "lane " .. tag)
      expect(rows == ctx.queryRounds * rowsPerQuery, string.format(
             "lane %d: %s rows, expected %d", tag, tostring(rows),
             ctx.queryRounds * rowsPerQuery))
      expect(sum == expectedSum(tag, ctx.queryRounds), string.format(
             "lane %d: sum %s, expected %d", tag, tostring(sum),
             expectedSum(tag, ctx.queryRounds)))
   end
end

-- The query of the "temp lobs" server counter, or nil.
local function tempLobQuery(ctx)
   for _, counter in ipairs(ctx.backend.serverCounters or {}) do
      if counter.label == "temp lobs" then
         return counter.query
      end
   end
   return nil
end

local function parallelPreparedCase(ctx)
   local rounds = ctx.queryRounds
   local handles = {}
   for tag = 1, ctx.laneCount do
      handles[tag] = start(ctx, "prepared", ctx.linda, tag, rounds,
                           clobRows, clobSize)
   end
   -- All lanes have done their work and wait with the session open.
   local ready = {}
   for _ = 1, ctx.laneCount do
      local entry = waitMessage(ctx, "ready", laneSeconds, "lanes ready")
      ready[#ready + 1] = entry
      track(ctx, entry.sid)
   end
   local query = tempLobQuery(ctx)
   if ctx.adminConn and query then
      for _, entry in ipairs(ready) do
         local count = adminValue(ctx, string.format(query, entry.sid),
                                  "temporary LOBs")
         expect(count == 0, string.format("lane %d: %d temporary LOBs left"
                                          .. " in the session", entry.tag,
                                          count))
      end
   end
   for tag = 1, ctx.laneCount do
      ctx.linda:send("go" .. tag, true)
   end
   local triangle = clobRows * (clobRows + 1) // 2
   local expectedChars = (rounds // 10) * clobSize * triangle
   for tag, handle in ipairs(handles) do
      local sum, rows, chars = join(handle, laneSeconds, "lane " .. tag)
      expect(rows == rounds * rowsPerQuery, string.format(
             "lane %d: %s rows, expected %d", tag, tostring(rows),
             rounds * rowsPerQuery))
      expect(sum == expectedSum(tag, rounds), string.format(
             "lane %d: sum %s, expected %d", tag, tostring(sum),
             expectedSum(tag, rounds)))
      expect(chars == expectedChars, string.format(
             "lane %d: %s CLOB characters, expected %d", tag,
             tostring(chars), expectedChars))
   end
end

local function parallelConnectCase(ctx)
   local base = baseSessions(ctx)
   local handles = {}
   for tag = 1, ctx.laneCount do
      handles[tag] = start(ctx, "connectLoop", ctx.connectRounds)
   end
   for tag, handle in ipairs(handles) do
      local rounds = join(handle, laneSeconds, "lane " .. tag)
      expect(rounds == ctx.connectRounds, string.format(
             "lane %d: %s rounds, expected %d", tag, tostring(rounds),
             ctx.connectRounds))
   end
   expectSessionsBack(ctx, base, "after the lanes")
end

local function parallelWritersCase(ctx)
   resetTable(ctx)
   local handles = {}
   for tag = 1, ctx.laneCount do
      handles[tag] = start(ctx, "writer", ctx.writerRounds,
                           writerWaitSeconds)
   end
   local commits = 0
   for tag, handle in ipairs(handles) do
      commits = commits + join(handle, laneSeconds, "lane " .. tag)
   end
   local valueNow, err = dbutil.queryValue(ctx.testConn, string.format(
      ctx.backend.threadsValue, 1))
   valueNow = tonumber(check("value of row 1", valueNow, err))
   expect(valueNow == commits, string.format("v of row 1 is %s after %d"
          .. " commits", tostring(valueNow), commits))
end

local function lockWaitCase(ctx)
   resetTable(ctx)
   local holder = start(ctx, "lockHolder", ctx.linda)
   local holderSid = track(ctx, waitMessage(ctx, "holder", messageSeconds,
                                            "lock holder"))
   local waiter = start(ctx, "lockWaiter", ctx.linda, lockWaitSeconds)
   local waiterSid = track(ctx, waitMessage(ctx, "waiter", messageSeconds,
                                            "waiting lane"))
   waitBlocked(ctx, waiter, waiterSid, holderSid, "waiting lane")

   -- A third lane works while B waits inside the driver.
   local tag = 99
   local querying = start(ctx, "queries", tag, loopRounds)
   local sum = join(querying, laneSeconds, "querying lane")
   expect(sum == expectedSum(tag, loopRounds), string.format(
          "querying lane: sum %s, expected %d", tostring(sum),
          expectedSum(tag, loopRounds)))
   expect(not ended[waiter.status], "the waiting lane ended before the"
          .. " lock was released (status " .. tostring(waiter.status) .. ")")
   if ctx.adminConn and ctx.backend.blockingSessionQuery then
      local blocker = adminValue(ctx, string.format(
         ctx.backend.blockingSessionQuery, waiterSid), "blocking session")
      expect(blocker == holderSid, "the waiting lane is no longer blocked"
             .. " by the holder (blocking session " .. tostring(blocker)
             .. ")")
   end

   ctx.linda:send("release", true)
   join(holder, messageSeconds, "lock holder")
   local value = join(waiter, lockWaitSeconds + messageSeconds,
                      "waiting lane")
   expect(value == 1, "waiting lane: v of row 1 is " .. tostring(value)
          .. ", expected 1 (the holder's commit)")
end

-- v of row id of the threads table on the server, read through the test
-- connection (autocommit on).
local function serverValue(ctx, id)
   local value, err = dbutil.queryValue(ctx.testConn, string.format(
      ctx.backend.threadsValue, id))
   check("read row " .. id, value, err)
   return math.tointeger(tonumber(value))
end

-- The deadlock where the DBMS ends the whole transaction of the victim
-- and frees its locks (backend.deadlockAborts: commit, what the
-- victim's conn:commit() must give; commitError, a pattern of its
-- message if commit is false; reason). The two results come in any
-- order: the victim gets deadlockError and commits as soon as it has
-- reported, the survivor gets its row, commits and reads its values;
-- the server holds the survivor's values in both rows, nothing of the
-- victim. All of it holds: the limit with the reason of the key.
local function deadlockAbortsCase(ctx, party, aborts)
   local victim, survivor
   for _ = 1, 2 do
      local result = waitMessage(ctx, "result", deadlockSeconds, "deadlock")
      expect(result ~= nil, string.format("no result of a lane within %d s",
                                          deadlockSeconds))
      if result.err then
         expect(victim == nil, string.format("both lanes got an error"
                   .. " (lane %d: %s; lane %d: %s)", victim and victim.me
                   or 0, victim and victim.err or "", result.me,
                   result.err))
         victim = result
         ctx.linda:send("commit" .. result.me, true)
      else
         expect(survivor == nil, "no lane got an error: the deadlock was"
                .. " not reported")
         survivor = result
      end
   end
   expect(victim.err:find(ctx.backend.deadlockError) ~= nil, string.format(
          "lane %d: unexpected error: %s", victim.me, victim.err))
   local role, committed, commitErr = join(party[victim.me], messageSeconds,
                                           "lane " .. victim.me)
   expect(role == "victim", string.format("lane %d returned %s", victim.me,
                                          tostring(role)))
   local what = string.format("lane %d: commit of the victim gave %s, %s",
                              victim.me, tostring(committed),
                              tostring(commitErr))
   if aborts.commit then
      expect(committed == true, what .. ", expected true")
   else
      expect(committed == false and type(commitErr) == "string"
                and commitErr ~= "",
             what .. ", expected false and a message (B1a)")
      expect(aborts.commitError == nil
                or commitErr:find(aborts.commitError) ~= nil,
             what .. ", expected the message " .. tostring(aborts.commitError))
   end
   local other = survivor.me
   local role2, v1, v2 = join(party[other], messageSeconds, "lane " .. other)
   expect(role2 == "survivor" and v1 == other and v2 == other,
          string.format("lane %d: %s, rows %s and %s, expected survivor"
                        .. " and %d in both", other, tostring(role2),
                        tostring(v1), tostring(v2), other))
   for id = 1, 2 do
      local value = serverValue(ctx, id)
      expect(value == other, string.format("row %d on the server is %s,"
                .. " expected %d (the survivor's commit, nothing of the"
                .. " victim)", id, tostring(value), other))
   end
   return "limit", aborts.reason
end

local function deadlockCase(ctx)
   resetTable(ctx)
   local party = {
      start(ctx, "deadlockParty", ctx.linda, 1, 1, 2),
      start(ctx, "deadlockParty", ctx.linda, 2, 2, 1),
   }
   local sid1 = track(ctx, waitMessage(ctx, "locked1", messageSeconds,
                                       "lane 1"))
   local sid2 = track(ctx, waitMessage(ctx, "locked2", messageSeconds,
                                       "lane 2"))
   -- Lane 1 waits for lane 2 first, then lane 2 closes the circle.
   ctx.linda:send("go1", true)
   waitBlocked(ctx, party[1], sid1, sid2, "lane 1")
   ctx.linda:send("go2", true)

   local aborts = ctx.backend.deadlockAborts
   if aborts then
      return deadlockAbortsCase(ctx, party, aborts)
   end
   local first = waitMessage(ctx, "result", deadlockSeconds, "deadlock")
   if first.err == nil then
      -- The other lane must have got an error; its locks were released
      -- too early.
      local next = waitMessage(ctx, "result", messageSeconds, "deadlock")
      error(string.format("lane %d got its row before lane %d rolled back"
                          .. " (lane %d: %s); the victim of a deadlock"
                          .. " must keep its locks", first.me, next.me,
                          next.me, tostring(next.err or "no error")), 0)
   end
   expect(first.err:find(ctx.backend.deadlockError) ~= nil, string.format(
          "lane %d: unexpected error: %s", first.me, first.err))
   expect(first.own == first.me, string.format(
          "lane %d: after the deadlock error its first update reads %s,"
          .. " expected %d (only the statement is rolled back)", first.me,
          tostring(first.own), first.me))
   local other = 3 - first.me
   local early = ctx.linda:receive(stillWaitingSeconds, "result")
   expect(early == nil, string.format("lane %d went on before lane %d"
                                      .. " rolled back", other, first.me))

   ctx.linda:send("rollback" .. first.me, true)
   local second = waitMessage(ctx, "result", messageSeconds,
                              "after the rollback")
   expect(second.err == nil, string.format("lane %d: %s", second.me,
                                           tostring(second.err)))
   local role = join(party[first.me], messageSeconds, "lane " .. first.me)
   expect(role == "victim", string.format("lane %d returned %s", first.me,
                                          tostring(role)))
   local role2, v1, v2 = join(party[other], messageSeconds, "lane " .. other)
   expect(role2 == "survivor" and v1 == other and v2 == other,
          string.format("lane %d: %s, rows %s and %s, expected survivor"
                        .. " and %d in both", other, tostring(role2),
                        tostring(v1), tostring(v2), other))
end

local function killDuringCallCase(ctx)
   local base = baseSessions(ctx)
   local handle = start(ctx, "sleeper", ctx.linda, sleepSeconds)
   local sid = track(ctx, waitMessage(ctx, "sleeper", messageSeconds,
                                      "sleeping lane"))
   waitSleeping(ctx, sid, "sleeping lane")
   -- A session only marked for the kill counts as killed; the lane must
   -- get its error within the time checked below just the same.
   local killed, killErr = kill(ctx, sid)
   local marked = ctx.backend.killMarkedError
   if not killed and not (marked and tostring(killErr):find(marked)) then
      error("kill session: " .. tostring(killErr), 0)
   end
   local started = now()
   local result = join(handle, sleepSeconds + messageSeconds,
                       "sleeping lane")
   local seconds = now() - started
   expect(not result.ok, "the sleep came back without an error after the"
          .. " kill")
   expectLost(ctx, "the sleep after the kill", result.err)
   expect(seconds < sleepSeconds / 2, string.format(
          "the lane needed %.1f s after the kill (sleep of %d s)", seconds,
          sleepSeconds))
   expect(not result.ok2, "a call after the kill worked")
   expectLost(ctx, "a call after the kill", result.err2)
   expect(result.closed, "close after the kill: " .. result.closeErr)
   expectSessionsBack(ctx, base, "after the lane")
end

-- Runs a task that leaves objects open in a lane that is not tracked,
-- so nothing keeps it once it has ended. Raises an error unless it ended
-- as expected: with the planned error, or with "ended".
local function runAndDrop(ctx, task, failing)
   local handle = spawn(ctx, task)
   local result = table.pack(handle:join(laneSeconds))
   if failing then
      expect(result[1] == nil and tostring(result[2]):find("planned error")
             ~= nil, "lane: expected the planned error, got "
             .. tostring(result[2]))
   else
      expect(result[1] == true and result[2] == "ended",
             "lane: unexpected result " .. tostring(result[2]))
   end
end

local function laneErrorCleanupCase(ctx)
   local base = baseSessions(ctx)
   runAndDrop(ctx, "errorWithOpen", true)
   dbutil.scrubStack()
   expectSessionsBack(ctx, base, "after the lane ended")
end

local function laneEndCleanupCase(ctx)
   local base = baseSessions(ctx)
   runAndDrop(ctx, "endWithOpen", false)
   dbutil.scrubStack()
   expectSessionsBack(ctx, base, "after the lane ended")
end

-- A driver written in Lua (luasql.ado) has a table as environment,
-- which a linda copies: the original must work on all the same, then
-- the case fails (a limit of the backend, threadsLimits).
local function envNotSendableCase(ctx)
   local env = check("new environment", ctx.newEnvironment())
   local ok, sent = pcall(ctx.linda.send, ctx.linda, "env", env)
   local copied = ok and sent
   if copied then
      pcall(ctx.linda.receive, ctx.linda, 0, "env")
   end
   -- The environment works on.
   local conn = check("connect", ctx.openTestConnection(env))
   local value, err = dbutil.queryValue(conn, ctx.backend.singleRowQuery)
   check("query", value, err)
   check("close connection", conn:close())
   check("close environment", env:close())
   if copied then
      error("sending an environment through a linda worked, expected an"
            .. " error", 0)
   end
end

-- Backend keys of the cases that use the threads table, and of the
-- cases that count what lanes leave behind (needsLeftovers).
local tableKeys = { "threadsTableCreate", "threadsTableDrop", "threadsFill",
                    "threadsReset", "threadsUpdate", "threadsValue" }

local caseList = {
   { name = "parallelQueries", run = parallelQueriesCase },
   { name = "parallelPrepared", run = parallelPreparedCase,
     usesBindApi = true },
   { name = "parallelConnect", run = parallelConnectCase,
     needsAdmin = true, needsLeftovers = true },
   { name = "parallelWriters", run = parallelWritersCase, needsTable = true,
     needs = { "threadsIncrement" } },
   { name = "lockWait", run = lockWaitCase, needsTable = true,
     needs = { "threadsLockWait" } },
   { name = "deadlock", run = deadlockCase, needsTable = true,
     needs = { "deadlockError" } },
   { name = "killDuringCall", run = killDuringCallCase, needsAdmin = true,
     needsLeftovers = true,
     needs = { "killSession", "serialQuery", "lostConnectionErrors",
               "sleepingSessionQuery", "sleepBlock" } },
   { name = "laneErrorCleanup", run = laneErrorCleanupCase,
     needsAdmin = true, needsLeftovers = true },
   { name = "laneEndCleanup", run = laneEndCleanupCase, needsAdmin = true,
     needsLeftovers = true },
   { name = "envNotSendable", run = envNotSendableCase },
}

-- Lanes of ctx.lanes that have not ended.
local function runningLanes(ctx)
   local running = {}
   for k, handle in ipairs(ctx.lanes) do
      if not ended[handle.status] then
         running[#running + 1] = k
      end
   end
   return running
end

-- Ends the lanes a case left running: a lane waiting for a message gets
-- "abort", a lane that hangs in a call is freed by killing the sessions
-- the case knows (admin connection). Returns a warning for lanes that
-- still run, or nil.
local function cleanUp(ctx)
   local running = runningLanes(ctx)
   if #running > 0 then
      for _ = 1, #running do
         ctx.linda:send("abort", true)
      end
      for _, k in ipairs(running) do
         ctx.lanes[k]:join(2)
      end
      running = runningLanes(ctx)
   end
   if #running > 0 and ctx.adminConn and ctx.backend.killSession then
      for _, sid in ipairs(ctx.sids) do
         kill(ctx, sid)
      end
      for _, k in ipairs(running) do
         ctx.lanes[k]:join(messageSeconds)
      end
      running = runningLanes(ctx)
   end
   ctx.lanes, ctx.sids = {}, {}
   -- Messages left over must not reach the next case.
   ctx.linda = lanes.linda()
   collectgarbage("collect")
   if #running > 0 then
      return plural(#running, "lane") .. " still running after the case"
   end
   return nil
end

-- Why a case is skipped, or nil.
local function skipReason(ctx, case)
   if case.usesBindApi and not dbutil.hasBindApi(ctx) then
      return dbutil.noBindApiReason
   end
   if case.needsAdmin and not ctx.adminConn then
      return "needs the admin connection"
   end
   if case.needsLeftovers and not ctx.sessionQuery
      and not ctx.backend.leftoverCounter then
      return "backend has no liveSessionCountQuery or leftoverCounter"
   end
   if case.needsTable and not ctx.hasTable then
      return "backend has no threads table"
   end
   for _, key in ipairs(case.needs or {}) do
      if ctx.backend[key] == nil then
         return "backend has no " .. key
      end
   end
   return nil
end

-- Runs all cases, prints failures, limits, skips and a summary.
-- Returns the number of failed cases and of limits.
local function runCases(ctx)
   print("  cases:")
   local passed, limits, failed, skipped = 0, 0, 0, 0
   for _, case in ipairs(caseList) do
      local prefix = string.format("    %-17s ", case.name)
      local reason = skipReason(ctx, case)
      if reason then
         skipped = skipped + 1
         report.print(prefix, "skipped: " .. reason, "skip")
      else
         ctx.lanes, ctx.sids, ctx.linda = {}, {}, lanes.linda()
         local ok, status, message = pcall(case.run, ctx)
         if not ok then
            status, message = "fail", status
         end
         local limit = (ctx.backend.threadsLimits or {})[case.name]
         if status == "fail" and limit
            and tostring(message):find(limit.error) then
            status, message = "limit", limit.reason
         end
         local warning = cleanUp(ctx)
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
         if warning then
            report.print("      warning: ", warning, "note")
         end
      end
   end
   report.print("    ", string.format("%d passed, %s, %d failed, %d skipped",
                                    passed, plural(limits, "limit"), failed,
                                    skipped), failed > 0 and "fail" or "pass")
   return failed, limits
end

-- Phase: a pool of N lanes that live for the whole phase; per iteration
-- each of them connects, queries and closes once. New threads per
-- iteration would make the memory measurement useless: on Windows the
-- resident memory of threads that connect moves in steps of up to a few
-- MB (seen: no steady growth over 16000 threads, about 30 bytes per
-- thread in the long run, as for threads without OCI). Creating and
-- ending threads is checked by the cases, through the sessions.

local function setupLaneLoop(ctx)
   ctx.lanes, ctx.sids, ctx.linda = {}, {}, lanes.linda()
   for tag = 1, ctx.laneCount do
      start(ctx, "poolMember", ctx.linda, tag, loopRounds)
   end
   return { iterations = 0 }
end

local function laneLoopStep(ctx, i, shared)
   for tag = 1, ctx.laneCount do
      ctx.linda:send("go" .. tag, i)
   end
   local problem
   for _ = 1, ctx.laneCount do
      local result = waitMessage(ctx, "done", laneSeconds, "lane pool")
      local laneTag = result.tag * 1000 + i % 1000
      if result.sum ~= expectedSum(laneTag, loopRounds) then
         problem = problem or string.format("lane %d: sum %s, expected %d",
                                            result.tag, tostring(result.sum),
                                            expectedSum(laneTag,
                                                        loopRounds))
      end
   end
   shared.iterations = i
   if problem then
      error(problem, 0)
   end
end

-- Ends the pool; raises an error if a lane failed or did not do every
-- iteration. Also called after a failed step, then its error counts.
local function finishLaneLoop(ctx, shared)
   for tag = 1, ctx.laneCount do
      ctx.linda:send("stop" .. tag, true)
   end
   local problem
   for tag, handle in ipairs(ctx.lanes) do
      local ok, count = pcall(join, handle, messageSeconds, "lane " .. tag)
      if not ok then
         problem = problem or count
      elseif count ~= shared.iterations then
         problem = problem or string.format("lane %d: %s iterations,"
                                            .. " expected %d", tag,
                                            tostring(count),
                                            shared.iterations)
      end
   end
   local warning = cleanUp(ctx)
   if problem or warning then
      error(problem or warning, 0)
   end
end

-- Iterations before the memory measurement of laneLoop: the pool grows
-- with the first connections of its threads (seen on Windows: about
-- +20 MB at first, flat after about 300 iterations of 8 lanes).
local laneLoopWarmup = 300

local phaseList = {
   { name = "laneLoop", setup = setupLaneLoop, step = laneLoopStep,
     finish = finishLaneLoop, warmup = laneLoopWarmup },
}

-- ctx: tier, driver, backend, testConn, adminConn (may be nil),
-- testUser, openTestConnection, newEnvironment, laneSpec
-- Returns true and optionally a note on known limitations, "skipped"
-- and the reason if it skips itself, or nil and an error message.
function threads.run(ctx)
   local backend = ctx.backend
   local conn = ctx.testConn
   -- The queries of the prepared tasks only with the bind API.
   local required = { "offsetQuery", "multiRowQuery" }
   if dbutil.hasBindApi(ctx) then
      required[#required + 1] = "offsetBindQuery"
      required[#required + 1] = "clobRowsQuery"
   end
   for _, key in ipairs(required) do
      if backend[key] == nil then
         return "skipped", "backend has no " .. key
      end
   end
   if not (ctx.laneSpec and ctx.openTestConnection and ctx.newEnvironment)
   then
      return "skipped", "runner gives no lane settings"
   end
   local lanesOk, lanesErr = loadLanes()
   if not lanesOk then
      return "skipped", lanesErr
   end
   local count = iterations[ctx.tier]
   if not count then
      return nil, "unknown tier: " .. tostring(ctx.tier)
   end

   -- The sessions of the test user as extra counter, if the DBMS has
   -- sessions.
   local sessionQuery
   if backend.liveSessionCountQuery then
      sessionQuery = string.format(backend.liveSessionCountQuery,
                                   (ctx.testUser:gsub("'", "''")))
   end
   local counters = {}
   for _, counter in ipairs(backend.serverCounters or {}) do
      counters[#counters + 1] = counter
   end
   if sessionQuery then
      counters[#counters + 1] = { label = "sessions", query = sessionQuery }
   end
   local hasTable = true
   for _, key in ipairs(tableKeys) do
      hasTable = hasTable and backend[key] ~= nil
   end

   local threadsCtx = {
      backend = backend,
      testConn = conn,
      adminConn = ctx.adminConn,
      types = ctx.driver.type,
      openTestConnection = ctx.openTestConnection,
      newEnvironment = ctx.newEnvironment,
      laneSpec = ctx.laneSpec,
      serverCounters = ctx.adminConn and counters or nil,
      sessionQuery = sessionQuery,
      hasTable = hasTable,
      laneCount = laneCounts[ctx.tier],
      queryRounds = queryRounds[ctx.tier],
      writerRounds = writerRounds[ctx.tier],
      connectRounds = connectRounds[ctx.tier],
   }

   -- A table left behind by an aborted run is dropped first.
   local ok, err
   if hasTable then
      dbutil.exec(conn, backend.threadsTableDrop)
      ok, err = dbutil.exec(conn, backend.threadsTableCreate)
      if ok then
         ok, err = dbutil.exec(conn, backend.threadsFill)
      end
      if not ok then
         dbutil.exec(conn, backend.threadsTableDrop)
         return nil, "creating threads table: " .. err
      end
   end

   local casesOk, failed, limits = pcall(runCases, threadsCtx)
   local phasesOk, phasesResult, phasesErr
   if casesOk then
      phasesOk, phasesResult, phasesErr = pcall(phases.run, threadsCtx,
                                                phaseList, count)
   end

   if hasTable then
      ok, err = dbutil.exec(conn, backend.threadsTableDrop)
      if not ok then
         report.print("  warning: ", "cannot drop threads table: " .. err,
                      "note")
      end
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

return threads
