# MySQL

The driver `luasql.mysql` connects to MariaDB and MySQL servers through
MariaDB Connector/C, the client library of MariaDB, which OneLuaPro links
into the driver. It has been tested with MariaDB 12.3.4 on Windows and
Connector/C 3.4.11.

## Connecting

```lua
local driver = require "luasql.mysql"
local env  = assert(driver.mysql())
local conn = assert(env:connect("luatest", "luatest",
                                os.getenv("MYSQL_TEST_PASSWORD"),
                                "localhost", 3306))
```

The arguments are the name of the database, the user name, the password,
the host, the port, a Unix socket or named pipe, and client flags. Keep
passwords out of the source code, e.g. in an environment variable. A new
connection is in autocommit mode.

- **TLS is on by default**, as in Connector/C 3.4: the connection is
  encrypted and the certificate of the server is verified. MariaDB 11.4 and
  later can verify a certificate it made itself through the password of the
  user, so a local server needs no setup. Two flags of the module turn it
  off: `driver.CLIENT_SSL_DISABLE` (no TLS) and
  `driver.CLIENT_SSL_VERIFY_SERVER_CERT_DISABLE` (TLS without verifying the
  certificate). They use the bits of `CLIENT_SSL` and
  `CLIENT_SSL_VERIFY_SERVER_CERT` of Connector/C with the opposite meaning.
- **The other client flags** are fields of the module too; they are
  explained in the table under "Additions" at the end of this topic.
- **Option files** of Connector/C are read: `my.ini` and `my.cnf` in the
  Windows directory, in `C:\`, in the directory of the program and in
  `MARIADB_HOME` (or `MYSQL_HOME` if that is not set), with the groups
  `[client]`, `[client-server]`, `[client-mariadb]` and `[client-lua]`. An
  option there, e.g. `default-character-set`, changes every connection of
  the driver.

```lua
local conn = assert(env:connect("luatest", "luatest",
                                os.getenv("MYSQL_TEST_PASSWORD"),
                                "localhost", 3306, nil,
                                driver.CLIENT_MULTI_STATEMENTS))
