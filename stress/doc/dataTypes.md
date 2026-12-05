# Scenario `dataTypes`

Writes values of many types through prepared statements into a test table, reads them back and compares. Values are bound as pairs `{value, type}` with a constant of `luasql.type`, or as plain Lua values, which the driver binds by their Lua type alone (integer, float, string, boolean). It checks correctness at the boundaries of each type, not leaks: every case runs once per block, independent of the tier, and the scenario has no phases. It needs no admin connection.

This file describes the scenario for every DBMS. The cases, with what each one checks and its result, are listed per DBMS:

- [`dataTypes-oracle.md`](dataTypes-oracle.md): all cases with Oracle;
- [`dataTypes-sqlite3.md`](dataTypes-sqlite3.md): what differs with SQLite.
- [`dataTypes-duckdb.md`](dataTypes-duckdb.md): what differs with DuckDB.
- [`dataTypes-firebird.md`](dataTypes-firebird.md): what differs with Firebird.
- [`dataTypes-postgres.md`](dataTypes-postgres.md): what differs with PostgreSQL.
- [`dataTypes-mysql.md`](dataTypes-mysql.md): what differs with MariaDB.

For every case the scenario writes one row, reads it back with `cur:fetch` and checks:

- the value, and for a number also its Lua subtype (integer or float), see below;
- the column type the driver reports (`cur:getcoltypes()`) against `backend.columnTypes`;
- for numbers, also the value as stored on the server, read as text (`backend.numberAsText`, either a format with one `%s` for the column, e.g. `"CAST(%s AS TEXT)"`, or a function that takes the column and returns the SQL expression, for an expression that needs the column more than once): it tells whether a wrong result was lost while binding or while reading;
- for some types, the text of the value on the server: timestamps with local time zone, intervals, binary data as hex digits, JSON, vectors.

