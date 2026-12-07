# Scenario `soak`

Runs a mix of everything the other scenarios check one by one, for hours, to find slow leaks that a single phase cannot show. The same round runs over and over on the test connection and, at the same time, in a pool of threads (Lua Lanes) with a connection each: 2 threads, unless the backend sets another number (`backend.soakLanes`, 0 for none). Every 30 seconds the scenario takes a sample of the memory and the server counters; at the end it computes how fast each memory series grows. How the samples are judged is described in the README, see [Soak](../README.md#soak).

The scenario runs in tier `soak`, for `--duration` minutes (default 240), and for one minute in tier `smoke`, to check that it works; in the other tiers it is skipped. It is skipped if the backend declares no bind API (`driverApi.bindApi`, e.g. `luasql.ado`; see [Driver API](../README.md#driver-api)) or the backend lacks one of the statements of the round. Without Lua Lanes, or with `soakLanes = 0`, it runs on the test connection only and says so in its first line. It uses a table `luastress_soak`, dropped at the end.

## One round

Each worker (the test connection and each thread) has its own range of ids, works with autocommit off and keeps seven prepared statements for the whole run. Round *i* does:

| Step                    | How often             | What it does                                                                                                                              | Fails when                                                    |
| ----------------------- | --------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------- |
| query                   | every round           | a query with 3 rows through `conn:execute`, fetched to the end and closed                                                                 | the rows or their sum are wrong, or a value is not an integer |
| prepared query          | every round           | the same through a prepared statement with two parameters; `stmt:reset()` before it every 10th round                                       | as above                                                      |
| CLOB                    | every round           | a temporary CLOB (Character Large Object) of 100 to 149 characters, made on the server                                                    | a wrong value                                                 |
| BLOB, JSON              | every 5th round       | a temporary BLOB (Binary Large Object) and a JSON value of the same lengths; no JSON without `backend.jsonQuery` (Firebird)              | a wrong value                                                 |
| date and time           | every round           | four date and time values of the DBMS in one row (`backend.soakTypesQuery`)                                                               | a value is missing                                            |
| DML                     | every round           | insert, update and delete of one row (DML, Data Manipulation Language) through prepared statements; commit in even, rollback in odd rounds                                  | a call fails, or the update does not report 1 row             |
| invalid statement       | every round           | a statement that cannot be parsed                                                                                                         | it does not fail                                              |
| failing fetch           | every round           | a query that fails in its 5th row, fetched until the error; left out with `backend.soakLimits.fetchError` (a reason, shown as a known limitation) | the fetch does not fail                                       |
| cursor left to the GC   | every 25th round      | a cursor read once and dropped without closing, then a full garbage collection (GC)                                                       | a call fails                                                  |
| second connection       | every 100th round     | opens another connection, runs a query and closes it                                                                                      | a call fails                                                  |
| warning                 | every 100th round     | the statement with a compile error from scenario [`warnings`](warnings.md), if the backend has it, test connection only (DDL, Data Definition Language: one worker is enough) | it returns an error                                    |

Where an error aborts the transaction (`backend.transactionLimits.errorAborts`, DuckDB and PostgreSQL), the round rolls back after the invalid statement and after the failing fetch, as a program would; nothing of the round is lost, its DML is committed or rolled back before.

## Samples and result

A sample is taken every 30 seconds (in tier `smoke` every 10 seconds) after a full garbage collection:

- the memory of the process: private bytes on Windows (needs an ffi module), else the rss (needs `luv`);
- the Lua heap;
- with the admin connection: the server counters of the test session and, if the backend has a query for it (`backend.pgaQuery`), the memory the server keeps for the session.

Every 10 minutes a progress line shows the rounds and the latest sample. At the end the scenario prints the rounds and one line per series:

| Line                          | Fails when                                                                                                                    |
| ----------------------------- | ----------------------------------------------------------------------------------------------------------------------------- |
| private bytes (or rss)        | the robust slope after the warm-up is above 512 KB per hour; with `backend.soakLimits.memory` a limitation up to its bound     |
| lua                           | the slope is above 64 KB per hour                                                                                             |
| pga                           | the slope is above 256 KB per hour; admin connection and `backend.pgaQuery` only                                              |
| counters                      | a counter is higher at the end than in the first sample after the warm-up; admin connection only                              |
| sessions                      | the test user has more sessions at the end than before the scenario; admin connection only                                     |

Any failed call in a round, on the test connection or in a thread, ends the scenario with an error that names the round.

In tier `smoke` the run is too short for a verdict: the memory lines show only the start and end values, and the counters are compared from the first sample after 10 seconds, because a DBMS may open the cursors of the prepared statements only at their first execute. A soak run with fewer than 6 samples after its warm-up gets no verdict either (`too few for a verdict`); in both cases the result is `passed (no leak verdict)`, not a plain `passed`.

With `--csv <file>` every sample is written as a line with the columns `seconds`, `rounds`, the memory of the process, `lua`, `pga` and one column per server counter; memory in KB.

## Oracle

The date and time values are `DATE`, `TIMESTAMP WITH TIME ZONE`, `TIMESTAMP WITH LOCAL TIME ZONE` and `INTERVAL DAY TO SECOND`; the invalid statement is `SELEC 1 FROM dual`, the failing fetch divides by zero. The series `pga` is the PGA (Program Global Area) of the test session, the counters are the open cursors, temporary LOBs and open transactions. A smoke run looks like this:

```
scenario soak:
  1 min, a sample every 10 s, 2 lanes, memory as private bytes
  rounds          7731 on the test connection (128.8/s), 15548 in 2 lanes, 1 min
  private bytes   start 22912 KB, end 25572 KB (no leak verdict in tier smoke)
  lua             start 460 KB, end 462 KB (no leak verdict in tier smoke)
  pga             start 2703 KB, end 3407 KB (no leak verdict in tier smoke)
  counters        open cursors 10 -> 10, temp lobs 0 -> 0, open tx 0 -> 0
  sessions        2 -> 2
  passed (no leak verdict)
```

### Reference result

A run of 4 hours (`lua stress.lua oracle soak --csv soak240-oracle.csv`) on Windows with Oracle in a local VM, with option `prefetch` at 100, network encryption and the bind API of the driver, 482 samples:

| Series                     | Result                                                                                                                                                          |
| -------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| rounds                     | 1.96 million on the test connection (136 per second), 3.97 million in the 2 threads                                                                             |
| private bytes              | 22 832 KB at the start, 26 672 KB after the warm-up of 24 minutes, 27 216 KB at the end; slope +94 KB per hour (limit 512). Between 26 512 and 29 176 KB after the warm-up. From the end of the warm-up to hour 2 the slope is +197 KB per hour, in the last 2 hours +130 KB per hour. |
| Lua heap                   | 634 KB at the start, 636 KB from the first sample after 30 seconds to the end; slope 0                                                                          |
| PGA                        | 3407 KB at the start, between 3983 and 4303 KB after the warm-up, 4175 KB at the end; slope 0                                                                    |
| counters                   | open cursors 10, temporary LOBs 0, open transactions 0, the same from the first sample after the start to the end                                              |

The memory of the process jumps by megabytes up and down while the slope stays small: this is why the verdict uses the robust slope over all samples and not the difference between start and end.

## SQLite

The scenario runs without lanes (`backend.soakLanes = 0`): SQLite lets one connection at a time write to the file, so lanes would wait for each other or, in a transaction that has read before it writes, get `database is locked` at once; and the probe of the counters sees the locks of every connection on the file, not only those of the test connection. Several writers at once are case `parallelWriters` of scenario [`threads`](threads.md).

The table has the types `INTEGER` and `TEXT`; the date and time values come from the functions `date()`, `datetime()`, `strftime()` and `julianday()`. The failing fetch ends with an integer overflow, the warning step is left out (SQLite has no such statement), and there is no series `pga`. The counters are `locks` and `open tx` (see SQLite under [DBMS-Specific Notes](../README.md#dbms-specific-notes)). With autocommit off every statement runs in a transaction; after the commit or rollback of a round the following steps begin the next one, so the test connection holds a read lock between rounds and `locks` is 1 from start to end. A smoke run on Linux looks like this:

```
scenario soak:
  1 min, a sample every 10 s, no lanes: backend sets soakLanes = 0, memory as rss
  rounds          78700 on the test connection (1311.6/s), 0 in 0 lanes, 1 min
  rss             start 5440 KB, end 5824 KB (no leak verdict in tier smoke)
  lua             start 389 KB, end 390 KB (no leak verdict in tier smoke)
  counters        locks 1 -> 1, open tx 0 -> 0
  passed (no leak verdict)
```

### Reference result

A run of 4 hours (`lua stress.lua sqlite3 soak --csv soak240-sqlite3.csv`) on Windows, with the database file on a local disk, 482 samples:

| Series                     | Result                                                                                                                                                          |
| -------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| rounds                     | 7.76 million on the test connection (539 per second), no threads                                                                                                |
| private bytes              | 3888 KB at the start, 4352 KB after the warm-up of 24 minutes, 4344 KB at the end; slope +16 KB per hour (limit 512). Between 4000 and 4440 KB after the warm-up, in two levels: the samples move between about 4000 and 4352 KB up to minute 109 and between about 4000 and 4440 KB from minute 114 on. The slope comes from this single step of 88 KB; from the end of the warm-up to hour 2 and in the last 2 hours it is 0. |
| Lua heap                   | 547 KB at the start, 548 KB from the first sample after 30 seconds to the end; slope 0                                                                          |
| counters                   | locks 1, open transactions 0, the same from the start to the end (the read lock between rounds, see above)                                                      |

## DuckDB

The scenario runs with lanes: each worker changes rows of its own ids only, so the transactions of the lanes do not conflict. The table has the types `INTEGER` and `VARCHAR`; the date and time values come from `current_timestamp`, `make_date`, `make_time`, `epoch_ms(0)` and an `INTERVAL` (`current_date` and `today()` need the extension `icu`, which the DuckDB of the test does not contain). The failing fetch reads a column of type `BIGNUM`, for which `luasql.duckdb` has no Lua value (see [`errorPaths`](errorPaths.md)); an error of DuckDB itself would abort the transaction of the round. The warning step is left out (DuckDB has no such statement), and there is no series `pga`. The only counter is `connections`, the connections to the database of the file, the lanes included.
A smoke run on Windows looks like this:

```
scenario soak:
  1 min, a sample every 10 s, 2 lanes, memory as private bytes
  rounds          6993 on the test connection (116.5/s), 13959 in 2 lanes, 1 min
  private bytes   start 13112 KB, end 29752 KB (no leak verdict in tier smoke)
  lua             start 461 KB, end 461 KB (no leak verdict in tier smoke)
  counters        connections 4 -> 4
  sessions        2 -> 2
  passed (no leak verdict)
```

### Reference result

A run of 4 hours (`lua stress.lua duckdb soak --csv soak240-duckdb.csv`) on Windows, with the database file on a local disk, 482 samples:

| Series                     | Result                                                                                                                                                          |
| -------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| rounds                     | 1.79 million on the test connection (124 per second), 3.56 million in the 2 lanes                                                                               |
| private bytes              | 12 980 KB at the start, 29 564 KB after 30 seconds, 30 908 KB after the warm-up of 24 minutes, 33 056 KB at the end; slope +156 KB per hour (limit 512). Between 28 700 and 33 728 KB after the warm-up. From the end of the warm-up to hour 2 the slope is +411 KB per hour, in the last 2 hours +276 KB per hour. |
| Lua heap                   | 609 KB from the start to the end; slope 0                                                                                                                       |
| counters                   | connections 4 from the start to the end (the test connection, the admin connection and the 2 lanes), 5 in a single sample after 3 hours 9 minutes               |

## Firebird

The rounds run with two lanes, each on ids of its own. Firebird 5 has no JSON functions: the rounds read no JSON value (`backend.jsonQuery` is missing). The date and time query reads `LOCALTIMESTAMP`, `CURRENT_TIMESTAMP` (with time zone), `CURRENT_DATE` and `LOCALTIME`. The server counters are `statements` and `transactions` of the test attachment, as in the other scenarios.

## PostgreSQL

The scenario runs with lanes: each worker changes rows of its own ids only. The table has the types `integer` and `varchar`; the date and time query reads `localtimestamp`, `current_timestamp`, `current_date`, `localtime` and `interval '36 hours'`. The JSON value is built with `to_json`, as in [`stmtLifecycle`](stmtLifecycle.md). The errors of a round abort its transaction in PostgreSQL, so the round rolls back after the invalid statement and after the failing fetch (`backend.transactionLimits.errorAborts`); the failing fetch fails at the execute, as `luasql.postgres` reads the whole result there. The warning step is left out (see [`warnings`](warnings.md)), and there is no series `pga`. The server counters are `open tx` and `prepared` of the test session: it works with autocommit off and keeps the seven prepared statements of the round, so a sample shows `open tx 1` and `prepared 7`; both must stay the same.

A smoke run on Windows looks like this:

```
scenario soak:
  1 min, a sample every 10 s, 2 lanes, memory as private bytes
  rounds          21887 on the test connection (364.8/s), 43327 in 2 lanes, 1 min
  private bytes   start 4604 KB, end 5188 KB (no leak verdict in tier smoke)
  lua             start 480 KB, end 481 KB (no leak verdict in tier smoke)
  counters        open tx 1 -> 1, prepared 7 -> 7
  sessions        2 -> 2
  passed (no leak verdict)
```

### Reference result

A run of 4 hours (`lua stress.lua postgres soak --csv soak240-postgres.csv`) on Windows 10, with the server in the same VM, 481 samples:

| Series                     | Result                                                                                                                                                          |
| -------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| rounds                     | 4.79 million on the test connection (332 per second), 9.52 million in the 2 lanes                                                                               |
| private bytes              | 5064 KB at the start, 5572 KB after the warm-up of 24 minutes, 5784 KB at the end; slope +28 KB per hour (limit 512). Between 5568 and 5640 KB up to minute 40, then a step of 136 KB to 5708 KB and from there steps of 4 to 12 KB, the last one after 3 hours 50 minutes; in the last 2 hours +60 KB. |
| Lua heap                   | 632 KB from the first sample after 30 seconds to the end; slope 0                                                                                               |
| counters                   | open tx 1 and prepared 7, the same from the start to the end (see above); sessions 2                                                                            |

## MariaDB

The scenario runs with lanes: each worker changes rows of its own ids only. The table `luastress_soak` (InnoDB) has the types `INT` and `VARCHAR`; the date and time query reads `NOW(6)`, `CURRENT_TIMESTAMP`, `CURDATE()`, `CURTIME(6)` and `UTC_TIMESTAMP()`. The JSON value is built as in [`stmtLifecycle`](stmtLifecycle.md). An error of a round rolls back its statement only. The warning step is left out (see [`warnings`](warnings.md)), and there is no series `pga`. The server counters are `open tx` of the test session and `prepared`, which counts the statements of all sessions on the server (see [`stmtLifecycle`](stmtLifecycle.md)), the lanes included; both must stay the same from sample to sample.

## ODBC

The tables and queries are those of the native backends; the lanes connect through the DSN of the target. An error of a round rolls back its statement only with both targets (psqlODBC rolls back to a savepoint of its own), so the round needs no rollback after its errors. The warning step is left out (see [`warnings`](warnings.md)), and there is no series `pga`.

Each round runs a new SQL text through `conn:execute` (the offset query with the number of the round). With `odbc_mariadb` the round leaves the failing query out (`backend.soakLimits.fetchError`, shown as a known limitation): after a query that fails while Connector/ODBC 3.2.10 stores its result, its full statement cache no longer evicts, and from about round 250 every new text would fail with `Could not deallocate query` (fault A, see [`README.md`](../README.md#odbc-2)). [`errorPaths`](errorPaths.md) covers the failing query.

The server counters are `open tx` and `prepared`: with `odbc_postgres` the prepared statements of the test session, which works with autocommit off and keeps the seven statements of the round (`open tx 1`, `prepared 7`); with `odbc_mariadb` the bound `prepared beyond cache` (see [`stmtLifecycle`](stmtLifecycle.md)). Both must stay the same from sample to sample.

With `odbc_mariadb` the private bytes are a limit (`backend.soakLimits.memory`): the second connection every 100 rounds, on the test connection and in each lane, connects through TLS, and Connector/C loses about 250 bytes per TLS connect (MariaDB JIRA CONC-883, see [`connectionLifecycle`](connectionLifecycle.md#odbc)). The limit has a bound, `{ reason = ..., perConnect = 400 }`: the soak counts its connects, the second connections of the test process and, for each lane, its rounds divided by 100 (the first connect of each lane is not counted), and the slope may be at most 400 bytes times the connects per hour; above that it fails. The line names the bound, e.g. `limit: ...; within the bound of its limit (400 bytes per connect x 42000 connects per hour: 16406 KB per hour): <reason>`. A plain string instead of the table is a limit without a bound, shown as `limit: ...; not judged, <reason>`, temporary until one is measured. A table without `perConnect`, or with one that is not a number >= 0, ends the run at its start as a setup error (exit code 2). The Lua heap, the counters and the sessions stay judged.

| Run                                         | Result |
| ------------------------------------------- | ------ |
| `odbc_postgres`, 120 min, 23 November 2026   | 1.38 million rounds on the test connection (192 per second), 2.75 million in 2 lanes; private bytes 8140 KB after 10 minutes, 8124 KB at the end, slope +0 KB per hour; Lua heap 555 KB, slope 0; `open tx 1 -> 1`, `prepared 7 -> 7` |
| `odbc_mariadb`, 120 min, 24 November 2026    | 2.90 million rounds on the test connection (403 per second), 5.79 million in 2 lanes; private bytes 20 644 KB after 10 minutes, 38 500 KB at the end, slope +9645 KB per hour: 86 858 connects, about 227 bytes each (CONC-883); Lua heap 555 KB, slope 0; counters and sessions unchanged |
| `odbc_mariadb` without TLS, 20 min, 24 November 2026 | 0.48 million rounds on the test connection (397 per second), 0.94 million in 2 lanes; private bytes 19 760 KB after 10 minutes, 18 876 KB at the end, slope -1344 KB per hour; Lua heap 492 KB, slope 0 |

The private bytes of `odbc_mariadb` rise to about 19 MB in the first minutes, also without TLS, against about 8 MB with `odbc_postgres`; after that they are flat without TLS. Where the higher level comes from is not checked.
