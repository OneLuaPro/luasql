-- phases.lua
-- Runs the phases of a scenario and checks the server counters of the
-- test session (backend.serverCounters, e.g. open cursors) before and
-- after each phase.
--
-- A phase is a table with these fields:
--   name      shown in the output
--   precheck  optional, function(ctx, phase), runs first; returns why
--             the phase would not test anything, or nil
--   setup     optional, function(ctx), its result is passed to step and
--             finish
--   step      function(ctx, i, shared), raises an error on failure
--   finish    optional, function(ctx, shared), raises an error on
--             failure
--   warmup    optional, iterations before the memory measurement
--             starts, instead of warmupIterations
--   confirm   optional, false if the phase cannot run a second round
--             (see below)
--
-- ctx needs testConn and backend; adminConn is optional. Without it the
-- phases still run, but the server side check is skipped. The optional
-- ctx.serverCounters replaces backend.serverCounters, e.g. to add a
-- counter for one scenario. A counter is { label, query } (query on the
-- admin connection, %d the session id) or { label, read } (read(ctx,
-- sid) gives the value); with idle, the counter must have that value
-- before each phase.
--
-- Each phase also reports how the memory of this process changed and
-- how the Lua heap changed (lua), both measured after a full GC. The
-- memory of the process comes from memory.lua: on Windows the private
-- bytes (needs ffi), which Windows does not trim, unlike the working set
-- that luv reports as rss; elsewhere the rss (needs luv). The first
-- iterations are a warm-up and not measured, so one-time allocations do
-- not count as growth. A phase whose iterations are all warm-up (count
-- <= warm-up) measures no memory at all and says so: no verdict on the
-- process memory and the Lua heap, the server counters are judged as
-- usual. So it is with connectionLoss in tier smoke (20 iterations),
-- threads.laneLoop below nightly (warm-up 300) and
-- cursorLifecycle.commitCursor in smoke (50 iterations). The first
-- sample does not move: the steps of a thread pool in its warm-up would
-- look like growth.
--
-- The memory of the process does not grow smoothly: the heap takes
-- memory from the system in blocks and gives it back later, so the
-- difference between start and end may fall into such a step (up to
-- 1.8 MB seen in phases with many logons). The phase therefore takes
-- trendSamples samples after the warm-up, splits them into trendParts
-- thirds and judges the median of their robust slopes (trend.lua),
-- projected onto the measured iterations: the trend. A single step
-- lies in one third, a leak shows in all of them. The Lua heap is
-- judged by its difference. It moves little, but it does jump when the
-- array of the registry doubles (it grows in powers of two), so a
-- reference that a driver takes per call and never frees may stay
-- below its limit for a long time. Each round therefore also counts the
-- references in use in the registry (registryRefs) and prints the
-- change as "refs +n". Any growth fails the phase (tolerance 0), under
-- the rule of the limit: a first round with refs > 0 runs a second one
-- (unless confirm = false), and the phase fails if refs grew in both
-- rounds, else in the first: a reference taken once passes in a phase
-- with two rounds, but fails at once in a phase with confirm = false
-- (e.g. volume.bulkInsert). A phase whose iterations are all warm-up
-- counts no refs. No backend key
-- allows growth: a driver that keeps references is a driver defect.
--
-- Every sample starts with two full GC cycles (memoryUsage). Between
-- them, garbage collects until the automatic GC of Lua frees it, and
-- the heap keeps a varying part of that peak afterwards. In phases that
-- read large values (LOBs of up to 90 KB, as in stmtLifecycle) the
-- samples then scatter in a band of up to 5 MB with 20 samples per
-- round, and the trend reached 3.5 MB without any leak; with 60 samples
-- the band of the samples was a few hundred KB to 1.3 MB and the trend
-- stayed below 750 KB (Oracle and SQLite, 2026-11-11). Hence 60 samples:
-- the samples themselves keep the band narrow, and every third has 20
-- of them.
--
-- The heap may also settle slowly, e.g. when blocks of very different
-- sizes alternate: then the memory grows for 100 000 iterations and
-- more, and stops. A phase whose trend is over the limit therefore runs
-- a second round of the same length, with its setup and finish again;
-- only a trend over the limit in both rounds is a leak. A phase that
-- cannot run twice (e.g. it inserts fixed ids) sets confirm = false.
--
-- The process memory of a phase can grow for a reason outside the
-- driver: an embedded DBMS may keep the data of the phase in this
-- process (e.g. DuckDB the rows of a table that grows during the
-- phase), or a vendor client library may lose memory per connect or
-- call (e.g. Connector/ODBC per TLS connect, CONC-883). Such a phase
-- cannot tell this from a leak of the driver: the backend names it in
-- memoryLimits, keyed "<scenario>.<phase>" (phases.scenario is set by
-- the runner), as { reason = ..., perRound = <KB>, perIteration =
-- <bytes> }, at least one of the two parts. Its process memory over the
-- limit is then a limit, shown with the reason, as long as it stays
-- within the bound of the round: perRound + perIteration x the measured
-- iterations. perRound fits a growth that comes once per round (e.g. a
-- heap that ADO and luacom build up during the first commits),
-- perIteration a loss per connect or call. Above the bound the phase
-- fails, under the rule of the limit: in both rounds where there is a
-- second one, else in the first. A plain string (the reason, no bound)
-- is a limit at any height; it is temporary, for a phase whose bound is
-- still to be measured. phases.checkMemoryLimits checks the entries
-- when the run starts. The Lua heap, the counters and the data are
-- judged as before.
--
-- A DBMS in this process may also keep memory after its statements up
-- to a cap, e.g. DuckDB about 14 MB. A phase that does not fill it
-- would show it as growth in some tiers and not in others. The backend
-- then names statements that fill it in processWarmup, a list of
-- { sql = ..., count = ..., args = ... }: before the first phase of the
-- process (also with --inline) each runs count times on the test
-- connection, prepared with args if given, all rows read; the output
-- shows a note.

