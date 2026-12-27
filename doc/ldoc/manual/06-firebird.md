# Firebird

The driver `luasql.firebird` connects to Firebird databases through the
client library of Firebird. It has been tested with Firebird 5.0.4
(SuperServer) on Windows and the client of Firebird 5.0.5, built into the
driver.

## Setup

A build may link the Firebird client statically into the driver, as
`CMakeLists.txt` does; then no `fbclient.dll` is needed. This client has no
embedded engine, so a connection always goes to a Firebird server, also on
the same machine (`localhost`).

## Connecting

```lua
local driver = require "luasql.firebird"
local env  = assert(driver.firebird())
local conn = assert(env:connect("localhost/3050:C:/data/test.fdb", "LUATEST",
                                os.getenv("FIREBIRD_TEST_PASSWORD")))
```

The first argument names the database in a form the client accepts:

<table>
<tr><th>Form</th><th>Example</th></tr>
<tr><td>host and path</td><td><code>"localhost:C:/data/test.fdb"</code>, <code>"dbhost:/srv/data/test.fdb"</code> (port 3050)</td></tr>
<tr><td>host, port and path</td><td><code>"dbhost/3051:/srv/data/test.fdb"</code></td></tr>
<tr><td>host and alias</td><td><code>"dbhost:test"</code>, with the alias in <code>databases.conf</code> of the server</td></tr>
<tr><td>URL form</td><td><code>"inet://dbhost:3050/test"</code></td></tr>
</table>

The name of the database, the user name and the password are read as UTF-8.
Keep passwords out of the source code, e.g. in an environment variable. A new
connection has autocommit on, and its statements use the SQL dialect of
the database (normally 3).

## Character Set

The character set of the connection is always UTF8. The server converts the
text of every character set to and from UTF-8, so all text arrives as UTF-8.

- A `CHAR(n)` value has n characters, filled up with spaces.
- A `VARCHAR` in UTF8 holds at most 8191 characters: Firebird limits it to
  32765 bytes and counts 4 bytes per character.
- Text sent to the server must be valid UTF-8; other bytes give
  `Malformed string`. Binary data goes into columns of the character set
  `OCTETS` or into a `BLOB`, bound as `T.binary` (see Parameters).
- Columns of the character set `OCTETS` and `BLOB` columns without a
  character set give their bytes unchanged.

## Data Types

`cur:fetch()` returns a value by the type of its column:

<table>
<tr><th>Firebird type</th><th>Lua value</th></tr>
<tr><td><code>SMALLINT</code>, <code>INTEGER</code>, <code>BIGINT</code></td><td>integer</td></tr>
<tr><td><code>NUMERIC</code>, <code>DECIMAL</code> with a scale</td><td>exact text, e.g. <code>"12.30"</code>; with a scale of 0 an integer</td></tr>
<tr><td><code>FLOAT</code>, <code>DOUBLE PRECISION</code></td><td>float</td></tr>
<tr><td><code>CHAR</code>, <code>VARCHAR</code></td><td>string, UTF-8</td></tr>
<tr><td><code>BLOB</code></td><td>string of any length; text in UTF-8 for <code>SUB_TYPE TEXT</code></td></tr>
<tr><td><code>BOOLEAN</code></td><td><code>true</code> or <code>false</code></td></tr>
<tr><td><code>DATE</code></td><td><code>"YYYY-MM-DD"</code></td></tr>
<tr><td><code>TIME</code></td><td><code>"HH:MM:SS.ffff"</code>, with four digits of a second</td></tr>
<tr><td><code>TIMESTAMP</code></td><td><code>"YYYY-MM-DD HH:MM:SS.ffff"</code></td></tr>
<tr><td><code>INT128</code>, <code>DECFLOAT</code>, the types <code>WITH TIME ZONE</code></td><td>text written by the server</td></tr>
<tr><td><code>ARRAY</code></td><td><code>nil</code> where it is NULL; a value gives <code>nil</code> and a message (not supported)</td></tr>
<tr><td>any type, NULL</td><td><code>nil</code></td></tr>
</table>

