-- scenarios/dataTypes.lua
-- Writes values of many types through prepared statements into a test
-- table, reads them back and compares. Checks correctness at type
-- boundaries, not leaks; every case runs once, independent of the tier.
-- Values are bound as pairs {value, type} or as plain Lua values, which
-- the driver binds by their Lua type.
--
-- Blocks, in this order:
--   numbers, dates, booleans  once per test locale of the backend
--                             (decimal comma, date format); the session
--                             locale must not change any result; dates
--                             include intervals
--   numbers, float mode       again with conn:setoption("numbers",
--                             "float"), if the driver has it
--   strings                   multibyte, length limit, empty, \0,
--                             national character set, fixed length
--   rowids                    ROWIDs read as strings must find their
--                             row again, also logical ROWIDs and
--                             ROWIDs stored in a column
--   raw                       binary data, written as hex text or as
--                             luasql.type.binary, read as bytes; also
--                             checked as hex on the server
--   clob, blob, json          last: a failed LOB read may leave the
--                             session unusable; the driver reads JSON
--                             through a CLOB
--   vector                    vectors bound as text and read as text:
--                             formats, NULL, a large vector, the longest
--                             text a driver binds, wrong dimension,
--                             invalid text
--   rows                      several rows in one cursor: changing
--                             lengths, NULL between values, several
--                             columns at once
--   unsupported               column types the driver does not support
--                             on purpose: reading must fail cleanly; a
--                             known limitation
--
-- Cases with TIMESTAMP WITH LOCAL TIME ZONE also read the value as text
-- on the server (TO_CHAR in the same session) and run in several session
-- time zones: one that differs from the offset of this computer, and a
-- region with summer and winter time. A client library that converts
-- in its own time zone instead of the session's fails there.
--
-- Every read also checks the column type the driver reports
-- (cur:getcoltypes()) against backend.columnTypes, if given.
--
-- Number cases also read the stored value as text on the server and
-- convert it with tonumber. That tells whether a wrong result was lost
-- while binding or while reading. In exact mode a number must also have
-- the expected subtype (integer or float); in float mode every number
-- must be a float close to the expected value. A driver without the
-- option numbers has no mode: the subtype is that of the expected value,
-- but every number read from a floating point column of the backend
-- (backend.floatColumns) must be a float. Binary floating point
-- columns (BINARY_FLOAT, BINARY_DOUBLE) hold IEEE values that the client
-- library does not convert: their cases must be exact in every mode and
-- skip the server text check.
--
-- A case that hits a documented limit of the DBMS or its client library
-- counts as "limit", not as failure: it is listed with its reason, but
-- does not fail the scenario. The reasons come from backend.limits and
-- the case overrides, so they can go into the documentation.
--
-- Some cases read with fetch modes other than fetch({}): "a" (named
-- keys), "na" (both, every column is read twice) and "multi" (fetch()
-- without a table, values as return values). The named keys are the
-- column names as the DBMS describes them: in upper case where
-- backend.columnNameCase is "upper" (Firebird); the case of names is
-- not part of the LuaSQL API.
--
-- Placeholders are :1, :2, ... (Oracle), with backend.paramPrefix e.g.
-- $1, $2, ...; a DBMS with positions only gives the one placeholder in
-- backend.positionalPlaceholder (e.g. ? in Firebird).
--
-- Skipped if the driver has no bind API (conn:prepare and luasql.type)
-- or the backend has no test table.

local dbutil = require("dbutil")
local report = require("report")

local dataTypes = {}

-- Session time zone during the run; the cases with time zone expect
-- this offset.
local testTimeZone = "+02:00"

-- Session time zone for a case that must not match the offset of this
-- computer: the first of these that differs from os.date("%z").
local foreignTimeZones = { "+05:45", "-03:30" }

-- Region with summer and winter time for the LTZ cases.
local regionTimeZone = "Europe/Berlin"

-- First of foreignTimeZones that differs from the offset of this
-- computer ("+0100" from os.date("%z") is compared as "+01:00").
local function foreignTimeZone()
   local own = os.date("%z")
   own = own:gsub("^([+-]%d%d)(%d%d)$", "%1:%2")
   for _, zone in ipairs(foreignTimeZones) do
      if zone ~= own then
         return zone
      end
   end
end

-- 2026-10-19 11:45:30 UTC as local time in zone ("+hh:mm" or
-- "-hh:mm"); the zones above keep the date.
local function timeInZone(zone)
   local sign, hours, minutes = zone:match("^([+-])(%d%d):(%d%d)$")
   local shift = tonumber(hours) * 60 + tonumber(minutes)
   if sign == "-" then
      shift = -shift
   end
   local total = 11 * 60 + 45 + shift
   return string.format("2026-10-19 %02d:%02d:30.000000", total // 60,
                        total % 60)
end

-- Numbers read in float mode are converted by OCI, which is off by a
-- few ULP (about 4e-16 relative was seen); allowed relative deviation.
local floatModeTolerance = 1e-14

-- a-umlaut, o-umlaut, u-umlaut (2 bytes each), euro sign (3 bytes) and
-- an emoji (4 bytes).
local utf8Text = "\u{E4}\u{F6}\u{FC}\u{20AC}\u{1F600}"

-- Exactly 4000 bytes: 1333 euro signs of 3 bytes plus one ASCII byte.
local maxBytesText = string.rep("\u{20AC}", 1333) .. "x"

local asciiClob = string.rep("abc", 1000)
local utf8Clob = string.rep(utf8Text, 100)
-- 65000 bytes, far above the 4000 byte limit of string binds in SQL.
local largeClob = string.rep(utf8Text, 5000)
local zeroClob = "ab\0cd" .. asciiClob

