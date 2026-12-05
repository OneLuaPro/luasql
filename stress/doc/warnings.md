# Scenario `warnings`

Checks statements that succeed with a warning. Such a statement must count as success, as in the ODBC driver: a driver that returns `nil` and an error instead ("Success with info!") makes the program believe the statement failed, and at a fetch it even loses the row. Each case also checks that the server state fits and that the session works on afterwards. Passing the warning text on to Lua is an open topic for all LuaSQL drivers and not checked here.

Each case and the phase run where the backend has their statements: the compile error cases and `warnLoop` need `backend.warnProcCreate`, `warnProcDrop` and `warnProcStatus`, the null aggregate cases `backend.nullAggregateQuery`, `passwordGrace` its own keys. The scenario is skipped if the backend has none of them. So far only Oracle has warning statements; statements for other DBMS are open (topic 4).

## Cases

Each case runs once.

| Test                    | Checks                                                                                                                                                                               | Results                                                                                                                                                                                              |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `compileErrorExecute`   | Creates a PL/SQL procedure with a compile error through `conn:execute`; Oracle stores it as invalid and warns with `ORA-24344`.                                                       | Pass: the call succeeds, the procedure exists with status `INVALID`, the session works. Fail: the call returns an error, the procedure is missing or valid, or the session is broken.                |
| `compileErrorPrepared`  | The same through `conn:prepare` and `stmt:execute()`.                                                                                                                                | As above. Skipped without `conn:prepare`.                                                                                                                                                            |
| `nullAggregateExecute`  | `SUM` over a NULL and a 1 through `conn:execute`; some Oracle releases warn with `ORA-24347` (NULL ignored in an aggregate), at execute or at fetch.                                  | Pass: execute and fetch succeed and return 1. Fail: an error at execute or fetch, or a wrong value.                                                                                                  |
| `nullAggregatePrepared` | The same through a prepared statement.                                                                                                                                              | As above. Skipped without `conn:prepare`.                                                                                                                                                            |
| `passwordGrace`         | Connects as a user whose password is in its grace period (`ORA-28098`, before Oracle 23ai `ORA-28002`). The admin connection creates the user and a profile with a password lifetime of one second, waits two seconds, and drops both afterwards; the test user is never touched. | Pass: the connect returns a working connection, the account status is `EXPIRED(GRACE)`, a second connect works too. Fail: a connect returns an error, or the status does not fit. Skipped without the admin connection. |

None of these cases has a known limitation: a warning returned as an error is a failure of the driver.

## Phases

Iterations per phase: smoke 100, standard 1000, nightly 5000. Fewer than in other scenarios, because every iteration is DDL (Data Definition Language).

| Phase      | Each iteration                                                                     | Fails when                                                                                                             |
| ---------- | ---------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| `warnLoop` | runs the statement with the compile error again through `conn:execute`             | the statement returns an error, or a counter or the memory grows on the path of the warning (see [Phases](../README.md#phases)) |

## Oracle

OCI (Oracle Call Interface) reports a warning as `OCI_SUCCESS_WITH_INFO`. The cases above are those of Oracle.

## SQLite

Skipped: the backend has no warning statements; the C interface of SQLite has no result for a success with a warning.

## DuckDB

Skipped: the backend has no warning statements; the C interface of DuckDB has no result for a success with a warning.

## Firebird

Skipped: the backend has no warning statements; Firebird has no statements that succeed with a warning of this kind.

## PostgreSQL

Skipped: the backend has no warning statements. A function of PL/pgSQL is checked when it is created and fails with an error, not with a warning; the notices and warnings of the server (`RAISE WARNING`) are not part of the LuaSQL API.

## MariaDB

Skipped: the backend has no warning statements. MariaDB reports a stored program with an error in its body as an error when it is created, not as a warning. A statement can succeed with warnings (e.g. `SELECT 1 / 0` gives `NULL` and warning 1365, `Division by 0`), but `luasql.mysql` neither passes them on nor takes them as errors; warnings are an open topic for all LuaSQL drivers.
