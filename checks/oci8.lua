-- checks/oci8.lua
-- Short functional test of the luasql OCI8 driver against an Oracle database.
-- The password comes from the environment variable ORACLE_TEST_PASSWORD
-- only and is never printed; a password on the command line is refused.
-- Connection and user default to the variables of the stress test:
-- ORACLE_TEST_HOST, _PORT (1521), _NAME and ORACLE_TEST_USER; an argument
-- given wins. Optional: ORACLE_TEST_EXTERNAL, a connect
-- string for a logon without a password (operating system or wallet),
-- and ORACLE_TEST_PROXY_USER with ORACLE_TEST_PROXY_PASSWORD for a proxy
-- logon as ORACLE_TEST_USER; without them these checks are skipped.
-- Errors are compared by their ORA- code only, never by their text.
--
--   set ORACLE_TEST_PASSWORD=...
--   lua checks/oci8.lua
--   lua checks/oci8.lua tcps://dbhost:2484/FREEPDB1
--   lua checks/oci8.lua dbhost:1521/FREEPDB1 luatest
--
-- Needs the Oracle Instant Client (oci.dll) in PATH.
-- Exit code: 0 = all checks passed, 1 = at least one check failed,
-- 2 = a password on the command line or missing variables.

local argparse = require "argparse"

local parser = argparse("checks/oci8.lua", "Functional test of the luasql OCI8 driver")
parser:argument("connect", "Easy Connect string, e.g. host:1521/service"
                .. " (default: ORACLE_TEST_HOST:_PORT/_NAME)"):args("?")
parser:argument("user", "Database user (default: env ORACLE_TEST_USER)"):args("?")
-- a password on the command line is refused below; not shown in --help
parser:argument("passwd"):args("?"):hidden(true)
local args = parser:parse()
if args.passwd then
  io.stderr:write("checks/oci8.lua: the password comes from"
                  .. " ORACLE_TEST_PASSWORD only, not from the command line\n")
  os.exit(2)
end
if not args.connect and os.getenv("ORACLE_TEST_HOST") then
  args.connect = os.getenv("ORACLE_TEST_HOST") .. ":"
    .. (os.getenv("ORACLE_TEST_PORT") or "1521") .. "/"
    .. (os.getenv("ORACLE_TEST_NAME") or "")