A case is a limit instead of a failure if it hits a documented limitation of the DBMS or its client library; the reasons come from the backend (see [DBMS-Specific Notes](../README.md#dbms-specific-notes) in the README). A case "fails cleanly" when the write or read returns `nil` and an error message without crashing.

The scenario is skipped if the backend declares no bind API (`driverApi.bindApi`, e.g. `luasql.ado`; see [Driver API](../README.md#driver-api)) or the backend has no test table. A case is skipped if its column, its SQL literal or a backend key it needs is missing.

## Blocks and how often they run

| Block                       | Runs                                                                                                                      |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| numbers, dates, booleans    | once per test locale of the backend (`backend.sessionSettings.locale`), else once; the locale must not change any result |
| numbers, float mode         | once more for the numbers, after `conn:setoption("numbers", "float")`; skipped if the driver has no `setoption`          |
| strings, rowids, raw, clob, blob, json, vector, rows, unsupported | once each; vector is skipped as a whole (one line) if the backend has none of the vector columns |

In exact mode (`numbers = "exact"`, the mode of the run) an integral value in the integer range must come back as a Lua integer, any other number as the correctly rounded float. In float mode every number must be a float within a relative deviation of 1e-14; if it is close but not exact, the case is a limit. A driver without the option `numbers` has no number mode: the subtype is that of the expected value, as in exact mode, but every number read from a floating point column must be a float, an integral one included (42 bound as an integer into a `DOUBLE` column reads back 42.0). The backend declares these columns in `backend.floatColumns`, every column of the test table that is floating point in its DBMS (e.g. `{ n = true, bf = true, bd = true }`). Binary floating point columns hold IEEE values that the client library does not convert; their cases must be exact in every mode.

Some cases read with other fetch modes than `fetch({})`: `"a"` (named keys), `"na"` (numeric and named keys, both must give the same value) and `"multi"` (`fetch()` without a table, values as return values). The named keys are the column names as the DBMS describes them: in upper case where `backend.columnNameCase` is `"upper"` (Firebird). The case of names is not part of the LuaSQL API.

The placeholders are `:1`, `:2`, ... (Oracle), with `backend.paramPrefix` e.g. `$1`, `$2`, ...; a DBMS with positions only gives its one placeholder in `backend.positionalPlaceholder` (`?` in Firebird).

## Columns

The test table has one column per kind of value. A backend creates those its DBMS has (`backend.typesTableCreate`, `backend.typesColumns`); the cases of a missing column are skipped.

| Column        | Holds                                                                                                                                                                       |
| ------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `n`           | an exact decimal number                                                                                                                                                     |
| `s`, `ns`     | text of up to 4000 bytes; text in the national character set                                                                                                               |
| `d`           | a date with time of day in seconds: a `luasql.type.date` value may have a time of day (`YYYY-MM-DD HH:MM:SS`), so the column must hold it without loss, e.g. Oracle `DATE`, PostgreSQL `timestamp(0)`, MySQL `DATETIME`; read as `YYYY-MM-DD HH:MM:SS` |
| `ts`          | a timestamp with 6 digits of fractional seconds, read with all 6 digits                                                                                                     |
| `tstz`, `tsltz` | a timestamp with time zone, with local time zone                                                                                                                          |
| `b`           | a boolean                                                                                                                                                                   |
| `c`, `nc`     | a character LOB (Large Object), in the national character set                                                                                                               |
| `bf`, `bd`    | binary floating point, single and double precision                                                                                                                          |
| `ch`, `nch`   | text of fixed length, 10 characters, padded with spaces                                                                                                                     |
| `r`           | a stored row id                                                                                                                                                             |
| `rw`, `bl`    | binary data of up to 2000 bytes; a binary LOB                                                                                                                               |
| `js`          | JSON                                                                                                                                                                        |
| `iym`, `ids`  | intervals year to month and day to second, also with other precisions (`iym4`, `ids3`)                                                                                      |
| `v3`, `v64`   | a vector of 3 dimensions of 32-bit floats (Oracle `VECTOR(3, FLOAT32)`); a vector of any dimension of 64-bit floats |
| `vi8`         | a vector of 4 dimensions of 8-bit integers |
| `vbin`, `vsp` | a binary vector of 16 dimensions (2 bytes); a sparse vector of 10 dimensions of 32-bit floats |

## Expected values

Where LuaSQL promises nothing, e.g. for the text form of a date read back, the expected value is the form most DBMS give; a DBMS that differs gets a limit in its backend, with the reason. Where the DBMS differ evenly, the expected value stays as it was.

- **SQL literals.** Some cases write an SQL literal instead of binding a value, e.g. to read back a number with more digits than a bind keeps. The literal comes from the backend (`backend.typeLiterals`), the expected value from the case list; without a literal the case is skipped.
- **Binary data as hex text.** A plain string is bound as text: the driver goes by the Lua type, never by the content. The cases that bind hex text such as `"00FF4100"` into a binary column and expect the bytes check a conversion of the DBMS; they run only if the backend says the DBMS does it (`backend.hexTextBinary`). Binary data itself is checked by the cases with `luasql.type.binary`, which run for every DBMS.
- **JSON.** How a DBMS stores JSON (order of the keys, numbers, `\u` escapes, spaces) is its own matter. A JSON case expects the text the server gives for the stored value (`backend.jsonAsText`): the driver must deliver it unchanged.
- **Vectors.** A vector is bound as text, plain or with `luasql.type.string`, and read as text. How a DBMS writes the numbers (`1.5`, `1.5E+000`) is its own matter: a vector case expects the text the server gives for the stored value (`backend.vectorAsText`), which the driver must deliver unchanged, as with JSON. The cases cover the formats (one column each), NULL, an empty string (no vector), a large vector written as a literal of the backend (`vecLarge`), a text of 32 767 bytes (`vecBind32767`), a wrong dimension (`vecDimension`) and invalid text (`vecSyntax`). `vecBindTooLong` (32 769 bytes) runs only where the backend names the error of a text bind above 32 767 bytes (`backend.vectorTooLongError`, e.g. `luasql.oci8`). A case that expects an error may name a backend key with a Lua pattern the message must match (`errorMatch`): `vectorDimensionError`, `vectorSyntaxError`, `vectorTooLongError`; without the key any error passes.
- **Limits.** The backend marks a case as a limit with a reason (`backend.typeCaseOverrides`): NULL read back (`limitNull`), an expected write error (`limitError`), a value read back (`limitValue`, also for a case that expects an error but the DBMS stored the value), or cells of a rows case (`limitCells`).

## Firebird

The cases with Firebird, its columns, literals and limits are listed in [`dataTypes-firebird.md`](dataTypes-firebird.md).

## PostgreSQL

The cases with PostgreSQL, its columns, literals and limits are listed in [`dataTypes-postgres.md`](dataTypes-postgres.md).

## MariaDB

The cases with MariaDB, its columns, literals and limits are listed in [`dataTypes-mysql.md`](dataTypes-mysql.md).

## ODBC

The cases with the targets `odbc_postgres` and `odbc_mariadb`, their columns, literals and limits are listed in [`dataTypes-odbc_postgres.md`](dataTypes-odbc_postgres.md) and [`dataTypes-odbc_mariadb.md`](dataTypes-odbc_mariadb.md).