### Parameters

The only placeholder of Firebird is `?`, bound by position. A table of
parameters with names raises an error. The rules for calling `execute` are
in the @{02-prepared-statements.md|topic on prepared statements}.

The driver binds every value in a type of its own and leaves it to the
server to convert it to the type of the parameter, as it converts a literal
in SQL:

<table>
<tr><th>Type</th><th>Bound as</th></tr>
<tr><td><code>T.int</code>, an integer</td><td><code>BIGINT</code>; out of the range of the column it gives an error</td></tr>
<tr><td><code>T.number</code>, a float</td><td><code>DOUBLE PRECISION</code></td></tr>
<tr><td><code>T.string</code>, a string</td><td>text in UTF8; over 32767 bytes a temporary <code>BLOB SUB_TYPE TEXT</code></td></tr>
<tr><td><code>T.boolean</code>, a boolean</td><td><code>BOOLEAN</code></td></tr>
<tr><td><code>T.date</code></td><td><code>DATE</code>, or <code>TIMESTAMP</code> with a time</td></tr>
<tr><td><code>T.time</code></td><td><code>TIME</code>; four digits of the fraction are kept, more are cut off</td></tr>
<tr><td><code>T.timestamp</code></td><td><code>TIMESTAMP</code>, the fraction as for <code>T.time</code></td></tr>
<tr><td><code>T.binary</code></td><td>bytes in the character set <code>OCTETS</code>; over 32767 bytes a temporary <code>BLOB</code></td></tr>
<tr><td><code>T.null</code></td><td>NULL, for a parameter of any type</td></tr>
</table>

What follows from the conversion by the server:

- **The server must know the type of each parameter** from its place in the
  statement. `SELECT ? FROM rdb$database`, `SELECT ? || ?` and an
  expression in the select list such as `1 / (id - ?)` fail at the prepare
  (`Data type unknown`); `CAST(? AS INTEGER)` works there, and so do
  `WHERE id = ?`, `VALUES (?)` and `? IS NULL`.
- **A string goes into a parameter of any type** the server can convert it
  to: `"12.34"` into a `NUMERIC`, `"true"` into a `BOOLEAN`, a date in any
  form the server knows into a `DATE`, also `"15.11.2026"` or `"today"`. An
  invalid date as a plain string gives the error of the server; as `T.date`
  the driver checks it first.
- **A boolean goes only into a `BOOLEAN` and into text** (`"TRUE"`); into an
  `INTEGER` it gives an error.
- **A float into an `INTEGER` or a `NUMERIC` is rounded**: 2.5 becomes 3,
  12.345 becomes 12.35 in a `NUMERIC(10,2)`. Bind exact values as integers
  or as strings.
- **NaN and infinity** of a float go into a `DOUBLE PRECISION` column.
- **`''` is not NULL**: it is stored as an empty string.
- **Binary data in a UTF8 column** gives `Malformed string`; `T.binary` is
  for `OCTETS` and `BLOB` columns. Text longer than a column gives
  `string right truncation`; the length of a `VARCHAR(n)` counts
  characters, not bytes.
- **`T.time` into a `TIMESTAMP`** gets the current date of the server
  (`CURRENT_DATE`); into a text column it is written with four digits of
  a second, e.g. `13:45:30.0000`.
- **A value over 32767 bytes** goes into a temporary `BLOB`, written in the
  transaction of the execute. A `BLOB` column takes it of any size, a
  `VARCHAR` up to its length.

## Transactions

- A new connection has **autocommit on**: every statement runs in a
  transaction of its own, committed when the statement ends; for a query
  when its cursor is closed, after its last row or by `cur:close()`.
  Between statements no transaction is open, so each statement sees what
  other connections have committed.
