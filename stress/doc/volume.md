# Scenario `volume`

Moves large amounts of data through the driver. It checks that the memory stays constant however many rows pass, that every value arrives unchanged, that a large transaction can be rolled back, that an exhausted tablespace gives a clean error after which the session works on, also inside a transaction, and that the longest value the DBMS takes goes through and one byte more gives a clean error.

The scenario uses the tables `luastress_vol` (`id`, a number `n`, a text `s`) and `luastress_vollob` (`id`, a CLOB `c`), and for `binaryInsert` the table `luastress_volbin` (`id`, a BLOB `b`) that keeps no rows after a commit; it is skipped if the backend has none or declares no bind API (`driverApi.bindApi`, e.g. `luasql.ado`; see [Driver API](../README.md#driver-api)). `binaryInsert` is skipped if the backend has no temporary table (`volBinaryTableCreate`) or the driver no `luasql.type.binary`. A DBMS without such a table can empty the slot of each row before the insert (`volBinaryDelete`) and run statements before and after the phase (`volBinarySetup` and `volBinaryFinish`, each a statement or a list); the finish runs also when the setup or the phase fails, so a setting does not stay for the phases and cases after it. `stringInsert` has the same form with a table of its own and a text column (`volStringTableCreate`, `volStringTableDrop`, `volStringInsert`, `volStringSelect`, optionally `volStringDelete`, `volStringSetup` and `volStringFinish`); it is skipped if the backend has no such table. `vectorBind` uses a temporary table of its own with a vector column (`volVectorTableCreate`, `volVectorInsert`, `volVectorSelect`, optionally `volVectorDelete` as `volBinaryDelete`) and the list `volVectorValues` of `{ bind = ..., text = ... }`: the text bound and the text read back; it is skipped if the backend has no such table. Tables left by an aborted run are dropped first.

## Phases

Rows per phase: smoke 10 000, standard 100 000, nightly 1 000 000; the two LOB (Large Object) phases use a tenth of it, `binaryInsert`, `stringInsert` and `vectorBind` smoke and standard 1000, nightly 5000. One iteration is one row. `binaryInsert` has as many rows in smoke as in standard: with values up to 1 MB the process memory moves in a band of about 10 MB, and over the 150 measured rows of 200 the trend depended on where a few jumps fell (DuckDB: from -3297 to +2462 KB in 10 runs with 200 rows, one of them failed; from -59 to +4 KB in 3 runs with 1000).

Row *i* holds `id` = *i*, `n` = *i* + 0.25 and a string `s` of 53 characters with the row number; in every 7th row `s` is NULL. The fetch phases compare every row with these values, in order.

Besides the usual server counters the phases count the open transactions of the test session (`open tx`), as in scenario [`transactions`](transactions.md).

| Phase           | Each iteration                                                                                                   | Fails when                                                                                                                                               |
| --------------- | ---------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `bulkInsert`    | inserts a row through a prepared statement, autocommit off; commits every 1000 rows                              | an insert fails, the table does not hold all rows at the end, or a counter or the memory grows (see [Phases](../README.md#phases))                      |
| `fetchExecute`  | fetches the next row of one cursor opened with `conn:execute` and checks it                                      | a row is missing or has a wrong value, the cursor has more rows than inserted, or a counter or the memory grows                                         |
| `fetchPrepared` | the same through a prepared statement                                                                            | as `fetchExecute`                                                                                                                                        |
| `fetchReuse`    | the same, fetching into one result table that is reused, with numeric and named keys (`"na"`); the named key in upper case where `backend.columnNameCase` is `"upper"` (Firebird) | as `fetchExecute`; also when `fetch` returns another table, or a NULL does not remove the value of the row before under both keys                       |
| `bigRollback`   | inserts a row with an id above the rows of `bulkInsert`, all in one transaction; at the end one rollback          | an insert fails, the table does not hold the same rows as before the phase after the rollback, or a counter or the memory grows                         |
| `lobInsert`     | inserts a row with a CLOB (Character Large Object) of 4000 characters through a prepared statement               | an insert fails, or a counter or the memory grows                                                                                                        |
| `lobFetch`      | fetches the next row with its CLOB and checks it                                                                 | a row or its CLOB is missing or wrong, or a counter or the memory grows                                                                                  |
| `binaryInsert`  | inserts a row with `luasql.type.binary` of 32 767, 32 768, 100 000 and 1 048 576 bytes in turn (all byte values) into the BLOB (Binary Large Object) of the temporary table, autocommit off; every 10th row is read back and compared, then committed, which empties the table | an insert fails, a value read back differs, or a counter or the memory grows |
| `stringInsert`  | the same with `luasql.type.string`: strings of 4000, 32 767, 32 768 and 100 000 characters in turn (the row number at the start, letters and digits after it) into the text column of its table | an insert fails, a value read back differs, or a counter or the memory grows |
| `vectorBind`    | inserts a row with the vectors of the backend in turn (`backend.volVectorValues`), bound as plain strings into the vector column of the temporary table, autocommit off; every 10th row is read back and compared with the text of its entry, then committed                   | an insert fails, a value read back differs, or a counter or the memory grows |

Before `lobFetch` the scenario reads one CLOB, before `binaryInsert` and `stringInsert` it writes and reads one row of their table of the largest size (a smaller value may come with its row through the LOB prefetch of the client library and need no LOB read), and before `vectorBind` one row of the vector table, so that what the DBMS opens on the first LOB read of a table does not count as a leak of the phase. `binaryInsert` writes real BLOBs, up to 1 MB per row, without filling the database.

The phases run in lists, each with a table of its own: the first five, the two LOB phases, `binaryInsert`, `stringInsert` and `vectorBind`. A list runs also when a list before it failed. A failed phase may leave a transaction open and autocommit off; both are reset before the next list and before the cases. Within a list the phases after a failed one still run; the fetch phases then fail on the rows that are missing.

After the phases a line shows the throughput of each phase in rows per second. It is information, not a check. From a nightly run on 27 November 2026 (Oracle, local VM, prefetch 100, Native Network Encryption, `luasql.oci8` as committed in `6661a76`, task `ext-oci8`):

```
  throughput: bulkInsert 4776 rows/s, fetchExecute 72274 rows/s, fetchPrepared 72277 rows/s,
              fetchReuse 63339 rows/s, bigRollback 4597 rows/s, lobInsert 1269 rows/s,
              lobFetch 1483 rows/s, binaryInsert 173 rows/s, vectorBind 456 rows/s
```

## Cases

The cases run once each, in this order, and build on each other. They fill a table in a space of limited size until the DBMS reports it full (`backend.fullErrorPattern`); the names and texts speak of a tablespace, as with Oracle; the sections of the DBMS below say what the space is. Without such a space the cases are skipped.

| Test             | Checks                                                                                                                                          | Results                                                                                                                                  |
| ---------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| `tablespaceFull` | Fills the tablespace on the server in steps of 500 rows of 4000 bytes, then inserts single rows of 4000 bytes through a prepared statement until one fails. | Pass: the fill stops with the error of a full tablespace, and so does an insert through the driver. Fail: the tablespace is not full after 100 steps, or another error. |
| `fullThenUsable` | After the error: a query, a rollback and a count on the same connection.                                                                        | Pass: all three work. Fail: the session is unusable after the error.                                                                     |
| `lobSegmentFull` | Inserts a CLOB of 100 000 characters, made on the server, into the full tablespace.                                                             | Pass: a clean error of a full tablespace. Fail: success or another error.                                                                |
| `fullPrepared`   | One prepared insert, executed twice into the full tablespace, then once more after `TRUNCATE TABLE`.                                            | Pass: the first two executions fail cleanly with the error of a full tablespace, the third one succeeds: the statement stays usable after the error. Fail: otherwise. |
| `fullCommit`     | Autocommit off, empty table: fills it as `tablespaceFull` does, then calls `conn:commit()`, then inserts a short row and rolls back.            | Pass: if the DBMS has ended the transaction itself (`backend.rolledBackHint`; SQLite rolls it back when an insert of a single row fails), the commit returns `false` and a message, as there is nothing to commit; otherwise it returns `true`, and the rows written before the error stay after a rollback. The short row is gone after the rollback, or fails with the error of a full tablespace: the driver is in a transaction again. Fail: the commit raises an error or returns something else (also `true` after SQLite rolled back), the rows before the error are gone, or the short row stays: it was written without a transaction. |
| `fullKeepsTx`    | Autocommit off, empty table: fills it, then inserts a short row right after the error, before any commit or rollback, and rolls back.           | Pass: the short row is gone after the rollback, or fails with the error of a full tablespace. Fail: the row stays: after the error the driver wrote it without a transaction, although autocommit is off. |

In `fullCommit` and `fullKeepsTx`, if the DBMS ends the transaction itself at the error (SQLite), the message of the failing insert must say so (`backend.rolledBackHint`, with SQLite `(LuaSQL: SQLite rolled back the transaction)`); otherwise the case fails.

After each case an open transaction is rolled back; at the end the table is dropped, so the tablespace is empty again for the next run.

A value case runs after them, independent of the tablespace:

| Test        | Checks                                                                                                                                  | Results                                                                                                                       |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------- |
| `lobAfterError` | A text of 40 000 characters (60 000 bytes of UTF-8 with multi-byte characters, more than a driver may bind as plain text, e.g. 32 767 bytes in Firebird) into the LOB table: row -1, then row -1 again, then row -2 with the same statement; both rows read back. With autocommit off: row -3, then row -3 again, then `rollback()`. The rows are deleted at the end. | Pass: the duplicate key gives `nil` and a message, the statement works on, both rows come back unchanged, row -3 is gone after `rollback()`. Fail: a wrong value, a duplicate that is stored, an error afterwards, a row that stays, or a crash. Skipped without `backend.volLobSelectOne` and `backend.volLobDelete`. |
| `maxLength` | A value of the longest length the DBMS takes (`backend.maxValueLength`, SQLite 1 000 000 000 bytes), as text and as `luasql.type.binary`, through a query that returns its length (`backend.valueLengthQuery`); then one byte more, as text, as binary and through `conn:execute`; then a short value. | Pass: the length comes back for both, one byte more gives `nil` and a message (SQLite: `string or blob too big`) in all three calls, and the statement works on. Fail: a wrong length, an error at the limit, success or a crash above it. Needs about twice the length in memory (2 GB with SQLite). Skipped without these backend keys (Oracle). |

## Oracle

The tables are `luastress_vol (id NUMBER PRIMARY KEY, n NUMBER, s VARCHAR2(100))`, `luastress_vollob (id NUMBER PRIMARY KEY, c CLOB)` and the temporary table `luastress_volbin (id NUMBER, b BLOB)` with `ON COMMIT DELETE ROWS`, and for `vectorBind` the temporary table `luastress_volvec (id NUMBER, v VECTOR(*, FLOAT64))`, also with `ON COMMIT DELETE ROWS`.

On the first LOB read from a table Oracle opens an internal cursor (`table_304_11_<object id>`) that stays open in the session; read inside the phase, it would count as a cursor leak. A BLOB of `binaryInsert` is no temporary LOB (`temp lobs` stays 0, checked in SQL*Plus), and the commit frees its temporary segments. 32 767 and 32 768 bytes lie on both sides of the size where `luasql.oci8` changes its bind from `SQLT_BIN` to `SQLT_LBI`. `vectorBind` binds three texts in turn: three dimensions, four values with the precision of `FLOAT64`, and 16 383 ones, i.e. 32 767 bytes, the longest text `luasql.oci8` binds; read back, Oracle writes them in exponent form (147 448 characters for the last one).

The cases use a table in the small tablespace `LUASTRESS` (50 MB, no autoextend) that the [`prep`](prep.md) step creates; without it, i.e. without the admin connection, they are skipped. The error of a full tablespace is any `ORA-016..` error: `ORA-01653` (table), `ORA-01654` (index), `ORA-01691` (LOB segment) and relatives. `maxLength` is skipped.

## SQLite

The tables have the types `INTEGER`, `REAL`, `TEXT` and `BLOB`, and `luastress_volbin` keeps at most 16 rows: an insert replaces the row of its slot (id modulo 16), so the file does not grow. The page cache of the test connection is limited to 256 KB (see SQLite under [DBMS-Specific Notes](../README.md#dbms-specific-notes)); with the default of 2 MB, `bulkInsert` and `bigRollback` grew by up to 1.1 MB while the cache filled.

There are no tablespaces: before the cases `VACUUM` frees the space of dropped tables, then the test connection may add only 300 pages to the file (`PRAGMA max_page_count`, which holds for this connection only; `backend.fullSetup`), afterwards the limit is lifted again (`backend.fullReset`). The error of a full database is `database or disk is full`.

## DuckDB

The tables have the types `INTEGER`, `DOUBLE`, `VARCHAR` and `BLOB`, and `luastress_volbin` and `luastress_volstr` keep at most 16 rows: before each insert the row of its slot (id modulo 16) is deleted (`volBinaryDelete`, `volStringDelete`), so the file does not grow. DuckDB has no limit for the size of a database, so the cases with a full tablespace and `maxLength` are skipped.

**Process memory of `bulkInsert`, `lobInsert` and `bigRollback`: limit.** DuckDB keeps data of these phases in the process: the rows of the table that grows during `bulkInsert` and `lobInsert`, also after checkpoints, and the rows of the open transaction of `bigRollback` until the rollback frees them. The phase cannot tell this from a leak, so the backend names these phases with the reason and a bound (`backend.memoryLimits`, see [How Leaks Are Found](../README.md#how-leaks-are-found)); their memory is shown and reported as a limit as long as the trend of the round stays within the bound, while the Lua heap, the counters and the data are judged as usual. In a nightly run on Windows `bulkInsert` grew by 41 548 KB (trend 45 960 KB) over 1 000 000 rows, about 42 bytes per row; `bigRollback` had a trend of 74 474 KB, but only +1616 KB at its end, after the rollback. In a smoke run `lobInsert` grew by 3644 KB over 950 rows of 4000 characters, about the size of the data, in a nightly run by 43 508 KB over 100 000 rows, about 0.4 KB per row. Probes on Windows (2026-11-12) showed that it is not a leak:

- The growth is the same when the rows are inserted as SQL text through `conn:execute`, without the bind path of the driver.
- A table filled again after `DROP TABLE` takes no more memory than the first time; after `DROP TABLE` and `CHECKPOINT` the memory falls back, and when the connections are closed it is all free.
- No setting keeps it below the limit of the phase: with `memory_limit = '32MB'` the buffer pool of DuckDB never reaches the limit, and `checkpoint_threshold = '1MB'`, a table without primary key and `threads = 1` together still leave 2260 KB over 80 000 rows. The memory DuckDB reports for its buffer pool (`duckdb_memory()`) is only a part of the growth.

**Bounds of the limit.** They rest on 3 runs per tier of `--only volume` on Windows (2026-12-06); trends per round, with the measured rows:

| Phase | smoke | standard | nightly | Bound | Bound in standard / nightly | Smallest leak that fails in nightly |
| ----- | ----- | -------- | ------- | ----- | --------------------------- | ----------------------------------- |
| `bulkInsert` | +0 to +300 KB (9950), under the limit | +4254 to +5119 KB (99 950) | +32 193 to +46 080 KB (999 950) | 1024 KB + 80 bytes per row | 8833 KB (1.7 x) / 79 145 KB (1.7 x) | about 34 bytes per row |
| `bigRollback` (two rounds) | at most +0 KB, under the limit | +1491 to +6043 KB | +72 291 to +81 274 KB | 1024 KB + 120 bytes per row | 12 737 KB (2.1 x) / 118 205 KB (1.45 x) | about 38 bytes per row |
| `lobInsert` | +2993 to +3859 KB (950) | +32 655 to +36 363 KB (9950) | +50 744 to +55 661 KB (99 950) | 56 320 KB + 300 bytes per row | 59 235 KB (1.6 x) / 85 602 KB (1.5 x) | about 0.3 KB per row |

`bulkInsert` and `lobInsert` cannot run a second round, so their bound is at least 1.5 times the highest trend of a tier, that of `bigRollback` at least 1.25 times. The rows of `lobInsert` cost about 4 KB each up to 10 000 rows and much less after that (about 0.55 KB per row on average over 100 000), so its bound is mostly a fixed part. The row of `bigRollback` adds batch string-insert (2026-12-07; 11 runs of smoke, 4 of standard, 5 of nightly): its nightly trend reached +81 274 KB, 79 % of the first bound of 1024 KB + 104 bytes per row (102 581 KB), which was widened by the rule below.

**Why `lobInsert` keeps a wide bound.** Its growth in smoke is the raw rows DuckDB keeps until its first automatic checkpoint (at 16 MB of WAL, about 4000 rows of 4000 characters), as large as a leak of 4 KB per row would be; a phase whose table grows cannot tell the two apart there. A probe on Windows (2026-12-06, one fresh process per variant, after `processWarmup` and 50 rows of warm-up) measured the growth after 950, 9950 and 99 950 rows:

| Variant | 950 rows | 9950 rows | 99 950 rows |
| ------- | -------- | --------- | ----------- |
| as the phase runs | +4604 KB | +4824 KB | +54 560 KB |
| 10 000 rows in the LOB table before the phase | +4912 KB | +1976 KB | +58 992 KB |
| 10 000 rows in another table before the phase | +4524 KB | -1024 KB | +60 224 KB |
| `CHECKPOINT` and `checkpoint_threshold = '1MB'` before the phase | +1120 KB | +896 KB | +51 072 KB |

In the first 950 rows the buffer pool (`duckdb_memory()`) rose by 3.8 MB, about the size of the data, and by 1.2 MB with the small threshold; rows written before the phase did not change that. From about 10 000 rows on, process and buffer pool grew by about 0.55 KB per row in every variant. Check runs with the small threshold during the phase (batch lob-setup, 2026-12-06, 4 runs of smoke, 2 of standard, 1 of nightly) gave trends of +1504 to +5146 KB in smoke (growth +656 to +1564 KB) and +6.4 and +7.6 MB in standard instead of 32 to 36 MB, and slowed the phase in nightly from 601 to 681 rows/s (8 earlier runs) to 161 rows/s. A bound of 1024 KB + 800 bytes per row would still have failed three of the four smoke runs. So the phase runs with the default threshold and keeps its bound as a check of the growing table; a leak in the binding of long strings is found by `stringInsert`, whose table does not grow.

**Other platforms.** The bounds hold for Windows (private bytes). On Linux (rss) the trends were, in KB (runs of luasql-stress-review at `6645419`; smoke 10 runs):

| Phase | smoke | standard | nightly |
| ----- | ----- | -------- | ------- |
| `bulkInsert` | +950 to +3818, above its bound of 1801 in 3 runs | +5274 to +7551 (bound 8833: 85 %) | +27 142 |
| `bigRollback` | at most +0 | up to +6399 (bound 11 175) | +75 093 and +74 268 |
| `lobInsert` | +3040 to +4750 (bound 56 598) | +22 847 to +27 580 (bound 59 235) | +48 078 |

There are no bounds per operating system. Later runs note the trends of the three phases; a bound is widened when a trend comes within about 80 % of it.

The insert path of the driver is checked all the same by phases whose table does not grow, e.g. `connDml` of [`params`](params.md), `insertRollback` of [`transactions`](transactions.md), `binaryInsert`, `stringInsert` and scenario [`soak`](soak.md).

**Form of `stringInsert`.** As `binaryInsert`: `DELETE` and `INSERT` into a table without primary key, after a `CHECKPOINT` with `checkpoint_threshold = '1MB'` (`volStringSetup`, reset by `volStringFinish`). A probe on Windows (2026-12-07, one fresh process per variant, after `processWarmup`, 5000 rows in two rounds, as in tier nightly) measured the process after every 250 rows:

- With 1 MB the process stayed in a band of -7424 to +2708 KB in the first round and -3348 to +1880 KB in the second, which started 6.2 MB lower than the first; the buffer pool went from 0.5 to 4.3 MB and back every 1000 rows. About 500 rows/s.
- With the default threshold the buffer pool moved between 4 and 28 MB and the process in a band of up to 33 MB, without a direction; the trend of a round would depend on where it ends.
- Deleted strings are not kept: neither round grew.

**Form of `binaryInsert`.** The phase checks the binding of large values; two behaviors of DuckDB would hide it, so its table has no primary key and the phase runs after a `CHECKPOINT` with `checkpoint_threshold = '1MB'` (`volBinarySetup`, reset by `volBinaryFinish`). Probes on Windows (2026-11-13), 5000 rows each:

- `INSERT OR REPLACE` into a table with a primary key kept about 2.5 KB per row outside the buffer pool (26 MB after 5000 rows, about 2.3 KB per row also with values of 100 bytes), also after `CHECKPOINT` and `DROP TABLE`, until the database was closed; the documentation of DuckDB says that indexes are not managed by its buffer manager. In a nightly run the phase in this form grew by a trend of 11 578 KB, and 10 109 KB in its second round.
- With the default `checkpoint_threshold` of 16 MB the buffer pool grew to 38 MB with the large values and fell back to 1 MB at each automatic checkpoint, about every 3000 rows; with 1 MB it stayed at 1 MB.
- `DELETE` and `INSERT` into a table without key, with the small threshold, grew by about 6 MB only until the memory up to a cap was full (see `processWarmup` under DuckDB in the [README](../README.md#dbms-specific-notes)); after the warm-up it did not grow. A `TEMP` table instead kept every deleted value until `DROP TABLE` (1.6 GB after 5000 rows).
- Binding the values in a `SELECT` without a table did not grow (between +0.4 and +2.3 MB, no direction).
- In the scenario, after `lobInsert` and `lobFetch`, the phase in this form still grew by about 6 MB per round of 200 rows in tier `smoke` (trend +8871 KB, +7076 KB in the second round); without the two LOB phases before it, it did not. A `CHECKPOINT` before the phase stopped that (trend 0); `DROP TABLE` of the LOB table before the `CHECKPOINT` did not (trend +3236 KB, +2403 KB in the second round). One run each.

## Firebird

The tables have the types `INTEGER`, `DOUBLE PRECISION`, `VARCHAR` in UTF8 and BLOBs (`luastress_vollob` with a text BLOB in UTF8); `luastress_volbin` is a global temporary table whose rows go at each commit (`ON COMMIT DELETE ROWS`), so the database does not grow. Values above 32 767 bytes, in `binaryInsert` and `lobAfterError`, go into a temporary BLOB that `luasql.firebird` writes in the transaction of the execute. `fetchReuse` reads the named key `S`: Firebird describes unquoted names in upper case. Firebird has no tablespaces of a limited size, so the cases with a full tablespace are skipped, and `maxLength` as well.

## PostgreSQL

The tables have the types `integer`, `double precision` and `varchar`; `luastress_vollob` has a `text` column, PostgreSQL has no LOB type of its own. `luastress_volbin` is a temporary table of the test session whose rows go at each commit (`ON COMMIT DELETE ROWS`), with a `bytea` column. `luasql.postgres` reads the whole result of a query at the execute, so the fetch phases hold all rows of a query in the process for a moment; the memory must still not grow from round to round. The tablespaces of PostgreSQL have no size limit of their own, so the cases with a full tablespace are skipped, and `maxLength` as well.

## MariaDB

The tables are InnoDB tables with the types `INT`, `DOUBLE` and `VARCHAR`; `luastress_vollob` has a `LONGTEXT` column. `luastress_volbin` has a `LONGBLOB` column and no key; its rows are deleted before each insert (`backend.volBinaryDelete`), as MariaDB has no temporary table whose rows go at a commit. `luasql.mysql` reads the whole result of a query at the execute, so the fetch phases hold all rows of a query in the process for a moment; the memory must still not grow from round to round. A single value sent or read is limited by `max_allowed_packet` (16 MB by default). The tablespaces of InnoDB have no size limit of their own, so the cases with a full tablespace are skipped, and `maxLength` as well.

## ODBC

The tables are those of the native backends: `luastress_volbin` is a temporary table of the session whose rows go at each commit with `odbc_postgres`, and a table whose rows are deleted before each insert with `odbc_mariadb`. Both vendor drivers read the whole result of a query at the execute, so the fetch phases hold all rows of a query in the process for a moment. `luasql.odbc` binds a string above 8000 bytes as `SQL_LONGVARCHAR` and `luasql.type.binary` as `SQL_LONGVARBINARY`. The cases with a full tablespace and `maxLength` are skipped, as with the native backends.