local dbutil = require("dbutil")
local memory = require("memory")
local report = require("report")
local trend = require("trend")

-- Iterations before the memory measurement starts.
local warmupIterations = 50

-- Growth limits per phase: the trend of the process, the difference of
-- the Lua heap. A leak crosses the process limit at about 1 MB over the
-- measured iterations: about 105 bytes per iteration in a phase of
-- 10 000 iterations, about 11 bytes in one of 100 000. These numbers are
-- per allocation of a step: the phases of volume find the smallest
-- leaks per execute in every tier, while a phase of 500 iterations in
-- smoke finds a leak per call only from about 2.3 KB.
local processLimitKb = 1024
local luaLimitKb = 64

-- Samples of the process memory after the warm-up, evenly spread over
-- the measured iterations (see above for why 60). A phase with fewer
-- measured iterations than samples takes a sample after every
-- iteration, at most trendSamples of them (e.g. 49 in a phase of 100
-- iterations with a warm-up of 50). With fewer than minTrendSamples, the
-- difference is judged instead of the trend.
local trendSamples = 60
local minTrendSamples = 5

-- Parts of the samples whose median slope is the trend (trend.lua): a
-- single step of the heap lies in one of them and does not count.
local trendParts = 3

local phases = {}

-- Name of the scenario that runs, set by the runner (stress.lua); with
-- the name of the phase the key of backend.memoryLimits.
phases.scenario = nil

-- Checks a part of the bound of a memory limit: nil, or a number >= 0.
-- Returns nil, or the message.
local function checkBoundPart(where, limit, field)
   local value = limit[field]
   -- value ~= value is NaN.
   if value ~= nil and (type(value) ~= "number"
                        or value ~= value or value < 0) then
      return string.format("%s: %s must be a number >= 0", where, field)
   end
   return nil
end