```

## Character Set

Text is in the character set of the connection, `utf8mb4` (UTF-8) by default
of Connector/C. The server converts the text of every column to it and the
text of every statement and parameter from it. A string that is not valid
UTF-8 gives an error of the server when it goes into a text column (strict
mode); into a binary column it goes unchanged.

## Data Types

`cur:fetch()` returns a value by the type of its column, the same for a
cursor of `conn:execute` (the text protocol of the server) and of
`stmt:execute` (its binary protocol):

<table>
<tr><th>MySQL type</th><th>Lua value</th></tr>
<tr><td><code>TINYINT</code>, <code>SMALLINT</code>, <code>MEDIUMINT</code>, <code>INT</code>, <code>BIGINT</code>, also <code>UNSIGNED</code>; <code>YEAR</code></td><td>integer; <code>TINYINT(1)</code> (<code>BOOLEAN</code>) too</td></tr>
<tr><td><code>BIGINT UNSIGNED</code></td><td>text, e.g. <code>"18446744073709551615"</code>: it can be larger than a Lua integer</td></tr>
<tr><td><code>FLOAT</code></td><td>float, the single-precision value the server holds: <code>0.1</code> as <code>0.10000000149011612</code></td></tr>
<tr><td><code>DOUBLE</code></td><td>float</td></tr>
<tr><td><code>DECIMAL</code></td><td>exact text, e.g. <code>"12.30"</code>, also with scale 0</td></tr>
<tr><td><code>CHAR</code>, <code>VARCHAR</code>, <code>TEXT</code>, <code>JSON</code>, <code>ENUM</code>, <code>SET</code></td><td>string; <code>CHAR(n)</code> without its trailing spaces</td></tr>
<tr><td><code>BINARY</code>, <code>VARBINARY</code>, <code>BLOB</code></td><td>string of the bytes; <code>BINARY(n)</code> filled up with zero bytes</td></tr>
<tr><td><code>BIT</code></td><td>string of its bytes, the highest first: <code>b'101010101'</code> in a <code>BIT(9)</code> as <code>"\1U"</code></td></tr>
<tr><td><code>DATE</code>, <code>TIME</code>, <code>DATETIME</code>, <code>TIMESTAMP</code></td><td>text, e.g. <code>"2026-11-18"</code>, <code>"-838:59:59.000001"</code>, <code>"2026-11-18 12:34:56.123456"</code>, with as many digits of a second as the column has</td></tr>
<tr><td><code>GEOMETRY</code></td><td>string: 4 bytes of the SRID, then WKB</td></tr>
<tr><td>any type, NULL</td><td><code>nil</code></td></tr>
</table>

MariaDB computes many expressions as `DECIMAL`: a number with a point
(`1.5`), `SUM` and `AVG` also over an integer column. They come as text;
`CAST(... AS SIGNED)` or `CAST(... AS DOUBLE)` in SQL gives a number. A
`BIT` column becomes a number with `CAST(bt AS SIGNED)` (`bt + 0` is
`BIGINT UNSIGNED` for longer columns, so text again). Unsigned system
variables such as `@@in_transaction` are `BIGINT UNSIGNED` too, so text.

`cur:getcoltypes()` returns names of the driver with the length of the
column, e.g. `"number(11)"`, `"decimal(12)"`, `"string(80)"`,
`"binary(65535)"`, `"datetime(26)"`, `"bit(9)"`, `"geometry(4294967295)"`.
The length is that of the server in bytes, four per character of a
`utf8mb4` column. MariaDB sends `ENUM` and `SET` as strings, and `BINARY`
and `VARBINARY` are `"string"` too (only `BLOB` is `"binary"`); their values
are bytes all the same.

### Parameters

Placeholders are `?`, bound by position; a table of parameters with names
raises an error. Every `?` is a parameter of its own. The rules for calling
`execute` are in the
@{02-prepared-statements.md|topic on prepared statements}.

The driver binds each value with a type of the binary protocol, and the
server converts it to the type the statement needs at its place, e.g. to
the type of the column of an `INSERT`:

<table>
<tr><th>Type</th><th>Bound as</th></tr>
<tr><td><code>T.int</code>, an integer</td><td><code>BIGINT</code></td></tr>
<tr><td><code>T.number</code>, a float</td><td><code>DOUBLE</code></td></tr>
<tr><td><code>T.string</code>, a string</td><td>text with its full length; a zero byte is kept</td></tr>
<tr><td><code>T.boolean</code>, a boolean</td><td>the integer 1 or 0 (<code>TINYINT</code>)</td></tr>
<tr><td><code>T.date</code></td><td><code>DATE</code>, with a time of day <code>DATETIME</code>, after the driver has checked its form and the calendar</td></tr>
<tr><td><code>T.time</code></td><td><code>TIME</code>, checked; more than six digits of a second are cut</td></tr>
<tr><td><code>T.timestamp</code></td><td><code>DATETIME</code>, checked; more than six digits of a second are cut</td></tr>
<tr><td><code>T.binary</code></td><td><code>BLOB</code>, the bytes unchanged</td></tr>
<tr><td><code>T.null</code></td><td>NULL; the type in <code>{T.null, type}</code> is not needed</td></tr>
</table>

What follows from this, in the strict mode of the server (the default of
MariaDB):

- **The server converts as for a literal of SQL.** A string goes into a
  column of any type it can be read as: `"42"` into an `INT`, `"12.5"` into
  a `DECIMAL`, `"2026-11-17"` into a `DATE`. An integer goes into a text
  column as its digits, a boolean as `1` or `0`.
- **A value that does not fit gives an error of the server**: `"12abc"` into
  an `INT`, 300 into a `TINYINT`, six characters into a `VARCHAR(5)`, 256
  into a `BIT(8)`, a string that is not UTF-8 into a text column. A float
  into an `INT` is rounded (2.5 gives 2), and a float into a `DECIMAL` is
  rounded to its scale with a note (`0.125` into `DECIMAL(10,2)` is
  `0.13`).
- **Dates and times:** `T.date` with a time of day into a `DATE` column
  keeps the day, and `T.time` into a `DATETIME` column gets the current
  date of the server. The driver checks the fixed forms of LuaSQL, so
  `{"2026-11-6", T.date}` gives `nil` and a message, while the server takes
  the plain string `"2026-11-6"` for a `DATE`. A `TIME` outside the hours
  0 to 23 (MySQL allows `-838:59:59` to `838:59:59`) and the dates of MySQL
  with zeros (`0000-00-00`) are not in these forms: bind them as plain
  strings.
- **`''` is not NULL**: it is stored as an empty string, and an empty
  `T.binary` as an empty value.
- **`FLOAT` and `DOUBLE` hold no NaN and no infinity**: such a value gives
  `Out of range value for column`.
- **`VARCHAR(n)` counts characters**, not bytes; a `JSON` column keeps the
  text as written, also with a key twice.
- **A placeholder stands for a value**, also in `LIMIT`; as the name of a
  table or a column the prepare fails. `SELECT ?` returns the value with the
  type it was bound as: an integer, a float, a string, and a boolean as the
  integer 1 or 0. `SELECT ? + ?` adds integers as integers, and two strings
  as floats (`"1" + "2"` is 3.0).
- **One statement per prepare.** Several statements give a syntax error,
  `""` gives an error (`Query was empty`), a comment only can be prepared.
  DDL, `SET`, `BEGIN`, `COMMIT`, `CALL`, `SHOW` and compound statements can
  be prepared.
- **`conn:execute` with parameters** prepares the statement, executes it and
  closes it at each call, so it takes one statement. A single `nil` or an
  empty table counts as parameters. Without parameters it runs through the
  text protocol and takes several statements with `CLIENT_MULTI_STATEMENTS`.
- **Long values** are sent with the execute, not in pieces
  (`mysql_stmt_send_long_data`): a statement with its values must fit into
  `max_allowed_packet` of the server (16 MB by default). A larger value gives
  `nil` and `Got a packet bigger than 'max_allowed_packet' bytes`, and the
  server ends the connection. A string or binary value over 4 GB − 1 gives
  `nil` and `LuaSQL: value too large to bind` before anything is sent.
- **Prepared statements on the server**: a statement closed by the garbage
  collector, or the statement of `conn:execute` with parameters whose cursor
  was collected, is closed on the server with the next call of its
  connection; the end of the connection closes them all.

## Transactions

- A new connection is in **autocommit** mode: every statement is committed
  when it ends.
- `conn:setautocommit(false)`: the next statement begins a transaction,
  `conn:commit()` and `conn:rollback()` end it. `conn:prepare` begins none.
  `conn:setautocommit(true)` rolls back an open transaction first (the
  server would commit it).
- **An ordinary error rolls back the statement only**: the transaction
  stays open, and `conn:commit()` stores the work before and after it.
- **Some errors end the whole transaction**: InnoDB rolls it back on a
  deadlock (1213), a write conflict (1020, `Record has changed since last
  read`), a full lock table (1206), and a lock wait timeout (1205) only with
  `innodb_rollback_on_timeout`. The next statement silently begins a new
  transaction. After such an error the driver asks the server whether a
  transaction is still open; if not, `conn:commit()` rolls back the work
  done since and returns `false` and `LuaSQL: transaction was rolled back by
  an earlier error, COMMIT rolled back the work done since that error`.
  `conn:rollback()` and `conn:setautocommit(true)` end this state. This
  holds for statements, prepared statements and later results of a
  `CALL`. Since the driver asks the server, `conn:getlastautoid()` then
  returns 0.
- **Not detected**: a transaction ended by SQL (`COMMIT`, `ROLLBACK`, also in
  a procedure); with autocommit off use `conn:commit()` and
  `conn:rollback()`. And a failing DDL: DDL commits the open transaction
  before it runs, also when it fails after the parser, so the work before it
  is stored and `conn:commit()` after it returns `true`.
- **Cursors stay readable** after `commit` and `rollback`: their result is in
  the memory of the client.
- Prepared statements stay valid over commits and rollbacks.
- `conn:close()`, the garbage collector and a to-be-closed variable end the
  connection; the server rolls back its open transaction.

## Several Results

A statement can give several results: several statements in one
`conn:execute` with `CLIENT_MULTI_STATEMENTS`, and every `CALL`, which gives
a result for each result set of the procedure and a status result at the
end.

```lua
local cur = assert(conn:execute("CALL report()"))
print(cur:fetch())             -- the first result set
if cur:nextresult() then       -- before a fetch of the first one returns nil
   print(cur:fetch())          -- the second