- `conn:setautocommit(false)` starts working with one transaction of the
  connection (`SNAPSHOT`, read and write). The first statement starts it,
  `conn:commit()` and `conn:rollback()` end it.
- While cursors of that transaction are open, `commit` and `rollback` only
  retain it: the changes are committed (or undone), the cursors stay
  readable, and the snapshot stays. The transaction ends with its last
  cursor, unless a statement or a fetch runs in it before; then it stays
  the transaction of the connection.
- `conn:setautocommit(true)` rolls back the transaction of the connection.
  A transaction with open cursors ends with its last cursor, committed.
- `conn:close()`, the garbage collector and a to-be-closed variable roll
  back the transaction of the connection.
- **Locks are waited for without a limit** by default, in both modes; the
  option `locktimeout` changes this (see Lock Timeout below). With
  `SNAPSHOT`, a transaction that waited for a row lock cannot change or lock
  the row once the holder has committed: it gets `update conflicts with
  concurrent update` and must roll back; it goes on only if the holder rolls
  back.
- **A cursor left to the garbage collector keeps its transaction** until it
  is collected, and with autocommit on its changes (e.g. of
  `UPDATE ... RETURNING`) are committed only then. Close cursors, or read
  them to their end.
- A prepared statement stays valid over commits and rollbacks. With
  autocommit on, `conn:prepare` uses a short transaction of its own; with
  autocommit off the transaction of the connection, which it starts if
  there is none.
- `COMMIT`, `ROLLBACK` and `SET TRANSACTION` by SQL are refused:
  `LuaSQL: unsupported SQL statement (use conn:commit, conn:rollback and
  conn:setautocommit)`. `SAVEPOINT`, `RELEASE SAVEPOINT`,
  `ROLLBACK TO SAVEPOINT` and the locks of `SELECT ... WITH LOCK` are
  accepted; they make sense with autocommit off, since with autocommit on a
  transaction ends with its statement or cursor.
- **Autocommit costs time**: a statement needs a start and a commit of its
  transaction in addition. Measured on one machine (see Measured Times), a
  short prepared query took about four times as long with autocommit on.
  Many statements in a row are faster with autocommit off and one commit at
  the end.

### Lock Timeout

The option `locktimeout` sets how long a statement waits for a row that
another transaction has locked, in milliseconds: `-1`, the default, waits
without a limit, `0` does not wait (`NOWAIT`), a value from 1 to 32767000
waits that long. `conn:getoption("locktimeout")` returns the value as set.
`SET TRANSACTION` by SQL is refused, so this option is the way to limit the
wait.

```lua
conn:setoption("locktimeout", 5000)          -- wait up to 5 s
print(conn:getoption("locktimeout"))         --> 5000
conn:setoption("locktimeout", 0)             -- report a lock at once
```

- **Whole seconds:** Firebird counts the lock timeout in seconds, from 1 to
  32767, so the driver rounds up: 1 to 999 ms wait one second, 1500 ms two
  seconds. `getoption` returns the value as set, not rounded.
- **From the next transaction:** the option is part of the parameters with
  which the driver starts a transaction (TPB), so it applies to the next
  transaction: with autocommit on from the next statement and the next
  `conn:prepare`, with autocommit off after the next `conn:commit()` or
  `conn:rollback()`. A transaction that a commit or rollback only retained,
  because cursors of it are open, keeps its old value until its last cursor
  ends.
- **The same error as a conflict:** when the wait ends without the lock, or
  at once with `0`, the statement returns `nil` and the message of Firebird,
  with `SNAPSHOT` the same as for an update conflict (`deadlock`,
  `update conflicts with concurrent update`, SQLSTATE 40001). A program
  cannot tell a lock timeout from an update conflict by the message.

## Reading Rows

The first row of a query is read at the execute. An error in it, e.g. a
division by zero or an overflow, is the result of `conn:execute` or
`stmt:execute`, not of the first `fetch`; a lock of `WITH LOCK` is taken at
the execute as well. The client sends the open of a query only with the
next call on the statement; the driver makes that call at the execute, so
that an error of the open is an error of the execute. Errors in later rows
come from `fetch`.

