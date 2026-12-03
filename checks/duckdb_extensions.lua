-- checks/duckdb_extensions.lua
-- Functional test of the extensions built into luasql.duckdb (linked
-- statically by CMakeLists.txt; none is loaded from the network).
--
--   lua checks/duckdb_extensions.lua [--scenario <name>]...
--
-- All scenarios run in their order, or only those given with --scenario
-- (repeatable). A scenario that needs the network, credentials or another
-- DBMS runs only with its environment variables; without them it prints
-- one line [SKIP] with the reason and counts as passed. So a run without
-- any variable is green.
--
-- Scenarios and what they need:
--   loaded            the extensions of the build are built in and loaded
--   parquet, json, excel, fts, sqlite_scanner, spatial, vss
--                     nothing (files in the folder of TEMP)
--   odbc_scanner      nothing; the query through the system DSN
--                     luatest_pg needs POSTGRES_TEST_USER and
--                     POSTGRES_TEST_PASSWORD
--   postgres_scanner  POSTGRES_TEST_HOST, _PORT, _NAME, _USER, _PASSWORD
--                     (as checks/postgres.lua)
--   mysql_scanner     MYSQL_TEST_HOST, _PORT, _NAME, _USER, _PASSWORD
--                     (as checks/mysql.lua)
--   httpfs            DUCKDB_TEST_NETWORK=1 (files of blobs.duckdb.org)
--   azure             nothing for the offline part; the anonymous read of
--                     a public blob needs DUCKDB_TEST_NETWORK=1
--                     (AZURE_TEST_ACCOUNT and AZURE_TEST_PATH choose it,
--                     default the NYC taxi data of Azure Open Datasets)
--   azure_account     AZURE_STORAGE_CONNECTION_STRING, and/or a service
--                     principal: AZURE_TENANT_ID, AZURE_CLIENT_ID,
--                     AZURE_CLIENT_SECRET, AZURE_STORAGE_ACCOUNT;
--                     AZURE_TEST_CONTAINER (default duckdbtest),
--                     AZURE_TEST_BLOB optional. It writes small files to
--                     <container>/luasql_test/ and leaves them there.
--   aws               nothing for the offline part; with
--                     AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY the
--                     secret is created from them, with AWS_TEST_S3_URL
--                     (s3://<bucket>/<object>, AWS_REGION as needed) the
--                     object is read (its size only)
--
-- Credentials come from the environment only and are never printed: every
-- message is masked. Temporary files are named luasql_ext_* in the folder
-- of TEMP (TMP, /tmp) and removed at the end; the tables on the servers
-- are named luasql_ex_duckdb_* and dropped at the end.
--
-- The scenario azure pauses four times for about 10 s, each announced by
-- an [INFO] line: the reads from a closed local port and through a
-- credential chain without an account fail only after the retries of
-- Windows, the transport and the Azure SDK. That is expected, not a hang.
--
-- Windows 7: lua.exe hangs at exit after the curl transport of azure (an
-- open item of luasql.duckdb); there, run with --scenario and leave out
-- azure and azure_account.
--
-- Exit code: 0 = all checks passed, 1 = at least one check failed (or a
-- call that argparse refuses), 2 = an unknown scenario. Needs argparse.

-- the scenarios in their order, with the line of --help
local SCENARIO_LIST = {
   { "loaded", "the extensions of the build are built in and loaded" },
   { "parquet", "write a Parquet file and read it back" },
   { "json", "JSON functions and read_json" },
   { "excel", "excel_text, write an .xlsx file and read it back" },
   { "fts", "stemmers, full text index and BM25 search" },
   { "sqlite_scanner", "a SQLite file of luasql.sqlite3, also FTS5" },
   { "spatial", "PROJ, GEOS, GDAL (GeoJSON, GeoPackage, Shapefile)" },
   { "vss", "HNSW index and nearest neighbours" },
   { "odbc_scanner", "ODBC lists; a query through luatest_pg (*)" },
   { "postgres_scanner", "the PostgreSQL server (POSTGRES_TEST_*)" },
   { "mysql_scanner", "the MariaDB server (MYSQL_TEST_*)" },
   { "httpfs", "files over HTTPS (DUCKDB_TEST_NETWORK=1)" },
   { "azure", "offline; a public blob with DUCKDB_TEST_NETWORK=1" },
   { "azure_account", "a storage account of your own (AZURE_*)" },
   { "aws", "offline; an S3 object with AWS_TEST_S3_URL (AWS_*)" },
}

local function scenarioHelp()
   local lines = { "Scenarios (all of them without --scenario):" }
   for _, s in ipairs(SCENARIO_LIST) do
      lines[#lines + 1] = string.format("   %-17s %s", s[1], s[2])
   end
   lines[#lines + 1] = "(*) with POSTGRES_TEST_USER and"
      .. " POSTGRES_TEST_PASSWORD"
   lines[#lines + 1] = "The variables are described in the head of the file."
   return table.concat(lines, "\n")
end

local argparse = require "argparse"

local parser = argparse("checks/duckdb_extensions.lua",
                        "Functional test of the extensions of luasql.duckdb")
   :epilog(scenarioHelp())
parser:option("--scenario", "Only run the named scenario (repeatable),"
              .. " see the list below")
   :count("*")
local args = parser:parse()

-- the extensions linked into luasql.duckdb by CMakeLists.txt
local EXPECTED = {
   "aws", "azure", "core_functions", "excel", "fts", "httpfs", "json",
   "mysql_scanner", "odbc_scanner", "parquet", "postgres_scanner",
   "spatial", "sqlite_scanner", "vss",
}

----------------------------------------------------------------------
-- helpers

local function var(name)
   local v = os.getenv(name)
   if v == "" then return nil end
   return v
end

-- everything secret from the environment, masked in every message
local secrets = {}
local function addSecret(s)
   if s and #s >= 3 then secrets[#secrets + 1] = s end
end
for _, name in ipairs({ "POSTGRES_TEST_PASSWORD", "MYSQL_TEST_PASSWORD",
                        "AZURE_STORAGE_CONNECTION_STRING",
                        "AZURE_CLIENT_SECRET", "AWS_ACCESS_KEY_ID",
                        "AWS_SECRET_ACCESS_KEY" }) do
   addSecret(var(name))
end
do
   local cs = var("AZURE_STORAGE_CONNECTION_STRING")
   if cs then
      addSecret(cs:match("AccountKey=([^;]+)"))
      addSecret(cs:match("SharedAccessSignature=([^;]+)"))
   end
end
table.sort(secrets, function(a, b) return #a > #b end)

local function mask(text)
   text = tostring(text)
   for _, s in ipairs(secrets) do
      local out, pos = {}, 1
      while true do
         local a, b = text:find(s, pos, true)
         if not a then break end
         out[#out + 1] = text:sub(pos, a - 1)
         out[#out + 1] = "***"
         pos = b + 1
      end
      out[#out + 1] = text:sub(pos)
      text = table.concat(out)
   end
   text = text:gsub("[\r\n]+", " ")
   if #text > 400 then text = text:sub(1, 400) .. "..." end
   return text
end

local failures = 0
local function check(label, ok, detail)
   if ok then
      print("  [OK] " .. label)
   else
      failures = failures + 1
      print("  [FAIL] " .. label
            .. (detail ~= nil and (" -> " .. mask(detail)) or ""))
   end
   return ok
end
local function info(text) print("  [INFO] " .. mask(text)) end
local function skip(text) print("  [SKIP] " .. mask(text)) end

local function near(a, b, eps)
   return type(a) == "number" and math.abs(a - b) <= eps
end

-- SQL string literal
local function lit(s) return "'" .. tostring(s):gsub("'", "''") .. "'" end

-- all rows of a query as tables by column name, or nil and the message
local function rows(con, sql)
   local cur, err = con:execute(sql)
   if not cur then return nil, err end
   if type(cur) ~= "userdata" then return {} end
   local out = {}
   local row = cur:fetch({}, "a")
   while row do
      local copy = {}
      for k, v in pairs(row) do copy[k] = v end
      out[#out + 1] = copy
      row = cur:fetch(row, "a")
   end
   cur:close()
   return out
end

-- first row of a query, or nil and the message
local function first(con, sql)
   local r, err = rows(con, sql)
   if not r then return nil, err end
   if not r[1] then return nil, "no row" end
   return r[1]
end

-- run a statement; true, or false and the message
local function exec(con, sql)
   local res, err = con:execute(sql)
   if res == nil then return false, err end
   if type(res) == "userdata" then res:close() end
   return true
end

-- temporary files: one name per use, removed at the end
local tmpdir = (os.getenv("TEMP") or os.getenv("TMP") or "/tmp")
   :gsub("\\", "/")
local tmpfiles = {}
local function tmpfile(name)
   local p = tmpdir .. "/luasql_ext_" .. name
   tmpfiles[#tmpfiles + 1] = p
   os.remove(p)
   return p
end
local function writeFile(path, text)
   local f = assert(io.open(path, "wb"))
   f:write(text)
   f:close()
end

local driver = require "luasql.duckdb"
local env = assert(driver.duckdb())

-- a new database in memory for each scenario
local function newConnection()
   return assert(env:connect(":memory:"))
end

----------------------------------------------------------------------
-- scenarios

local scenarios = {}
local function scenario(name, fn)
   assert(SCENARIO_LIST[#scenarios + 1][1] == name,
          "scenario " .. name .. " is not in SCENARIO_LIST at its place")
   scenarios[#scenarios + 1] = { name = name, fn = fn }
end

scenario("loaded", function(con)
   info("DuckDB " .. tostring(driver._CLIENTVERSION))
   local list, err = rows(con, "SELECT extension_name, loaded, install_mode"
                             .. " FROM duckdb_extensions()")
   if not check("duckdb_extensions() runs", list, err) then return end
   local byName = {}
   for _, r in ipairs(list) do byName[r.extension_name] = r end
   for _, name in ipairs(EXPECTED) do
      local r = byName[name]
      check(name .. " is built in and loaded",
            r and r.install_mode == "STATICALLY_LINKED" and r.loaded == true,
            r and (tostring(r.install_mode) .. ", loaded "
                   .. tostring(r.loaded)) or "not listed")
   end
   for _, setting in ipairs({ "autoinstall_known_extensions",
                              "autoload_known_extensions" }) do
      local r, e = first(con, "SELECT value FROM duckdb_settings()"
                            .. " WHERE name = " .. lit(setting))
      check(setting .. " is false (nothing is fetched from the network)",
            r and r.value == "false", e or (r and r.value))
   end
end)

scenario("parquet", function(con)
   local file = tmpfile("t.parquet")
   local ok, err = exec(con, "COPY (SELECT 9007199254740993::BIGINT AS b,"
                           .. " 0.1::DOUBLE AS d, 'K\u{E4}se \u{1F600}' AS s,"
                           .. " DATE '2026-12-02' AS dt,"
                           .. " NULL::INTEGER AS nul) TO " .. lit(file)
                           .. " (FORMAT parquet)")
   if not check("COPY ... (FORMAT parquet)", ok, err) then return end
   local r, e = first(con, "SELECT * FROM read_parquet(" .. lit(file) .. ")")
   if not check("read_parquet", r, e) then return end
   check("BIGINT above 2^53 exact",
         math.type(r.b) == "integer" and r.b == 9007199254740993, r.b)
   check("DOUBLE", r.d == 0.1, r.d)
   check("UTF-8 text byte for byte", r.s == "K\u{E4}se \u{1F600}", r.s)
   check("DATE", r.dt == "2026-12-02", r.dt)
   check("NULL", r.nul == nil, r.nul)
   r, e = first(con, "SELECT count(*) AS n FROM parquet_metadata("
                   .. lit(file) .. ")")
   check("parquet_metadata: one entry per column", r and r.n == 5,
         e or (r and r.n))
end)

scenario("json", function(con)
   local doc = lit('{"a":{"b":[1,2,3]},"s":"x\u{E4}"}')
   local r, e = first(con, "SELECT json_extract(" .. doc .. ", '$.a.b[1]')"
                         .. " AS e1, json_extract_string(" .. doc
                         .. ", '$.s') AS e2, " .. doc
                         .. "::JSON ->> '$.a.b[2]' AS e3,"
                         .. " to_json({'k': 'K\u{E4}se', 'n': 1.5}) AS e4")
   if check("json functions run", r, e) then
      check("json_extract", r.e1 == "2", r.e1)
      check("json_extract_string, UTF-8", r.e2 == "x\u{E4}", r.e2)
      check("->> (extract as text)", r.e3 == "3", r.e3)
      check("to_json of a struct", r.e4 == '{"k":"K\u{E4}se","n":1.5}', r.e4)
   end
   local file = tmpfile("t.json")
   writeFile(file, '[{"name":"M\u{FC}nchen","n":1,"f":1.5},'
                .. '{"name":"\u{41C}\u{43E}\u{441}\u{43A}\u{432}\u{430}",'
                .. '"n":2,"f":null}]')
   local list, err = rows(con, "SELECT name, n, f FROM read_json("
                             .. lit(file) .. ") ORDER BY n")
   if not check("read_json", list, err) then return end
   check("two rows", #list == 2, #list)
   if #list ~= 2 then return end
   check("text byte for byte (umlaut, Cyrillic)",
         list[1].name == "M\u{FC}nchen"
            and list[2].name == "\u{41C}\u{43E}\u{441}\u{43A}\u{432}\u{430}")
   check("numbers with their types",
         math.type(list[1].n) == "integer" and list[1].f == 1.5
            and math.type(list[1].f) == "float" and list[2].f == nil)
end)

scenario("excel", function(con)
   local r, e = first(con, "SELECT excel_text(1234567.897, '#,##0.00') AS a,"
                         .. " excel_text(0.256, '0.0%') AS b,"
                         .. " excel_text(1234567.897, 'h:mm AM/PM') AS c")
   if check("excel_text runs", r, e) then
      check("thousands", r.a == "1,234,567.90", r.a)
      check("percent", r.b == "25.6%", r.b)
      check("time of day", r.c == "9:31 PM", r.c)
   end
   local file = tmpfile("t.xlsx")
   local ok, err = exec(con, "COPY (SELECT * FROM (VALUES"
                           .. " (1, 'Alice', 1234.5, DATE '2026-10-03'),"
                           .. " (2, 'Bob', 99.0, DATE '2026-01-15'),"
                           .. " (3, 'C\u{E4}cilie', 0.25, DATE '2025-12-24'))"
                           .. " AS v(id, name, amount, day)) TO " .. lit(file)
                           .. " WITH (FORMAT xlsx, HEADER true)")
   if not check("COPY ... (FORMAT xlsx)", ok, err) then return end
   local list, e2 = rows(con, "SELECT * FROM read_xlsx(" .. lit(file)
                           .. ", header = true) ORDER BY id")
   if not check("read_xlsx", list, e2) then return end
   check("three rows", #list == 3, #list)
   if #list ~= 3 then return end
   check("numbers come back as DOUBLE",
         list[1].id == 1 and math.type(list[1].id) == "float"
            and list[1].amount == 1234.5 and list[3].amount == 0.25)
   check("UTF-8 text", list[3].name == "C\u{E4}cilie", list[3].name)
   check("dates", list[1].day == "2026-10-03"
            and list[3].day == "2025-12-24", list[1].day)
end)

scenario("fts", function(con)
   local r, e = first(con, "SELECT stem('running', 'porter') AS en,"
                         .. " stem('h\u{E4}user', 'german') AS de,"
                         .. " stem('\u{43A}\u{43E}\u{448}\u{43A}\u{438}',"
                         .. " 'russian') AS ru")
   if check("stem runs", r, e) then
      check("English stem", r.en == "run", r.en)
      check("German stem", r.de == "haus", r.de)
      check("Russian stem", r.ru == "\u{43A}\u{43E}\u{448}\u{43A}", r.ru)
   end
   assert(exec(con, "CREATE TABLE documents (document_identifier VARCHAR,"
                 .. " text_content VARCHAR, author VARCHAR)"))
   assert(exec(con, "INSERT INTO documents VALUES"
                 .. " ('doc1', 'The mallard is a dabbling duck that breeds"
                 .. " throughout the temperate.', 'Hannes M\u{FC}hleisen'),"
                 .. " ('doc2', 'The cat is a domestic species of small"
                 .. " carnivorous mammal.', 'Laurens Kuiper'),"
                 .. " ('doc3', 'Ducks and geese are waterfowl; a duck can"
                 .. " swim and a duck can fly.', 'Mark Raasveldt'),"
                 .. " ('doc4', 'Wolves hunt in packs across the northern"
                 .. " forests.', 'Pedro Holanda'),"
                 .. " ('doc5', 'Dogs bark loudly, cats purr softly, and"
                 .. " ducks quack.', 'Tania Bogatsch')"))
   local ok, err = exec(con, "PRAGMA create_fts_index('documents',"
                           .. " 'document_identifier', 'text_content',"
                           .. " 'author')")
   if not check("create_fts_index", ok, err) then return end
   local function search(query, fields)
      local extra = fields and (", fields := " .. lit(fields)) or ""
      local list, e2 = rows(con, "SELECT document_identifier AS id FROM"
                             .. " (SELECT *, fts_main_documents.match_bm25("
                             .. "document_identifier, " .. lit(query)
                             .. extra .. ") AS score FROM documents) sq"
                             .. " WHERE score IS NOT NULL")
      if not list then return "error: " .. tostring(e2) end
      local ids = {}
      for _, x in ipairs(list) do ids[#ids + 1] = x.id end
      table.sort(ids)
      return table.concat(ids, ",")
   end
   local got = search("duck")
   check("BM25 'duck' (duck, ducks)", got == "doc1,doc3,doc5", got)
   got = search("small cats")
   check("BM25 'small cats' (cat, cats)", got == "doc2,doc5", got)
   got = search("Muhleisen", "author")
   check("BM25 'Muhleisen' in author (accents stripped)", got == "doc1", got)
   ok, err = exec(con, "PRAGMA drop_fts_index('documents')")
   check("drop_fts_index", ok, err)
   r = first(con, "SELECT count(*) AS n FROM information_schema.schemata"
                 .. " WHERE schema_name = 'fts_main_documents'")
   check("the schema of the index is gone", r and r.n == 0)
end)

scenario("sqlite_scanner", function(con)
   local okReq, sqlite = pcall(require, "luasql.sqlite3")
   if not okReq then
      skip("luasql.sqlite3 cannot be loaded: " .. tostring(sqlite))
      return
   end
   local file = tmpfile("t.sqlite")
   local senv = assert(sqlite.sqlite3())
   local scon = assert(senv:connect(file))
   local version = first(scon, "SELECT sqlite_version() AS v")
   assert(exec(scon, "CREATE TABLE users (id INTEGER PRIMARY KEY,"
                  .. " name TEXT, score REAL)"))
   assert(exec(scon, "INSERT INTO users VALUES (1, 'Alice', 9.5),"
                  .. " (2, 'B\u{F6}b', 7.25)"))
   local fts5 = exec(scon, "CREATE VIRTUAL TABLE docs USING fts5(title,"
                        .. " body)")
   if fts5 then
      assert(exec(scon, "INSERT INTO docs VALUES ('Intro', 'DuckDB reads"
                     .. " SQLite files'), ('Other', 'nothing to see')"))
   end
   scon:close()
   senv:close()

   local ok, err = exec(con, "ATTACH " .. lit(file)
                           .. " AS lite (TYPE sqlite, READ_ONLY)")
   if not check("ATTACH (TYPE sqlite, READ_ONLY)", ok, err) then return end
   local list, e = rows(con, "SELECT id, name, score FROM lite.users"
                          .. " ORDER BY id")
   check("rows through ATTACH", list and #list == 2
            and list[2].name == "B\u{F6}b" and list[2].score == 7.25, e)
   local r, e2 = first(con, "SELECT count(*) AS n FROM sqlite_scan("
                          .. lit(file) .. ", 'users')")
   check("sqlite_scan", r and r.n == 2, e2)
   r, e2 = first(con, "SELECT * FROM sqlite_query('lite',"
                    .. " 'SELECT sqlite_version() AS v')")
   check("sqlite_query: the SQLite of the scanner",
         r and type(r.v) == "string", e2)
   if r and version then
      info("SQLite of sqlite_scanner " .. tostring(r.v)
           .. ", of luasql.sqlite3 " .. tostring(version.v))
   end
   if not fts5 then
      skip("FTS5 MATCH: luasql.sqlite3 is built without FTS5")
   else
      r, e2 = first(con, "SELECT * FROM sqlite_query('lite', 'SELECT title"
                       .. " FROM docs WHERE docs MATCH ''duckdb''')")
      check("FTS5 MATCH through sqlite_query", r and r.title == "Intro", e2)
   end
   exec(con, "DETACH lite")
end)

scenario("spatial", function(con)
   local r, e = first(con, "SELECT ST_X(g) AS x, ST_Y(g) AS y FROM"
                         .. " (SELECT ST_Transform(ST_Point(9.0, 48.0),"
                         .. " 'EPSG:4326', 'EPSG:25832', always_xy := true)"
                         .. " AS g)")
   check("ST_Transform 4326 -> 25832 (PROJ database built in)",
         r and near(r.x, 500000.0, 1e-3) and near(r.y, 5316300.2243, 1e-3),
         e or (r and (tostring(r.x) .. " " .. tostring(r.y))))
   r, e = first(con, "SELECT ST_X(g) AS x, ST_Y(g) AS y FROM"
                   .. " (SELECT ST_Transform(ST_Transform(ST_Point(9.0,"
                   .. " 48.0), 'EPSG:4326', 'EPSG:25832', always_xy := true),"
                   .. " 'EPSG:25832', 'EPSG:4326', always_xy := true) AS g)")
   check("ST_Transform there and back",
         r and near(r.x, 9.0, 1e-6) and near(r.y, 48.0, 1e-6), e)
   r, e = first(con, "SELECT ST_Area(ST_Buffer(ST_Point(0, 0), 1.0)) AS a")
   check("ST_Buffer (GEOS)", r and near(r.a, 3.121445152258052, 1e-9),
         e or (r and r.a))

   local geojson = tmpfile("t.geojson")
   writeFile(geojson, '{"type":"FeatureCollection","features":['
                   .. '{"type":"Feature","properties":{"name":"Stuttgart"},'
                   .. '"geometry":{"type":"Point","coordinates":[9.18,48.78]}},'
                   .. '{"type":"Feature","properties":{"name":"M\u{FC}nchen"},'
                   .. '"geometry":{"type":"Point",'
                   .. '"coordinates":[11.58,48.14]}}]}')
   local list, e2 = rows(con, "SELECT name, ST_X(geom) AS x FROM ST_Read("
                          .. lit(geojson) .. ") ORDER BY name")
   check("ST_Read of GeoJSON (GDAL), UTF-8 names",
         list and #list == 2 and list[1].name == "M\u{FC}nchen"
            and near(list[1].x, 11.58, 1e-9) and list[2].name == "Stuttgart",
         e2)

   local function roundtrip(drv, path, extra)
      for _, p in ipairs(extra) do tmpfile(p) end
      local ok, err = exec(con, "COPY (SELECT 1 AS id, 'a' AS name,"
                              .. " ST_Point(9.0, 48.0) AS geom) TO "
                              .. lit(path) .. " WITH (FORMAT GDAL, DRIVER "
                              .. lit(drv) .. ")")
      if check("COPY ... (FORMAT GDAL, DRIVER '" .. drv .. "')", ok, err) then
         local x, ex = first(con, "SELECT count(*) AS n,"
                               .. " ST_AsText(min(geom)) AS g FROM ST_Read("
                               .. lit(path) .. ")")
         check("ST_Read of the " .. drv .. " file",
               x and x.n == 1 and x.g == "POINT (9 48)", ex or (x and x.g))
      end
   end
   roundtrip("GPKG", tmpfile("t.gpkg"), {})
   roundtrip("ESRI Shapefile", tmpfile("t.shp"),
             { "t.shx", "t.dbf", "t.prj", "t.cpg" })
   r = first(con, "SELECT count(*) AS n FROM ST_Drivers()")
   if r then info(tostring(r.n) .. " drivers of GDAL") end
end)

scenario("vss", function(con)
   assert(exec(con, "CREATE TABLE items (id INTEGER, vec FLOAT[3])"))
   assert(exec(con, "INSERT INTO items VALUES"
                 .. " (1, [1.0, 0.0, 0.0]::FLOAT[3]),"
                 .. " (2, [0.0, 1.0, 0.0]::FLOAT[3]),"
                 .. " (3, [0.0, 0.0, 1.0]::FLOAT[3]),"
                 .. " (4, [1.0, 1.0, 0.0]::FLOAT[3])"))
   local ok, err = exec(con, "CREATE INDEX items_hnsw ON items USING HNSW"
                           .. " (vec)")
   if not check("CREATE INDEX ... USING HNSW", ok, err) then return end
   local r = first(con, "SELECT count(*) AS n FROM duckdb_indexes()"
                      .. " WHERE index_name = 'items_hnsw'")
   check("the index is in duckdb_indexes()", r and r.n == 1)
   local topk = "SELECT id, array_distance(vec, [0.9, 0.1, 0.0]::FLOAT[3])"
      .. " AS d FROM items ORDER BY array_distance(vec,"
      .. " [0.9, 0.1, 0.0]::FLOAT[3]) LIMIT 2"
   local list, e = rows(con, topk)
   check("the two nearest vectors and the distance",
         list and #list == 2 and list[1].id == 1 and list[2].id == 4
            and near(list[1].d, 0.14142136, 1e-6), e)
   local plan = rows(con, "EXPLAIN " .. topk)
   if plan then
      local text = ""
      for _, x in ipairs(plan) do text = text .. tostring(x.explain_value) end
      info(text:find("HNSW", 1, true) and "the plan uses the HNSW index"
              or "the plan does not name the HNSW index")
   end
end)

scenario("odbc_scanner", function(con)
   local r, e = first(con, "SELECT count(*) AS n FROM odbc_list_drivers()")
   check("odbc_list_drivers() lists drivers", r and r.n > 0, e)
   r, e = first(con, "SELECT count(*) AS n FROM odbc_list_data_sources()")
   if check("odbc_list_data_sources() runs", r, e) then
      info(tostring(r.n) .. " data sources")
   end
   local res, err = con:execute("SELECT * FROM odbc_query("
                                .. "'DSN=luasql_ext_none', 'SELECT 1')")
   check("an unknown DSN: nil, msg", res == nil and type(err) == "string",
         res)
   local user, pw = var("POSTGRES_TEST_USER"), var("POSTGRES_TEST_PASSWORD")
   if not (user and pw) then
      skip("query through luatest_pg: POSTGRES_TEST_USER and"
           .. " POSTGRES_TEST_PASSWORD not set")
      return
   end
   -- built at run time, never printed; the scanner repeats it in errors
   local cs = "DSN=luatest_pg;UID=" .. user .. ";PWD=" .. pw
   r, e = first(con, "SELECT * FROM odbc_query(" .. lit(cs)
                   .. ", 'SELECT version() AS v')")
   check("odbc_query through the DSN luatest_pg",
         r and tostring(r.v):match("^PostgreSQL"), e)
end)

-- a table of the server, filled and read through luasql and the scanner
local SEED_ROWS = 20

scenario("postgres_scanner", function(con)
   local v = { host = var("POSTGRES_TEST_HOST"),
               port = var("POSTGRES_TEST_PORT"),
               name = var("POSTGRES_TEST_NAME"),
               user = var("POSTGRES_TEST_USER"),
               pw = var("POSTGRES_TEST_PASSWORD") }
   if not (v.host and v.port and v.name and v.user and v.pw) then
      skip("POSTGRES_TEST_HOST, _PORT, _NAME, _USER, _PASSWORD not set")
      return
   end
   local function kv(k, val)
      return k .. "=" .. tostring(val):gsub("[\\ ']", "\\%0")
   end
   local conninfo = table.concat({ kv("host", v.host), kv("port", v.port),
                                   kv("dbname", v.name), kv("user", v.user),
                                   kv("password", v.pw) }, " ")
   local lpg = require "luasql.postgres"
   local penv = assert(lpg.postgres())
   local pcon, perr = penv:connect(conninfo)
   if not check("luasql.postgres connects", pcon, perr) then
      penv:close()
      return
   end
   local T, TT = "luasql_ex_duckdb_pg", "luasql_ex_duckdb_pgtypes"
   exec(pcon, "DROP TABLE IF EXISTS " .. T)
   exec(pcon, "DROP TABLE IF EXISTS " .. TT)
   assert(exec(pcon, "CREATE TABLE " .. T .. " (id integer PRIMARY KEY,"
                  .. " name text NOT NULL, value double precision)"))
   for i = 1, SEED_ROWS do
      assert(exec(pcon, string.format("INSERT INTO %s VALUES (%d,"
                                      .. " 'row_%02d', %.1f)", T, i, i,
                                      i * 1.5)))
   end
   assert(exec(pcon, "CREATE TABLE " .. TT .. " (i integer, b bigint,"
                  .. " d double precision, s text, dt date)"))
   assert(exec(pcon, "INSERT INTO " .. TT .. " VALUES (42, 5000000000, 2.5,"
                  .. " 'K\u{E4}se', '2026-10-11')"))

   local ok, err = exec(con, "ATTACH " .. lit(conninfo)
                           .. " AS pg (TYPE postgres)")
   if check("ATTACH (TYPE postgres)", ok, err) then
      local list, e = rows(con, "SELECT id, name, value FROM pg.public."
                             .. T .. " ORDER BY id")
      check("rows read back", list and #list == SEED_ROWS
               and list[1].name == "row_01" and list[SEED_ROWS].value == 30.0,
            e)
      local r, e2 = first(con, "SELECT count(*) AS n, avg(value) AS a"
                             .. " FROM pg.public." .. T)
      check("an aggregate in DuckDB",
            r and r.n == SEED_ROWS and near(r.a, 15.75, 1e-9), e2)
      r, e2 = first(con, "SELECT * FROM pg.public." .. TT)
      check("types and UTF-8 text", r and r.i == 42
               and math.type(r.b) == "integer" and r.b == 5000000000
               and r.d == 2.5 and r.s == "K\u{E4}se"
               and r.dt == "2026-10-11", e2)
      ok, err = exec(con, "INSERT INTO pg.public." .. T
                        .. " VALUES (21, 'row_21', 31.5)")
      check("DuckDB inserts a row", ok, err)
      r = first(pcon, "SELECT count(*) AS n FROM " .. T)
      check("luasql.postgres sees it", r and r.n == SEED_ROWS + 1)
      local sslq = "SELECT ssl, cipher FROM pg_stat_ssl"
         .. " WHERE pid = pg_backend_pid()"
      local mine = first(pcon, sslq)
      r, e2 = first(con, "SELECT * FROM postgres_query('pg', " .. lit(sslq)
                       .. ")")
      if check("postgres_query", r, e2) and mine then
         check("TLS of the scanner as of luasql.postgres (libpq)",
               r.ssl == mine.ssl, tostring(r.ssl) .. " / "
                  .. tostring(mine.ssl))
         info("TLS: " .. (r.ssl and tostring(r.cipher) or "none"))
      end
   end
   -- the scanner may hold a transaction on the server: detach first
   con:close()
   exec(pcon, "DROP TABLE IF EXISTS " .. T)
   exec(pcon, "DROP TABLE IF EXISTS " .. TT)
   pcon:close()
   penv:close()
end)

scenario("mysql_scanner", function(con)
   local v = { host = var("MYSQL_TEST_HOST"), port = var("MYSQL_TEST_PORT"),
               name = var("MYSQL_TEST_NAME"), user = var("MYSQL_TEST_USER"),
               pw = var("MYSQL_TEST_PASSWORD") }
   if not (v.host and v.port and v.name and v.user and v.pw) then
      skip("MYSQL_TEST_HOST, _PORT, _NAME, _USER, _PASSWORD not set")
      return
   end
   if v.pw:find("[%s'\"\\]") then
      skip("the password has a space, a quote or a backslash: it goes"
           .. " unescaped into the ATTACH string of mysql_scanner")
      return
   end
   local lmy = require "luasql.mysql"
   local menv = assert(lmy.mysql())
   local mcon, merr = menv:connect(v.name, v.user, v.pw, v.host,
                                   tonumber(v.port))
   if not check("luasql.mysql connects", mcon, merr) then
      menv:close()
      return
   end
   local T, TT = "luasql_ex_duckdb_my", "luasql_ex_duckdb_mytypes"
   exec(mcon, "DROP TABLE IF EXISTS " .. T)
   exec(mcon, "DROP TABLE IF EXISTS " .. TT)
   assert(exec(mcon, "CREATE TABLE " .. T .. " (id INT NOT NULL PRIMARY KEY,"
                  .. " name VARCHAR(20) NOT NULL, value DOUBLE)"
                  .. " DEFAULT CHARSET=utf8mb4"))
   local vals = {}
   for i = 1, SEED_ROWS do
      vals[#vals + 1] = string.format("(%d,'row_%02d',%.1f)", i, i, i * 1.5)
   end
   assert(exec(mcon, "INSERT INTO " .. T .. " VALUES "
                  .. table.concat(vals, ",")))
   assert(exec(mcon, "CREATE TABLE " .. TT .. " (i INT, b BIGINT,"
                  .. " d DOUBLE, s VARCHAR(40), dt DATE)"
                  .. " DEFAULT CHARSET=utf8mb4"))
   assert(exec(mcon, "INSERT INTO " .. TT .. " VALUES (42, 5000000000, 2.5,"
                  .. " 'K\u{E4}se', '2026-10-11')"))

   local base = string.format("host=%s port=%s database=%s user=%s"
                              .. " password=%s", v.host, v.port, v.name,
                              v.user, v.pw)
   local sslq = "SELECT VARIABLE_VALUE AS v"
      .. " FROM information_schema.SESSION_STATUS"
      .. " WHERE VARIABLE_NAME = 'SSL_CIPHER'"
   local ok, err = exec(con, "ATTACH " .. lit(base) .. " AS my (TYPE mysql)")
   if check("ATTACH (TYPE mysql)", ok, err) then
      local list, e = rows(con, "SELECT id, name, value FROM my." .. T
                             .. " ORDER BY id")
      check("rows read back", list and #list == SEED_ROWS
               and list[1].name == "row_01" and list[SEED_ROWS].value == 30.0,
            e)
      local r, e2 = first(con, "SELECT count(*) AS n, avg(value) AS a"
                             .. " FROM my." .. T)
      check("an aggregate in DuckDB",
            r and r.n == SEED_ROWS and near(r.a, 15.75, 1e-9), e2)
      r, e2 = first(con, "SELECT * FROM my." .. TT)
      check("types and UTF-8 text", r and r.i == 42
               and math.type(r.b) == "integer" and r.b == 5000000000
               and r.d == 2.5 and r.s == "K\u{E4}se"
               and r.dt == "2026-10-11", e2)
      ok, err = exec(con, "INSERT INTO my." .. T
                        .. " VALUES (21, 'row_21', 31.5)")
      check("DuckDB inserts a row", ok, err)
      r = first(mcon, "SELECT count(*) AS n FROM " .. T)
      check("luasql.mysql sees it", r and r.n == SEED_ROWS + 1)
      r, e2 = first(con, "SELECT * FROM mysql_query('my',"
                       .. " 'SELECT VERSION() AS v')")
      check("mysql_query gives the server version",
            r and type(r.v) == "string" and r.v ~= "", e2)
      local mine = first(mcon, sslq)
      check("luasql.mysql is encrypted", mine and mine.v ~= "")
      r, e2 = first(con, "SELECT * FROM mysql_query('my', " .. lit(sslq)
                       .. ")")
      check("mysql_scanner is encrypted by default", r and r.v ~= "", e2)
      if r then info("TLS: " .. tostring(r.v)) end
   end
   exec(con, "DETACH my")
   ok, err = exec(con, "ATTACH " .. lit(base .. " ssl_mode=disabled")
                     .. " AS my2 (TYPE mysql)")
   if check("ATTACH with ssl_mode=disabled", ok, err) then
      local r, e = first(con, "SELECT * FROM mysql_query('my2', "
                            .. lit(sslq) .. ")")
      check("then not encrypted", r and r.v == "", e or (r and r.v))
   end
   -- the scanner may hold a connection to the server: close it first
   con:close()
   exec(mcon, "DROP TABLE IF EXISTS " .. T)
   exec(mcon, "DROP TABLE IF EXISTS " .. TT)
   mcon:close()
   menv:close()
end)

scenario("httpfs", function(con)
   if var("DUCKDB_TEST_NETWORK") ~= "1" then
      skip("needs the network: set DUCKDB_TEST_NETWORK=1")
      return
   end
   local r, e = first(con, "SELECT size FROM"
                         .. " read_blob('https://duckdb.org/')")
   check("read_blob over HTTPS", r and r.size > 0, e)
   r, e = first(con, "SELECT count(*) AS n, count(species) AS s FROM"
                   .. " 'https://blobs.duckdb.org/data/penguins.csv'")
   check("CSV over HTTPS", r and r.n > 0 and r.s > 0, e)
   if r then info(tostring(r.n) .. " rows of penguins.csv") end
   r, e = first(con, "SELECT count(*) AS n FROM"
                   .. " 'https://blobs.duckdb.org/stations.parquet'")
   check("Parquet over HTTPS", r and r.n > 0, e)
end)

-- the reads of azure that fail take about 10 s each (retries)
local WAIT_NOTE = "the next check takes about 10 s (retries before it fails)"

local function setTransport(con, t)
   return exec(con, "SET azure_transport_option_type = " .. lit(t))
end

scenario("azure", function(con)
   -- a secret that points to a local port where nothing listens
   local ok, err = exec(con, "CREATE OR REPLACE SECRET t_conn (TYPE azure,"
                           .. " CONNECTION_STRING 'DefaultEndpointsProtocol="
                           .. "http;AccountName=azsmoke;AccountKey=ZHVtbXk=;"
                           .. "BlobEndpoint=http://127.0.0.1:1/azsmoke;')")
   check("secret with CONNECTION_STRING", ok, err)
   local msgs = {}
   for _, t in ipairs({ "default", "curl" }) do
      setTransport(con, t)
      info(WAIT_NOTE)
      local res, e = con:execute("SELECT size FROM"
                                 .. " read_blob('az://smoke/test.bin')")
      check("the closed port fails cleanly (" .. t .. " transport)",
            res == nil and tostring(e):find("could not open file", 1, true),
            e or res)
      msgs[t] = e
   end
   check("the two transports are different code",
         msgs.default ~= msgs.curl)
   setTransport(con, "bogus")
   local res, e = con:execute("SELECT size FROM"
                              .. " read_blob('az://smoke/test.bin')")
   check("an invalid transport type is refused", res == nil
            and tostring(e):find("transport_option_type", 1, true), e)
   setTransport(con, "default")
   exec(con, "DROP SECRET t_conn")

   ok, err = exec(con, "CREATE OR REPLACE SECRET t_chain (TYPE azure,"
                     .. " PROVIDER credential_chain, ACCOUNT_NAME"
                     .. " 'azsmokeaccount', CHAIN 'env')")
   check("credential_chain secret without credentials", ok, err)
   info(var("AZURE_TENANT_ID") and "AZURE_TENANT_ID is set: the chain"
           .. " asks Microsoft for a token" or "the chain fails locally")
   for _, t in ipairs({ "default", "curl" }) do
      setTransport(con, t)
      info(WAIT_NOTE)
      res = con:execute("SELECT size FROM read_blob('az://azsmokeaccount"
                        .. ".blob.core.windows.net/c/b.bin')")
      check("a read through the chain fails (" .. t .. " transport)",
            res == nil)
   end
   setTransport(con, "default")
   exec(con, "DROP SECRET t_chain")

   if var("DUCKDB_TEST_NETWORK") ~= "1" then
      skip("anonymous read of a public blob: set DUCKDB_TEST_NETWORK=1")
      return
   end
   local account = var("AZURE_TEST_ACCOUNT") or "azureopendatastorage"
   local path = var("AZURE_TEST_PATH")
      or "nyctlc/yellow/puYear=2018/puMonth=6/*.parquet"
   ok, err = exec(con, "CREATE OR REPLACE SECRET t_anon (TYPE azure,"
                     .. " PROVIDER config, ACCOUNT_NAME " .. lit(account)
                     .. ")")
   if not check("anonymous secret", ok, err) then return end
   local target = "az://" .. account .. ".blob.core.windows.net/" .. path
   if path:find("*", 1, true) then
      local g, ge = first(con, "SELECT file FROM glob(" .. lit(target)
                            .. ") LIMIT 1")
      if not check("glob finds a blob", g, ge) then return end
      target = g.file
   end
   local sql = target:lower():match("%.parquet$")
      and ("SELECT count(*) AS n FROM parquet_metadata(" .. lit(target)
           .. ")")
      or ("SELECT size AS n FROM read_blob(" .. lit(target) .. ")")
   for _, t in ipairs({ "default", "curl" }) do
      setTransport(con, t)
      local r, re = first(con, sql)
      check("anonymous read of " .. account .. " (" .. t .. " transport)",
            r and r.n > 0, re)
   end
   setTransport(con, "default")
   exec(con, "DROP SECRET t_anon")
end)

scenario("azure_account", function(con)
   local cs = var("AZURE_STORAGE_CONNECTION_STRING")
   local tenant, client = var("AZURE_TENANT_ID"), var("AZURE_CLIENT_ID")
   local csecret = var("AZURE_CLIENT_SECRET")
   local account = var("AZURE_STORAGE_ACCOUNT")
      or (cs and cs:match("AccountName=([^;]+)"))
   local container = var("AZURE_TEST_CONTAINER") or "duckdbtest"
   local blob = var("AZURE_TEST_BLOB")
   local haveSp = tenant and client and csecret and account
   if not cs and not haveSp then
      skip("AZURE_STORAGE_CONNECTION_STRING or AZURE_TENANT_ID,"
           .. " AZURE_CLIENT_ID, AZURE_CLIENT_SECRET, AZURE_STORAGE_ACCOUNT"
           .. " not set")
      return
   end
   info("account " .. tostring(account) .. ", container " .. container)

   local function roundtrip(scheme, prefix, transport)
      setTransport(con, transport)
      local tag = scheme .. " (" .. transport .. ")"
      local file = prefix .. "/luasql_test/t_" .. scheme:match("^%a+")
         .. "_" .. transport .. ".parquet"
      local ok, err = exec(con, "COPY (SELECT 1 AS id, 'K\u{E4}se \u{20AC}'"
                              .. " AS txt UNION ALL SELECT 2, 'plain') TO "
                              .. lit(file) .. " (FORMAT parquet)")
      if not check(tag .. ": write", ok, err) then return end
      local r, e = first(con, "SELECT count(*) AS n, max(CASE WHEN id = 1"
                            .. " THEN txt END) AS txt FROM read_parquet("
                            .. lit(file) .. ")")
      check(tag .. ": read back, UTF-8", r and r.n == 2
               and r.txt == "K\u{E4}se \u{20AC}", e)
      r, e = first(con, "SELECT count(*) AS n FROM glob("
                     .. lit(prefix .. "/luasql_test/*") .. ")")
      check(tag .. ": folder listing", r and r.n >= 1, e)
   end

   local function stage(name, secretSql, secretName, pblob, pdfs)
      print("  -- " .. name)
      local ok, err = exec(con, secretSql)
      if not check("secret is created", ok, err) then return end
      for _, t in ipairs({ "default", "curl" }) do
         roundtrip("az://", pblob, t)
         roundtrip("abfss://", pdfs, t)
      end
      setTransport(con, "default")
      if blob then
         local r, e = first(con, "SELECT size FROM read_blob("
                               .. lit(pblob .. "/" .. blob) .. ")")
         if check("AZURE_TEST_BLOB can be read", r and r.size > 0, e) then
            info("size of AZURE_TEST_BLOB: " .. tostring(r.size))
         end
      end
      exec(con, "DROP SECRET " .. secretName)
   end

   if cs then
      stage("connection string", "CREATE OR REPLACE SECRET t_cs (TYPE"
               .. " azure, CONNECTION_STRING " .. lit(cs) .. ")", "t_cs",
            "az://" .. container, "abfss://" .. container)
   else
      skip("connection string: AZURE_STORAGE_CONNECTION_STRING not set")
   end
   if haveSp then
      local pb = "az://" .. account .. ".blob.core.windows.net/" .. container
      local pd = "abfss://" .. account .. ".dfs.core.windows.net/"
         .. container
      stage("service_principal", "CREATE OR REPLACE SECRET t_sp (TYPE"
               .. " azure, PROVIDER service_principal, TENANT_ID "
               .. lit(tenant) .. ", CLIENT_ID " .. lit(client)
               .. ", CLIENT_SECRET " .. lit(csecret) .. ", ACCOUNT_NAME "
               .. lit(account) .. ")", "t_sp", pb, pd)
      stage("credential_chain (CHAIN 'env')", "CREATE OR REPLACE SECRET"
               .. " t_chain (TYPE azure, PROVIDER credential_chain, CHAIN"
               .. " 'env', ACCOUNT_NAME " .. lit(account) .. ")", "t_chain",
            pb, pd)
   else
      skip("service principal: AZURE_TENANT_ID, AZURE_CLIENT_ID,"
           .. " AZURE_CLIENT_SECRET, AZURE_STORAGE_ACCOUNT not all set")
   end
end)

scenario("aws", function(con)
   local key, secret = var("AWS_ACCESS_KEY_ID"), var("AWS_SECRET_ACCESS_KEY")
   local haveKeys = key ~= nil and secret ~= nil
   local ok, err = exec(con, "CREATE OR REPLACE SECRET t_none (TYPE s3,"
                           .. " PROVIDER credential_chain, CHAIN 'env',"
                           .. " VALIDATION 'none')")
   check("credential_chain with VALIDATION 'none'", ok, err)
   ok = exec(con, "CREATE OR REPLACE SECRET t_env (TYPE s3,"
                .. " PROVIDER credential_chain, CHAIN 'env')")
   if haveKeys then
      check("with AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY the secret"
            .. " is created", ok)
      local r = first(con, "SELECT secret_string FROM duckdb_secrets()"
                         .. " WHERE name = 't_env'")
      check("the key id from the environment is in the secret",
            r and tostring(r.secret_string):find(key, 1, true) ~= nil)
   else
      check("without credentials the secret is refused", not ok)
   end
   local url = var("AWS_TEST_S3_URL")
   if not url then
      skip("S3 read: AWS_TEST_S3_URL not set")
   elseif not (haveKeys and ok) then
      skip("S3 read: needs AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY")
   else
      local r, e = first(con, "SELECT size FROM read_blob(" .. lit(url)
                            .. ")")
      if check("AWS_TEST_S3_URL is read with the secret",
               r and r.size > 0, e) then
         info("size: " .. tostring(r.size))
      end
   end
end)

----------------------------------------------------------------------
-- main

assert(#scenarios == #SCENARIO_LIST, "SCENARIO_LIST and the scenarios differ")

local wanted, selected = {}, false
for _, name in ipairs(args.scenario) do
   local known = false
   for _, sc in ipairs(scenarios) do
      if sc.name == name then known = true end
   end
   if not known then
      io.stderr:write("unknown scenario '" .. name .. "'\n\n"
                      .. scenarioHelp() .. "\n")
      os.exit(2)
   end
   wanted[name], selected = true, true
end

print("LuaSQL " .. tostring(driver._VERSION) .. ", DuckDB "
      .. tostring(driver._CLIENTVERSION))
for _, sc in ipairs(scenarios) do
   if not selected or wanted[sc.name] then
      print("-- " .. sc.name)
      local con = newConnection()
      local ok, err = pcall(sc.fn, con)
      if not ok then check("scenario runs to its end", false, err) end
      pcall(con.close, con)
   end
end

for _, p in ipairs(tmpfiles) do os.remove(p) end
env:close()

if failures == 0 then
   print("\nDone, all checks passed.")
   os.exit(0)
end
print(string.format("\nDone, %d check(s) failed.", failures))
os.exit(1)