end
cur:close()
```

- `cur:nextresult()` moves the cursor to the next result; it returns `false`,
  `0` and `""` for a result without rows, such as the status result of a
  `CALL`, `false`, the number and the message for an error, and `false` and
  `-1` when there are no more. Call it before the `fetch` that returns
  `nil`: that one closes the cursor. `conn:get_result()` returns the further
  results of `conn:execute` as well, after the cursor is closed.
- **Results that were not read are read and dropped by the next call that
  goes to the server** (`execute`, `prepare`, `stmt:execute`, `stmt:close`,
  `send_query`, `commit`, `rollback`, `setautocommit`, `ping`): the client
  library refuses every other command until they are read. If one of them is
  an error, that call returns it, with the message `LuaSQL: a later result of
  the previous statement failed, call not executed: ` followed by the
  message of the server, and does nothing else. `ping` and `stmt:close` keep
  it for the next call, `conn:close` does not report it. The server runs no
  statement after an error.
- **A prepared `CALL`** gives its results in the same way through the cursor
  of `stmt:execute`; `conn:get_result()` does not read them. The values of
  `OUT` and `INOUT` parameters come as one more result set before the status
  result. If another call goes to the server while the cursor of such a
  statement is open, the driver copies the rows of its result into the
  cursor first; the cursor reads on from the copy, and the statement is free
  for the next execute.

## Asynchronous Queries

`send_query`, `poll`, `get_result` and `getfd` are there, but they are not
asynchronous: Connector/C is used in its blocking mode.

- `conn:send_query(sql)` runs the query and waits for its first result; it
  returns `0` and `0`, or `nil` and a message if the query fails.
- `conn:poll()` returns `false` and `0`: the query is never busy.
- `conn:get_result()` returns the results one by one: a cursor, the number
  of rows changed, or `nil` and a message for an error, and `nil` without a
  message after the last one.
- **Until `get_result` has returned `nil`, the connection can do nothing
  else**: `execute`, `prepare`, `stmt:execute`, `send_query` and `ping`
  raise an error, `commit`, `rollback`, `setautocommit` and `stmt:close` return
  `false` and a message, as with PostgreSQL.

## Large Results

The driver reads the whole result of a query at the execute and keeps it in
the memory of the client until the cursor is closed; `fetch` then costs no
call to the server. A prepared statement keeps its result in buffers as long
as the longest value of each column. For results too large for memory, read
them in parts with `LIMIT` and a key.

## Threads

Connector/C is thread-safe; the driver initializes it once for the whole
process and never ends it. Several Lua states in different threads, e.g.
the lanes of Lua Lanes, can use the driver at the same time, each with its
own environment and connections. Objects of the driver cannot be passed
between threads.

## Measured Times

Prepared statements save a little time, and reading a large result through
the binary protocol saves more, since the client converts no text to
numbers. `conn:execute` with parameters costs a second round trip, for the
prepare, at each call: for a statement that runs often, prepare it once.
Measured on one machine (localhost, MariaDB 12.3.4, Connector/C 3.4.11, µs
per call):

<table>
<tr><th>Statement</th><th>autocommit</th><th><code>conn:execute</code>, text</th><th>prepared</th><th><code>conn:execute(sql, arg)</code></th></tr>
<tr><td><code>SELECT 1</code></td><td>on</td><td>111.5</td><td>106.5</td><td></td></tr>
<tr><td><code>SELECT ?</code>, one parameter (text: <code>SELECT 42</code>)</td><td>on</td><td>112</td><td>107.5</td><td>248</td></tr>
<tr><td><code>INSERT</code>, one parameter</td><td>on</td><td>249.5</td><td>248</td><td>409</td></tr>
<tr><td><code>SELECT ?</code>, one parameter</td><td>off</td><td>112</td><td>107.5</td><td>247</td></tr>
<tr><td><code>INSERT</code>, one parameter</td><td>off</td><td>124</td><td>119</td><td>267</td></tr>
<tr><td>1000 rows of 10 columns</td><td>on</td><td>3400</td><td>2650</td><td></td></tr>
</table>

Most of the time is the round trip to the server; an `INSERT` with
autocommit on also waits for the commit to be written.

## Behavior Worth Knowing

These come from MariaDB and Connector/C, not from the driver, and are kept
as they are:

- **The number of rows changed**: an `UPDATE` counts the rows it changed,
  not those it matched: setting a column to its own value counts 0 (with
  `CLIENT_FOUND_ROWS` it counts the matched rows). Statements that change
  no rows, e.g. `CREATE`, return 0, and so does an SQL text with only a
  comment; an empty text gives an error (`Query was empty`).
- **A connection lost** gives `nil` and the message of Connector/C, e.g.
  `Lost connection to server during query`; `conn:ping()` returns `false`.
  There is no automatic reconnect.
- **Messages of the server** are in the language of `lc_messages` of the
  server.
- **A prepared statement whose table changes** so that its result has
  another number of columns (e.g. a column added to the table of
  `SELECT *`) gives `nil` and a message of Connector/C at its execute
  (`The number of parameters in bound buffers differs from number of
  columns in resultset`): prepare it again. The driver drops the rows the
  server sent, so the connection stays usable.
- **A result that fails while it is read**, e.g. with an error of the
  server in a later row (`Subquery returns more than 1 row` in row 5),
  gives `nil` and the message of the server at the execute (or `false`,
  the number and the message from `cur:nextresult()`), since the driver
  reads the whole result there. Connector/C 3.4.11 then leaves the
  statement waiting for its result, and while it waits it refuses to close
  any other statement of the connection (MariaDB JIRA
  [ODBC-530](https://jira.mariadb.org/browse/ODBC-530), whose core is in
  Connector/C). The driver therefore resets the failed statement to its
  state after the prepare (`mysql_stmt_reset`, one round trip, only after
  such an error): it can run again, and the other statements close as
  usual.

## Differences from lunarmodules/luasql

Where `luasql.mysql` behaves differently from the same driver of LuaSQL of
lunarmodules (branch `master`), it is listed here; changes that alter the
behavior of existing code without an error message come first. The differences
common to all drivers, among them the handling of errors, are in the
@{01-introduction.md|introduction}.

### Changes without an error message

- **Values are read by their type**: the integer types `TINYINT` to `BIGINT`
  and `YEAR` as integers, `FLOAT` and `DOUBLE` as floats; LuaSQL returns every
  value as text (`"42"`). `BIGINT UNSIGNED` (it can be larger than a Lua
  integer), `DECIMAL`, `BIT`, dates, times and the other types stay text or
  bytes, so a number with a point in SQL (`1.5`) and `SUM` or `AVG` over an
  integer column, which MariaDB computes as `DECIMAL`, are still strings;
  `CAST(... AS SIGNED)` or `CAST(... AS DOUBLE)` in SQL gives a number.
  `TINYINT(1)` (`BOOLEAN` in MariaDB) is an integer, not a boolean.
- **`conn:setautocommit(true)` rolls back an open transaction**; with LuaSQL
  the server commits it.
- **`conn:commit()` returns `false` and a message when an error has ended the
  transaction**: InnoDB rolls back the whole transaction on a deadlock (1213),
  a write conflict (1020, `Record has changed since last read`), a full lock
  table (1206), and a lock wait timeout (1205) only with
  `innodb_rollback_on_timeout`; the next statement silently begins a new
  transaction. The driver rolls back the work done since then too. LuaSQL
  returns `true`, while the changes before the error are lost. Not detected: a
  transaction ended by SQL (with autocommit off use `conn:commit()` and
  `conn:rollback()`), and a failing DDL, which commits the open transaction
  before it runs.
- **`luasql._CLIENTVERSION` is the version of MariaDB Connector/C loaded**
  (e.g. `"3.4.11"`); LuaSQL gives the MariaDB version the client is compatible
  with (`"10.8.8"`).
- **The number of rows `conn:get_result()` returns is an integer** (`1`);
  LuaSQL returns a float (`1.0`).

### Other changes

- **`conn:close()` with open cursors or statements and `env:close()` with open
  connections** return `false` and a message, and a to-be-closed connection or
  environment with open objects stays open, as with `close`; LuaSQL closes
  them all the same. `conn:close()` with an open transaction leaves it to the
  server, which rolls it back, as in LuaSQL.
- **A closed object raises an error that starts with `LuaSQL:`** (e.g.
  `LuaSQL: cursor is closed`); LuaSQL raises it as `bad argument #1 to ...`.