end
args.user = args.user or os.getenv("ORACLE_TEST_USER")
local passwd = os.getenv("ORACLE_TEST_PASSWORD")
do
  local missing = {}
  if not args.connect then
    missing[#missing + 1] = "no connection; give it as the first argument"
      .. " or set ORACLE_TEST_HOST, _PORT and _NAME"
  end
  if not args.user then
    missing[#missing + 1] = "no user; give it as the second argument or set"
      .. " ORACLE_TEST_USER"
  end
  if not passwd or passwd == "" then
    missing[#missing + 1] = "no password; set ORACLE_TEST_PASSWORD"
  end
  if #missing > 0 then
    for _, m in ipairs(missing) do
      io.stderr:write("checks/oci8.lua: " .. m .. "\n")
    end
    os.exit(2)
  end
end
do
  local odd = passwd:match("^[%s\"']") or passwd:match("[%s\"']$")
  print(string.format("  [INFO] password length %d%s", #passwd,
    odd and ", has a leading/trailing blank or quote!" or ""))
end

local failed = 0
local function check(name, cond, detail)
  if cond then
    print("  [OK] " .. name)
  else
    failed = failed + 1
    print("  [FAIL] " .. name .. (detail and (" -> " .. tostring(detail)) or ""))
  end
end
local function info(name, value)
  print(string.format("  [INFO] %s: %s", name, tostring(value)))
end
local function mask(s)
  if passwd and #passwd > 0 then
    s = tostring(s):gsub(passwd:gsub("%p", "%%%0"), "***")
  end
  return s
end

local TABLE = "lt_oci8"
-- a-umlaut, o-umlaut, u-umlaut, sharp s, euro sign: 5 characters, 11 bytes in UTF-8
local TXT = "\u{E4}\u{F6}\u{FC}\u{DF}\u{20AC}"

print("-- load driver")
local ok, luasql = pcall(require, "luasql.oci8")
check("require luasql.oci8", ok and type(luasql) == "table", luasql)
if not ok or type(luasql) ~= "table" then os.exit(1) end
info("version", luasql._VERSION)

print("-- connect")
local env = assert(luasql.oci8())
local conn, err = env:connect(args.connect, args.user, passwd)
check("connect", conn ~= nil, err and mask(err))
if not conn then os.exit(1) end

local function exec(sql)
  return conn:execute(sql)
end
-- PURGE: no copy in the recycle bin of the test user (LOB segments
-- included); IF EXISTS: no error if the table is not there (Oracle 23ai)
local function drop(name)
  return exec("DROP TABLE IF EXISTS " .. name .. " PURGE")
end
local function scalar(sql)
  local cur, e = exec(sql)
  if not cur or type(cur) ~= "userdata" then return nil, e end
  local v = cur:fetch()
  cur:close()
  return v
end

-- how the session is connected: protocol and, if the view may be read,
-- the negotiated encryption and integrity algorithms (information only)
info("network protocol",
  scalar("SELECT SYS_CONTEXT('USERENV', 'NETWORK_PROTOCOL') FROM dual"))
do
  local cur = exec([[SELECT network_service_banner FROM v$session_connect_info
                      WHERE sid = SYS_CONTEXT('USERENV', 'SID')]])
  if type(cur) == "userdata" then
    local enc, sum = "none", "none"
    local b = cur:fetch()
    while b do
      enc = b:match("^(%S+) Encryption service adapter") or enc
      sum = b:match("^(%S+) Crypto%-checksumming service adapter") or sum
      b = cur:fetch()
    end
    info("network encryption", enc)
    info("network integrity", sum)
  else
    info("network encryption", "unknown (no access to V$SESSION_CONNECT_INFO)")
  end
end

-- drop leftovers of an earlier run
drop(TABLE)

print("-- DDL and DML")
local r, e = exec("CREATE TABLE " .. TABLE ..
  " (id NUMBER(10) PRIMARY KEY, txt VARCHAR2(40 CHAR), num NUMBER(12,3), d DATE, ts TIMESTAMP)")
check("create table", r ~= nil, e)
r, e = exec("INSERT INTO " .. TABLE .. " VALUES (1, '" .. TXT .. "', 3.5, DATE '2026-10-17', " ..
  "TIMESTAMP '2026-10-17 12:34:56')")
check("insert returns 1", r == 1, e or r)
check("row count of conn:execute is an integer", math.type(r) == "integer",
      tostring(math.type(r)))
r, e = exec("UPDATE " .. TABLE .. " SET num = num + 1 WHERE id = 1")
check("update returns 1", r == 1, e or r)

print("-- query")
local cur
cur, e = exec("SELECT id, txt, num, d, ts FROM " .. TABLE .. " ORDER BY id")
check("select returns a cursor", type(cur) == "userdata", e)
if type(cur) == "userdata" then
  local names, types = cur:getcolnames(), cur:getcoltypes()
  check("column names", names[1] == "id" and names[2] == "txt" and names[5] == "ts",
        table.concat(names, ","))
  info("column types", table.concat(types, ","))
  local id, txt, num, d, ts = cur:fetch()
  check("id read back", tonumber(id) == 1, id)
  info("id lua type", math.type(id) or type(id))
  check("text read back with umlauts", txt == TXT, txt)
  check("number read back", tonumber(num) == 4.5, num)
  info("date as delivered", d)
  info("timestamp as delivered", ts)
  check("second fetch returns nil", cur:fetch() == nil)
  local fok = pcall(cur.fetch, cur)
  check("cursor is closed after the last row", not fok)
  pcall(cur.close, cur)
end
-- server side check: Lua round trips hide a wrong character set
check("server counts 5 characters (UTF-8 intact)",
      tonumber(scalar("SELECT LENGTH(txt) FROM " .. TABLE .. " WHERE id = 1")) == 5)

print("-- transactions")
check("setautocommit(false)", conn:setautocommit(false))
exec("INSERT INTO " .. TABLE .. " (id, txt) VALUES (2, 'rollback')")
conn:rollback()
check("rollback undoes the insert",
      tonumber(scalar("SELECT COUNT(*) FROM " .. TABLE)) == 1)
exec("INSERT INTO " .. TABLE .. " (id, txt) VALUES (3, 'commit')")
conn:commit()
check("commit keeps the insert",
      tonumber(scalar("SELECT COUNT(*) FROM " .. TABLE)) == 2)
conn:setautocommit(true)
-- a commit that violates a deferred constraint fails, and Oracle rolls
-- the transaction back
drop("lt_oci8_def")
exec("CREATE TABLE lt_oci8_def (id NUMBER CONSTRAINT lt_oci8_def_pk"
     .. " PRIMARY KEY DEFERRABLE INITIALLY DEFERRED)")
conn:setautocommit(false)
exec("INSERT INTO lt_oci8_def (id) VALUES (1)")
exec("INSERT INTO lt_oci8_def (id) VALUES (1)")
local cok, cerr = conn:commit()
-- A commit, rollback or other call that OCI answers with
-- OCI_SUCCESS_WITH_INFO counts as success. No normal call gives that
-- warning, so this is checked once with a fault build (not in the
-- repo), as are the paths of an unknown status in checkerr, a failed
-- error handle in create_environment and a failed rollback in
-- conn:close() (detach before the logoff).
check("failing commit returns false and a message",
      cok == false and tostring(cerr):find("ORA%-") ~= nil, tostring(cerr))
if cerr then info("failing commit", mask(cerr)) end
check("failing commit rolls back",
      tonumber(scalar("SELECT COUNT(*) FROM lt_oci8_def")) == 0)
conn:setautocommit(true)
drop("lt_oci8_def")

print("-- error path")
local c2, e2 = exec("SELECT * FROM lt_oci8_does_not_exist")
check("error returns nil and ORA-00942", c2 == nil and tostring(e2):find("ORA%-00942") ~= nil, e2)
if e2 then info("message", mask(e2)) end
-- an empty statement fails before the execute (OCIStmtPrepare); the
-- statement handle must be freed on that path, too
local c3, e3 = exec("")
check("empty statement returns nil and ORA-24373",
  c3 == nil and tostring(e3):find("ORA%-24373") ~= nil, e3)
local c4, e4 = conn:prepare("")
check("prepare of an empty statement returns nil and ORA-24373",
  c4 == nil and tostring(e4):find("ORA%-24373") ~= nil, e4)

print("-- unsupported column type")
local cu, eu = conn:execute("select bfilename('X', 'y') from dual")
check("unsupported type returns nil and message",
      cu == nil and tostring(eu):find("unsupported column type") ~= nil, eu)
collectgarbage()

local st = conn:prepare("select bfilename('X', 'y') from dual")
local cs, es = st:execute({})
check("prepared: unsupported type returns nil and message",
      cs == nil and tostring(es):find("unsupported column type") ~= nil, es)
check("statement closes after failed execute", st:close())

print("-- CLOB")
local function fetch1(sql)
  local fc, fe = conn:execute(sql)
  if not fc then return false, fe end
  local fv, fe2 = fc:fetch()
  fc:close()
  return fe2 == nil, fv, fe2
end

local parts, expect = {}, {}
for _ = 1, 10 do
  for _, ch in ipairs{"x", "ä", "ö", "ü", "ß"} do
    parts[#parts + 1] = "to_clob(rpad('" .. ch .. "', 1500, '" .. ch .. "'))"
    expect[#expect + 1] = string.rep(ch, 1500)
  end
end

local expr, exp = table.concat(parts, " || "), table.concat(expect)
do
  local _, len, lerr = fetch1("select dbms_lob.getlength(" .. expr .. ") from dual")
  print("  [INFO] server length (chars): " .. tostring(len or lerr))
end
local v
ok, v, e = fetch1("select " .. expr .. " from dual")
check("large CLOB with umlauts is read completely", ok and v == exp,
      e or (v and (#v .. " bytes, expected " .. #exp .. ": " .. (#v < 200 and v or v:sub(1, 60)))))
check("session usable after CLOB read", fetch1("select 1 from dual"))

ok, v, e = fetch1("select to_clob('abc') from dual")
check("short CLOB", ok and v == "abc", e)
ok, v, e = fetch1("select empty_clob() from dual")
check("empty CLOB gives empty string", ok and v == "", e)
ok, v, e = fetch1("select to_clob(null) from dual")
check("NULL CLOB gives nil", ok and v == nil, e)
ok, v, e = fetch1("select to_nclob('Grüße') from dual")
check("NCLOB", ok and v == "Grüße", e or v)
local cr, er = conn:execute("select to_clob('row ' || level) as c from dual connect by level <= 3")
local n, good = 0, cr ~= nil
while cr do
  local row = cr:fetch({}, "na")
  if not row then break end
  n = n + 1
  good = good and row[1] == "row " .. n and row.c == row[1]
end
check("temporary CLOBs over several rows, read twice per row", good and n == 3, er or n)

-- surrogate pairs across a chunk boundary (LOB_CHUNK_CHARS = 16384 UTF-16 units)
local EMO = "\u{1F600}"   -- 1 character, 2 UTF-16 units, 4 bytes in UTF-8
for _, f in ipairs{ "to_clob", "to_nclob" } do
  for _, lead in ipairs{ "", "a" } do
    local p = {}
    if lead ~= "" then p[1] = f .. "('" .. lead .. "')" end
    for _ = 1, 10 do p[#p + 1] = f .. "('" .. EMO:rep(900) .. "')" end
    local want = lead .. EMO:rep(9000)
    ok, v, e = fetch1("select " .. table.concat(p, " || ") .. " from dual")
    check(string.format("%s: 9000 emojis%s across a chunk boundary", f,
          lead ~= "" and " after 'a' (pair split at 16384)" or ""),
          ok and v == want, e or (v and (#v .. " bytes, expected " .. #want)))
  end
end

print("-- BOOLEAN")
ok, v, e = fetch1("select true from dual")
check("BOOLEAN true", ok and v == true, e or tostring(v))
ok, v, e = fetch1("select false from dual")
check("BOOLEAN false", ok and v == false, e or tostring(v))
ok, v, e = fetch1("select cast(null as boolean) from dual")
check("BOOLEAN NULL gives nil", ok and v == nil, e or tostring(v))
local cb, eb = conn:execute("select true from dual")
local tb = cb and cb:getcoltypes()[1]
check("BOOLEAN column type", tb == "boolean", eb or tb)
if cb then cb:close() end

print("-- BINARY_FLOAT / BINARY_DOUBLE")
local function fdesc(x) return tostring(x) .. " (" .. tostring(math.type(x)) .. ")" end
local F01 = string.unpack("f", string.pack("f", 0.1))   -- 0.1 rounded to float32
local bcases = {
   { "1.5f", 1.5 },
   { "0.1f", F01 },
   { "0.1d", 0.1 },
   { "0.1d + 0.2d", 0.1 + 0.2 },
   { "1e300d", 1e300 },
   { "binary_double_infinity", math.huge },
   { "-binary_double_infinity", -math.huge },
}
for _, c in ipairs(bcases) do
   ok, v, e = fetch1("select " .. c[1] .. " from dual")
   check("binary: " .. c[1], ok and v == c[2] and math.type(v) == "float", e or fdesc(v))
end
ok, v, e = fetch1("select binary_double_nan from dual")
check("binary: NaN", ok and v ~= v, e or fdesc(v))
ok, v, e = fetch1("select cast(null as binary_double) from dual")
check("binary: NULL gives nil", ok and v == nil, e)
local cbt = conn:execute("select 1f, 1d from dual")
local tbt = cbt and table.concat(cbt:getcoltypes(), ",")
check("BINARY_FLOAT/DOUBLE column types", tbt == "number,number", tbt)
if cbt then cbt:close() end
conn:setoption("numbers", "exact")
ok, v, e = fetch1("select 42d from dual")
check("binary: stays float in exact mode", ok and v == 42 and math.type(v) == "float", e or fdesc(v))
conn:setoption("numbers", "float")

print("-- strings")
ok, v, e = fetch1("select 'ab' || chr(0) || 'cd' from dual")
check("embedded zero is kept", ok and v == "ab\0cd", e or (v and #v .. " bytes"))
ok, v, e = fetch1("select 'abc  ' from dual")
check("trailing blanks are kept", ok and v == "abc  ", e or (v and "'" .. v .. "'"))
ok, v, e = fetch1("select cast('abc' as char(5)) from dual")
check("CHAR(5) stays blank-padded", ok and v == "abc  ", e or (v and "'" .. v .. "'"))
ok, v, e = fetch1("select 'Grüße' from dual")
check("umlauts in VARCHAR2", ok and v == "Grüße", e or v)

print("-- NCHAR / NVARCHAR2")
local EURO5 = string.rep("\u{20AC}", 5)   -- 5 characters, 15 bytes in UTF-8
local U_EURO5 = "unistr('" .. string.rep("\\20AC", 5) .. "')"
ok, v, e = fetch1("select cast(" .. U_EURO5 .. " as nchar(5)) from dual")
check("NCHAR(5) with 5 euro signs", ok and v == EURO5, e or (v and #v .. " bytes"))
ok, v, e = fetch1("select cast(" .. U_EURO5 .. " as nvarchar2(5)) from dual")
check("NVARCHAR2(5) with 5 euro signs", ok and v == EURO5, e or (v and #v .. " bytes"))
ok, v, e = fetch1("select cast(unistr('ab') as nchar(5)) from dual")
check("NCHAR(5) stays blank-padded", ok and v == "ab   ", e or (v and "'" .. v .. "'"))
ok, v, e = fetch1("select cast(unistr('Gr\\00FC\\00DFe') as nvarchar2(10)) from dual")
check("NVARCHAR2 with umlauts", ok and v == "Gr\u{FC}\u{DF}e", e or v)
ok, v, e = fetch1("select unistr('\\D83D\\DE00') from dual")
check("NVARCHAR2 outside the BMP (emoji)", ok and v == "\u{1F600}", e or (v and #v .. " bytes"))
local cn = conn:execute("select cast('x' as nchar(1)), cast('x' as nvarchar2(1)) from dual")
local tn = cn and table.concat(cn:getcoltypes(), ",")
check("NCHAR/NVARCHAR2 column types", tn == "string,string", tn)
if cn then cn:close() end

print("-- ROWID / UROWID")
ok, v, e = fetch1("select rowid from " .. TABLE .. " where id = 1")
check("ROWID as 18-character string", ok and type(v) == "string" and #v == 18, e or tostring(v))
local rid = v
ok, v, e = fetch1("select id from " .. TABLE .. " where rowid = '" .. tostring(rid) .. "'")
check("ROWID string finds the row again", ok and tonumber(v) == 1, e or tostring(v))
ok, v, e = fetch1("select cast(rowid as urowid) from " .. TABLE .. " where id = 1")
check("UROWID of a heap row equals its ROWID", ok and v == rid, e or tostring(v))
drop("lt_oci8_iot")
exec("CREATE TABLE lt_oci8_iot (id NUMBER PRIMARY KEY) ORGANIZATION INDEX")
exec("INSERT INTO lt_oci8_iot VALUES (7)")
ok, v, e = fetch1("select rowid from lt_oci8_iot")
check("logical rowid of an index-organized table", ok and type(v) == "string" and v:sub(1, 1) == "*", e or tostring(v))
local lrid = v
ok, v, e = fetch1("select id from lt_oci8_iot where rowid = '" .. tostring(lrid) .. "'")
check("logical rowid finds the row again", ok and tonumber(v) == 7, e or tostring(v))
drop("lt_oci8_iot")
local crt = conn:execute("select rowid, cast(rowid as urowid) from " .. TABLE .. " where id = 1")
local trt = crt and table.concat(crt:getcoltypes(), ",")
check("ROWID/UROWID column types", trt == "string,string", trt)
if crt then crt:close() end

print("-- RAW")
local function hex(s) return (s:gsub(".", function(c) return string.format("%02X", c:byte()) end)) end
ok, v, e = fetch1("select hextoraw('00FF4100') from dual")
check("RAW with zero bytes", ok and v == "\0\255A\0", e or (v and hex(v)))
ok, v, e = fetch1("select sys_guid() from dual")
check("RAW(16) from SYS_GUID", ok and type(v) == "string" and #v == 16, e or (v and #v .. " bytes"))
ok, v, e = fetch1("select utl_raw.copies(hextoraw('DEADBEEF'), 500) from dual")
check("RAW with 2000 bytes", ok and v == string.rep("\222\173\190\239", 500), e or (v and #v .. " bytes"))
ok, v, e = fetch1("select hextoraw('') from dual")
check("empty RAW gives nil (Oracle: NULL)", ok and v == nil, e or (v and hex(v)))
local cw = conn:execute("select hextoraw('41') from dual")
local tw = cw and cw:getcoltypes()[1]
check("RAW column type", tw == "binary", tw)
if cw then cw:close() end

print("-- BLOB")
ok, v, e = fetch1("select to_blob(hextoraw('00FF4100')) from dual")
check("short BLOB with zero bytes", ok and v == "\0\255A\0", e or (v and hex(v)))
ok, v, e = fetch1("select empty_blob() from dual")
check("empty BLOB gives empty string", ok and v == "", e or (v and hex(v)))
local function what(x) return type(x) == "string" and (#x .. " bytes") or tostring(x) end
ok, v, e = fetch1("select to_blob(null) from dual")
check("NULL BLOB (to_blob) gives nil", ok and v == nil, e or what(v))
drop("lt_oci8_blob")
exec("CREATE TABLE lt_oci8_blob (id NUMBER PRIMARY KEY, b BLOB)")
exec("INSERT INTO lt_oci8_blob VALUES (1, EMPTY_BLOB())")
exec("INSERT INTO lt_oci8_blob VALUES (2, NULL)")
ok, v, e = fetch1("select b from lt_oci8_blob where id = 2")
check("NULL BLOB from a table column gives nil", ok and v == nil, e or what(v))
r, e = exec([[
DECLARE
  v BLOB;
BEGIN
  SELECT b INTO v FROM lt_oci8_blob WHERE id = 1 FOR UPDATE;
  DBMS_LOB.APPEND(v, TO_BLOB(UTL_RAW.COPIES(HEXTORAW('AA'), 30000)));
  DBMS_LOB.APPEND(v, TO_BLOB(UTL_RAW.COPIES(HEXTORAW('BB'), 30000)));
  DBMS_LOB.APPEND(v, TO_BLOB(UTL_RAW.COPIES(HEXTORAW('CC'), 30000)));
END;]])
check("PL/SQL fills a BLOB with 90000 bytes", r ~= nil, e)
local BIG = string.rep("\170", 30000) .. string.rep("\187", 30000) .. string.rep("\204", 30000)
ok, v, e = fetch1("select b from lt_oci8_blob where id = 1")
check("BLOB with 90000 bytes over several chunks", ok and v == BIG, e or (v and #v .. " bytes"))
drop("lt_oci8_blob")
local cbr, ebr = conn:execute("select to_blob(hextoraw('0' || level)) as b from dual connect by level <= 3")
local nb, goodb = 0, cbr ~= nil
while cbr do
  local row = cbr:fetch({}, "na")
  if not row then break end
  nb = nb + 1
  goodb = goodb and row[1] == string.char(nb) and row.b == row[1]
end
check("temporary BLOBs over several rows, read twice per row", goodb and nb == 3, ebr or nb)
local cbt2 = conn:execute("select empty_blob() from dual")
local tbt2 = cbt2 and cbt2:getcoltypes()[1]
check("BLOB column type", tbt2 == "binary", tbt2)
if cbt2 then cbt2:close() end

print("-- INTERVAL")
-- expected texts as shown by SQL*Plus and TO_CHAR
local icases = {
  { "interval '1-2' year to month", "+01-02" },
  { "interval '-1-2' year to month", "-01-02" },
  { "interval '123-11' year(3) to month", "+123-11" },
  { "interval '1 02:03:04.5' day to second", "+01 02:03:04.500000" },
  { "interval '-0 00:00:00.000001' day to second", "-00 00:00:00.000001" },
  { "interval '12345 0:0:0' day(5) to second(0)", "+12345 00:00:00" },
  { "timestamp '2026-10-24 12:00:00' - timestamp '2026-10-23 10:30:15.25'",
    "+000000001 01:29:44.750000000" },
  { "numtodsinterval(1.5, 'DAY')", "+000000001 12:00:00.000000000" },
  { "numtoyminterval(14, 'MONTH')", "+000000001-02" },
}
for _, c in ipairs(icases) do
  ok, v, e = fetch1("select " .. c[1] .. " from dual")
  check("interval: " .. c[1], ok and v == c[2], e or ("'" .. tostring(v) .. "'"))
end
ok, v, e = fetch1("select cast(null as interval day to second) from dual")
check("interval: NULL gives nil", ok and v == nil, e or tostring(v))
drop("lt_oci8_iv")
exec("CREATE TABLE lt_oci8_iv (ym INTERVAL YEAR(4) TO MONTH, ds INTERVAL DAY(3) TO SECOND(2))")
exec("INSERT INTO lt_oci8_iv VALUES (INTERVAL '12-3' YEAR(4) TO MONTH, " ..
  "INTERVAL '4 05:06:07.89' DAY(3) TO SECOND(2))")
local civ, eiv = conn:execute("select ym, ds from lt_oci8_iv")
local ym, ds
if civ then ym, ds = civ:fetch(); civ:close() end
check("interval column YEAR(4) TO MONTH", ym == "+0012-03", eiv or ("'" .. tostring(ym) .. "'"))
check("interval column DAY(3) TO SECOND(2)", ds == "+004 05:06:07.89", eiv or ("'" .. tostring(ds) .. "'"))
drop("lt_oci8_iv")
-- the text goes back in via TO_DSINTERVAL / TO_YMINTERVAL
local function back(sql, fn, lit)
  local bok, bv, be = fetch1(sql)
  if not bok or type(bv) ~= "string" then return false, nil, be or tostring(bv) end
  return fetch1("select case when " .. fn .. "('" .. bv .. "') = " .. lit ..
                " then 1 else 0 end from dual")
end
ok, v, e = back("select timestamp '2026-10-24 12:00:00' - timestamp '2026-10-23 10:30:15.25' from dual",
  "to_dsinterval", "interval '1 01:29:44.75' day to second")
check("interval text goes back via TO_DSINTERVAL", ok and tonumber(v) == 1, e or tostring(v))
ok, v, e = back("select numtoyminterval(14, 'MONTH') from dual",
  "to_yminterval", "interval '1-2' year to month")
check("interval text goes back via TO_YMINTERVAL", ok and tonumber(v) == 1, e or tostring(v))
local ci = conn:execute("select interval '1-2' year to month, interval '1' day from dual")
local ti = ci and table.concat(ci:getcoltypes(), ",")
check("INTERVAL column types", ti == "interval,interval", ti)
if ci then ci:close() end

print("-- string binds")
local T = luasql.type  -- same source as 't' in dataTypes.lua
local function bind1(val)
   local s, se = conn:prepare("select :1 from dual")
   if not s then return false, nil, se end
   local c, ce = s:execute({ { val, T.string } })
   if not c then s:close(); return false, nil, ce end
   local bv, be = c:fetch()
   c:close(); s:close()
   return be == nil, bv, be
end
ok, v, e = bind1("ab\0cd")
check("bind: embedded zero is kept", ok and v == "ab\0cd", e or (v and #v .. " bytes"))
ok, v, e = bind1("abc  ")
check("bind: trailing blanks are kept", ok and v == "abc  ", e or (v and "'" .. v .. "'"))
ok, v, e = bind1("Grüße")
check("bind: umlauts", ok and v == "Grüße", e or v)

print("-- string binds into CLOB/NCLOB columns")
drop("lt_oci8_cb")
exec("CREATE TABLE lt_oci8_cb (id NUMBER PRIMARY KEY, c CLOB, n NCLOB)")
local function putclob(id, col, val)
  local s, se = conn:prepare("INSERT INTO lt_oci8_cb (id, " .. col .. ") VALUES (:1, :2)")
  if not s then return nil, se end
  local pr, pe = s:execute({ { id, T.int }, { val, T.string } })
  s:close()
  return pr, pe
end
local cbcases = {
  { 1, "c", string.rep("x", 4000) },
  { 2, "c", string.rep("x", 4001) },
  { 3, "c", string.rep("x", 32767) },
  { 4, "c", string.rep("x", 32768) },
  { 5, "c", string.rep("x", 100000) },
  { 6, "c", string.rep("\u{E4}", 50000) },   -- 50000 characters, 100000 bytes
  { 7, "n", string.rep("\u{E4}", 50000) },
}
for _, c in ipairs(cbcases) do
  local id, col, val = c[1], c[2], c[3]
  local pr, pe = putclob(id, col, val)
  local okr, vr, rerr = fetch1("select " .. col .. " from lt_oci8_cb where id = " .. id)
  check(string.format("bind string of %d bytes%s into %s", #val,
		      val:find("\u{E4}", 1, true) and " (umlauts)" or "",
		      col == "c" and "CLOB" or "NCLOB"),
        pr == 1 and okr and vr == val,
        pe or rerr or (vr and (#vr .. " bytes read back")) or "nothing read back")
end
drop("lt_oci8_cb")

print("-- options")
check("numbers defaults to float", conn:getoption("numbers") == "float")
check("setoption numbers=exact", conn:setoption("numbers", "exact") == true)
check("getoption reflects change", conn:getoption("numbers") == "exact")
local r1, m1 = pcall(conn.setoption, conn, "numbers", "bogus")
check("invalid value raises an error", not r1 and tostring(m1):find("invalid value") ~= nil, m1)
check("invalid value keeps mode", conn:getoption("numbers") == "exact")
local r2, m2 = pcall(conn.setoption, conn, "bogus", "x")
check("unknown option raises an error", not r2 and tostring(m2):find("unknown option") ~= nil, m2)
local r3, m3 = pcall(conn.getoption, conn, "bogus")
check("getoption: unknown option raises an error", not r3 and tostring(m3):find("unknown option") ~= nil, m3)
check("back to float", conn:setoption("numbers", "float") == true and conn:getoption("numbers") == "float")

print("-- prefetch")
check("prefetch defaults to 100", conn:getoption("prefetch") == 100)
check("prefetch is an integer", math.type(conn:getoption("prefetch")) == "integer")
for _, bad in ipairs{ -1, 1.5, 2^31, "100", 0/0 } do
  local pr, pm = pcall(conn.setoption, conn, "prefetch", bad)
  check("prefetch rejects " .. type(bad) .. " " .. tostring(bad),
    not pr and tostring(pm):find("invalid value") ~= nil, pm)
end
check("invalid prefetch keeps the value", conn:getoption("prefetch") == 100)
-- the largest value OCI accepts (MINSWORDMAXVAL); only set, not used
check("prefetch accepts 2147483647",
  conn:setoption("prefetch", 2147483647) == true and conn:getoption("prefetch") == 2147483647)
-- every value reads every row exactly once, by execute and by prepared
drop("lt_oci8_pf")
assert(exec("CREATE TABLE lt_oci8_pf (id NUMBER)"))
assert(exec("INSERT INTO lt_oci8_pf SELECT level FROM dual CONNECT BY level <= 250"))
local function ids(c)
  if type(c) ~= "userdata" then return -1, -1 end
  local count, total = 0, 0
  local id = c:fetch()
  while id do
    count, total = count + 1, total + id
    id = c:fetch()
  end
  return count, total
end
local pfstmt = assert(conn:prepare("SELECT id FROM lt_oci8_pf WHERE id <= :1 ORDER BY id"))
for _, pf in ipairs{ 0, 1, 7, 100, 1000 } do
  check("setoption prefetch=" .. pf,
    conn:setoption("prefetch", pf) == true and conn:getoption("prefetch") == pf)
  local rows, sum = ids(exec("SELECT id FROM lt_oci8_pf ORDER BY id"))
  check("prefetch " .. pf .. ": execute reads 250 rows", rows == 250 and sum == 31375,
    rows .. " rows, sum " .. sum)
  rows, sum = ids(pfstmt:execute{ {250, T.int} })
  check("prefetch " .. pf .. ": prepared reads 250 rows", rows == 250 and sum == 31375,
    rows .. " rows, sum " .. sum)
end
check("back to 100", conn:setoption("prefetch", 100) == true)
local pfcur = exec("SELECT id FROM lt_oci8_pf ORDER BY id")
check("prefetched cursor closed after its first row",
  type(pfcur) == "userdata" and pfcur:fetch() == 1 and pfcur:close() == true)
pfcur = pfstmt:execute{ {250, T.int} }
check("prepared: prefetched cursor closed after its first row",
  type(pfcur) == "userdata" and pfcur:fetch() == 1 and pfcur:close() == true)
local pfrows = ids(pfstmt:execute{ {10, T.int} })
check("statement usable after an early close", pfrows == 10, pfrows)
pfstmt:close()
drop("lt_oci8_pf")

print("-- numbers = exact")
local function num1(ex) return fetch1("select " .. ex .. " from dual") end
local function desc(x) return tostring(x) .. " (" .. tostring(math.type(x)) .. ")" end
check("setoption numbers=exact", conn:setoption("numbers", "exact") == true)
local cases = {
  { "42", 42, "integer" },
  { "-7", -7, "integer" },
  { "0", 0, "integer" },
  { "count(*)", 1, "integer" },
  { "9007199254740993", 9007199254740993, "integer" },
  { "9223372036854775807", math.maxinteger, "integer" },
  { "-9223372036854775808", math.mininteger, "integer" },
  { "1e30", 1e30, "float" },
  { "1.5", 1.5, "float" },
  { "-0.25", -0.25, "float" },
  { "1e-100", 1e-100, "float" },
  { "1.5e100", 1.5e100, "float" },
}
for _, c in ipairs(cases) do
  ok, v, e = num1(c[1])
  check("exact: " .. c[1], ok and v == c[2] and math.type(v) == c[3], e or desc(v))
end
ok, v, e = num1("cast(null as number)")
check("exact: NULL gives nil", ok and v == nil, e)
conn:execute("alter session set nls_numeric_characters = ',.'")
ok, v, e = num1("1.5")
check("exact: 1.5 with decimal comma session", ok and v == 1.5, e or desc(v))
conn:execute("alter session set nls_numeric_characters = '.,'")
check("back to float", conn:setoption("numbers", "float") == true)
ok, v, e = num1("42")
check("float: 42 stays float (legacy)", ok and v == 42 and math.type(v) == "float", e or desc(v))

print("-- JSON")
local JSRC = '{"a":1,"b":[true,null,"x"]}'
ok, v, e = fetch1("select json('" .. JSRC .. "') from dual")
check("JSON as compact text", ok and v == JSRC, e or tostring(v))
ok, v, e = fetch1([[select json('{"k":"Grüße"}') from dual]])
check("JSON with umlauts", ok and v == '{"k":"Grüße"}', e or tostring(v))
ok, v, e = fetch1("select json(null) from dual")
check("JSON NULL gives nil", ok and v == nil, e or tostring(v))
-- larger than one LOB chunk (16384 characters)
local jparts = { "to_clob('{\"s\":\"')" }
for _ = 1, 10 do jparts[#jparts + 1] = "to_clob(rpad('x', 4000, 'x'))" end
jparts[#jparts + 1] = "to_clob('\"}')"
ok, v, e = fetch1("select json(" .. table.concat(jparts, " || ") .. ") from dual")
check("JSON larger than one LOB chunk", ok and v == '{"s":"' .. string.rep("x", 40000) .. '"}',
      e or (v and #v .. " bytes"))
-- JSON column, written by a string bind
drop("lt_oci8_js")
exec("CREATE TABLE lt_oci8_js (id NUMBER PRIMARY KEY, j JSON)")
local stj, esj = conn:prepare("INSERT INTO lt_oci8_js VALUES (1, :1)")
local rj, ejw
if stj then rj, ejw = stj:execute({ { JSRC, T.string } }); stj:close() end
check("JSON column written by a string bind", rj == 1, esj or ejw)
ok, v, e = fetch1("select j from lt_oci8_js where id = 1")
check("JSON column read back", ok and v == JSRC, e or tostring(v))
local jread = v
local cjs = conn:execute("select j from lt_oci8_js")
local tjs = cjs and cjs:getcoltypes()[1]
check("JSON column type", tjs == "json", tjs)
if cjs then cjs:close() end
drop("lt_oci8_js")
-- decoding is the application's job, e.g. with lua-cjson or dkjson
local okc, cjson = pcall(require, "cjson")
if okc and type(jread) == "string" then
   local d = cjson.decode(jread)
   check("cjson decodes the JSON text",
	 d.a == 1 and d.b[1] == true and d.b[2] == cjson.null and d.b[3] == "x")
else
   info("cjson", "not available, decode check skipped")
end

print("-- DATE / TIMESTAMP")
local function bindv(val, typ)
   local s, se = conn:prepare("select :1 from dual")
   if not s then return false, nil, se end
   local c, ce = s:execute({ { val, typ } })
   if not c then s:close(); return false, nil, ce end
   local bv, be = c:fetch()
   c:close(); s:close()
   return be == nil, bv, be
end
local dcases = {
   { "date '2026-10-24'", "2026-10-24 00:00:00" },
   { "date '0001-01-01'", "0001-01-01 00:00:00" },
   { "date '-4712-01-01'", "-4712-01-01 00:00:00" },
   { "to_date('-0044-03-15 12:00:00', 'SYYYY-MM-DD HH24:MI:SS')", "-0044-03-15 12:00:00" },
   { "timestamp '2026-10-24 12:00:00.5'", "2026-10-24 12:00:00.500000" },
   { "to_timestamp('-0044-03-15 12:00:00.5', 'SYYYY-MM-DD HH24:MI:SS.FF')",
     "-0044-03-15 12:00:00.500000" },
   { "to_timestamp_tz('-0044-03-15 12:00:00 +01:00', 'SYYYY-MM-DD HH24:MI:SS TZH:TZM')",
     "-0044-03-15 12:00:00.000000 +01:00" },
}
for _, c in ipairs(dcases) do
   ok, v, e = fetch1("select " .. c[1] .. " from dual")
   check("read: " .. c[1], ok and v == c[2], e or ("'" .. tostring(v) .. "'"))
end
check("luasql.type has date and timestamp", T.date ~= nil and T.timestamp ~= nil)
local dbcases = {
   { "2026-10-24", "date", "2026-10-24 00:00:00" },
   { "2026-10-24 12:34:56", "date", "2026-10-24 12:34:56" },
   { "-4712-01-01", "date", "-4712-01-01 00:00:00" },
   { "2026-10-24 12:00:00", "timestamp", "2026-10-24 12:00:00.000000" },
   { "2026-10-24 12:00:00.5", "timestamp", "2026-10-24 12:00:00.500000" },
   { "-0044-03-15 12:00:00.500000", "timestamp", "-0044-03-15 12:00:00.500000" },
}
for _, c in ipairs(dbcases) do
   ok, v, e = bindv(c[1], T[c[2]])
   check("bind " .. c[2] .. ": " .. c[1], ok and v == c[3], e or ("'" .. tostring(v) .. "'"))
end
-- what was read goes back in unchanged
for _, sql in ipairs({ "date '-4712-01-01'", "timestamp '2026-10-24 12:00:00.123456'" }) do
   local okr, vr, rerr = fetch1("select " .. sql .. " from dual")
   local typ = sql:match("^%a+")
   local okb, vb, berr = false, nil, rerr
   if okr then okb, vb, berr = bindv(vr, T[typ]) end
   check("read value binds back: " .. sql, okb and vb == vr, berr or ("'" .. tostring(vb) .. "'"))
end
ok, v, e = bindv("24.10.2026", T.date)
check("bind date: wrong format gives an error", not ok and v == nil and e ~= nil, e or tostring(v))
info("wrong date format message", e)

print("-- NaN / infinity binds")
drop("lt_oci8_nan")
exec("CREATE TABLE lt_oci8_nan (id NUMBER, n NUMBER, bd BINARY_DOUBLE)")
local function ins(col, id, val)
   local s, se = conn:prepare("INSERT INTO lt_oci8_nan (id, " .. col .. ") VALUES (:1, :2)")
   if not s then return nil, se end
   local ir, ie = s:execute({ { id, T.number }, { val, T.number } })
   s:close()
   return ir, ie
end
local inf = math.huge
local n1, ne1 = ins("n", 1, 0/0)
check("NaN into NUMBER fails", n1 == nil and tostring(ne1):find("ORA%-03087") ~= nil, ne1 or n1)
local n2, ne2 = ins("n", 2, inf)
check("inf into NUMBER fails", n2 == nil and tostring(ne2):find("ORA%-01426") ~= nil, ne2 or n2)
local n3, ne3 = ins("n", 3, -inf)
check("-inf into NUMBER fails", n3 == nil and tostring(ne3):find("ORA%-01426") ~= nil, ne3 or n3)
check("NaN into BINARY_DOUBLE", ins("bd", 4, 0/0) == 1)
check("inf into BINARY_DOUBLE", ins("bd", 5, inf) == 1)
check("-inf into BINARY_DOUBLE", ins("bd", 6, -inf) == 1)
check("finite value into NUMBER", ins("n", 7, 2.5) == 1)
local cnan, enan = conn:execute("SELECT id, n, bd FROM lt_oci8_nan ORDER BY id")
local got = {}
while cnan do
   local id, nv, bd = cnan:fetch()
   if not id then break end
   got[math.tointeger(id) or id] = { n = nv, bd = bd }
end
if cnan then cnan:close() end
check("no row from the failed NUMBER inserts", got[1] == nil and got[2] == nil and got[3] == nil, enan)
check("NaN read back from BINARY_DOUBLE", got[4] and got[4].bd ~= got[4].bd, got[4] and tostring(got[4].bd))
check("inf read back from BINARY_DOUBLE", got[5] and got[5].bd == inf, got[5] and tostring(got[5].bd))
check("-inf read back from BINARY_DOUBLE", got[6] and got[6].bd == -inf, got[6] and tostring(got[6].bd))
check("finite NUMBER still read back", got[7] and got[7].n == 2.5, got[7] and tostring(got[7].n))
drop("lt_oci8_nan")

print("-- stmt:execute() without parameters")
local sp = conn:prepare("select 42 from dual")
local cp, ep, vp
if sp then cp, ep = sp:execute() end
vp = cp and cp:fetch()
if cp then cp:close() end
check("execute() runs a statement without placeholders", tonumber(vp) == 42, ep or tostring(vp))
if sp then cp, ep = sp:execute(nil) end
check("execute(nil) is one parameter: nil, msg without placeholders",
      cp == nil and tostring(ep):find("statement has 0 parameters, 1 given", 1, true) ~= nil,
      tostring(ep))
if sp then cp, ep = sp:execute() end
vp = cp and cp:fetch()
if cp then cp:close() end
check("execute() again on the same statement", tonumber(vp) == 42, ep or tostring(vp))
if sp then sp:close() end
local sq = conn:prepare("select :1 from dual")
local cq, eq
if sq then cq, eq = sq:execute() end
if cq then cq:close() end
check("execute() with a placeholder gives ORA-01008",
      cq == nil and tostring(eq):find("ORA%-01008") ~= nil, eq or tostring(cq))
if sq then sq:close() end

print("-- bindings stay on the statement, stmt:reset()")
-- runs stmt:execute(...) and returns ok, first row values or the error
local function run(s, ...)
   local c, re = s:execute(...)
   if type(c) ~= "userdata" then return false, re end
   local a, b = c:fetch()
   c:close()
   return true, a, b
end
local ok1, a1, b1, e1
local s1 = assert(conn:prepare("select cast(:1 as number) from dual"))
ok1, a1 = run(s1, { { 42, T.int } })
check("bind 42", ok1 and tonumber(a1) == 42, tostring(a1))
for i = 1, 3 do
   collectgarbage("collect")
   ok1, a1 = run(s1)
   check("execute() repeats 42 (" .. i .. ")", ok1 and tonumber(a1) == 42, tostring(a1))
end
ok1, a1 = run(s1, {})
check("execute({}) repeats 42", ok1 and tonumber(a1) == 42, tostring(a1))
ok1, a1 = run(s1, { { 7, T.int } })
check("new value replaces the old one", ok1 and tonumber(a1) == 7, tostring(a1))
check("reset returns true", s1:reset() == true)
ok1, e1 = run(s1)
check("after reset: ORA-01008", not ok1 and tostring(e1):find("ORA%-01008") ~= nil, tostring(e1))
ok1, a1 = run(s1, { { 9, T.int } })
check("after reset: binding works again", ok1 and tonumber(a1) == 9, tostring(a1))
s1:close()

local s2 = assert(conn:prepare("select cast(:1 as number), cast(:2 as number) from dual"))
ok1, a1, b1 = run(s2, { { 1, T.int }, { 2, T.int } })
check("two values", ok1 and tonumber(a1) == 1 and tonumber(b1) == 2, tostring(a1) .. ", " .. tostring(b1))
ok1, a1, b1 = run(s2, { { 3, T.int } })
check("only :1 given: :2 keeps 2 (OCI)", ok1 and tonumber(a1) == 3 and tonumber(b1) == 2,
      tostring(a1) .. ", " .. tostring(b1))
s2:close()

-- the string is referenced only by the parameter table, which is
-- garbage after the call
local s3 = assert(conn:prepare("select length(:1) from dual"))
ok1, a1 = run(s3, { { string.rep("x\u{E4}", 1000), T.string } })
check("string bind", ok1 and tonumber(a1) == 2000, tostring(a1))
for _ = 1, 3 do collectgarbage("collect") end
ok1, a1 = run(s3)
check("string kept after garbage collection", ok1 and tonumber(a1) == 2000, tostring(a1))
s3:close()

local s4 = assert(conn:prepare("select :1 from dual"))
ok1, a1 = run(s4, { { "2026-10-24 12:00:00.5", T.timestamp } })
check("timestamp bind", ok1 and a1 == "2026-10-24 12:00:00.500000", tostring(a1))
collectgarbage("collect")
ok1, a1 = run(s4)
check("timestamp kept", ok1 and a1 == "2026-10-24 12:00:00.500000", tostring(a1))
ok1, a1 = run(s4, { { "2026-10-25 01:02:03", T.timestamp } })
check("timestamp rebound", ok1 and a1 == "2026-10-25 01:02:03.000000", tostring(a1))
check("reset with timestamp", s4:reset() == true)
s4:close()

local s5 = assert(conn:prepare("select cast(:a as number) from dual"))
ok1, a1 = run(s5, { a = { 5, T.int } })
check("named bind", ok1 and tonumber(a1) == 5, tostring(a1))
ok1, a1 = run(s5)
check("named binding kept", ok1 and tonumber(a1) == 5, tostring(a1))
s5:close()

local s6 = assert(conn:prepare("select cast(:1 as number) from dual"))
ok1, e1 = run(s6, { { 5, T.int }, { 6, T.int } })
check("too many parameters: ORA-01036", not ok1 and tostring(e1):find("ORA%-01036") ~= nil, tostring(e1))
ok1, a1 = run(s6, { { 7, T.int } })
check("statement usable after ORA-01036", ok1 and tonumber(a1) == 7, tostring(a1))
s6:close()

local s7 = assert(conn:prepare("select 1 from dual"))
check("reset without bindings", s7:reset() == true)
local c7 = s7:execute()
local r7, e7 = pcall(s7.reset, s7)
check("reset with open cursor raises an error",
      not r7 and tostring(e7):find("open cursor") ~= nil, tostring(e7))
r7, e7 = pcall(s7.execute, s7)
check("execute with open cursor raises an error",
      not r7 and tostring(e7):find("cursor still open") ~= nil, tostring(e7))
r7, e7 = s7:close()
check("close with open cursor returns false",
      r7 == false and tostring(e7):find("open cursor") ~= nil, tostring(e7))
if c7 then c7:close() end
check("close after the cursor is closed", s7:close() == true)
r7, e7 = s7:close()
check("close twice returns false", r7 == false and e7 ~= nil, tostring(e7))

print("-- invalid parameters raise an error before binding")
local s8 = assert(conn:prepare("select cast(:a as number) from dual"))
local bad_params = {
   { "mixed keys", { a = { 1, T.int }, [1] = { 2, T.int } }, "cannot mix" },
   { "wrong type", { a = { "x", T.int } }, "does not match" },
   { "unknown type constant", { a = { 1, 999 } }, "unknown luasql.type constant" },
   { "a function as value", { a = print }, "a function cannot be bound" },
   { "a table that is not a pair", { a = { 1, 2, 3 } }, "parameter must be a value or" },
   { "a float as T.int", { a = { 3.7, T.int } }, "does not match" },
}
for _, b in ipairs(bad_params) do
   r7, e7 = pcall(s8.execute, s8, b[2])
   check("execute: " .. b[1] .. " raises an error",
         not r7 and tostring(e7):find(b[3], 1, true) ~= nil, tostring(e7))
end
ok1, a1 = run(s8, { a = { 5, T.int } })
check("statement usable after the errors", ok1 and tonumber(a1) == 5, tostring(a1))
s8:close()

print("-- plain values and T.null")
check("T.null is not a number", type(T.null) == "userdata", type(T.null))
check("T.binary is a type constant", math.type(T.binary) == "integer")
drop("lt_oci8_pv")
exec("CREATE TABLE lt_oci8_pv (id NUMBER, n NUMBER, f BINARY_DOUBLE,"
     .. " s VARCHAR2(20), b BOOLEAN, z VARCHAR2(5))")
local spv = assert(conn:prepare("INSERT INTO lt_oci8_pv VALUES (:1, :2, :3, :4, :5, :6)"))
local rpv, epv = spv:execute(1, 9007199254740993, 0.1, TXT, true, nil)
check("variable arguments of all Lua types", rpv == 1, epv)
check("row count of stmt:execute is an integer", math.type(rpv) == "integer",
      tostring(math.type(rpv)))
rpv, epv = spv:execute{ 2, -7, 1.5, "", false, T.null }
check("table of plain values", rpv == 1, epv)
spv:close()
conn:setoption("numbers", "exact")
do
   local cpv = assert(exec("SELECT n, f, s, b, z FROM lt_oci8_pv ORDER BY id"))
   local num, f, s, b, z = cpv:fetch()
   check("integer above 2^53 is exact", num == 9007199254740993 and math.type(num) == "integer",
         tostring(num))
   check("float as double", f == 0.1, tostring(f))
   check("string as text", s == TXT, tostring(s))
   check("true as TRUE", b == true, tostring(b))
   check("nil as variable argument is NULL", z == nil, tostring(z))
   num, f, s, b, z = cpv:fetch()
   check("second row: -7, 1.5, NULL, false, NULL",
         num == -7 and f == 1.5 and s == nil and b == false and z == nil,
         table.concat({ tostring(num), tostring(f), tostring(s), tostring(b), tostring(z) }, ", "))
   cpv:close()
end
conn:setoption("numbers", "float")
drop("lt_oci8_pv")

local s9 = assert(conn:prepare("select nvl2(:1, 'value', 'null') from dual"))
ok1, a1 = run(s9, { 7 })
check("execute{7} binds the number 7", ok1 and a1 == "value", tostring(a1))
ok1, a1 = run(s9, { T.null })
check("execute{T.null} binds NULL", ok1 and a1 == "null", tostring(a1))
ok1, a1 = run(s9, nil)
check("execute(nil) binds NULL", ok1 and a1 == "null", tostring(a1))
ok1, a1 = run(s9, { { T.null, T.int } })
check("{T.null, T.int} is NULL", ok1 and a1 == "null", tostring(a1))
ok1, a1 = run(s9, { { "x", T.null } })
check("{value, T.null} is NULL", ok1 and a1 == "null", tostring(a1))
s9:close()

local s10 = assert(conn:prepare("select cast(:1 as number) from dual"))
ok1, a1 = run(s10, { { 3.0, T.int } })
check("{3.0, T.int} binds 3", ok1 and tonumber(a1) == 3, tostring(a1))
r7, e7 = pcall(s10.execute, s10, { { 3.7, T.int } })
check("{3.7, T.int} raises an error",
      not r7 and tostring(e7):find("does not match", 1, true) ~= nil, tostring(e7))
for _, bad in ipairs{ { "a function", print }, { "a thread", coroutine.create(print) },
                      { "a userdata", io.stdout }, { "a table that is not a pair", { 1, 2, 3 } } } do
   r7, e7 = pcall(s10.execute, s10, bad[2], 1)
   check("variable argument: " .. bad[1] .. " raises an error",
         not r7 and tostring(e7):find("LuaSQL:", 1, true) ~= nil, tostring(e7))
end
ok1, a1 = run(s10)
check("bindings kept after the errors", ok1 and tonumber(a1) == 3, tostring(a1))
s10:close()

local s11 = assert(conn:prepare("select to_char(:1, 'YYYY-MM-DD') from dual"))
ok1, a1 = run(s11, { { "2026-11-07", T.date } })
check("single typed value in a table", ok1 and a1 == "2026-11-07", tostring(a1))
ok1, e1 = run(s11, { "2026-11-07", T.date })
check("a pair alone is a table of two parameters: ORA-01036",
      not ok1 and tostring(e1):find("ORA%-01036") ~= nil, tostring(e1))
s11:close()

print("-- T.binary")
local bytes = {}
for i = 0, 255 do bytes[#bytes + 1] = string.char(i) end
bytes = table.concat(bytes)          -- "\0" and bytes above 0x7F
local big = string.rep(bytes, 400)   -- 102400 bytes, bound as SQLT_LBI
drop("lt_oci8_bin")
exec("CREATE TABLE lt_oci8_bin (id NUMBER, r RAW(2000), b BLOB)")
local sb = assert(conn:prepare("INSERT INTO lt_oci8_bin VALUES (:1, :2, :3)"))
rpv, epv = sb:execute(1, { bytes, T.binary }, { bytes, T.binary })
check("binary into RAW and BLOB", rpv == 1, epv)
rpv, epv = sb:execute(2, { T.null, T.binary }, { big, T.binary })
check("NULL with type, 102400 bytes into BLOB", rpv == 1, epv)
sb:close()
do
   local cbin = assert(exec("SELECT r, b FROM lt_oci8_bin ORDER BY id"))
   local raw, blob = cbin:fetch()
   check("RAW: length and content", raw == bytes, raw and #raw)
   check("BLOB: length and content", blob == bytes, blob and #blob)
   raw, blob = cbin:fetch()
   check("RAW NULL", raw == nil, raw and #raw)
   check("BLOB of 102400 bytes", blob == big, blob and #blob)
   cbin:close()
end
local mb = string.rep(bytes, 4096)   -- 1 MiB
rpv, epv = conn:execute("INSERT INTO lt_oci8_bin (id, b) VALUES (3, :1)", { { mb, T.binary } })
check("1 MiB into BLOB", rpv == 1, epv)
check("1 MiB read back", scalar("SELECT b FROM lt_oci8_bin WHERE id = 3") == mb)
rpv, epv = conn:execute("DECLARE x BLOB := :1; BEGIN NULL; END;",
                        { { bytes:rep(128), T.binary } })
check("PL/SQL with 32768 bytes: nil, msg with ORA-01460",
      rpv == nil and tostring(epv):find("ORA%-01460") ~= nil, tostring(epv))
rpv, epv = conn:execute("DECLARE x BLOB := :1; BEGIN NULL; END;",
                        { { bytes:rep(128):sub(2), T.binary } })
check("PL/SQL with 32767 bytes", rpv ~= nil, epv)
drop("lt_oci8_bin")

print("-- variable arguments and the number of placeholders")
local s12 = assert(conn:prepare("select cast(:1 as number), cast(:2 as number) from dual"))
ok1, a1, b1 = run(s12, 1, 2)
check("two variable arguments", ok1 and tonumber(a1) == 1 and tonumber(b1) == 2,
      tostring(a1) .. ", " .. tostring(b1))
ok1, e1 = run(s12, 5)
check("execute(1, 2), then execute(5): nil, msg",
      not ok1 and tostring(e1):find("statement has 2 parameters, 1 given", 1, true) ~= nil,
      tostring(e1))
ok1, e1 = run(s12, 1, 2, 3)
check("three for two: nil, msg",
      not ok1 and tostring(e1):find("3 given", 1, true) ~= nil, tostring(e1))
ok1, a1, b1 = run(s12)
check("bindings kept after a wrong number", ok1 and tonumber(a1) == 1 and tonumber(b1) == 2,
      tostring(a1) .. ", " .. tostring(b1))
s12:close()

local s13 = assert(conn:prepare("SELECT :a + :a FROM dual"))
ok1, a1 = run(s13, { a = 5 })
check("SELECT :a + :a by name: one value", ok1 and tonumber(a1) == 10, tostring(a1))
ok1, a1 = run(s13, 5, 7)
check("SELECT :a + :a as variable arguments: two values", ok1 and tonumber(a1) == 12,
      tostring(a1))
ok1, e1 = run(s13, 5)
check("SELECT :a + :a with one variable argument: nil, msg",
      not ok1 and tostring(e1):find("statement has 2 parameters", 1, true) ~= nil,
      tostring(e1))
s13:close()

local s14 = assert(conn:prepare("DECLARE x NUMBER; BEGIN x := :a + :a; END;"))
rpv, epv = s14:execute(5)
check("PL/SQL with a repeated name: one variable argument", rpv ~= nil, epv)
rpv, epv = s14:execute(5, 7)
check("PL/SQL with a repeated name: two give nil, msg",
      rpv == nil and tostring(epv):find("statement has 1 parameter, 2 given", 1, true) ~= nil,
      tostring(epv))
s14:close()

print("-- conn:execute with parameters")
do
   local function first_row(...)
      local c, ce = conn:execute(...)
      if type(c) ~= "userdata" then return nil, ce end
      local val = c:fetch()
      c:close()
      return val
   end
   a1, e1 = first_row("select cast(:1 as number) from dual", 41)
   check("variable arguments", tonumber(a1) == 41, e1 or tostring(a1))
   a1, e1 = first_row("select cast(:id as number) from dual", { id = 42 })
   check("table by name", tonumber(a1) == 42, e1 or tostring(a1))
   a1, e1 = first_row("select :1 || :2 from dual", { "a", "b" })
   check("table by position", a1 == "ab", e1 or tostring(a1))
   a1, e1 = first_row("select :1 + :2 from dual", 1)
   check("wrong number: nil, msg",
         a1 == nil and tostring(e1):find("statement has 2 parameters, 1 given", 1, true) ~= nil,
         tostring(e1))
   a1, e1 = first_row("select :1 + :2 from dual", { 1 })
   check("table without a value for :2: ORA-01008",
         a1 == nil and tostring(e1):find("ORA%-01008") ~= nil, tostring(e1))
   a1, e1 = first_row("select :x from dual", { y = 1 })
   check("unknown name: ORA-01036",
         a1 == nil and tostring(e1):find("ORA%-01036") ~= nil, tostring(e1))
   -- the cursor keeps the parameters until it is closed
   local c, ce = conn:execute("select :1, :2 from dual connect by level <= 3",
                              { "2026-11-07 12:00:00.25", T.timestamp },
                              string.rep("y", 100))
   check("query with parameters", type(c) == "userdata", ce)
   if type(c) == "userdata" then
      for _ = 1, 3 do collectgarbage("collect") end
      local t, s = c:fetch()
      check("parameters kept by the cursor",
            t == "2026-11-07 12:00:00.250000" and s == string.rep("y", 100), tostring(t))
      c:close()
   end
   drop("lt_oci8_ce")
   exec("CREATE TABLE lt_oci8_ce (id NUMBER, s VARCHAR2(10))")
   rpv, epv = conn:execute("INSERT INTO lt_oci8_ce VALUES (:1, :2)", 1, "x")
   check("DML with variable arguments", rpv == 1, epv)
   rpv, epv = conn:execute("INSERT INTO lt_oci8_ce VALUES (:id, :s)", { id = 2, s = T.null })
   check("DML with a table", rpv == 1, epv)
   check("two rows", tonumber(scalar("SELECT COUNT(*) FROM lt_oci8_ce")) == 2)
   drop("lt_oci8_ce")
   r7, e7 = pcall(conn.execute, conn, "select 1 from dual", print)
   check("invalid parameter raises an error",
         not r7 and tostring(e7):find("cannot be bound", 1, true) ~= nil, tostring(e7))
   a1, e1 = first_row("select 7 from dual")
   check("without parameters as before", tonumber(a1) == 7, e1 or tostring(a1))
end

print("-- TIMESTAMP WITH LOCAL TIME ZONE follows the session time zone")
local ltz_instants = { "2026-07-19 13:45:30 Europe/Berlin", "2026-12-19 13:45:30 Europe/Berlin" }
for _, zone in ipairs({ "+00:00", "+05:30", "-03:00", "Europe/Berlin" }) do
   exec("ALTER SESSION SET TIME_ZONE = '" .. zone .. "'")
   for _, instant in ipairs(ltz_instants) do
      local lexpr = "CAST(TIMESTAMP '" .. instant .. "' AS TIMESTAMP WITH LOCAL TIME ZONE)"
      local cz, ez = conn:execute("select " .. lexpr .. ", to_char(" .. lexpr ..
				  ", 'YYYY-MM-DD HH24:MI:SS.FF6') from dual")
      local drv, srv
      if cz then drv, srv = cz:fetch(); cz:close() end
      check("LTZ in session zone " .. zone .. ": " .. instant:sub(1, 10),
	    drv ~= nil and drv == srv, ez or (tostring(drv) .. " vs " .. tostring(srv)))
   end
end
-- TIMESTAMP WITH TIME ZONE keeps the zone of the value
exec("ALTER SESSION SET TIME_ZONE = '+05:30'")
ok, v, e = fetch1("select to_timestamp_tz('2026-07-19 13:45:30 +02:00', 'YYYY-MM-DD HH24:MI:SS TZH:TZM') from dual")
check("TZ value keeps its own zone", ok and v == "2026-07-19 13:45:30.000000 +02:00", e or tostring(v))
exec("ALTER SESSION SET TIME_ZONE = LOCAL")

print("-- OCI_SUCCESS_WITH_INFO is a success")
local aggr = "select sum(x) from (select null x from dual union all select 1 from dual)"
ok, v, e = fetch1(aggr)
check("aggregate with NULL (ORA-24347) gives its row", ok and tonumber(v) == 1, e or tostring(v))
local sa = assert(conn:prepare(aggr))
local ca, ea = sa:execute()
local va = ca and ca:fetch()
if ca then ca:close() end
check("the same over a prepared statement", tonumber(va) == 1, ea or tostring(va))
sa:close()
local bad = "CREATE OR REPLACE PROCEDURE lt_oci8_warn IS BEGIN x; END;"
local rw, ew = conn:execute(bad)
check("compilation error (ORA-24344) is a success", rw == 0, ew or tostring(rw))
local sw = assert(conn:prepare(bad))
rw, ew = sw:execute()
check("the same over a prepared statement", rw == 0, ew or tostring(rw))
sw:close()
ok, v, e = fetch1("select status from user_objects where object_name = 'LT_OCI8_WARN'")
check("procedure exists and is INVALID", ok and v == "INVALID", e or tostring(v))
pcall(exec, "DROP PROCEDURE lt_oci8_warn")

print("-- VECTOR")
-- read natively (text as VECTOR_SERIALIZE), bound as text (up to 32767 bytes)
drop("lt_oci8_vec")
local rv, ev = exec("CREATE TABLE lt_oci8_vec (id NUMBER, v3 VECTOR(3, FLOAT32),"
  .. " v64 VECTOR(*, FLOAT64), vi8 VECTOR(4, INT8), vbin VECTOR(16, BINARY),"
  .. " vsp VECTOR(10, FLOAT32, SPARSE))")
if not rv then
  info("VECTOR", "skipped, the server has no VECTOR: " .. tostring(ev):gsub("\n.*", ""))
else
  exec("INSERT INTO lt_oci8_vec VALUES (1, '[-1.1,2,3]', '[0.1,-2.5e-300]',"
    .. " '[1,-2,127,-128]', '[255,1]', '[10,[2,5],[1.5,2.5]]')")
  exec("INSERT INTO lt_oci8_vec (id) VALUES (2)")
  for _, col in ipairs{"v3", "v64", "vi8", "vbin", "vsp"} do
    local cv, cverr = exec("SELECT " .. col .. ", VECTOR_SERIALIZE(" .. col
      .. " RETURNING CLOB) FROM lt_oci8_vec WHERE id = 1")
    local a, b = nil, nil
    if cv then a, b = cv:fetch(); cv:close() end
    check("VECTOR " .. col .. " as VECTOR_SERIALIZE writes it",
      type(a) == "string" and a == b, cverr or tostring(a))
  end
  ok, v, e = fetch1("SELECT v3 FROM lt_oci8_vec WHERE id = 1")
  check("VECTOR FLOAT32 text", ok and v == "[-1.10000002E+000,2.0E+000,3.0E+000]",
    e or tostring(v))
  ok, v, e = fetch1("SELECT v3 FROM lt_oci8_vec WHERE id = 2")
  check("VECTOR NULL gives nil", ok and v == nil, e or tostring(v))
  local ctv = exec("SELECT v3 FROM lt_oci8_vec WHERE id = 1")
  local tv = ctv and ctv:getcoltypes()[1]
  if ctv then ctv:close() end
  check("VECTOR column type", tv == "vector", tv)
  local sv = assert(conn:prepare("SELECT v3 FROM lt_oci8_vec WHERE id = :id"))
  local csv, esv = sv:execute{id = 1}
  local vsv = csv and csv:fetch()
  if csv then csv:close() end
  check("VECTOR through a prepared statement",
    vsv == "[-1.10000002E+000,2.0E+000,3.0E+000]", esv or tostring(vsv))
  sv:close()
  -- 65535 x FLOAT64, about 1.6 MB of text, built on the server
  local rl, el = exec([[
DECLARE
  c CLOB;
BEGIN
  DBMS_LOB.CREATETEMPORARY(c, TRUE);
  DBMS_LOB.APPEND(c, '[');
  FOR i IN 1 .. 65535 LOOP
    DBMS_LOB.APPEND(c, CASE WHEN i > 1 THEN ',' END || '-1.2345678901234567E-123');
  END LOOP;
  DBMS_LOB.APPEND(c, ']');
  INSERT INTO lt_oci8_vec (id, v64) VALUES (3, TO_VECTOR(c, 65535, FLOAT64));
END;]])
  check("large VECTOR inserted", rl ~= nil, el)
  ok, v, e = fetch1("SELECT v64 FROM lt_oci8_vec WHERE id = 3")
  local want = tonumber(scalar("SELECT DBMS_LOB.GETLENGTH(VECTOR_SERIALIZE(v64"
    .. " RETURNING CLOB)) FROM lt_oci8_vec WHERE id = 3"))
  check("large VECTOR read whole", ok and type(v) == "string" and #v == want
    and v:sub(1, 26) == "[-1.2345678901234567E-123,", e or (v and #v))
  -- binding text
  local iv = assert(conn:prepare("INSERT INTO lt_oci8_vec (id, v3) VALUES (:id, :v)"))
  r, e = iv:execute{id = 10, v = "[4,5,6]"}
  check("VECTOR bound as text", r == 1, e)
  ok, v, e = fetch1("SELECT v3 FROM lt_oci8_vec WHERE id = 10")
  check("VECTOR bound as text, read back", ok and v == "[4.0E+000,5.0E+000,6.0E+000]",
    e or tostring(v))
  r, e = iv:execute{id = 11, v = "[1,2]"}
  check("VECTOR wrong dimension gives nil and ORA-51803",
    r == nil and tostring(e):find("ORA%-51803") ~= nil, e or tostring(r))
  r, e = iv:execute{id = 12, v = "abc"}
  check("VECTOR invalid text gives nil and ORA-51804",
    r == nil and tostring(e):find("ORA%-51804") ~= nil, e or tostring(r))
  r, e = iv:execute{id = 13, v = ""}
  ok, v = fetch1("SELECT v3 FROM lt_oci8_vec WHERE id = 13")
  check("VECTOR empty string is NULL", r == 1 and ok and v == nil, e or tostring(v))
  iv:close()
  local ib = assert(conn:prepare("INSERT INTO lt_oci8_vec (id, v64) VALUES (:id, :v)"))
  local t32767 = "[" .. string.rep("1,", 16382) .. "1]"
  r, e = ib:execute{id = 20, v = t32767}
  check("VECTOR text of 32767 bytes binds", #t32767 == 32767 and r == 1, e)
  r, e = ib:execute{id = 21, v = t32767:sub(1, -2) .. ",1]"}
  check("VECTOR text above 32767 bytes gives nil and ORA-01461",
    r == nil and tostring(e):find("ORA%-01461") ~= nil, e or tostring(r))
  ib:close()
  drop("lt_oci8_vec")
end

-- a flexible column with rows of different formats and dimensions
drop("lt_oci8_vmix")
local rvm, evm = exec("CREATE TABLE lt_oci8_vmix (id NUMBER, v VECTOR)")
if not rvm then
  info("VECTOR mixed formats", "skipped: " .. tostring(evm):gsub("\n.*", ""))
else
  exec("INSERT INTO lt_oci8_vmix VALUES (1, TO_VECTOR('[1,-2,3]', 3, INT8))")
  exec("INSERT INTO lt_oci8_vmix VALUES (2, TO_VECTOR('[0.1,-2.5e-300]', 2, FLOAT64))")
  exec("INSERT INTO lt_oci8_vmix VALUES (3, TO_VECTOR('[1.5,2,3,4]', 4, FLOAT32))")
  exec("INSERT INTO lt_oci8_vmix VALUES (4, TO_VECTOR('[255,1]', 16, BINARY))")
  exec("INSERT INTO lt_oci8_vmix VALUES (5, NULL)")
  local cm, em = exec("SELECT id, v, VECTOR_SERIALIZE(v RETURNING CLOB),"
    .. " VECTOR_DIMENSION_FORMAT(v) FROM lt_oci8_vmix ORDER BY id")
  local same, formats, nrows = true, {}, 0
  if cm then
    local id, a, b, f = cm:fetch()
    while id do
      nrows = nrows + 1
      if a ~= b then same = false end
      formats[#formats + 1] = tostring(f)
      id, a, b, f = cm:fetch()
    end
  end
  check("VECTOR mixed formats in one column as VECTOR_SERIALIZE writes them",
    cm ~= nil and nrows == 5 and same, em or table.concat(formats, ","))
  info("VECTOR mixed formats", table.concat(formats, ","))
  drop("lt_oci8_vmix")
end

print("-- BOOLEAN parameters")
drop("lt_oci8_bool")
exec("CREATE TABLE lt_oci8_bool (id NUMBER, b BOOLEAN, n NUMBER, s VARCHAR2(5))")
local ibo = assert(conn:prepare("INSERT INTO lt_oci8_bool VALUES (:id, :b, :n, :s)"))
check("true into BOOLEAN, NUMBER, VARCHAR2",
  ibo:execute{id = 1, b = true, n = true, s = true} == 1)
check("false into BOOLEAN, NUMBER, VARCHAR2",
  ibo:execute{id = 2, b = false, n = false, s = false} == 1)
ibo:close()
do
  local cbo = exec("SELECT b, n, s FROM lt_oci8_bool ORDER BY id")
  local bo1, no1, so1 = cbo:fetch()
  local bo2, no2, so2 = cbo:fetch()
  cbo:close()
  check("read back as true, 1, '1' and false, 0, '0'",
    bo1 == true and tonumber(no1) == 1 and so1 == "1"
    and bo2 == false and tonumber(no2) == 0 and so2 == "0",
    string.format("%s %s %s / %s %s %s", tostring(bo1), tostring(no1), tostring(so1),
      tostring(bo2), tostring(no2), tostring(so2)))
end
ok, v, e = fetch1("SELECT COUNT(*) FROM lt_oci8_bool WHERE b = '1'")
check("WHERE b = '1' finds the true row", ok and tonumber(v) == 1, e or tostring(v))
drop("lt_oci8_bool")
exec("CREATE OR REPLACE FUNCTION lt_oci8_neg (x BOOLEAN) RETURN BOOLEAN IS"
  .. " BEGIN RETURN NOT x; END;")
do
  local cf, ef = conn:execute("SELECT lt_oci8_neg(:x) FROM dual", {x = true})
  local vf = cf and cf:fetch()
  if cf then cf:close() end
  check("BOOLEAN parameter of a function called from SQL", vf == false, ef or tostring(vf))
  local rp, eplsql = conn:execute("DECLARE r BOOLEAN; BEGIN r := lt_oci8_neg(:x); END;", {x = true})
  check("BOOLEAN parameter in a PL/SQL block gives nil and PLS-00306",
    rp == nil and tostring(eplsql):find("PLS%-00306") ~= nil, eplsql or tostring(rp))
  rp, eplsql = conn:execute("DECLARE r BOOLEAN; BEGIN r := lt_oci8_neg(:x = '1'); END;", {x = true})
  check("the workaround :x = '1' works in the block", rp ~= nil, eplsql)
end
pcall(exec, "DROP FUNCTION lt_oci8_neg")

print("-- calltimeout")
check("calltimeout defaults to 0 (no limit)", conn:getoption("calltimeout") == 0)
check("calltimeout is an integer", math.type(conn:getoption("calltimeout")) == "integer")
check("setoption calltimeout=1500",
  conn:setoption("calltimeout", 1500) == true and conn:getoption("calltimeout") == 1500)
for _, badct in ipairs{-1, 1.5, 4294967296, "x"} do
  local pr, pm = pcall(conn.setoption, conn, "calltimeout", badct)
  check("calltimeout " .. tostring(badct) .. " raises an error",
    not pr and tostring(pm):find("calltimeout") ~= nil, pm)
end
check("invalid calltimeout keeps the value", conn:getoption("calltimeout") == 1500)
check("calltimeout 4294967295 is accepted", conn:setoption("calltimeout", 4294967295) == true
  and conn:getoption("calltimeout") == 4294967295)
check("back to 0", conn:setoption("calltimeout", 0) == true and conn:getoption("calltimeout") == 0)
do
  -- a call the server can stop: ORA-03156, the connection stays usable
  local ct = env:connect(args.connect, args.user, passwd)
  if ct then
    ct:setoption("calltimeout", 500)
    local rt, et = ct:execute("DECLARE n NUMBER := 0; BEGIN"
      .. " FOR i IN 1 .. 300000000 LOOP n := n + 1; END LOOP; END;")
    check("call over the limit gives nil and ORA-03156",
      rt == nil and tostring(et):find("ORA%-03156") ~= nil, et or tostring(rt))
    local cqt = ct:execute("SELECT 42 FROM dual")
    local vq = cqt and cqt:fetch()
    if cqt then cqt:close() end
    check("connection usable after a timeout the server stopped", tonumber(vq) == 42)
    check("close after the timeout", ct:close())
  else
    check("second connection for calltimeout", false)
  end
end

print("-- lobprefetch")
check("lobprefetch defaults to 0", conn:getoption("lobprefetch") == 0)
check("lobprefetch is an integer", math.type(conn:getoption("lobprefetch")) == "integer")
for _, badlp in ipairs{ -1, 1.5, 2^31, "100", 0/0 } do
  local pr, pm = pcall(conn.setoption, conn, "lobprefetch", badlp)
  check("lobprefetch rejects " .. type(badlp) .. " " .. tostring(badlp),
    not pr and tostring(pm):find("invalid value") ~= nil, pm)
end
check("invalid lobprefetch keeps the value", conn:getoption("lobprefetch") == 0)
check("lobprefetch accepts 2147483647",
  conn:setoption("lobprefetch", 2147483647) == true
  and conn:getoption("lobprefetch") == 2147483647)
-- every setting reads the same values: text with umlauts and emojis
-- across the size (5000 UTF-16 units), NCLOB, BLOB, JSON, empty and NULL
drop("lt_oci8_lp")
assert(exec("CREATE TABLE lt_oci8_lp (id NUMBER, c CLOB, n NCLOB, b BLOB, j JSON)"))
local lp_text = string.rep("a\195\164\240\159\152\128", 1250)   -- 5000 UTF-16 units
local lp_short = "kurz \195\164"
local lp_bin = string.rep("\0\255\127A", 10000)                  -- 40000 bytes
local lp_json = '{"t":"' .. string.rep("x", 8000) .. '"}'
local lpins = assert(conn:prepare("INSERT INTO lt_oci8_lp VALUES (:1, :2, :3, :4, :5)"))
assert(lpins:execute(1, lp_text, lp_text, {lp_bin, T.binary}, lp_json))
assert(lpins:execute(2, lp_short, lp_short, {"\1\2", T.binary}, '{"a":1}'))
assert(lpins:execute(3, nil, nil, nil, nil))
lpins:close()
assert(exec("INSERT INTO lt_oci8_lp VALUES (4, EMPTY_CLOB(), EMPTY_CLOB(), EMPTY_BLOB(), NULL)"))
local lp_want = {
  {lp_text, lp_text, lp_bin, lp_json},
  {lp_short, lp_short, "\1\2", '{"a":1}'},
  {nil, nil, nil, nil},
  {"", "", "", nil},
}
for _, size in ipairs{ 0, 10, 4000, 32767 } do
  check("setoption lobprefetch=" .. size,
    conn:setoption("lobprefetch", size) == true and conn:getoption("lobprefetch") == size)
  local goodlp, rows = true, 0
  local clp = exec("SELECT id, c, n, b, j FROM lt_oci8_lp ORDER BY id")
  if clp then
    local row = clp:fetch({}, "n")
    while row do
      rows = rows + 1
      local w = lp_want[rows]
      for k = 1, 4 do
        if row[k + 1] ~= w[k] then goodlp = false end
      end
      row = clp:fetch(row, "n")
    end
  end
  check("lobprefetch " .. size .. ": CLOB, NCLOB, BLOB, JSON read the same", rows == 4 and goodlp)
  local slp = assert(conn:prepare("SELECT c FROM lt_oci8_lp WHERE id = :1"))
  local cslp = slp:execute(1)
  local vs = cslp and cslp:fetch()
  if cslp then cslp:close() end
  check("lobprefetch " .. size .. ": the same through a prepared statement", vs == lp_text)
  slp:close()
end
drop("lt_oci8_lp")
-- in a block of its own: the main chunk is near the limit of 200 locals
do
  -- text outside the BMP longer than the size: 20000 emojis (40000 UTF-16
  -- units), pairs on odd and on even units
  local emoji = "\240\159\152\128"
  local lp_odd = string.rep(emoji, 20000)
  local lp_even = "a" .. lp_odd
  -- JSON is read as BLOB (UTF-8 bytes): whole with every setting, also
  -- longer than the 32768 UTF-16 units OCI sends with a JSON row itself
  drop("lt_oci8_lpj")
  assert(exec("CREATE TABLE lt_oci8_lpj (id NUMBER, c CLOB, j JSON)"))
  -- the long JSON first in the SQL (ORA-40441 otherwise, see below)
  assert(conn:execute("INSERT INTO lt_oci8_lpj (id, j, c) VALUES (1, :1, :2)",
    '{"s":"' .. lp_odd .. '"}', lp_odd))
  assert(conn:execute("INSERT INTO lt_oci8_lpj (id, j, c) VALUES (2, :1, :2)",
    '{"s":"' .. lp_even .. '"}', lp_even))
  local function lpj_read(col, id)
    local cj, ej = conn:execute("SELECT " .. col .. " FROM lt_oci8_lpj WHERE id = :1", id)
    if not cj then return nil, ej end
    local val, ferr = cj:fetch()
    cj:close()
    return val, ferr
  end
  for _, size in ipairs{ 0, 11, 32767 } do
    assert(conn:setoption("lobprefetch", size))
    for id, txt in ipairs{ lp_odd, lp_even } do
      local val, ej = lpj_read("j", id)
      check(string.format("lobprefetch %d: JSON of 20000 emojis (%s) read whole",
        size, id == 1 and "odd" or "even"), val == '{"s":"' .. txt .. '"}',
        ej or (val and #val .. " bytes"))
    end
  end
  -- the defect of OCI that keeps the option off by default: a CLOB longer
  -- than the size whose prefetched part ends inside a surrogate pair fails
  -- with ORA-22831 (client 23.26); if this check fails because the value is
  -- read whole, OCI is fixed
  assert(conn:setoption("lobprefetch", 11))
  local vd, ed = lpj_read("c", 1)
  check("lobprefetch 11: CLOB with a pair on units 11-12 gives ORA-22831 (OCI defect)",
    vd == nil and tostring(ed):find("ORA%-22831") ~= nil, ed or (vd and #vd .. " bytes"))
  assert(conn:setoption("lobprefetch", 0))
  vd, ed = lpj_read("c", 1)
  check("lobprefetch 0: the same CLOB read whole", vd == lp_odd, ed)
  check("back to 0", conn:getoption("lobprefetch") == 0)
  drop("lt_oci8_lpj")
  -- a string over 32767 bytes for a JSON column after another one in the
  -- SQL fails with ORA-40441 (server 26ai Free 23.26.3); with the JSON
  -- column first all values are stored
  drop("lt_oci8_lj")
end
assert(exec("CREATE TABLE lt_oci8_lj (id NUMBER, c CLOB, n NCLOB, j JSON)"))
local lj_c = string.rep("c\195\164", 20000)                -- 60000 bytes
local lj_n = string.rep("n\226\130\172", 10000)           -- 40000 bytes
local lj_j = '{"v":"' .. string.rep("j\195\188", 20000) .. '"}'
local rlj, elj = conn:execute("INSERT INTO lt_oci8_lj (id, c, n, j) VALUES (1, :1, :2, :3)",
  lj_c, lj_n, lj_j)
check("long JSON after long CLOB and NCLOB in the SQL gives ORA-40441",
  not rlj and tostring(elj):find("ORA%-40441") ~= nil, elj or tostring(rlj))
rlj, elj = conn:execute("INSERT INTO lt_oci8_lj (id, j, c, n) VALUES (2, :1, :2, :3)",
  lj_j, lj_c, lj_n)
check("long JSON first in the SQL: INSERT works", rlj == 1, elj)
local clj = conn:execute("SELECT c, n, j FROM lt_oci8_lj WHERE id = 2")
local gc, gn, gj
if clj then
  gc, gn, gj = clj:fetch()
  clj:close()
end
check("long JSON first in the SQL: all three values stored",
  gc == lj_c and gn == lj_n and gj == lj_j)
drop("lt_oci8_lj")
-- the way out in SQL: at most 4000 bytes, an error rather than a cut
-- 2000 euro signs (6000 bytes) as a CLOB
local euro2000 = "TO_CLOB(RPAD(UNISTR('\\20AC'), 1000, UNISTR('\\20AC')))"
  .. " || TO_CLOB(RPAD(UNISTR('\\20AC'), 1000, UNISTR('\\20AC')))"
ok, v, e = fetch1("SELECT LENGTHB(DBMS_LOB.SUBSTR(" .. euro2000 .. ", 1333)) FROM dual")
check("DBMS_LOB.SUBSTR(c, 1333) of euro signs fits 4000 bytes", ok and tonumber(v) == 3999,
  e or tostring(v))
ok, v = fetch1("SELECT LENGTHB(DBMS_LOB.SUBSTR(" .. euro2000 .. ", 1334)) FROM dual")
check("DBMS_LOB.SUBSTR(c, 1334) of euro signs gives ORA-06502",
  not ok and tostring(v):find("ORA%-06502") ~= nil, tostring(v))

print("-- blocks of rows (array fetch)")
-- results with a LOB, JSON or VECTOR column are fetched in blocks of up
-- to prefetch rows; in a function of its own (the main chunk is near
-- the limit of 200 locals)
;(function ()
  -- round trips and temporary LOBs of this session (nil without access)
  local function stat(name)
    return scalar("SELECT m.value FROM v$mystat m JOIN v$statname n"
      .. " ON n.statistic# = m.statistic# WHERE n.name = '" .. name .. "'")
  end
  local function trips() return stat("SQL*Net roundtrips to/from client") end
  local function templobs()
    return scalar("SELECT cache_lobs + nocache_lobs + abstract_lobs FROM v$temporary_lobs"
      .. " WHERE sid = SYS_CONTEXT('USERENV', 'SID')") or 0
  end
  -- all rows of a query as tables, and the error that ended it
  local function rows_of(c, ce)
    local list = {}
    if type(c) ~= "userdata" then return list, ce end
    local row, fe = c:fetch({}, "n")
    while row do
      list[#list + 1] = row
      row, fe = c:fetch({}, "n")
    end
    return list, fe
  end
  local function same(a, b)
    if #a ~= #b then return false, #a .. " rows against " .. #b end
    for ri = 1, #a do
      for k = 1, math.max(#a[ri], #b[ri]) do
        if a[ri][k] ~= b[ri][k] then
          return false, string.format("row %d, column %d: %s against %s", ri, k,
            tostring(a[ri][k]), tostring(b[ri][k]))
        end
      end
    end
    return true
  end

  -- temporary LOBs of this session before (earlier sections may leave
  -- some until the session ends); the checks compare with it
  local tbase = templobs()
  info("temporary LOBs of the session before", tbase)
  drop("lt_oci8_blk")
  assert(exec("CREATE TABLE lt_oci8_blk (id NUMBER, c CLOB, j JSON, w VARCHAR2(4000))"))
  assert(exec([[INSERT INTO lt_oci8_blk
    SELECT LEVEL, TO_CLOB(RPAD('c' || LEVEL, 100, 'x')), JSON('{"a":' || LEVEL || '}'),
           'w' || LEVEL
    FROM dual CONNECT BY LEVEL <= 2500]]))
  local function cval(id) return string.sub("c" .. id .. string.rep("x", 100), 1, 100) end

  -- every value with blocks of 1, 7 and 100 rows (250 rows: the last
  -- block is not full), by execute and by a prepared statement
  local bstmt = assert(conn:prepare("SELECT id, c, j FROM lt_oci8_blk WHERE id <= :1 ORDER BY id"))
  for _, pf in ipairs{ 0, 1, 7, 100 } do
    assert(conn:setoption("prefetch", pf))
    for _, way in ipairs{ "execute", "prepared" } do
      local list, fe
      if way == "execute" then
        list, fe = rows_of(exec("SELECT id, c, j FROM lt_oci8_blk WHERE id <= 250 ORDER BY id"))
      else
        list, fe = rows_of(bstmt:execute{ {250, T.int} })
      end
      local goodrows = #list == 250 and fe == nil
      for ri = 1, #list do
        local row = list[ri]
        if row[1] ~= ri or row[2] ~= cval(ri) or row[3] ~= '{"a":' .. ri .. '}' then
          goodrows = false
        end
      end
      check(string.format("prefetch %d, %s: 250 CLOB and JSON rows, all values", pf, way),
        goodrows, (fe or "") .. " " .. #list .. " rows")
    end
  end
  bstmt:close()

  -- round trips: JSON rows now follow prefetch
  local t0 = trips()
  if t0 then
    assert(conn:setoption("prefetch", 0))
    rows_of(exec("SELECT id, j FROM lt_oci8_blk WHERE id <= 250"))
    local t1 = trips()
    assert(conn:setoption("prefetch", 100))
    rows_of(exec("SELECT id, j FROM lt_oci8_blk WHERE id <= 250"))
    local t2 = trips()
    info("round trips of 250 JSON rows, prefetch 0 and 100", (t1 - t0) .. ", " .. (t2 - t1))
    check("JSON rows: prefetch 100 needs at most 10 round trips for 250 rows",
      t2 - t1 <= 10 and t1 - t0 >= 250, (t1 - t0) .. ", " .. (t2 - t1))
    -- the limit of a block: VARCHAR2(4000) takes 16000 bytes per row, so
    -- at most about 1000 rows per block, whatever prefetch
    assert(conn:setoption("prefetch", 100000))
    local t3 = trips()
    rows_of(exec("SELECT id, j FROM lt_oci8_blk"))
    local t4 = trips()
    local wide = rows_of(exec("SELECT id, j, w FROM lt_oci8_blk"))
    local t5 = trips()
    info("round trips of 2500 rows, prefetch 100000, narrow and with VARCHAR2(4000)",
      (t4 - t3) .. ", " .. (t5 - t4))
    check("a row with VARCHAR2(4000) gives blocks of about 1000 rows (16 MB)",
      #wide == 2500 and (t5 - t4) - (t4 - t3) >= 2, (t4 - t3) .. ", " .. (t5 - t4))
  else
    info("round trips", "skipped: no access to V$MYSTAT")
  end
  assert(conn:setoption("prefetch", 100))

  -- every column type in a result with a CLOB column: blocks of 3 (7 rows,
  -- the last block not full) read the same as one row at a time, in both
  -- modes of numbers
  local alltypes = [[SELECT id, 'v' || id, CAST('c' || id AS CHAR(4)),
      CAST(UNISTR('\20AC') || id AS NVARCHAR2(10)), HEXTORAW('0A0B' || LPAD(id, 2, '0')),
      DATE '2026-01-01' + id, TIMESTAMP '2026-01-01 12:00:00.5' + NUMTODSINTERVAL(id, 'SECOND'),
      TIMESTAMP '2026-01-01 12:00:00 +01:00' + NUMTODSINTERVAL(id, 'MINUTE'),
      CAST(TIMESTAMP '2026-01-01 12:00:00' AS TIMESTAMP WITH LOCAL TIME ZONE),
      NUMTOYMINTERVAL(id, 'MONTH'), NUMTODSINTERVAL(id, 'SECOND'),
      TO_BINARY_FLOAT(id / 4), TO_BINARY_DOUBLE(id / 3), id / 7, id > 3, ROWID,
      c, j, TO_VECTOR('[1,2,' || id || ']', 3, FLOAT32)
    FROM lt_oci8_blk WHERE id <= 7 ORDER BY id]]
  for _, mode in ipairs{ "float", "exact" } do
    assert(conn:setoption("numbers", mode))
    assert(conn:setoption("prefetch", 0))
    local one, eone = rows_of(exec(alltypes))
    assert(conn:setoption("prefetch", 3))
    local three, ethree = rows_of(exec(alltypes))
    local equal, why = same(one, three)
    check("numbers " .. mode .. ": all column types read the same in blocks of 3 as one by one",
      #one == 7 and eone == nil and ethree == nil and equal, eone or ethree or why)
  end
  assert(conn:setoption("numbers", "float"))
  assert(conn:setoption("prefetch", 100))

  -- an error in a row: the rows of its block before it are not delivered;
  -- with prefetch 0 every row before it arrives; no temporary LOB stays
  local function failing(k)
    return "SELECT LEVEL, TO_CLOB('x' || LEVEL), 1 / (LEVEL - " .. k .. ")"
      .. " FROM dual CONNECT BY LEVEL <= 250"
  end
  for _, case in ipairs{ {150, 100, 100}, {150, 0, 149}, {50, 100, 0} } do
    local k, pf, want = case[1], case[2], case[3]
    assert(conn:setoption("prefetch", pf))
    local c, ce = exec(failing(k))
    local list, fe = rows_of(c, ce)
    if type(c) == "userdata" then c:close() end
    check(string.format("error in row %d, prefetch %d: %d rows, then ORA-01476", k, pf, want),
      #list == want and tostring(fe):find("ORA%-01476") ~= nil,
      #list .. " rows, " .. tostring(fe))
  end
  assert(conn:setoption("prefetch", 100))
  -- OCI reports no row of a failing block, so the temporary LOBs of its
  -- rows before the error stay until the session ends: 49 of the error
  -- in row 150 and 49 of the error in row 50 (SQL*Plus with ARRAYSIZE 100
  -- the same); if this check fails, OCI has changed
  local kept = templobs() - tbase
  check("an error in a block keeps the temporary LOBs of its rows before it (OCI): 98",
    kept == 98, kept)
  tbase = templobs()

  -- close in the middle of a block: the temporary LOBs of all its rows
  -- are freed; a prepared statement executed again reads all rows
  local tsql = "SELECT LEVEL, RPAD(TO_CLOB('x'), 100, 'x') FROM dual CONNECT BY LEVEL <= :1"
  local tstmt = assert(conn:prepare(tsql))
  local tc = assert(tstmt:execute{ {250, T.int} })
  tc:fetch()
  local held = templobs() - tbase
  info("temporary LOBs after the first row of a block of 100", held)
  check("temporary LOBs of a block: at most one per row", held <= 100, held)
  for _ = 2, 150 do tc:fetch() end
  tc:close()
  check("close in the middle of a block frees its temporary LOBs", templobs() == tbase,
    templobs())
  local again = rows_of(tstmt:execute{ {250, T.int} })
  local goodt = #again == 250
  for ri = 1, #again do
    if again[ri][1] ~= ri or again[ri][2] ~= string.rep("x", 100) then goodt = false end
  end
  check("prepared statement executed again after the close: 250 rows", goodt, #again)
  check("no temporary LOB after reading to the end", templobs() == tbase, templobs())
  tstmt:close()

  -- OCI_SUCCESS_WITH_INFO (ORA-24347, NULL in an aggregate) for a block
  assert(conn:setoption("prefetch", 100))
  local agg = rows_of(exec([[SELECT g, TO_CLOB('g' || g), SUM(v) FROM
      (SELECT MOD(LEVEL, 5) g, CASE WHEN LEVEL = 3 THEN NULL ELSE LEVEL END v
         FROM dual CONNECT BY LEVEL <= 20)
    GROUP BY g ORDER BY g]]))
  local gooda = #agg == 5
  for ri = 1, #agg do
    if agg[ri][1] ~= ri - 1 or agg[ri][2] ~= "g" .. (ri - 1) then gooda = false end
  end
  check("ORA-24347 in a block: all 5 rows", gooda, #agg)
  drop("lt_oci8_blk")
end)()

print("-- closed objects, numrows, client check")
;(function ()
  -- closed objects raise with the message of the other drivers, without
  -- "bad argument #1 to ..."; luaL_error puts the position of the call
  -- in front, as with every error raised from Lua
  local e2 = assert(luasql.oci8())
  local c2 = assert(e2:connect(args.connect, args.user, passwd))
  local s2 = assert(c2:prepare("SELECT 1 FROM dual"))
  local k2 = assert(c2:execute("SELECT 1 FROM dual"))
  check("there is no cur:numrows()", k2.numrows == nil, tostring(k2.numrows))
  k2:close()
  s2:close()
  c2:close()
  e2:close()
  local function closed(name, f, want)
    local ok, msg = pcall(f)
    msg = tostring(msg)
    check(name .. " raises '" .. want .. "'", not ok
      and msg:sub(-#want) == want and not msg:find("bad argument", 1, true),
      mask(msg))
  end
  closed("cur:fetch after close", function () return k2:fetch() end,
    "LuaSQL: cursor is closed")
  closed("stmt:reset after close", function () return s2:reset() end,
    "LuaSQL: statement is closed")
  closed("conn:execute after close",
    function () return c2:execute("SELECT 1 FROM dual") end,
    "LuaSQL: connection is closed")
  closed("env:connect after close",
    function () return e2:connect(args.connect, args.user, passwd) end,
    "LuaSQL: environment is closed")

  -- the client check at require (Windows): LUASQL_OCI8_CLIENTCHECK in a
  -- child process each; the client of the test passes the check
  local lua = arg and arg[-1]
  if package.config:sub(1, 1) ~= "\\" or not lua then
    info("client check", "skipped: not Windows, or no interpreter in arg[-1]")
    return
  end
  local function child(value)
    local cmd = string.format('set "LUASQL_OCI8_CLIENTCHECK=%s" && "%s"'
      .. ' -W -e "print(pcall(require, \'luasql.oci8\'))" 2>&1', value, lua)
    local f = io.popen(cmd)
    local out = f and f:read("*a") or ""
    if f then f:close() end
    return out
  end
  for _, value in ipairs{ "", "error", "warn" } do
    local out = child(value)
    check(string.format("LUASQL_OCI8_CLIENTCHECK '%s': require works, no"
      .. " warning", value),
      out:find("^true") ~= nil and out:find("luasql.oci8:", 1, true) == nil,
      out)
  end
  local out = child("bogus")
  check("LUASQL_OCI8_CLIENTCHECK 'bogus': require raises",
    out:find("^false") ~= nil
      and out:find("luasql.oci8: LUASQL_OCI8_CLIENTCHECK must be 'error' or"
        .. " 'warn', got 'bogus'", 1, true) ~= nil, out)
end)()

print("-- logon without a password, proxy")
do
  local cnp, en = env:connect(args.connect, args.user)
  check("user without a password gives nil and ORA-01005",
    cnp == nil and tostring(en):find("ORA%-01005") ~= nil, en)
  if cnp then cnp:close() end
end
local function whoami(c)
  local cwho = c:execute("SELECT SYS_CONTEXT('USERENV', 'SESSION_USER'),"
    .. " SYS_CONTEXT('USERENV', 'PROXY_USER'),"
    .. " SYS_CONTEXT('USERENV', 'AUTHENTICATION_METHOD') FROM dual")
  if not cwho then return nil end
  local su, pu, am = cwho:fetch()
  cwho:close()
  return su, pu, am
end
local external = os.getenv("ORACLE_TEST_EXTERNAL")
if external and external ~= "" then
  local ce, ee = env:connect(external)
  check("connect without user and password to ORACLE_TEST_EXTERNAL", ce ~= nil, ee)
  if ce then
    local su, _, am = whoami(ce)
    info("external logon", tostring(su) .. ", method " .. tostring(am))
    check("close the external connection", ce:close())
  end
else
  info("external logon", "skipped: ORACLE_TEST_EXTERNAL not set (a connect string"
    .. " for a logon without a password; needs a sqlnet.ora with"
    .. " SQLNET.AUTHENTICATION_SERVICES = (NTS) and an OPS$ user, or a wallet with"
    .. " WALLET_LOCATION and SQLNET.WALLET_OVERRIDE = TRUE)")
end
local proxy_user = os.getenv("ORACLE_TEST_PROXY_USER")
local proxy_pw = os.getenv("ORACLE_TEST_PROXY_PASSWORD")
if proxy_user and proxy_user ~= "" and proxy_pw and proxy_pw ~= "" then
  local cpx, eplsql = env:connect(args.connect, proxy_user .. "[" .. args.user .. "]", proxy_pw)
  check("proxy logon " .. proxy_user .. "[" .. args.user .. "]", cpx ~= nil,
    eplsql and tostring(eplsql):gsub(proxy_pw:gsub("%p", "%%%0"), "***"))
  if cpx then
    local su, pu = whoami(cpx)
    check("proxy session is the target user, proxy named",
      su == args.user:upper() and pu == proxy_user:upper(),
      tostring(su) .. " / " .. tostring(pu))
    check("close the proxy connection", cpx:close())
  end
else
  info("proxy logon", "skipped: ORACLE_TEST_PROXY_USER and ORACLE_TEST_PROXY_PASSWORD"
    .. " not set (the proxy user needs GRANT CONNECT THROUGH on ORACLE_TEST_USER)")
end

print("-- cleanup")
r, e = drop(TABLE)
check("drop table", r ~= nil, e)
check("close connection", conn:close())
check("close environment", env:close())

if failed > 0 then
   print(string.format("\n%d check(s) FAILED.", failed))
   os.exit(1)
end
print("\nDone, all checks passed.")