-- Checks the memory limits of a backend when the run starts, so a bad
-- entry ends it as a setup error at once, not after a long phase or
-- soak: each entry of backend.memoryLimits is a string (the reason), or
-- a table with a string reason and perRound (KB) and/or perIteration
-- (bytes), each a number >= 0; backend.soakLimits.memory (scenario
-- soak) is a string, or a table with a string reason and perConnect
-- (bytes), a number >= 0. Returns true, or nil and a message.
function phases.checkMemoryLimits(backend)
   for key, limit in pairs(backend.memoryLimits or {}) do
      local where = string.format("backend.memoryLimits[%q]", key)
      if type(limit) == "table" then
         if type(limit.reason) ~= "string" then
            return nil, where .. ": reason must be a string"
         end
         for _, field in ipairs({ "perRound", "perIteration" }) do
            local problem = checkBoundPart(where, limit, field)
            if problem then
               return nil, problem
            end
         end
         if limit.perRound == nil and limit.perIteration == nil then
            return nil, where .. ": needs perRound or perIteration (or a"
               .. " plain string, bound pending)"
         end
      elseif type(limit) ~= "string" then
         return nil, where .. ": must be a string or a table"
      end
   end
   local soakLimit = (backend.soakLimits or {}).memory
   local where = "backend.soakLimits.memory"
   if type(soakLimit) == "table" then
      if type(soakLimit.reason) ~= "string" then
         return nil, where .. ": reason must be a string"
      end
      if soakLimit.perConnect == nil then
         return nil, where .. ": needs perConnect (or a plain string,"
            .. " bound pending)"
      end
      local problem = checkBoundPart(where, soakLimit, "perConnect")
      if problem then
         return nil, problem
      end
   elseif soakLimit ~= nil and type(soakLimit) ~= "string" then
      return nil, where .. ": must be a string or a table"
   end
   return true
end

-- The limit the backend gives for the process memory of this phase
-- (backend.memoryLimits): the reason, and the table with the parts of
-- its bound (nil for the plain string form). nil if none.
local function memoryLimit(ctx, phase)
   local limits = ctx.backend and ctx.backend.memoryLimits
   if not limits or not phases.scenario then
      return nil
   end
   local limit = limits[phases.scenario .. "." .. phase.name]
   if type(limit) == "table" then
      return limit.reason, limit
   end
   return limit
end

-- A number of the bound for the text: an integer without a fraction.
local function boundNumber(value)
   local integer = math.tointeger(value)
   return integer and string.format("%d", integer)
      or string.format("%g", value)
end

-- The bound of a round in KB and its text, from the parts that are set:
-- e.g. "2048 KB per round", "400 bytes per iteration x 9950 iterations:
-- 3887 KB", "2048 KB + 16 bytes per iteration x 99950 iterations:
-- 3610 KB".
local function memoryBound(limit, measured)
   local perRound, perIteration = limit.perRound, limit.perIteration
   local boundKb = (perRound or 0)
      + (perIteration or 0) * measured / 1024
   if not perIteration then
      return boundKb, boundNumber(perRound) .. " KB per round"
   end
   local text = string.format("%s bytes per iteration x %d iterations:"
                              .. " %.0f KB", boundNumber(perIteration),
                              measured, boundKb)
   if perRound then
      text = boundNumber(perRound) .. " KB + " .. text
   end
   return boundKb, text
end

-- Wall clock time in seconds, from luv if there.
local hasUv, uv = pcall(require, "luv")
local function now()
   if hasUv then
      return uv.hrtime() / 1e9
   end
   return os.time()
end

-- True once backend.processWarmup has run in this process.
local warmedUp = false