- **The client library is initialized once and never ended**; LuaSQL ends it
  with `env:close()` and when an environment is collected.
- **`cur:getcoltypes()`** gives `"decimal"`, `"bit"` and `"geometry"` for
  these types (LuaSQL: `"undefined"`), `"string"` for `TEXT` columns (LuaSQL:
  `"binary"`, as for `BLOB`), and the length of `JSON` and `GEOMETRY` columns
  without a sign (LuaSQL on Windows: `-1`).
- **The message of a failed connect is complete**; LuaSQL cuts it to 99
  characters.
- **`cur:seek()` with a negative row number** raises an error; LuaSQL moves
  past the last row.
- **`conn:ping()` returns `false` for a connection lost during a call too**
  (LuaSQL raises an error then).
- **`conn:execute(sql, ...)` binds further arguments as parameters**; LuaSQL
  ignores them. With parameters, also a single `nil` or an empty table, the
  driver prepares the statement, executes it and closes it again, so the text
  holds one statement.

#### Transactions

- **A failure of the server**: `commit`, `rollback` and `setautocommit`
  return `false` and a message; LuaSQL: `commit` and `rollback` return
  `false` without a message, `setautocommit` ignores the failure. If
  `setautocommit(true)` cannot roll back, autocommit stays off.
- **A lost connection**: `conn:rollback()` and `conn:setautocommit(true)`
  return `true` (the server rolls back the transaction of a lost
  connection), `conn:commit()` returns `false` and a message.