## Measured Times

Prepared statements save time. Measured on one machine (localhost, Firebird
5.0.4, client 5.0.5) with a short query, a prepared statement took about
160 µs per execute in one transaction and about 640 µs with autocommit on;
`conn:execute` with autocommit on, which prepares at each call, about
790 µs.

## Behavior Worth Knowing

These come from Firebird and its client, not from the driver, and are kept
as they are:

- **The client reads rows ahead.** After a lost connection, `fetch` still
  returns the rows the client has already read, then `nil` and a message.
  `conn:rollback()` and `conn:close()` return `true` then: the client takes
  a lost transaction as rolled back.
- **`INSERT ... RETURNING` and `EXECUTE PROCEDURE`** with output give one
  row, which the client returns with the execute: the result is a cursor
  with that row, and with autocommit on the statement is committed at the
  execute. `UPDATE ... RETURNING` and `DELETE ... RETURNING` are queries in
  Firebird 5: they change all their rows also if the cursor is closed
  early, and with autocommit on the changes are committed with the cursor.
- **`EXECUTE BLOCK` with `SUSPEND`** is a query that runs while it is read:
  each `fetch` runs the block up to its next `SUSPEND`. Without `SUSPEND` it
  gives no row.
- **The number of rows changed**: statements that change no rows, e.g.
  `CREATE`, return 0.

## Differences from lunarmodules/luasql

Where `luasql.firebird` behaves differently from the same driver of LuaSQL of
lunarmodules (branch `master`), it is listed here; changes that alter the
behavior of existing code without an error message come first. The differences
common to all drivers, among them the handling of errors, are in the
@{01-introduction.md|introduction}.

### Changes without an error message

- **A new connection has autocommit on**, as with the other drivers; LuaSQL
  starts with autocommit off, where nothing is stored without `conn:commit()`.
- **With autocommit on every statement runs in a transaction of its own** and
  sees what other connections have committed; the transaction of a query ends
  when its cursor is closed. With autocommit off the transaction starts with
  the first statement, and `conn:commit()` and `conn:rollback()` end it; while
  cursors of it are open they only retain it, so that the cursors stay
  readable. LuaSQL keeps one transaction for the whole life of a connection
  (it only retains it at a commit or rollback), so a connection never sees
  what others commit after it has connected. A statement costs a start and a
  commit more than before (see Transactions); with autocommit off nothing
  changes.
- **`conn:setautocommit(true)` rolls back pending work**; LuaSQL leaves it
  pending, and the next statement that changes data commits it.
- **Text is always UTF-8.** The character set of the connection is UTF8: the
  server converts the text of all character sets to and from it, and the name
  of the database, the user name and the password are read as UTF-8. LuaSQL
  uses the character set NONE: text comes and goes as the bytes that are
  stored.
- **A `CHAR(n)` value has n characters**; LuaSQL returns the bytes the client
  gives, which are n * 4 bytes for a column in UTF8, filled up with spaces.
- **Dates and times are text in ISO form**, times with four digits of a
  second, as Firebird writes them itself (`2026-11-14`, `12:34:56.0000`,
  `2026-11-14 12:34:56.0000`); LuaSQL writes them in the form of the locale of
  the C library (`%x`, `%X`), without the fraction of a second.
- **`NUMERIC` and `DECIMAL` with a scale are exact text** (`"12.30"`); LuaSQL
  returns the integer without its scale (`1230`). With a scale of 0 they are
  integers as before.
- **The number of rows a statement has changed is an integer** (`1`); LuaSQL
  returns a float (`1.0`).
- **The driver does not set the size of the page cache** (LuaSQL asks for 90
  pages with every connection, which a server in the mode Classic or
  SuperClassic follows): the configuration of the server decides.

### Other changes