-- Runs one statement of backend.processWarmup count times and reads all
-- its rows. Raises an error on failure.
local function runWarmupStatement(conn, entry)
   local stmt
   if entry.args then
      stmt = assert(conn:prepare(entry.sql))
   end
   for _ = 1, entry.count do
      local cur, err
      if stmt then
         cur, err = stmt:execute(table.unpack(entry.args))
      else
         cur, err = conn:execute(entry.sql)
      end
      if not cur then
         error(tostring(err), 0)
      end
      if type(cur) ~= "number" then
         local row = cur:fetch()
         while row ~= nil do
            row = cur:fetch()
         end
         cur:close()
      end
   end
   if stmt then
      stmt:close()
   end
end

-- Runs backend.processWarmup once per process, before the first phase
-- measures, and prints a note. Returns true, or nil and an error.
local function warmUpProcess(ctx)
   local list = ctx.backend and ctx.backend.processWarmup
   if warmedUp or not list then
      return true
   end
   warmedUp = true
   local started, statements = now(), 0
   for _, entry in ipairs(list) do
      local ok, err = pcall(runWarmupStatement, ctx.testConn, entry)
      if not ok then
         return nil, "process warmup: " .. tostring(err)
      end
      statements = statements + entry.count
   end
   report.print("  note: ", string.format("process warmed up for the"
                                          .. " memory measurement: %d"
                                          .. " statements in %.0f s"
                                          .. " (backend.processWarmup)",
                                          statements, now() - started),
                "note")
   return true
end

-- Returns the session id of the test connection, or nil without admin
-- connection. Raises an error on failure.
function phases.sessionId(ctx)
   if not ctx.adminConn then
      return nil
   end
   local value, err = dbutil.queryValue(ctx.testConn,
                                        ctx.backend.sessionIdQuery)
   if not value then
      error("reading session id: " .. err, 0)
   end
   local sid = math.tointeger(tonumber(value))
   if not sid then
      error("unexpected session id: " .. tostring(value), 0)
   end
   return sid
end

-- The server counters of a phase.
local function serverCounters(ctx)
   return ctx.serverCounters or ctx.backend.serverCounters
end

-- Reads one server counter of the test session sid: counter.query on
-- the admin connection (%d is sid), or counter.read(ctx, sid) for a
-- DBMS that has no such query (e.g. a probe of the locks of a file).
-- Returns the value as an integer. Raises an error on failure.
function phases.readCounter(ctx, counter, sid)
   local value, err
   if counter.read then
      value, err = counter.read(ctx, sid)
   else
      value, err = dbutil.queryValue(ctx.adminConn,
                                     string.format(counter.query, sid))
   end
   if value == nil then
      error("reading " .. counter.label .. ": " .. tostring(err), 0)
   end
   local number = math.tointeger(tonumber(value))
   if number == nil then
      error("reading " .. counter.label .. ": not an integer: "
            .. tostring(value), 0)
   end
   return number
end

-- Reads the server counters of the test session in the order of
-- serverCounters(ctx). Returns the list of values, or nil without
-- admin connection. Raises an error on failure.
local function readServerCounters(ctx, sid)
   if not ctx.adminConn then
      return nil
   end
   -- One round trip on the test connection first, so the client hands
   -- pending closes over to the server. Done the same way before and
   -- after each phase, so both readings are comparable.
   local _, err = dbutil.queryValue(ctx.testConn, ctx.backend.singleRowQuery)
   if err then
      error("sync query: " .. err, 0)
   end
   local values = {}
   for i, counter in ipairs(serverCounters(ctx)) do
      values[i] = phases.readCounter(ctx, counter, sid)
   end
   return values
end