#### Several Results

These are the results of statements with `CLIENT_MULTI_STATEMENTS` and the
extra status result of every `CALL`.

- **Results that were not read** are read and dropped before the next call
  that goes to the server (`execute`, `prepare`, `stmt:execute`,
  `stmt:close`, `send_query`, `commit`, `rollback`, `setautocommit`,
  `ping`); with LuaSQL that call and every later one fail with
  `Commands out of sync`, so a connection is unusable after a `CALL`.
- **An error in one of these results** is returned by that call (`nil` or
  `false` and the message "LuaSQL: a later result of the previous statement
  failed, call not executed: " followed by the message of the server), and
  the call does nothing else; `ping` and `stmt:close` pass it on to the next
  call. `conn:close` does not report it.
- **`cur:nextresult()` returns `false`, the error number and the message of
  the server**; LuaSQL returns `false`, `1` and `"Unknown"`. The cursor takes
  the columns of the new result (LuaSQL keeps those of the first).
- **`cur:nextresult()` and `cur:hasnextresult()` only see the results of the
  statement the cursor comes from**: after another statement on the
  connection they return `false` and `-1`, and `false`; LuaSQL hands out the
  results of the newer statement.

#### Asynchronous Queries

- **`send_query`, `poll`, `get_result` and `getfd` are not asynchronous**, as
  with LuaSQL, which never compiles in the non-blocking API of MariaDB
  Connector/C: `send_query` waits for the query; `poll` returns `false` and
  `0`.
- **`send_query` returns `nil` and a message if the query fails**; LuaSQL
  returns `0` and `1`, and the message comes from `get_result`.
- **Results of `send_query` not read yet**: until `get_result` has returned
  `nil`, `execute` and `send_query` raise an error, and `commit`, `rollback`
  and `setautocommit` return `false` and a message, as with postgres; with
  LuaSQL they fail with `Commands out of sync`.
- **`getfd`** returns the socket of `mysql_get_socket` on all systems,
  without cutting it to 32 bits.

### Additions

Beyond what the fork adds to all drivers (see the
@{01-introduction.md|introduction}):

- values of the same type through the text and the binary protocol;
- TLS by default, as MariaDB Connector/C 3.4 does it: a connection is
  encrypted and the certificate of the server is verified;
- the client flags of the table below as fields of the module, for the last
  argument of `env:connect`.

<table>
<tr><th>Flag</th><th>Meaning</th></tr>
<tr><td><code>CLIENT_SSL_DISABLE</code></td><td>No TLS: the connection is not encrypted. It uses the bit of <code>CLIENT_SSL</code> of Connector/C with the opposite meaning, and wins over <code>CLIENT_SSL_VERIFY_SERVER_CERT_DISABLE</code>.</td></tr>
<tr><td><code>CLIENT_SSL_VERIFY_SERVER_CERT_DISABLE</code></td><td>TLS without verifying the certificate of the server: the connection is encrypted, but the client does not check whom it talks to. It uses the bit of <code>CLIENT_SSL_VERIFY_SERVER_CERT</code> of Connector/C with the opposite meaning.</td></tr>
<tr><td><code>CLIENT_FOUND_ROWS</code></td><td>An <code>UPDATE</code> returns the number of rows it matched instead of those it changed.</td></tr>
<tr><td><code>CLIENT_COMPRESS</code></td><td>The client and the server compress what they send, if the server allows it: less data on a slow network, more work on both sides.</td></tr>
<tr><td><code>CLIENT_IGNORE_SPACE</code></td><td>Spaces are allowed between the name of a function and its <code>(</code>; the names of all functions become reserved words.</td></tr>
<tr><td><code>CLIENT_INTERACTIVE</code></td><td>The server closes an idle connection after <code>interactive_timeout</code> seconds instead of <code>wait_timeout</code> seconds.</td></tr>
<tr><td><code>CLIENT_MULTI_STATEMENTS</code></td><td>Several statements, separated by <code>;</code>, in one <code>conn:execute</code> or <code>conn:send_query</code> without parameters (see Several Results).</td></tr>
<tr><td><code>CLIENT_MULTI_RESULTS</code></td><td>Several results of one statement, e.g. of a <code>CALL</code>. Connector/C always sets it, so the flag changes nothing.</td></tr>
</table>

Several flags are combined with the bitwise or `|` of Lua:

```lua
local conn = assert(env:connect("luatest", "luatest",
                                os.getenv("MYSQL_TEST_PASSWORD"),
                                "localhost", 3306, nil,
                                driver.CLIENT_MULTI_STATEMENTS |
                                driver.CLIENT_FOUND_ROWS))
```

`+` gives the same as long as no flag appears twice; `|` is safe also then.

### Fixes

Among others, these faults of LuaSQL are fixed:

- `env:close()` and a collected environment ended the client library, after
  which the connections of other environments crashed the process;
- `fetch` after `nextresult` crashed when a statement without a result set
  came in between;
- `conn:ping()` passed the message of the client library to `luaL_error` as
  a format string;
- the message of a failed connect was cut to 99 characters without a
  terminating zero, so a long message could carry bytes beyond it.