- **A closed object raises an error that starts with `LuaSQL:`** (e.g.
  `LuaSQL: connection is closed`); LuaSQL raises it as
  `bad argument #1 to ...`, and `cur:fetch()` on a closed cursor returns no
  value. After the last row `fetch` returns `nil` and closes the cursor;
  LuaSQL returns no value (the same for `local row = cur:fetch()`).
- **`conn:close()` with open cursors** returns `false` and a message; LuaSQL
  returns `nil` and a message. A to-be-closed connection or environment with
  open objects stays open, as with `close`; LuaSQL closes them all the same,
  and the cursors of such a connection are left on a closed connection.
- **An error while reading a `BLOB`** returns `nil` and a message (see
  Fixes).
- **A column of type `ARRAY`** is `nil` where it is NULL; a value returns
  `nil` and a message (not supported). LuaSQL gives the client no valid
  buffer for such a column (see Fixes).
- **`BOOLEAN` is read as a boolean**, and `INT128`, `DECFLOAT` and the types
  `WITH TIME ZONE` as text written by the server; LuaSQL gives the client no
  valid buffer for them (see Fixes).
- **`cur:getcoltypes()`** names `NUMERIC` and `DECIMAL` with a scale
  `"string"`, `BOOLEAN` `"boolean"`, and `INT128`, `DECFLOAT` and the types
  `WITH TIME ZONE` `"string"`; LuaSQL names them `"integer"`, `"unknown"`
  and `"unknown"`.
- **`INSERT ... RETURNING` and `EXECUTE PROCEDURE` with output** return a
  cursor with their one row; with LuaSQL and a current client the `fetch` of
  that cursor fails (`Cursor is not open`).
- **`SAVEPOINT`, `RELEASE SAVEPOINT`, `ROLLBACK TO SAVEPOINT` and
  `SELECT ... FOR UPDATE` or `WITH LOCK`** are accepted; LuaSQL returns
  `unsupported SQL statement`. `COMMIT`, `ROLLBACK` and `SET TRANSACTION` by
  SQL are still refused: the driver holds the transactions.
- **Statements use the SQL dialect of the database**, and
  `conn:execute(sql, ...)` binds further arguments as parameters: a program
  that passes the dialect as third argument, as in LuaSQL, gets `nil` and
  `LuaSQL: statement has 0 parameters, 1 given`.
- **The first row of a query is read by the execute**: an error in it (e.g. a
  division by zero) is the result of `conn:execute`; with LuaSQL it comes from
  the first `fetch`. Cursors get no name; LuaSQL names each one, which costs a
  call to the server per query.

### Additions

Beyond what the fork adds to all drivers (see the
@{01-introduction.md|introduction}):

- long values as temporary `BLOB`s;
- `conn:setoption` and `conn:getoption` with the option `locktimeout` (see
  Lock Timeout);
- `luasql._CLIENTVERSION`, the version of the Firebird client library as
  `isc_get_client_version` gives it, e.g. `"WI-V6.3.5.2084 Firebird 5.0"`;
  the leading `6.3` is the InterBase compatibility version, the Firebird
  version is at the end.

### Fixes

Among others, these faults of LuaSQL are fixed:

- a query whose open failed left a cursor with unset fields to the garbage
  collector, which could crash the process;
- a statement that failed was left on the server;
- a column of a type the driver did not know (`BOOLEAN`, `INT128`,
  `DECFLOAT`, the types `WITH TIME ZONE`, `ARRAY`) got no valid buffer, so
  the client could write its value to random memory or the fetch failed;
- an error while reading a `BLOB` was ignored: the value was what had been
  read so far, or an empty string;
- the user name and the password were copied into a buffer of 256 bytes
  without a check of their length;
- a connect whose transaction did not start left the database attached;
- `conn:escape` worked on a closed connection, and for lack of memory it
  raised an error without `LuaSQL:`; now a closed connection raises
  `LuaSQL: connection is closed`, and a lack of memory is a memory error of
  Lua.