-- n bytes of all byte values 0 to 255 in turn, for luasql.type.binary.
local allBytes = {}
for byte = 0, 255 do
   allBytes[#allBytes + 1] = string.char(byte)
end
allBytes = table.concat(allBytes)
local function binaryOf(n)
   return string.rep(allBytes, n // 256 + 1):sub(1, n)
end

-- The vector columns (see the list below); without any of them the
-- block vector is skipped as a whole.
local vectorColumns = { "v3", "v64", "vi8", "vbin", "vsp" }

-- The columns of the test table (backend.typesTableCreate) and what a
-- backend must give for them; a backend leaves out what its DBMS does
-- not have (backend.typesColumns), the cases of such a column are
-- skipped:
--   n      exact decimal number (Oracle NUMBER)
--   s      text of up to 4000 bytes; ns text in the national
--          character set
--   d      a date with time of day in seconds: a luasql.type.date
--          value may have a time (YYYY-MM-DD HH:MM:SS), so the column
--          must hold that without loss, e.g. Oracle DATE, PostgreSQL
--          timestamp(0), MySQL DATETIME; read as "YYYY-MM-DD HH:MM:SS"
--   ts     timestamp with 6 digits of fractional seconds, read with all
--          6 digits; tstz, tsltz with time zone, local time zone
--   b      boolean
--   c, nc  character LOB, national character set
--   bf, bd binary floating point, single and double precision
--   ch,nch fixed length text of 10 characters, padded with spaces
--   r      a stored row id; rw binary of up to 2000 bytes; bl binary
--          LOB; js JSON; iym, ids (and iym4, ids3) intervals
--   v3     vector of 3 dimensions of 32-bit floats (Oracle
--          VECTOR(3, FLOAT32)); v64 vector of any dimension of 64-bit
--          floats; vi8 vector of 4 dimensions of 8-bit integers; vbin
--          binary vector of 16 dimensions (2 bytes); vsp sparse vector
--          of 10 dimensions of 32-bit floats
-- Where luasql promises nothing (e.g. the text form of a date read
-- back), the expected value is the form most DBMS give; a DBMS that
-- differs gets a limit in its backend. With no clear majority the
-- expectation stays as it was.
--
-- Builds the case list. A case has: name, block, column, param (as for
-- stmt:execute) and expected; optional: nullResult (expect NULL),
-- expectError, errorAllowed (an error is fine, a wrong value is not),
-- errorMatch (backend key of a Lua pattern that the error of such a case
-- must match; without the key in the backend any error is fine),
-- needsTimeZone, checkServer (also check the value stored on the
-- server, read as text through backend.numberAsText), literal (true:
-- an SQL literal from backend.typeLiterals is written instead of
-- param; without one the case is skipped), fetchMode
-- ("a", "na" or "multi"), exactRead (exact in float mode, too),
-- needs (backend keys the case needs), rowid (ROWID case, see
-- runRowidCase; with iot and store), checkHex (also check the bytes
-- stored on the server; set for all raw cases), expectedLength (value
-- made on the server: expect the stored bytes of this length), write
-- (backend key of a statement that writes row :1, with writeParams; %s
-- is the column), checkText (backend key of an expression that gives
-- the text of the value on the server; %s is the column), serverText
-- (expect the text of checkText instead of expected), readExpression
-- (read instead of the column), columnType (expected column type, for a
-- readExpression), unsupported (key in backend.unsupportedTypes),
-- columns and rows (rows case, see runRowsCase), sessionTimeZone (the
-- case runs with this session time zone instead of testTimeZone).
-- Backend overrides (backend.typeCaseOverrides) may change any field
-- and add limitReason with limitNull (NULL read back), limitError (Lua
-- pattern of an expected write error), limitValue (this value read
-- back; true: the value as bound) or, for a rows case, limitCells
-- ({ [row] = { [column] = value } }); limitNull and limitValue also
-- apply to a case that expects an error when the value was stored.
local function makeCases(t)
   local list = {}
   local function add(name, block, column, param, expected, extra)
      local case = { name = name, block = block, column = column,
                     param = param, expected = expected }
      -- Finite numbers only: infinity has no exact text form.
      if block == "numbers" and type(expected) == "number"
         and math.abs(expected) ~= math.huge then
         case.checkServer = true
      end
      if block == "raw" then
         case.checkHex = true
      end
      for key, value in pairs(extra or {}) do
         case[key] = value
      end
      list[#list + 1] = case
   end
   local null = { nullResult = true }
   local fails = { expectError = true }
   -- Binary floating point: no server text check, exact in every mode.
   local function native(extra)
      extra = extra or {}
      extra.checkServer = false
      extra.exactRead = true
      return extra
   end

   add("intSmall", "numbers", "n", { 42, t.int }, 42)
   add("intNegative", "numbers", "n", { -7, t.int }, -7)
   add("intAsNumber", "numbers", "n", { 42, t.number }, 42)
   add("int2pow53", "numbers", "n",
       { 9007199254740992, t.int }, 9007199254740992)
   add("int2pow53plus1", "numbers", "n",
       { 9007199254740993, t.int }, 9007199254740993)
   add("intMax", "numbers", "n",
       { math.maxinteger, t.int }, math.maxinteger)
   add("intMin", "numbers", "n",
       { math.mininteger, t.int }, math.mininteger)
   -- Integral, but outside the integer range: must come back as float.
   add("int2pow63", "numbers", "n", { 2.0 ^ 63, t.number }, 2.0 ^ 63)
   add("int1e20", "numbers", "n", { 1e20, t.number }, 1e20)
   add("intMinus1e19", "numbers", "n", { -1e19, t.number }, -1e19)
   add("float", "numbers", "n", { 0.1, t.number }, 0.1)
   add("floatNegative", "numbers", "n", { -123.456, t.number }, -123.456)
   add("floatTiny", "numbers", "n", { 1e-100, t.number }, 1e-100)
   add("floatHuge", "numbers", "n", { 1.5e100, t.number }, 1.5e100)
   -- 16 and 17 significant digits, as in everyday calculations.
   add("floatPi", "numbers", "n", { math.pi, t.number }, math.pi)
   add("floatSum", "numbers", "n", { 0.1 + 0.2, t.number }, 0.1 + 0.2)
   add("floatOverflow", "numbers", "n", { 1e200, t.number }, nil, fails)
   add("infinity", "numbers", "n", { math.huge, t.number }, math.huge,
       { errorAllowed = true })
   add("infinityNeg", "numbers", "n", { -math.huge, t.number }, -math.huge,
       { errorAllowed = true })
   add("numberNull", "numbers", "n", t.null, nil, null)
   add("numberNullTyped", "numbers", "n", { t.null, t.int }, nil, null)
   -- Plain values, bound by their Lua type: integers as 64 bits, floats
   -- as double; a float with an integral value stays a float, the
   -- server stores the integer.
   add("plainInt", "numbers", "n", 42, 42)
   add("plainInt53plus1", "numbers", "n", 9007199254740993,
       9007199254740993)
   add("plainIntMax", "numbers", "n", math.maxinteger, math.maxinteger)
   add("plainIntMin", "numbers", "n", math.mininteger, math.mininteger)
   add("plainFloat", "numbers", "n", 0.1, 0.1)
   add("plainFloatWhole", "numbers", "n", 42.0, 42)
   add("plainFloatPi", "numbers", "n", math.pi, math.pi)
   add("intFetchNa", "numbers", "n", { 42, t.int }, 42,
       { fetchMode = "na" })
   add("floatFetchMulti", "numbers", "n", { 0.25, t.number }, 0.25,
       { fetchMode = "multi" })
   -- Written as SQL literals, so the read path for 16 and 17 digits is
   -- not hidden by the bind limit; the expected values are hex float
   -- literals, which Lua parses exactly.
   add("litPi", "numbers", "n", nil, 0x1.921fb54442d18p+1,
       { literal = true })
   add("litSum", "numbers", "n", nil, 0x1.3333333333334p-2,
       { literal = true })
   add("litE", "numbers", "n", nil, -0x1.5bf0a8b145769p+1,
       { literal = true })
   -- 40 digits on the server.
   add("litThird", "numbers", "n", nil, 0x1.5555555555555p-2,
       { literal = true })
   -- Largest and smallest NUMBER, read in scientific notation.
   add("litMax", "numbers", "n", nil, 0x1.7a2ecc414a03fp+418,
       { literal = true })
   add("litTiny", "numbers", "n", nil, 0x1.1bebdf578b2f4p-432,
       { literal = true })
   add("nanNumber", "numbers", "n", { 0 / 0, t.number }, 0 / 0,
       { checkServer = false })
   -- 0.1 rounded to single precision, as BINARY_FLOAT stores it.
   local float32 = string.unpack("f", string.pack("f", 0.1))
   add("bfloat", "numbers", "bf", nil, float32, native({ literal = true }))
   add("bfloatBind", "numbers", "bf", { 0.1, t.number }, float32, native())
   add("bfloatInf", "numbers", "bf", nil, math.huge,
       native({ literal = true }))
   add("bdouble", "numbers", "bd", nil, 0.1 + 0.2,
       native({ literal = true }))
   add("bdoubleHuge", "numbers", "bd", nil, 1e300,
       native({ literal = true }))
   add("bdoubleInf", "numbers", "bd", nil, -math.huge,
       native({ literal = true }))
   add("bdoubleNan", "numbers", "bd", nil, 0 / 0,
       native({ literal = true }))
   add("bdoubleBind", "numbers", "bd", { 0.1 + 0.2, t.number }, 0.1 + 0.2,
       native())
   -- An integral float in a float column: must stay a float.
   add("bdoubleWhole", "numbers", "bd", { 42.0, t.number }, 42.0, native())
   add("bdoubleInfBind", "numbers", "bd", { math.huge, t.number },
       math.huge, native())
   add("bdoubleNegInfBind", "numbers", "bd", { -math.huge, t.number },
       -math.huge, native())
   add("bdoubleNanBind", "numbers", "bd", { 0 / 0, t.number }, 0 / 0,
       native())
   add("bdoubleNull", "numbers", "bd", t.null, nil,
       native({ nullResult = true }))

   add("date", "dates", "d", { "2026-10-19", t.date },
       "2026-10-19 00:00:00")
   add("leapDay", "dates", "d", { "2024-02-29", t.date },
       "2024-02-29 00:00:00")
   add("invalidDate", "dates", "d", { "2026-02-30", t.date }, nil, fails)
   add("dateWithTime", "dates", "d",
       { "2026-10-19 13:45:30", t.timestamp }, "2026-10-19 13:45:30")
   add("timestamp", "dates", "ts",
       { "2026-10-19 13:45:30", t.timestamp },
       "2026-10-19 13:45:30.000000")
   -- Binds have no fractional seconds, so a literal is written instead.
   add("timestampFraction", "dates", "ts", nil,
       "2026-10-19 13:45:30.123456",
       { literal = true })
   add("timestampTz", "dates", "tstz",
       { "2026-10-19 13:45:30", t.timestamp },
       "2026-10-19 13:45:30.000000 " .. testTimeZone,
       { needsTimeZone = true })
   add("timestampTzOffset", "dates", "tstz", nil,
       "2026-10-19 13:45:30.500000 +05:30",
       { literal = true })
   -- LTZ values come in the session time zone; checked against TO_CHAR
   -- in the same session.
   local function ltz(extra)
      extra.needsTimeZone = true
      extra.checkText = "timestampAsText"
      return extra
   end
   add("timestampLtz", "dates", "tsltz",
       { "2026-10-19 13:45:30", t.timestamp },
       "2026-10-19 13:45:30.000000", ltz({}))
   local foreign = foreignTimeZone()
   add("ltzOtherZone", "dates", "tsltz", nil, timeInZone(foreign),
       ltz({ literal = true,
             sessionTimeZone = foreign }))
   add("ltzSummer", "dates", "tsltz", nil, "2026-07-15 14:00:00.000000",
       ltz({ literal = true,
             sessionTimeZone = regionTimeZone }))
   add("ltzWinter", "dates", "tsltz", nil, "2026-01-15 13:00:00.000000",
       ltz({ literal = true,
             sessionTimeZone = regionTimeZone }))
   add("dateNull", "dates", "d", t.null, nil, null)
   -- Bind formats: DATE with optional time, TIMESTAMP with optional
   -- fraction; years before Christ with a minus sign.
   add("dateBindTime", "dates", "d", { "2026-10-19 13:45:30", t.date },
       "2026-10-19 13:45:30")
   add("dateBindFraction", "dates", "d",
       { "2026-10-19 13:45:30.5", t.date }, nil, fails)
   add("tsBindFraction", "dates", "ts",
       { "2026-10-19 13:45:30.123456", t.timestamp },
       "2026-10-19 13:45:30.123456")
   add("tsBindZone", "dates", "tstz",
       { "2026-10-19 13:45:30 +02:00", t.timestamp }, nil,
       { needsTimeZone = true })
   add("dateMin", "dates", "d", { "0001-01-01", t.date },
       "0001-01-01 00:00:00")
   add("dateMax", "dates", "d", { "9999-12-31 23:59:59", t.date },
       "9999-12-31 23:59:59")
   add("dateOld", "dates", "d", { "1900-03-01", t.date },
       "1900-03-01 00:00:00")
   add("dateBc", "dates", "d", { "-4712-01-01", t.date },
       "-4712-01-01 00:00:00")
   add("dateBcLiteral", "dates", "d", nil, "-0044-03-15 00:00:00",
       { literal = true })
   add("tsBc", "dates", "ts", { "-0044-03-15 12:00:00.25", t.timestamp },
       "-0044-03-15 12:00:00.250000")
   add("tsMax", "dates", "ts",
       { "9999-12-31 23:59:59.999999", t.timestamp },
       "9999-12-31 23:59:59.999999")
   add("tstzBcLiteral", "dates", "tstz", nil,
       "-0044-03-15 12:00:00.000000 +01:00",
       { literal = true })
   -- luasql.type.time is bound as a plain string.
   add("timeAsString", "dates", "s", { "13:45:30", t.time }, "13:45:30")
   add("timeInDate", "dates", "d", { "13:45:30", t.time }, nil)

   -- Intervals, read as Oracle's text form in the precision of the
   -- column and compared with the text of the server. Binds are strings
   -- converted on the server.
   local function interval(extra)
      extra = extra or {}
      extra.checkText = "intervalAsText"
      return extra
   end
   local function ymBind(text)
      return interval({ write = "ymIntervalInsert",
                        writeParams = { { text, t.string } } })
   end
   local function dsBind(text)
      return interval({ write = "dsIntervalInsert",
                        writeParams = { { text, t.string } } })
   end
   add("ymLiteral", "dates", "iym", nil, "+01-02",
       interval({ literal = true }))
   add("ymBind", "dates", "iym", nil, "+01-02", ymBind("1-2"))
   add("ymNegative", "dates", "iym", nil, "-01-02", ymBind("-1-2"))
   -- The text the driver reads must be accepted as input again.
   add("ymOwnText", "dates", "iym", nil, "+01-02", ymBind("+01-02"))
   add("ymYear4", "dates", "iym4", nil, "+0001-02", ymBind("1-2"))
   add("ymNull", "dates", "iym", t.null, nil, interval({ nullResult = true }))
   add("dsLiteral", "dates", "ids", nil, "+01 02:03:04.500000",
       interval({ literal = true }))
   add("dsBind", "dates", "ids", nil, "+01 02:03:04.500000",
       dsBind("1 02:03:04.5"))
   add("dsNegative", "dates", "ids", nil, "-01 02:03:04.500000",
       dsBind("-1 02:03:04.5"))
   add("dsOwnText", "dates", "ids", nil, "+01 01:29:44.750000",
       dsBind("+000000001 01:29:44.750000000"))
   add("dsDay3", "dates", "ids3", nil, "+123 02:03:04.56",
       dsBind("123 2:3:4.56"))
   local tooLarge = dsBind("123 0:0:0")
   tooLarge.expectError = true
   add("dsTooLarge", "dates", "ids", nil, nil, tooLarge)
   -- A computed interval has the largest precisions (9 and 9).
   -- The backend gives the literal and the expression it is read with.
   add("dsDifference", "dates", "ts", nil, "+000000001 01:29:44.750000000",
       interval({ literal = true }))
   add("dsFetchNa", "dates", "ids", nil, "+01 02:03:04.500000",
       interval({ literal = true, fetchMode = "na" }))
   add("dsNull", "dates", "ids", t.null, nil, interval({ nullResult = true }))

   add("trueAsNumber", "booleans", "n", { true, t.boolean }, 1)
   add("falseAsNumber", "booleans", "n", { false, t.boolean }, 0)
   add("booleanColumn", "booleans", "b", { true, t.boolean }, true)
   add("booleanFalse", "booleans", "b", { false, t.boolean }, false)
   add("booleanNull", "booleans", "b", t.null, nil, null)
   add("plainTrue", "booleans", "b", true, true)
   add("plainFalse", "booleans", "b", false, false)
   add("plainTrueAsNumber", "booleans", "n", true, 1)
   add("booleanFetchNa", "booleans", "b", { true, t.boolean }, true,
       { fetchMode = "na" })

   add("ascii", "strings", "s", { "hello", t.string }, "hello")
   add("utf8", "strings", "s", { utf8Text, t.string }, utf8Text)
   add("spaces", "strings", "s", { "  padded  ", t.string }, "  padded  ")
   add("maxBytes", "strings", "s", { maxBytesText, t.string },
       maxBytesText)
   add("tooLong", "strings", "s", { maxBytesText .. "x", t.string }, nil,
       fails)
   add("emptyString", "strings", "s", { "", t.string }, "")
   add("embeddedZero", "strings", "s", { "ab\0cd", t.string }, "ab\0cd")
   add("stringNull", "strings", "s", t.null, nil, null)
   -- Plain strings stay text, also when they look like a date.
   add("plainString", "strings", "s", utf8Text, utf8Text)
   add("plainDateText", "strings", "s", "2026-10-19", "2026-10-19")
   add("plainZero", "strings", "s", "ab\0cd", "ab\0cd")
   add("stringFetchA", "strings", "s", { utf8Text, t.string }, utf8Text,
       { fetchMode = "a" })
   add("stringFetchMulti", "strings", "s", { utf8Text, t.string },
       utf8Text, { fetchMode = "multi" })
   add("nvarchar", "strings", "ns", { utf8Text, t.string }, utf8Text)
   add("nvarcharLong", "strings", "ns", { maxBytesText, t.string },
       maxBytesText)
   add("nvarcharNull", "strings", "ns", t.null, nil, null)
   -- Fixed length columns of 10 characters, padded with spaces.
   add("charPadded", "strings", "ch", { "abc", t.string },
       "abc" .. string.rep(" ", 7))
   add("charFull", "strings", "ch", { string.rep("\u{20AC}", 10), t.string },
       string.rep("\u{20AC}", 10))
   add("charTooLong", "strings", "ch", { "abcdefghijk", t.string }, nil,
       fails)
   add("charEmpty", "strings", "ch", { "", t.string },
       string.rep(" ", 10))
   add("charNull", "strings", "ch", t.null, nil, null)
   -- 10 euro signs: 20 bytes in AL16UTF16, 30 bytes in UTF-8.
   add("ncharEuro", "strings", "nch",
       { string.rep("\u{20AC}", 10), t.string },
       string.rep("\u{20AC}", 10))
   -- 5 emojis: 2 UTF-16 code units each, so the column is full.
   add("ncharEmoji", "strings", "nch",
       { string.rep("\u{1F600}", 5), t.string },
       string.rep("\u{1F600}", 5))
   add("ncharPadded", "strings", "nch", { "\u{E4}", t.string },
       "\u{E4}" .. string.rep(" ", 9))
   add("ncharNull", "strings", "nch", t.null, nil, null)

   local rowidNeeds = { "rowidSelect", "rowidLookup" }
   local iotNeeds = { "rowidSelect", "rowidLookup", "iotTableCreate" }
   add("rowid", "rowids", nil, nil, nil,
       { rowid = true, needs = rowidNeeds })
   add("rowidLogical", "rowids", nil, nil, nil,
       { rowid = true, iot = true, needs = iotNeeds })
   add("urowid", "rowids", "r", nil, nil,
       { rowid = true, store = true, needs = rowidNeeds })
   add("urowidLogical", "rowids", "r", nil, nil,
       { rowid = true, iot = true, store = true, needs = iotNeeds })
   add("urowidNull", "rowids", "r", t.null, nil, null)

   -- RAW, a binary column of at most 2000 bytes; reads give the bytes.
   -- A plain string is bound as text (by its Lua type); the cases with hex
   -- text check a conversion of the DBMS (Oracle) and need
   -- backend.hexTextBinary.
   local bytes = "\0\255A\0"
   local function hexText(extra)
      extra = extra or {}
      extra.needs = { "hexTextBinary" }
      return extra
   end
   add("rawLiteral", "raw", "rw", nil, bytes, { literal = true })
   add("rawHexBind", "raw", "rw", { "00FF4100", t.string }, bytes,
       hexText())
   add("rawHexLower", "raw", "rw", { "deadbeef", t.string },
       "\xDE\xAD\xBE\xEF", hexText())
   add("rawLarge", "raw", "rw", nil, string.rep("\xDE\xAD\xBE\xEF", 500),
       { literal = true })
   add("rawGuid", "raw", "rw", nil, nil,
       { literal = true, expectedLength = 16,
         needs = { "rawAsHex" } })
   add("rawTooLong", "raw", "rw", { string.rep("AB", 2001), t.string },
       nil, hexText({ expectError = true }))
   add("rawInvalidHex", "raw", "rw", { "XYZ", t.string }, nil,
       hexText({ expectError = true }))
   add("rawEmpty", "raw", "rw", { "", t.string }, "", hexText())
   add("rawNull", "raw", "rw", t.null, nil, null)
   -- luasql.type.binary: the bytes as they are, no hex text.
   add("rawBinary", "raw", "rw", { bytes, t.binary }, bytes)
   add("rawBinaryAll", "raw", "rw", { binaryOf(256), t.binary },
       binaryOf(256))
   add("rawBinaryMax", "raw", "rw", { binaryOf(2000), t.binary },
       binaryOf(2000))
   add("rawBinaryTooLong", "raw", "rw", { binaryOf(2001), t.binary }, nil,
       fails)
   add("rawBinaryEmpty", "raw", "rw", { "", t.binary }, "")
   add("rawBinaryNull", "raw", "rw", { t.null, t.binary }, nil, null)
   -- A plain string is text: the server reads it as hex.
   add("rawPlainHex", "raw", "rw", "00FF4100", bytes, hexText())
   add("rawFetchNa", "raw", "rw", { bytes, t.binary }, bytes,
       { fetchMode = "na" })

   -- BLOB: written as a literal, as luasql.type.binary or (with
   -- backend.hexTextBinary) as hex text, read as bytes.
   add("blobLiteral", "blob", "bl", nil, bytes, { literal = true })
   add("blobHexBind", "blob", "bl", { "00FF4100", t.string }, bytes,
       hexText())
   add("blobEmpty", "blob", "bl", nil, "", { literal = true })
   add("blobNull", "blob", "bl", t.null, nil, null)
   -- luasql.type.binary into a BLOB, below and above 32767 bytes, where
   -- the bind of the driver may change (luasql.oci8: SQLT_BIN, SQLT_LBI).
   add("blobBinary", "blob", "bl", { bytes, t.binary }, bytes)
   add("blobBinary32767", "blob", "bl", { binaryOf(32767), t.binary },
       binaryOf(32767))
   add("blobBinary32768", "blob", "bl", { binaryOf(32768), t.binary },
       binaryOf(32768))
   add("blobBinary1M", "blob", "bl", { binaryOf(1048576), t.binary },
       binaryOf(1048576))
   add("blobBinaryEmpty", "blob", "bl", { "", t.binary }, "")
   add("blobBinaryNull", "blob", "bl", { t.null, t.binary }, nil, null)
   add("blobFetchNa", "blob", "bl", { bytes, t.binary }, bytes,
       { fetchMode = "na" })
   -- 100000 bytes, more than one read piece in the driver.
   add("blobLarge", "blob", "bl", nil,
       string.rep("\xDE\xAD\xBE\xEF", 25000),
       { write = "blobLargeInsert", needs = { "blobLargeInsert" },
         writeParams = { { "DEADBEEF", t.string }, { 25000, t.int } } })

   -- JSON: written as text and read as text. How the DBMS stores it
   -- (key order, numbers, \u escapes, spaces) is its own matter; the
   -- read value must be the text the server gives for the stored value
   -- (backend.jsonAsText), unchanged by the driver.
   local function json(extra)
      extra = extra or {}
      extra.checkText = "jsonAsText"
      extra.serverText = true
      extra.needs = { "jsonAsText" }
      return extra
   end
   local jsonLong = '{"t":"' .. string.rep("x", 20000) .. '"}'
   add("jsonCompact", "json", "js",
       { '{"b" : 1.0, "a" : [1, 2e2, -0.5, true, null],'
            .. ' "s" : "\\u00e4\\u20ac"}', t.string }, nil, json())
   add("jsonUtf8", "json", "js", { '{"s" : "' .. utf8Text .. '"}', t.string },
       nil, json())
   add("jsonLiteral", "json", "js", nil, nil, json({ literal = true }))
   -- About 20000 characters, more than one read piece of 16384.
   add("jsonLarge", "json", "js", nil, nil, json({ literal = true }))
   add("jsonLargeBind", "json", "js", { jsonLong, t.string }, nil,
       json())
   add("jsonDuplicate", "json", "js", { '{"a":1,"a":2}', t.string }, nil,
       json({ expectError = true }))
   add("jsonInvalid", "json", "js", { '{"a":', t.string }, nil,
       json({ expectError = true }))
   -- An empty string is no JSON (PostgreSQL, MySQL, SQLite with
   -- json_valid reject it).
   add("jsonEmpty", "json", "js", { "", t.string }, nil,
       json({ expectError = true }))
   add("jsonNull", "json", "js", t.null, nil, json({ nullResult = true }))
   add("jsonFetchNa", "json", "js", { '{"a" : 1}', t.string }, nil,
       json({ fetchMode = "na" }))

   -- VECTOR: bound as text, plain or as luasql.type.string, and read as
   -- text. How the DBMS writes the numbers is its own matter; the read
   -- value must be the text the server gives for the stored value
   -- (backend.vectorAsText), unchanged by the driver, as with JSON.
   local function vector(extra)
      extra = extra or {}
      extra.checkText = "vectorAsText"
      extra.serverText = true
      extra.needs = extra.needs or {}
      extra.needs[#extra.needs + 1] = "vectorAsText"
      return extra
   end
   -- "[1,1,...,1]" of n dimensions: 2 * n + 1 bytes.
   local function onesVector(n)
      return "[" .. string.rep("1,", n - 1) .. "1]"
   end
   add("vecFloat32", "vector", "v3", { "[1.5,-2,0.25]", t.string }, nil,
       vector())
   add("vecPlain", "vector", "v3", "[1,2,3]", nil, vector())
   add("vecFloat64", "vector", "v64", { "[0.1,-2.5,1e-300,3]", t.string },
       nil, vector())
   add("vecInt8", "vector", "vi8", { "[1,-2,127,-128]", t.string }, nil,
       vector())
   add("vecBinary", "vector", "vbin", { "[255,1]", t.string }, nil,
       vector())
   -- Dimensions, indices of the values that are set, the values;
   -- indices 1 and 3 hold whether they count from 0 or from 1.
   add("vecSparse", "vector", "vsp", { "[10,[1,3],[1.5,-2]]", t.string },
       nil, vector())
   add("vecNull", "vector", "v3", t.null, nil, vector({ nullResult = true }))
   -- An empty string is no vector.
   add("vecEmpty", "vector", "v3", { "", t.string }, nil,
       vector({ expectError = true }))
   -- Larger than any text bind (literal from the backend).
   add("vecLarge", "vector", "v64", nil, nil, vector({ literal = true }))
   -- 32767 bytes, the longest text some drivers bind (luasql.oci8).
   add("vecBind32767", "vector", "v64", { onesVector(16383), t.string },
       nil, vector())
   -- One dimension more, 32769 bytes: only where the backend names the
   -- error of a text bind over 32767 bytes.
   add("vecBindTooLong", "vector", "v64", { onesVector(16384), t.string },
       nil, vector({ expectError = true, errorMatch = "vectorTooLongError",
                     needs = { "vectorTooLongError" } }))
   add("vecDimension", "vector", "v3", { "[1,2]", t.string }, nil,
       vector({ expectError = true, errorMatch = "vectorDimensionError" }))
   add("vecSyntax", "vector", "v3", { "[1,2,x]", t.string }, nil,
       vector({ expectError = true, errorMatch = "vectorSyntaxError" }))
   add("vecFetchNa", "vector", "v3", { "[4,5,6]", t.string }, nil,
       vector({ fetchMode = "na" }))

   add("clobAscii", "clob", "c", { asciiClob, t.string }, asciiClob)
   add("clobNull", "clob", "c", t.null, nil, null)
   add("clobUtf8", "clob", "c", { utf8Clob, t.string }, utf8Clob)
   add("clobZero", "clob", "c", { zeroClob, t.string }, zeroClob)
   add("clobFetchNa", "clob", "c", { utf8Clob, t.string }, utf8Clob,
       { fetchMode = "na" })
   add("nclobUtf8", "clob", "nc", { utf8Clob, t.string }, utf8Clob)
   add("nclobNull", "clob", "nc", t.null, nil, null)
   add("clobLarge", "clob", "c", { largeClob, t.string }, largeClob)
   -- An emoji takes two UTF-16 code units, which LOB lengths and offsets
   -- count. 40001 code units cross the driver's read pieces of 16384
   -- several times; with the leading "a" each piece border falls into a
   -- pair, without it between two pairs.
   local pairsText = string.rep("\u{1F600}", 20000)
   add("clobPairSplit", "clob", "c", { "a" .. pairsText, t.string },
       "a" .. pairsText)
   add("clobPairs", "clob", "c", { pairsText, t.string }, pairsText)
   add("nclobPairSplit", "clob", "nc", { "a" .. pairsText, t.string },
       "a" .. pairsText)
   add("nclobPairs", "clob", "nc", { pairsText, t.string }, pairsText)

   -- Several rows in one cursor; a cell is { param, expected }.
   local nullCell = { t.null }
   local function text(value)
      return { { value, t.string }, value }
   end
   local function rows(columns, rowList, extra)
      extra = extra or {}
      extra.columns = columns
      extra.rows = rowList
      extra.needs = { "typesInsertColumns", "typesRangeSelect" }
      return extra
   end
   local deadBeef = { { string.rep("\xDE\xAD\xBE\xEF", 500), t.binary },
                      string.rep("\xDE\xAD\xBE\xEF", 500) }
   local zeroByte = { { "\0", t.binary }, "\0" }
   add("rowsString", "rows", "s", nil, nil, rows({ "s" }, {
      { text(string.rep("x", 3000)) }, { text("ab") }, { nullCell },
      { text(string.rep("\u{E4}", 1000)) }, { nullCell }, { text("z") },
   }))
   add("rowsNumber", "rows", "n", nil, nil, rows({ "n" }, {
      { { { 42, t.int }, 42 } }, { nullCell }, { { { 0.5, t.number }, 0.5 } },
      { { { -7, t.int }, -7 } }, { nullCell },
   }))
   add("rowsTimestamp", "rows", "ts", nil, nil, rows({ "ts" }, {
      { { { "2026-10-19 13:45:30.5", t.timestamp },
          "2026-10-19 13:45:30.500000" } },
      { nullCell },
      { { { "2000-01-01 00:00:00", t.timestamp },
          "2000-01-01 00:00:00.000000" } },
   }))
   add("rowsClob", "rows", "c", nil, nil, rows({ "c" }, {
      { text(largeClob) }, { nullCell }, { text("x") }, { nullCell },
      { text(utf8Clob) },
   }))
   add("rowsNclob", "rows", "nc", nil, nil, rows({ "nc" }, {
      { text(utf8Clob) }, { nullCell }, { text(largeClob) }, { nullCell },
      { text("y") },
   }))
   add("rowsBlob", "rows", "bl", nil, nil, rows({ "bl" }, {
      { deadBeef }, { nullCell }, { zeroByte }, { nullCell }, { deadBeef },
   }))
   add("rowsRaw", "rows", "rw", nil, nil, rows({ "rw" }, {
      { deadBeef }, { nullCell }, { zeroByte }, { nullCell },
   }))
   add("rowsJson", "rows", "js", nil, nil, rows({ "js" }, {
      { text(jsonLong) }, { nullCell }, { text('{"a":1}') }, { nullCell },
   }))
   -- All columns at once, read with both kinds of keys.
   add("rowsColumnsNa", "rows", "n", nil, nil, rows(
      { "n", "s", "d", "c", "bl", "js" }, {
         { { { 1, t.int }, 1 }, text("a"),
           { { "2026-10-19", t.date }, "2026-10-19 00:00:00" },
           text(utf8Clob), deadBeef, text('{"a":1}') },
         { nullCell, nullCell, nullCell, nullCell, nullCell, nullCell },
         { nullCell, text("b"), nullCell, text("c"), nullCell,
           text(jsonLong) },
      }, { fetchMode = "na" }))

   add("long", "unsupported", nil, nil, nil, { unsupported = "long" })
   add("longRaw", "unsupported", nil, nil, nil, { unsupported = "longRaw" })
   return list
end

-- Count with a noun, singular for 1: "1 limit", "2 limits".
local function plural(count, noun)
   return string.format("%d %s%s", count, noun, count == 1 and "" or "s")
end

-- Bytes of a string of hex digits.
local function fromHex(hex)
   local bytes = hex:gsub("%x%x", function(digits)
      return string.char(tonumber(digits, 16))
   end)
   return bytes
end

-- Short readable form of a value for messages; binary data (not valid
-- UTF-8) as hex digits.
local function describe(value)
   if type(value) == "number" then
      if math.type(value) == "integer" then
         return string.format("%d (integer)", value)
      end
      return string.format("%.17g (float)", value)
   elseif type(value) == "string" and not utf8.len(value) then
      local hex = value:sub(1, 12):gsub(".", function(byte)
         return string.format("%02X", byte:byte())
      end)
      return string.format("0x%s%s (%d bytes)", hex,
                           #value > 12 and "..." or "", #value)
   elseif type(value) == "string" then
      -- At most 24 characters, cut at a character border.
      local shown = value
      local cut = utf8.offset(value, 25)
      if cut and cut <= #value then
         shown = value:sub(1, cut - 1) .. "..."
      end
      return string.format("%q (%d bytes)", shown, #value)
   end
   return tostring(value)
end

-- Compares a value read from column (nil for an expression) with the
-- expected one, depending on the number mode of the connection
-- (ctx.numberMode, nil if the driver has none). The subtype of a number
-- must fit: in exact mode and without a mode it is that of the expected
-- value, but a column the backend declares as floating point
-- (backend.floatColumns) gives a float. Returns "exact", "close" (float
-- mode only: within the tolerance, but not exact) or nil.
local function compare(ctx, value, expected, column)
   local mode = ctx.numberMode
   if type(value) ~= "number" or type(expected) ~= "number" then
      return value == expected and "exact" or nil
   end
   -- NaN is not equal to anything, not even to itself.
   if expected ~= expected then
      return value ~= value and "exact" or nil
   end
   if mode == "float" then
      if math.type(value) ~= "float" then
         return nil
      end
      if value == expected then
         return "exact"
      end
      -- As float first: math.abs(math.mininteger) overflows.
      local scale = math.abs(expected + 0.0)
      if math.abs(value - expected) <= scale * floatModeTolerance then
         return "close"
      end
      return nil
   end
   if value ~= expected then
      return nil
   end
   local subtype = math.type(expected)
   if mode == nil and column ~= nil
      and (ctx.backend.floatColumns or {})[column] then
      subtype = "float"
   end
   if math.type(value) ~= subtype then
      return nil
   end
   return "exact"
end

-- The expected value for messages, with the subtype compare requires:
-- from a column the backend declares as floating point
-- (backend.floatColumns) without a number mode, a float, with the name
-- of the column.
local function describeExpected(ctx, expected, column)
   if ctx.numberMode == nil and column ~= nil
      and type(expected) == "number"
      and (ctx.backend.floatColumns or {})[column] then
      return string.format("%.17g (float, float column %s)",
                           expected + 0.0, column)
   end
   return describe(expected)
end

-- The column a case reads, or nil if it reads an expression.
local function caseColumn(case)
   if case.readExpression ~= nil then
      return nil
   end
   return case.column
end

local function prepare(conn, sql)
   local stmt, err = conn:prepare(sql)
   if not stmt then
      error("prepare: " .. tostring(err), 0)
   end
   return stmt
end

local function closeStatement(stmt)
   local ok, err = stmt:close()
   if not ok then
      error("close statement: " .. tostring(err), 0)
   end
end

-- Executes a statement with parameters.
-- Returns true, or nil and an error message.
local function executeStatement(ctx, sql, params)
   local stmt = prepare(ctx.testConn, sql)
   local result, err = stmt:execute(params)
   closeStatement(stmt)
   if result == nil then
      return nil, tostring(err)
   end
   return true
end

-- Writes the value of a case into row id.
-- Returns true, or nil and an error message.
local function writeValue(ctx, id, case)
   local sql, params
   if case.literal then
      sql = string.format(ctx.backend.typesInsertLiteral, case.column,
                          case.literal)
      params = { { id, ctx.types.int } }
   elseif case.write then
      sql = string.format(ctx.backend[case.write], case.column)
      params = { { id, ctx.types.int }, table.unpack(case.writeParams) }
   else
      sql = string.format(ctx.backend.typesInsert, case.column)
      params = { { id, ctx.types.int }, case.param }
   end
   return executeStatement(ctx, sql, params)
end

-- The key of column name in a row fetched with names: the name in upper
-- case where the DBMS describes unquoted names so
-- (backend.columnNameCase).
local function columnKey(ctx, name)
   if ctx.backend.columnNameCase == "upper" then
      return name:upper()
   end
   return name
end

-- Fetches the only row of a cursor with the given fetch mode (nil for
-- fetch({})); name is the key of the column for the named modes.
-- Returns true and the value, or nil and an error message.
local function fetchValue(cur, fetchMode, name)
   if fetchMode == "multi" then
      local value, err = cur:fetch()
      if value == nil then
         return nil, err and tostring(err) or "row not found"
      end
      return true, value
   end
   local row, err
   if fetchMode == "a" or fetchMode == "na" then
      row, err = cur:fetch({}, fetchMode)
   else
      row, err = cur:fetch({})
   end
   if row == nil then
      return nil, err and tostring(err) or "row not found"
   end
   if fetchMode == "a" then
      return true, row[name]
   end
   if fetchMode == "na" and row[1] ~= row[name] then
      return nil, string.format("numeric key gives %s, named key %s",
                                describe(row[1]), describe(row[name]))
   end
   return true, row[1]
end

-- Runs a query with parameters and fetches the only row (see
-- fetchValue). Returns true and the value, or nil and an error message.
-- The third result is the column type the driver reports.
local function queryValue(ctx, sql, params, fetchMode, name)
   local stmt = prepare(ctx.testConn, sql)
   local cur, err = stmt:execute(params)
   if not cur then
      closeStatement(stmt)
      return nil, tostring(err)
   end
   local columnTypes = cur.getcoltypes and cur:getcoltypes()
   local ok, value = fetchValue(cur, fetchMode, name)
   -- Closes a cursor that is still open; the result does not matter.
   cur:close()
   closeStatement(stmt)
   return ok, value, columnTypes and columnTypes[1]
end

-- Returns a message if the reported column type is not the expected
-- one, nil if it matches or nothing is expected.
local function columnTypeProblem(expected, actual)
   if expected == nil or actual == expected then
      return nil
   end
   return string.format("column type %s, expected %s", tostring(actual),
                        expected)
end

-- The SQL expression that reads the number in column as text on the
-- server. backend.numberAsText is a format with one %s for the column,
-- or a function(column) that returns the expression, for SQL that needs
-- the column more than once.
local function numberAsText(backend, column)
   local form = backend.numberAsText
   if type(form) == "function" then
      return form(column)
   end
   return string.format(form, column)
end

-- Reads an expression of row id. Returns true and the value (nil for
-- NULL), or nil and an error message.
-- The third result is the column type the driver reports.
local function readValue(ctx, id, expression, fetchMode)
   local sql = string.format(ctx.backend.typesSelect, expression)
   return queryValue(ctx, sql, { { id, ctx.types.int } }, fetchMode,
                     columnKey(ctx, expression))
end

-- Runs a ROWID case: inserts row id, reads its ROWID and finds the row
-- again with it. With case.iot the row goes into the index organized
-- table (logical ROWID); with case.store the ROWID is written into the
-- column of the case first and read back from there.
-- Returns "pass", or "fail" and a message.
local function runRowidCase(ctx, id, case)
   local backend = ctx.backend
   local int = ctx.types.int
   local tableName = case.iot and backend.iotTable or backend.typesTable
   local ok, err
   if case.iot then
      ok, err = executeStatement(ctx, backend.iotInsert, { { id, int } })
   else
      ok, err = executeStatement(ctx, string.format(backend.typesInsert,
         "n"), { { id, int }, { 1, int } })
   end
   if not ok then
      return "fail", "insert: " .. err
   end
   local columnTypes = backend.columnTypes or {}
   local rowid, rowidType
   ok, rowid, rowidType = queryValue(ctx, string.format(backend.rowidSelect,
      tableName), { { id, int } })
   if not ok then
      return "fail", "read ROWID: " .. rowid
   end
   -- A string (Oracle) or an integer (SQLite); bound back as read.
   if rowid == "" or (type(rowid) ~= "string"
                      and math.type(rowid) ~= "integer") then
      return "fail", "ROWID read as " .. describe(rowid)
   end
   local problem = columnTypeProblem(columnTypes.rowid, rowidType)
   if problem then
      return "fail", "ROWID: " .. problem
   end

   if case.store then
      ctx.nextId = ctx.nextId + 1
      local storeId = ctx.nextId
      ok, err = executeStatement(ctx, string.format(backend.typesInsert,
         case.column), { { storeId, int }, rowid })
      if not ok then
         return "fail", "write: " .. err
      end
      local stored, storedType
      ok, stored, storedType = readValue(ctx, storeId, case.column)
      if not ok then
         return "fail", "read: " .. stored
      end
      problem = columnTypeProblem(columnTypes[case.column], storedType)
      if problem then
         return "fail", problem
      end
      if stored ~= rowid then
         return "fail", string.format("wrote %s, read back %s", rowid,
                                      describe(stored))
      end
   end

   local found
   ok, found = queryValue(ctx, string.format(backend.rowidLookup,
      tableName), { rowid })
   if not ok then
      return "fail", "find by ROWID " .. rowid .. ": " .. found
   end
   if found ~= id then
      return "fail", string.format("ROWID %s finds %s, not row %d", rowid,
                                   describe(found), id)
   end
   return "pass"
end

-- Returns the reason if the stored value of a number bind is the
-- expected one cut to the significant digits the backend keeps, else nil.
local function numberBindLimit(ctx, case, stored, expected)
   local limits = ctx.backend.limits or {}
   local digits = limits.numberBindDigits
   -- A float, plain or as luasql.type.number, is bound as a double.
   local doubleBind = math.type(case.param) == "float"
      or type(case.param) == "table" and case.param[2] == ctx.types.number
   if not digits or not stored or stored.value == expected
      or type(expected) ~= "number" or not doubleBind then
      return nil
   end
   local cut = tonumber(string.format("%." .. digits .. "g", expected))
   if stored.value ~= cut then
      return nil
   end
   local reason = limits.numberBind
   -- The hint only helps for values that luasql.type.int can hold.
   if limits.numberBindHint and math.tointeger(expected) then
      reason = reason .. "; " .. limits.numberBindHint
   end
   return string.format("%s; server has %s", reason, stored.text)
end

-- Runs a case for a column type the driver does not support on purpose:
-- reading must fail with the expected error, not return a value.
-- Returns "limit" and the reason, or "fail" and a message.
local function runUnsupportedCase(ctx, id, case)
   local spec = ctx.backend.unsupportedTypes[case.unsupported]
   local params = { { id, ctx.types.int } }
   local ok, err = executeStatement(ctx, spec.insert, params)
   if not ok then
      return "fail", "insert: " .. err
   end
   local value
   ok, value = queryValue(ctx, spec.select, params)
   if ok then
      return "fail", "read " .. describe(value) .. ", expected an error"
   end
   if not value:find(spec.errorPattern, 1, true) then
      return "fail", "unexpected error: " .. value
   end
   return "limit", spec.reason
end

-- Runs a rows case: writes case.rows into consecutive rows starting at
-- id (one cell { param, expected } per column of case.columns), reads
-- them back in one cursor and compares cell by cell.
-- Returns "pass", or "fail" and a message.
local function runRowsCase(ctx, id, case)
   local backend = ctx.backend
   local int = ctx.types.int
   -- Placeholders :2, :3, ...; with backend.paramPrefix e.g. $2, $3;
   -- with backend.positionalPlaceholder that one for each.
   local placeholders = {}
   for k = 1, #case.columns do
      placeholders[k] = backend.positionalPlaceholder
         or (backend.paramPrefix or ":") .. (k + 1)
   end
   local columnList = table.concat(case.columns, ", ")
   local insert = string.format(backend.typesInsertColumns, columnList,
                                table.concat(placeholders, ", "))
   local lastId = id + #case.rows - 1
   ctx.nextId = lastId
   for k, row in ipairs(case.rows) do
      local params = { { id + k - 1, int } }
      for c, cell in ipairs(row) do
         params[c + 1] = cell[1]
      end
      local ok, err = executeStatement(ctx, insert, params)
      if not ok then
         return "fail", string.format("insert row %d: %s", k, err)
      end
   end

   local stmt = prepare(ctx.testConn,
      string.format(backend.typesRangeSelect, columnList))
   local cur, err = stmt:execute({ { id, int }, { lastId, int } })
   if not cur then
      closeStatement(stmt)
      return "fail", "select: " .. tostring(err)
   end
   local mode = case.fetchMode or "n"
   local count, problem, limited = 0, nil, false
   local row
   row, err = cur:fetch({}, mode)
   while row ~= nil and problem == nil do
      count = count + 1
      local cells = case.rows[count]
      if cells == nil then
         problem = "more rows than written"
         break
      end
      for c, column in ipairs(case.columns) do
         local name = columnKey(ctx, column)
         local value = mode == "a" and row[name] or row[c]
         local expected = cells[c][2]
         if mode == "na" and row[c] ~= row[name] then
            problem = string.format("row %d, %s: numeric key gives %s,"
               .. " named key %s", count, name, describe(row[c]),
               describe(row[name]))
         elseif not compare(ctx, value, expected, column) then
            local limit = (case.limitCells or {})[count]
            limit = limit and limit[column]
            if limit ~= nil and compare(ctx, value, limit, column) then
               limited = true
            else
               problem = string.format("row %d, %s: expected %s, got %s",
                  count, name, describeExpected(ctx, expected, column),
                  describe(value))
            end
         end
         if problem then
            break
         end
      end
      if problem == nil then
         row, err = cur:fetch({}, mode)
      end
   end
   -- Closes a cursor that is still open; the result does not matter.
   cur:close()
   closeStatement(stmt)
   if problem then
      return "fail", problem
   end
   if err ~= nil then
      return "fail", "fetch: " .. tostring(err)
   end
   if count ~= #case.rows then
      return "fail", string.format("expected %d rows, got %d", #case.rows,
                                   count)
   end
   if limited then
      return "limit", case.limitReason
   end
   return "pass"
end

-- The value of case.limitValue; true stands for the bound value.
local function limitValue(case)
   if case.limitValue ~= true then
      return case.limitValue
   end
   if type(case.param) == "table" then
      return case.param[1]
   end
   return case.param
end

-- A case that expects an error stored its value: reads it back.
-- Returns the reason if the backend expects this value as a limit
-- (limitNull, limitValue), else nil.
local function storedLimit(ctx, id, case)
   if not case.limitNull and case.limitValue == nil then
      return nil
   end
   local ok, value = readValue(ctx, id, case.readExpression or case.column,
                               case.fetchMode)
   if not ok then
      return nil
   end
   if case.limitNull and value == nil
      or case.limitValue ~= nil
         and compare(ctx, value, limitValue(case), caseColumn(case)) then
      return case.limitReason
   end
   return nil
end

-- Runs one case. Returns "pass", or "limit" or "fail" and a message.
local function runCase(ctx, id, case)
   if case.rowid then
      return runRowidCase(ctx, id, case)
   end
   if case.unsupported then
      return runUnsupportedCase(ctx, id, case)
   end
   if case.rows then
      return runRowsCase(ctx, id, case)
   end
   local ok, err = writeValue(ctx, id, case)
   if not ok then
      if case.expectError or case.errorAllowed then
         local pattern = case.errorMatch and ctx.backend[case.errorMatch]
         if pattern and not tostring(err):find(pattern) then
            return "fail", string.format("write: expected an error like"
                                         .. " %s, got %s", pattern, err)
         end
         return "pass"
      end
      if case.limitError and err:find(case.limitError) then
         return "limit", case.limitReason
      end
      return "fail", "write: " .. err
   end
   if case.expectError then
      local reason = storedLimit(ctx, id, case)
      if reason then
         return "limit", reason
      end
      return "fail", "expected an error, the value was stored"
   end

   local value
   local expression = case.readExpression or case.column
   local columnType
   ok, value, columnType = readValue(ctx, id, expression, case.fetchMode)
   if not ok then
      return "fail", "read: " .. value
   end
   local expectedType = case.columnType
   if expectedType == nil and case.readExpression == nil then
      expectedType = (ctx.backend.columnTypes or {})[case.column]
   end
   local problem = columnTypeProblem(expectedType, columnType)
   if problem then
      return "fail", problem
   end

   local stored
   if case.checkServer then
      local textOk, text = readValue(ctx, id,
         numberAsText(ctx.backend, case.column))
      if textOk then
         stored = { text = tostring(text), value = tonumber(text) }
      else
         stored = { text = "unknown (" .. tostring(text) .. ")" }
      end
   end
   local textQuery = case.checkText and ctx.backend[case.checkText]
   if textQuery then
      local textOk, text = readValue(ctx, id,
         string.format(textQuery, expression))
      if textOk then
         stored = { text = describe(text), value = text }
      else
         stored = { text = "unknown (" .. tostring(text) .. ")" }
      end
   end
   if case.checkHex and ctx.backend.rawAsHex then
      local hexOk, hex = readValue(ctx, id,
         string.format(ctx.backend.rawAsHex, case.column))
      if hexOk then
         local bytes = hex and fromHex(hex)
         stored = { text = describe(bytes), value = bytes }
      else
         stored = { text = "unknown (" .. tostring(hex) .. ")" }
      end
   end

   local expected = case.expected
   if case.nullResult then
      expected = nil
   end
   -- The text of the server is the expected value; it must exist.
   if case.serverText and not case.nullResult then
      if stored == nil or stored.value == nil then
         return "fail", "no text of the stored value on the server: "
            .. (stored and stored.text or "NULL")
      end
      expected = stored.value
   end
   -- A value made on the server is known only from there.
   if case.expectedLength and stored then
      expected = stored.value
      if type(expected) ~= "string" or #expected ~= case.expectedLength then
         return "fail", string.format("expected %d bytes, server has %s",
                                      case.expectedLength, stored.text)
      end
   end
   -- At a known bind limit the read is judged against the stored value.
   -- Without conversion by the client library, the read value is the
   -- stored one.
   local bindStored = stored
   if case.exactRead and type(value) == "number" then
      bindStored = { value = value, text = string.format("%.17g", value) }
   end
   local limitReason = numberBindLimit(ctx, case, bindStored, expected)
   if limitReason then
      expected = bindStored.value
   end

   local match = compare(ctx, value, expected, caseColumn(case))
   -- Values the client library does not convert must be exact.
   if match == "close" and case.exactRead then
      match = nil
   end
   local storedOk = stored == nil or stored.value == expected
   if match and storedOk then
      if match == "close" then
         local limits = ctx.backend.limits or {}
         local reason = limits.floatRead or "float mode: not exact"
         -- The nearest double to an integer is a limit of the type, not
         -- a rounding error of the client library.
         local exact = stored and stored.value or expected
         if limits.doubleInteger and math.type(expected) == "integer"
            and value == exact + 0.0 then
            reason = limits.doubleInteger
         end
         reason = string.format("%s; got %s", reason, describe(value))
         limitReason = limitReason and (limitReason .. "; " .. reason)
            or reason
      end
      if limitReason then
         return "limit", limitReason
      end
      return "pass"
   end
   if case.limitNull and value == nil
      and (stored == nil or stored.value == nil) then
      return "limit", case.limitReason
   end
   if case.limitValue ~= nil
      and compare(ctx, value, limitValue(case), caseColumn(case)) then
      return "limit", case.limitReason
   end

   if match then
      return "fail", "read back correctly, but server has " .. stored.text
   end
   local message = string.format("expected %s, got %s",
                                 describeExpected(ctx, expected,
                                                  caseColumn(case)),
                                 describe(value))
   if stored and storedOk then
      message = message .. "; stored correctly as " .. stored.text
         .. ", lost while reading"
   elseif stored then
      message = message .. "; server has " .. stored.text
         .. ", lost while binding"
   end
   return "fail", message
end

-- Returns why a case is skipped, or nil.
local function skipReason(ctx, case)
   if case.column and not ctx.columns[case.column] then
      return "backend has no column " .. case.column
   end
   if case.skip then
      return case.skip
   end
   for _, column in ipairs(case.columns or {}) do
      if not ctx.columns[column] then
         return "backend has no column " .. column
      end
   end
   for _, key in ipairs(case.needs or {}) do
      if not ctx.backend[key] then
         return "backend has no " .. key
      end
   end
   if case.unsupported
      and not (ctx.backend.unsupportedTypes or {})[case.unsupported] then
      return "backend has no unsupported type " .. case.unsupported
   end
   if case.needsTimeZone and not ctx.timeZoneSet then
      return "session time zone not set"
   end
   if case.literal and not ctx.backend.typesInsertLiteral then
      return "backend has no typesInsertLiteral"
   end
   return nil
end

-- Runs a case; one with sessionTimeZone runs in that session time zone,
-- and testTimeZone is set again afterwards.
local function runCaseInZone(ctx, id, case)
   if not case.sessionTimeZone then
      return runCase(ctx, id, case)
   end
   local set = ctx.backend.sessionSettings.timeZone.set
   local ok, err = dbutil.exec(ctx.testConn,
                               string.format(set, case.sessionTimeZone))
   if not ok then
      return "fail", string.format("cannot set session time zone %s: %s",
                                   case.sessionTimeZone, err)
   end
   local runOk, status, message = pcall(runCase, ctx, id, case)
   ok, err = dbutil.exec(ctx.testConn, string.format(set, testTimeZone))
   if not runOk then
      error(status, 0)
   end
   if not ok then
      return "fail", "cannot restore session time zone: " .. err
   end
   return status, message
end

-- Runs all cases of the given blocks, prints failures, limits, skips
-- and a summary. Adds the limits to ctx.limitCount and returns the number
-- of failed cases.
local function runBlock(ctx, title, cases, blocks)
   print("  " .. title .. ":")
   local passed, limits, failed, skipped = 0, 0, 0, 0
   for _, case in ipairs(cases) do
      if blocks[case.block] then
         local prefix = string.format("    %-17s ", case.name)
         local reason = skipReason(ctx, case)
         if reason then
            skipped = skipped + 1
            report.print(prefix, "skipped: " .. reason, "skip")
         else
            ctx.nextId = ctx.nextId + 1
            local ok, status, message = pcall(runCaseInZone, ctx,
                                              ctx.nextId, case)
            if not ok then
               status, message = "fail", status
            end
            if status == "pass" then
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
   end
   report.print("    ", string.format("%d passed, %s, %d failed, %d skipped",
                                    passed, plural(limits, "limit"), failed,
                                    skipped), failed > 0 and "fail" or "pass")
   ctx.limitCount = ctx.limitCount + limits
   return failed
end

-- Sets a session setting of the backend. Returns the old value, or nil
-- and an error message.
local function changeSetting(ctx, name, value)
   local settings = ctx.backend.sessionSettings or {}
   local setting = settings[name]
   if not setting then
      return nil, "backend has no session setting " .. name
   end
   local old, err = dbutil.queryValue(ctx.testConn, setting.query)
   if old == nil then
      return nil, err
   end
   local ok
   ok, err = dbutil.exec(ctx.testConn, string.format(setting.set, value))
   if not ok then
      return nil, err
   end
   return old
end

local function restoreSetting(ctx, name, old)
   local setting = ctx.backend.sessionSettings[name]
   local ok, err = dbutil.exec(ctx.testConn, string.format(setting.set, old))
   if not ok then
      report.print("  warning: ",
                   string.format("cannot restore %s: %s", name, err), "note")
   end
end

-- Switches the number mode of the test connection; affects cursors
-- opened afterwards. Raises an error on failure.
local function setNumberMode(ctx, mode)
   local ok, err = ctx.testConn:setoption("numbers", mode)
   if not ok then
      error(string.format("cannot set number mode %s: %s",
                          mode, tostring(err)), 0)
   end
   ctx.numberMode = mode
end

-- Runs all blocks. Returns the number of failed cases.
local function runBlocks(ctx, cases)
   local failed = 0

   local oldTimeZone, err = changeSetting(ctx, "timeZone", testTimeZone)
   ctx.timeZoneSet = oldTimeZone ~= nil
   if not oldTimeZone then
      report.print("  note: ", "time zone not set: " .. tostring(err),
                   "note")
   end

   local settings = ctx.backend.sessionSettings or {}
   local locale = settings.locale
   local localeValues = locale and locale.testValues or { false }
   local typeBlocks = { numbers = true, dates = true, booleans = true }
   for _, value in ipairs(localeValues) do
      local title = "numbers, dates, booleans"
      local oldLocale
      if value then
         title = string.format("%s, %s = %s", title, locale.label, value)
         oldLocale, err = changeSetting(ctx, "locale", value)
      end
      if value and not oldLocale then
         report.print("  ", string.format("cannot set %s = %s: %s",
                                          locale.label, value,
                                          tostring(err)), "fail")
         failed = failed + 1
      else
         failed = failed + runBlock(ctx, title, cases, typeBlocks)
      end
      if oldLocale then
         restoreSetting(ctx, "locale", oldLocale)
      end
   end

   if ctx.numberMode then
      local oldMode = ctx.numberMode
      setNumberMode(ctx, "float")
      local ok, result = pcall(runBlock, ctx, "numbers, float mode", cases,
                               { numbers = true })
      setNumberMode(ctx, oldMode)
      if not ok then
         error(result, 0)
      end
      failed = failed + result
   end

   failed = failed + runBlock(ctx, "strings", cases, { strings = true })
   failed = failed + runBlock(ctx, "rowids", cases, { rowids = true })
   failed = failed + runBlock(ctx, "raw", cases, { raw = true })
   if oldTimeZone then
      restoreSetting(ctx, "timeZone", oldTimeZone)
   end
   failed = failed + runBlock(ctx, "clob", cases, { clob = true })
   failed = failed + runBlock(ctx, "blob", cases, { blob = true })
   failed = failed + runBlock(ctx, "json", cases, { json = true })
   -- One line instead of a skipped line per case for a DBMS without
   -- vectors.
   local hasVector = false
   for _, column in ipairs(vectorColumns) do
      hasVector = hasVector or ctx.columns[column] == true
   end
   if hasVector then
      failed = failed + runBlock(ctx, "vector", cases, { vector = true })
   else
      report.print("  vector: ", "skipped: backend has no vector column",
                   "skip")
   end
   failed = failed + runBlock(ctx, "rows", cases, { rows = true })
   failed = failed + runBlock(ctx, "unsupported", cases,
                              { unsupported = true })
   return failed
end

-- ctx: tier, driver, backend, testConn, adminConn (may be nil)
-- Returns true and optionally a note on known limitations, "skipped"
-- and the reason if it skips itself, or nil and an error message.
function dataTypes.run(ctx)
   local backend = ctx.backend
   local conn = ctx.testConn
   if not dbutil.hasBindApi(ctx) then
      return "skipped", dbutil.noBindApiReason
   end
   if backend.typesTableCreate == nil then
      return "skipped", "backend has no test table"
   end

   local typesCtx = {
      testConn = conn,
      backend = backend,
      types = ctx.driver.type,
      columns = {},
      nextId = 0,
      limitCount = 0,
      timeZoneSet = false,
   }
   -- nil if the driver has no number modes (getoption raises an error
   -- for an unknown option).
   if conn.getoption and conn.setoption then
      local ok, mode = pcall(conn.getoption, conn, "numbers")
      typesCtx.numberMode = ok and mode or nil
   end
   for _, column in ipairs(backend.typesColumns) do
      typesCtx.columns[column] = true
   end
   local cases = makeCases(typesCtx.types)
   local overrides = backend.typeCaseOverrides or {}
   local literals = backend.typeLiterals or {}
   for _, case in ipairs(cases) do
      -- The SQL of a literal case: a string, or a table of case fields
      -- with the literal (e.g. also readExpression).
      if case.literal == true then
         local entry = literals[case.name]
         if type(entry) == "table" then
            for key, value in pairs(entry) do
               case[key] = value
            end
         elseif entry then
            case.literal = entry
         else
            case.literal = nil
            case.skip = "backend has no literal for this case"
         end
      end
      for key, value in pairs(overrides[case.name] or {}) do
         case[key] = value
      end
   end

   -- Tables left behind by an aborted run are dropped first.
   local tables = { { backend.typesTableCreate, backend.typesTableDrop } }
   if backend.iotTableCreate then
      tables[#tables + 1] = { backend.iotTableCreate, backend.iotTableDrop }
   end
   for _, spec in pairs(backend.unsupportedTypes or {}) do
      tables[#tables + 1] = { spec.create, spec.drop }
   end
   local function dropTables()
      for _, statements in ipairs(tables) do
         local ok, err = dbutil.exec(conn, statements[2])
         if not ok then
            report.print("  warning: ", "cannot drop test table: " .. err,
                         "note")
         end
      end
   end
   for _, statements in ipairs(tables) do
      dbutil.exec(conn, statements[2])
      local ok, err = dbutil.exec(conn, statements[1])
      if not ok then
         dropTables()
         return nil, "creating test table: " .. err
      end
   end

   local runOk, result = pcall(runBlocks, typesCtx, cases)
   dropTables()

   if not runOk then
      return nil, tostring(result)
   end
   if result > 0 then
      return nil, plural(result, "case") .. " failed"
   end
   if typesCtx.limitCount > 0 then
      return true, plural(typesCtx.limitCount, "known limitation")
   end
   return true
end

return dataTypes
