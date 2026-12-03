# Introduction

LuaSQL is a simple interface from Lua to a DBMS (Database Management System).
It lets a Lua program connect to a database, execute SQL statements and read
the results row by row. This is the documentation of a fork of
[LuaSQL](https://github.com/lunarmodules/luasql) of the Lunar Modules
project, developed at
[github.com/OneLuaPro/luasql](https://github.com/OneLuaPro/luasql).

It covers the Oracle driver `luasql.oci8`, the SQLite driver
`luasql.sqlite3`, the DuckDB driver `luasql.duckdb`, the Firebird driver
`luasql.firebird`, the PostgreSQL driver `luasql.postgres`, the MySQL driver
`luasql.mysql`, the ODBC driver `luasql.odbc` and the ADO driver
`luasql.ado`, which have been reworked in this fork and tested in depth.
The ADO driver on purpose has no prepared statements and binds no
parameters.

## Objects

Every driver works with the same four kinds of objects:

<table>
<tr><th>Object</th><th>Created by</th><th>Purpose</th></tr>
<tr><td>environment</td><td><code>driver.oci8()</code>, <code>driver.sqlite3()</code>, <code>driver.duckdb()</code>, <code>driver.firebird()</code>, <code>driver.postgres()</code>, <code>driver.mysql()</code>, <code>driver.odbc()</code>, <code>driver.ado()</code></td><td>holds the client library of the driver; opens connections</td></tr>
<tr><td>connection</td><td><code>env:connect(...)</code></td><td>a session with the database; runs statements and controls transactions</td></tr>
<tr><td>cursor</td><td><code>conn:execute(...)</code>, <code>stmt:execute(...)</code></td><td>the rows of a query, read one by one</td></tr>
<tr><td>statement</td><td><code>conn:prepare(...)</code> (not in <code>luasql.ado</code>)</td><td>a prepared statement, executed many times with parameters</td></tr>
</table>

An object can be closed only after the objects it created, so they are closed
in the reverse order: cursors and statements, then connections, then the
environment.

## First Steps

```lua
local driver = require "luasql.oci8"

local env  = assert(driver.oci8())
local conn = assert(env:connect("dbhost:1521/FREEPDB1", "scott",
                                os.getenv("ORACLE_PASSWORD")))

-- a statement that is not a query returns the number of rows affected
assert(conn:execute([[CREATE TABLE fruit (id NUMBER PRIMARY KEY,
                                          name VARCHAR2(40))]]))
assert(conn:execute("INSERT INTO fruit VALUES (1, 'apple')"))
assert(conn:execute("INSERT INTO fruit VALUES (2, 'pear')"))

-- a query returns a cursor
local cur = assert(conn:execute("SELECT id, name FROM fruit ORDER BY id"))
local id, name = cur:fetch()
while id do
  print(id, name)
  id, name = cur:fetch()
end
-- after its last row the cursor is closed

conn:execute("DROP TABLE fruit PURGE")
conn:close()
env:close()
```

`cur:fetch()` returns the values of the columns of the next row, and `nil`
after the last row. With a table as first argument it stores the row in the
table instead: `cur:fetch({}, "a")` uses the column names as keys,
`cur:fetch({}, "n")` (the default) the column numbers.

The case of column names, in `cur:fetch({}, "a")` and in
`cur:getcolnames()`, depends on the driver and the database: e.g.
Firebird gives unquoted names in upper case (`ID`), `luasql.oci8` and
PostgreSQL in lower case (`id`). Portable code uses quoted aliases
(`SELECT id AS "id" ...`) or compares names without regard to case.

## Errors

There are two kinds of errors.

A call that fails at the database returns `nil` and an error message,
so a program can decide what to do:

```lua
local cur, err = conn:execute("SELECT * FROM no_such_table")
if not cur then
  print(err)   --> LuaSQL: ORA-00942: table or view "SCOTT"."NO_SUCH_TABLE" does not exist ...
end
```

Wrapping such a call in `assert` turns the failure into an error with the
message.

A call that is used wrongly raises an error: using a closed object, an
argument of the wrong type, an unknown option, invalid parameters of a
prepared statement, or an execute while the cursor of the statement is
still open. These are mistakes in the program, not failures of the
database; `pcall` catches them:

```lua
local ok, err = pcall(conn.setoption, conn, "no_such_option", 1)
print(ok, err)   --> false   LuaSQL: unknown option 'no_such_option'
```

An unknown parameter name and a wrong number of parameters depend on the SQL
text, which only the client library knows: they return `nil` and a message,
like a failure at the database.

The functions without a result of their own, `close`, `commit`, `rollback`
and `setautocommit`, never raise an error for a failure: they return `true`,
or `false` and a message, e.g. for a `commit` that the database refuses.
`close` returns `false` only if the object is already closed or still has
open objects of its own (cursors, statements, connections); an error of the
client library while releasing the object is ignored, and the object is
closed all the same.

## Closing

Objects are closed by their `close` method, by the garbage collector, or at
the end of a block with a to-be-closed variable (Lua 5.4 and later):

```lua
do
  local conn <close> = assert(env:connect(source, user, password))
  local cur <close> = assert(conn:execute("SELECT COUNT(*) FROM emp"))
  print(cur:fetch())
end  -- cur, then conn are closed here
```

Variables are closed in the reverse order of their declaration, so the
cursor is closed before the connection. A connection that still has open
cursors or statements refuses to close, and a to-be-closed variable ignores
that refusal: the connection then stays open until the garbage collector
has collected its cursors and statements and closes it.

## Differences from lunarmodules/luasql

The fork changes the behavior of the drivers where this makes the LuaSQL API
as uniform as possible across them. Each driver uses the client library of
its DBMS correctly and covers it well, but does not try to improve it: where
the DBMS or the client library behaves unexpectedly, the topic of the driver
says so instead of the driver hiding it.

Common to all drivers documented here:

- **Errors** follow the section "Error handling" of the LuaSQL manual (see
  Errors above). A wrong use of the API raises an error, also in cases where
  LuaSQL returns `nil` and a message. A failure in the database or the
  client library returns `nil` and a message. `commit`, `rollback` and
  `setautocommit` return `false` and a message on failure (LuaSQL: `nil`
  and a message in most drivers, `false` without a message in some, and no
  value at all from oci8 on success); code that tests for `nil` misses it.
  `close` returns `false` and a message only if the object is already closed
  or still has open objects of its own; an error of the client library while
  releasing an object is ignored, and the object is closed.
- **The number of rows a statement has changed is an integer** (`1`);
  LuaSQL returns a float (`1.0`) in most drivers.
- **Prepared statements** for oci8, sqlite3, duckdb, firebird, postgres and
  mysql: `conn:prepare` and statement objects with `execute`, `reset` and
  `close` (upstream pull request
  [#209](https://github.com/lunarmodules/luasql/pull/209), extended); odbc
  has them in LuaSQL already.
- **`luasql.type`** with the pairs `{value, type}`, `T.null` (a special
  value), `T.binary`, fixed forms for dates and times, `{T.null, type}`, in
  all drivers except ado.
- **Plain Lua values and variable arguments as parameters**, also for
  `conn:execute`, in all drivers except ado.

Each driver lists its own differences at the end of its topic, the changes
without an error message first:
@{03-oracle.md|Oracle}, @{04-sqlite3.md|SQLite}, @{05-duckdb.md|DuckDB},
@{06-firebird.md|Firebird}, @{07-postgres.md|PostgreSQL},
@{08-mysql.md|MySQL}, @{09-odbc.md|ODBC} and @{10-ado.md|ADO}.

## Where to Go Next

- @{02-prepared-statements.md|Prepared Statements}: parameters, types and
  how they stay bound.
- @{03-oracle.md|Oracle}: setup of the driver, data types, transactions,
  threads and the behavior of Oracle worth knowing.
- @{04-sqlite3.md|SQLite}: connecting, data types, the functions of sqlean,
  transactions and the behavior of SQLite worth knowing.
- @{05-duckdb.md|DuckDB}: connecting, data types, the built-in extensions,
  transactions and the behavior of DuckDB worth knowing.
- @{06-firebird.md|Firebird}: connecting, the character set, data types,
  transactions and the behavior of Firebird worth knowing.
- @{07-postgres.md|PostgreSQL}: connecting, the character set, data types,
  parameters, transactions, asynchronous queries and the behavior of
  PostgreSQL worth knowing.
- @{08-mysql.md|MySQL}: connecting, TLS, data types, parameters,
  transactions, several results and the behavior of MariaDB worth knowing.
- @{09-odbc.md|ODBC}: connecting, text, data types, parameters,
  transactions, statements on the server and the behavior of psqlODBC and
  MariaDB Connector/ODBC worth knowing.
- @{10-ado.md|ADO}: requirements, connecting, session pooling, statements
  without parameters, data types, transactions and the behavior of ADO
  worth knowing.
- The reference of the modules @{luasql.oci8}, @{luasql.sqlite3},
  @{luasql.duckdb}, @{luasql.firebird}, @{luasql.postgres}, @{luasql.mysql},
  @{luasql.odbc} and @{luasql.ado} with every function.
- The examples, ready to run against your own database.