-- Server counters and open cursors (backend.openCursorQuery) of the test
-- session, taken before and after a scenario by the runner. Returns nil
-- without admin connection. Raises an error on failure.
function phases.snapshot(ctx)
   if not ctx.adminConn then
      return nil
   end
   local sid = phases.sessionId(ctx)
   local snapshot = { counters = readServerCounters(ctx, sid), cursors = {} }
   local query = ctx.backend.openCursorQuery
   if query then
      local cur, err = ctx.adminConn:execute(string.format(query, sid))
      if not cur then
         error("reading open cursors: " .. tostring(err), 0)
      end
      local row = cur:fetch({})
      while row ~= nil do
         snapshot.cursors[#snapshot.cursors + 1] =
            string.format("%s: %s", tostring(row[1]), tostring(row[2]))
         row = cur:fetch({})
      end
      cur:close()
   end
   return snapshot
end

-- Judges the server counters of two snapshots, before and after a part
-- of the run ('what', e.g. a scenario). A counter with idle must be at
-- its idle value afterwards. Any other counter must not have grown,
-- except by what the cases of the part accepted and passed on
-- (ctx.allowedGrowth, keyed by the counter label) and, for the counter
-- named in backend.dbmsCursors, by the new open cursors that match one
-- of its patterns: cursors the DBMS opens itself (e.g. recursive SQL).
-- Cursors that are gone lower the growth, so for that counter the new
-- cursors that match no pattern (the sync query of the check aside)
-- must not be more than the cases accepted either, whether it grew or
-- not (needs backend.openCursorQuery).
-- Growth covered that way is a note of one line. Otherwise the lines
-- of the failure list the new open cursors (backend.openCursorQuery;
-- only cursors of a type starting with "OPEN" count as open, cached
-- ones are only counted) and the open cursors of the first snapshot
-- that are gone, so the list adds up to the counter. Returns nil, or
-- the text of the failure.
function phases.judgeGrowth(ctx, before, after, what)
   -- New open cursors (the second snapshot minus the first), and those
   -- of the first snapshot that are gone.
   local seen = {}
   for _, entry in ipairs(before.cursors) do
      seen[entry] = (seen[entry] or 0) + 1
   end
   local new, cached = {}, 0
   for _, entry in ipairs(after.cursors) do
      if (seen[entry] or 0) > 0 then
         seen[entry] = seen[entry] - 1
      elseif entry:find("^OPEN") then
         new[#new + 1] = entry
      else
         cached = cached + 1
      end
   end
   local gone = {}
   for _, entry in ipairs(before.cursors) do
      if (seen[entry] or 0) > 0 and entry:find("^OPEN") then
         seen[entry] = seen[entry] - 1
         gone[#gone + 1] = entry
      end
   end
   -- The sync query of the snapshot is the last statement on the test
   -- connection, its cursor is closed with the next round trip.
   local syncQuery = "OPEN: " .. tostring(ctx.backend.singleRowQuery)
   local dbms = ctx.backend.dbmsCursors
   local dbmsCount, unmatched = 0, 0
   for _, entry in ipairs(dbms and new or {}) do
      local matched = false
      for _, pattern in ipairs(dbms.patterns) do
         if entry:find(pattern) then
            matched = true
            break
         end
      end
      if matched then
         dbmsCount = dbmsCount + 1
      elseif entry ~= syncQuery then
         unmatched = unmatched + 1
      end
   end

   local allowed = ctx.allowedGrowth or {}
   local covered, failed = {}, {}
   for i, counter in ipairs(serverCounters(ctx)) do
      local from, to = before.counters[i], after.counters[i]
      local text = string.format("%s %d -> %d", counter.label, from, to)
      if counter.idle then
         if to ~= counter.idle then
            failed[#failed + 1] = string.format("%s (idle %d)", text,
                                                counter.idle)
         end
      else
         local byCases = allowed[counter.label] or 0
         local isDbms = dbms ~= nil and dbms.counter == counter.label
         local byDbms = isDbms and dbmsCount or 0
         -- Gone cursors lower the counter, so they must not hide one the
         -- driver left open: checked also when the counter did not grow.
         local hidden = isDbms and ctx.backend.openCursorQuery ~= nil
            and unmatched > byCases
         if to > from or hidden then
            local parts = {}
            if byCases > 0 then
               parts[#parts + 1] = string.format("%d accepted by its"
                                                 .. " cases", byCases)
            end
            if byDbms > 0 then
               parts[#parts + 1] = string.format("%d opened by the DBMS",
                                                 byDbms)
            end
            if #parts > 0 then
               text = text .. " (" .. table.concat(parts, ", ") .. ")"
            end
            if to - from > byCases + byDbms then
               failed[#failed + 1] = text
            elseif hidden then
               failed[#failed + 1] = string.format("%s, %d new cursor%s"
                  .. " not opened by the DBMS", text, unmatched,
                  unmatched > 1 and "s" or "")
            else
               covered[#covered + 1] = text
            end
         end
      end
   end
   if #failed == 0 then
      if #covered > 0 then
         report.print("  note: ", string.format("%s during %s",
                         table.concat(covered, ", "), what), "note")
      end
      return nil
   end

   local problem = string.format("%s during %s", table.concat(failed, ", "),
                                 what)
   report.print("  FAILED: ", problem .. "; new open cursors of the"
                   .. " session:", "fail")
   local function show(entry)
      report.print("        ", entry .. (entry == syncQuery
                      and " (sync query of this check)" or ""), "fail")
   end
   if not ctx.backend.openCursorQuery then
      report.print("        ", "cannot list open cursors (backend has no"
                      .. " openCursorQuery)", "fail")
   elseif #new == 0 then
      report.print("        ", "none", "fail")
   end
   for _, entry in ipairs(new) do
      show(entry)
   end
   if cached > 0 then
      report.print("        ", string.format("(plus %d cached, not counted)",
                                                cached), "fail")
   end
   if #gone > 0 then
      report.print("        ", "no longer open:", "fail")
      for _, entry in ipairs(gone) do
         show(entry)
      end
   end
   return problem
end

-- Returns the memory of this process in KB (see memory.lua; nil if it
-- cannot be measured) and the size of the Lua heap in KB, both after a
-- full GC.
local function memoryUsage()
   collectgarbage("collect")
   collectgarbage("collect")
   return memory.processKb(), collectgarbage("count")
end

-- The references in use in the Lua registry (luaL_ref): its length minus
-- the slots on its free list. In Lua 5.5 the head of the free list is
-- registry[1], and each free slot holds the index of the next one (0
-- ends it). A driver that takes a reference per call and never frees it
-- grows this count; the Lua heap shows it only when the array of the
-- registry doubles.
local function registryRefs()
   local registry = debug.getregistry()
   local length = rawlen(registry)
   local free, slot = 0, rawget(registry, 1)
   while math.type(slot) == "integer" and slot > 0 and free < length do
      free = free + 1
      slot = rawget(registry, slot)
   end
   return length - free
end

-- The change of the references in use in the registry over a round (0
-- if the round counted none: all iterations warm-up).
local function refsGrowth(result)
   if not result.refsBefore then
      return 0
   end
   return result.refsAfter - result.refsBefore
end

-- "refs +n" of the first round, ", second round +m" if there is one.
local function describeRefs(first, second)
   local text = string.format("refs %+d", refsGrowth(first))
   if second then
      text = text .. string.format(", second round %+d", refsGrowth(second))
   end
   return text
end

-- Memory change for the output, rounded to whole KB; never "-0".
local function signedKb(kb)
   return string.format("%+d KB", math.floor(kb + 0.5))
end

-- Runs 'count' iterations of a phase, with its setup and finish, and
-- measures the memory; 'round' names the round in error messages.
-- Returns a table with processBefore and processAfter (nil if the
-- memory of the process cannot be measured), luaBefore, luaAfter,
-- refsBefore, refsAfter (registryRefs), trendKb (nil with too few
-- samples) and measured (the iterations after the warm-up); only
-- notMeasured = true if all iterations are warm-up. Raises an error on
-- failure.
local function measureRound(ctx, phase, count, round)
   local shared
   if phase.setup then
      shared = phase.setup(ctx)
   end
   local warmup = phase.warmup or warmupIterations
   -- Rounded up, so the samples spread over all measured iterations.
   local interval = math.max(1, (count - warmup + trendSamples - 1)
                                // trendSamples)
   -- Filled in place, so taking a sample does not grow the Lua heap.
   local xs, ys, samples = {}, {}, 0
   for k = 1, trendSamples + 2 do
      xs[k], ys[k] = 0, 0
   end
   -- The last slot is kept for the sample at the end.
   local function addSample(i, kb, last)
      if kb and (last or samples < #xs - 1) then
         samples = samples + 1
         xs[samples], ys[samples] = i, kb
      end
   end
   local result = { measured = count - warmup }
   if count <= warmup then
      result = { notMeasured = true }
   end
   for i = 1, count do
      local ok, err = pcall(phase.step, ctx, i, shared)
      if not ok then
         -- Release what can be released, the step error is what counts.
         if phase.finish then
            pcall(phase.finish, ctx, shared)
         end
         error(string.format("%siteration %d: %s", round, i,
                             tostring(err)), 0)
      end
      -- All iterations warm-up (notMeasured): no samples.
      if not result.notMeasured then
         if i == warmup then
            result.processBefore, result.luaBefore = memoryUsage()
            result.refsBefore = registryRefs()
            addSample(i, result.processBefore)
         elseif i > warmup and i < count
            and (i - warmup) % interval == 0 then
            addSample(i, (memoryUsage()))
         end
      end
   end
   if phase.finish then
      phase.finish(ctx, shared)
   end
   if result.notMeasured then
      return result
   end
   -- memoryUsage runs two full GC cycles: an object finalized in the
   -- first one may keep another one reachable until the second, e.g. a
   -- cursor keeps its prepared statement alive.
   result.processAfter, result.luaAfter = memoryUsage()
   result.refsAfter = registryRefs()
   addSample(count, result.processAfter, true)
   if result.processBefore and samples >= minTrendSamples then
      result.trendKb = trend.partSlope(xs, ys, samples, trendParts)
         * result.measured
   end
   return result
end

-- The growth of the process memory a round is judged by: its trend, or
-- its difference with too few samples; nil if it cannot be measured.
local function judgedGrowth(result)
   if not result.processBefore then
      return nil
   end
   return result.trendKb or (result.processAfter - result.processBefore)
end

-- Process memory of a round for the output and for messages.
local function describeProcess(result)
   local text = signedKb(result.processAfter - result.processBefore)
   if result.trendKb then
      text = text .. " (trend " .. signedKb(result.trendKb) .. ")"
   end
   return text
end

-- Runs one phase and returns a short summary, and the text of a limit
-- (backend.memoryLimits) if the process memory grew over the limit.
-- Raises an error on failure.
local function runPhase(ctx, phase, count, sid)
   if phase.precheck then
      local problem = phase.precheck(ctx, phase)
      if problem then
         error("invalid: " .. problem, 0)
      end
   end
   local before = readServerCounters(ctx, sid)
   -- A counter that only says whether something is held (e.g. a lock,
   -- counter.idle = 0) cannot grow beyond 1: it must be at its idle
   -- value before the phase, else an earlier step left something.
   for i, counter in ipairs(before and serverCounters(ctx) or {}) do
      if counter.idle and before[i] ~= counter.idle then
         error(string.format("%s is %d before the phase, expected %d: left"
                             .. " by an earlier step", counter.label,
                             before[i], counter.idle), 0)
      end
   end
   local first = measureRound(ctx, phase, count, "")
   -- A heap that settles grows in the first round only, a leak in both:
   -- a phase over the limit runs a second round of the same length.
   local second
   local growth = judgedGrowth(first)
   if ((growth and growth > processLimitKb) or refsGrowth(first) > 0)
      and phase.confirm ~= false then
      second = measureRound(ctx, phase, count, "second round, ")
   end
   local after = readServerCounters(ctx, sid)

   local counters = serverCounters(ctx)
   if before then
      for i, counter in ipairs(counters) do
         if after[i] > before[i] then
            error(string.format("%s grew from %d to %d",
                                counter.label, before[i], after[i]), 0)
         end
      end
   end

   local limitText
   if growth and growth > processLimitKb then
      local secondGrowth = second and judgedGrowth(second)
      if not secondGrowth or secondGrowth > processLimitKb then
         local reason, limit = memoryLimit(ctx, phase)
         local text = string.format("process memory (%s) grows: %s"
                                    .. " over %d iterations",
                                    memory.label, describeProcess(first),
                                    first.measured)
         if second then
            text = text .. ", second round " .. describeProcess(second)
         end
         if not reason then
            error(text, 0)
         end
         limitText = "process memory not judged, " .. reason
         if limit then
            -- The same rule as the limit: above the bound in both rounds
            -- where there is a second one, else in the first. Both
            -- rounds measure the same number of iterations.
            local boundKb, bound = memoryBound(limit, first.measured)
            if growth > boundKb
               and (not secondGrowth or secondGrowth > boundKb) then
               error(string.format("%s, above the bound of its limit (%s):"
                                   .. " %s", text, bound, reason), 0)
            end
            limitText = string.format("process memory within the bound"
                                      .. " of its limit (%s): %s", bound,
                                      reason)
         end
      end
   end
   for _, result in ipairs(first.notMeasured and {} or { first, second }) do
      local luaGrowthKb = result.luaAfter - result.luaBefore
      if luaGrowthKb > luaLimitKb then
         error(string.format("Lua heap grew by %.0f KB", luaGrowthKb), 0)
      end
   end
   -- The registry, under the rule of the limit (tolerance 0).
   if refsGrowth(first) > 0 and (not second or refsGrowth(second) > 0) then
      error("Lua registry grows: " .. describeRefs(first, second), 0)
   end

   local parts = { string.format("%d iterations", count) }
   if second then
      parts[1] = parts[1] .. " and a second round"
   end
   if before == nil then
      parts[#parts + 1] = "server check skipped"
   else
      for i, counter in ipairs(counters) do
         parts[#parts + 1] = string.format("%s %d -> %d", counter.label,
                                           before[i], after[i])
      end
   end
   if first.notMeasured then
      parts[#parts + 1] = "memory not measured (all iterations are"
         .. " warm-up)"
      return table.concat(parts, ", "), limitText
   end
   if first.processBefore then
      local text = memory.label .. " " .. describeProcess(first)
      if second then
         text = text .. ", second round " .. describeProcess(second)
      end
      parts[#parts + 1] = text
   end
   local last = second or first
   parts[#parts + 1] = "lua " .. signedKb(last.luaAfter - last.luaBefore)
   parts[#parts + 1] = describeRefs(first, second)
   return table.concat(parts, ", "), limitText
end

-- Runs all phases with 'count' iterations each and prints one line per
-- phase. Returns true, or nil and an error message.
function phases.run(ctx, list, count)
   local ok, sid = pcall(phases.sessionId, ctx)
   if not ok then
      return nil, tostring(sid)
   end
   local warmErr
   ok, warmErr = warmUpProcess(ctx)
   if not ok then
      return nil, warmErr
   end

   local failed = {}
   for _, phase in ipairs(list) do
      local phaseOk, result, limitText = pcall(runPhase, ctx, phase,
                                               count, sid)
      local prefix = string.format("  %-14s ", phase.name)
      if phaseOk and limitText then
         report.print(prefix, result .. "; limit: " .. limitText, "limit")
      elseif phaseOk then
         report.print(prefix, result, "pass")
      else
         report.print(prefix, "FAILED: " .. tostring(result), "fail")
         failed[#failed + 1] = phase.name
      end
   end

   if #failed > 0 then
      return nil, "failed phases: " .. table.concat(failed, ", ")
   end
   return true
end

return phases
