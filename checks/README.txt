checks - functional tests of the drivers
========================================

Purpose
-------

The scripts in this folder check each driver of LuaSQL for OneLuaPro
against a real database, case by case: the functions of the API, the
handling of errors, transactions, data types, parameters, closing and the
behavior after a lost connection. They test what the fork adds to LuaSQL
or changes in it, and they are run after every change to a driver, before
it is committed.

LuaSQL for OneLuaPro has three kinds of tests:

  tests/    The test bench of upstream LuaSQL: the common API of all
            drivers. Still in use, extended by the fork.

  checks/   This folder: one functional test per driver of the fork,
            short enough to run after every change.

  stress/   The stress test suite: the drivers under load for minutes or
            hours, with many threads, errors and killed sessions, looking
            for crashes, leaks and wrong data. See stress/README.md.

Files
-----

  oci8.lua        luasql.oci8 against an Oracle database
  sqlite3.lua     luasql.sqlite3 with a database file (by default in the
                  folder of TEMP)
  duckdb.lua      luasql.duckdb with a database file (by default in the
                  folder of TEMP)
  duckdb_extensions.lua
                  the extensions built into luasql.duckdb (parquet, json,
                  excel, fts, spatial, vss, the scanners of SQLite,
                  PostgreSQL, MySQL and ODBC, httpfs, azure, aws); the
                  scenarios that need the network, credentials or another
                  DBMS run only with their environment variables. The one
                  exception to one file per driver.
  firebird.lua    luasql.firebird against a Firebird server
  postgres.lua    luasql.postgres against a PostgreSQL server
  mysql.lua       luasql.mysql against a MariaDB server
  odbc.lua        luasql.odbc against PostgreSQL and MariaDB, through ODBC
                  data sources (DSN)
  ado.lua         luasql.ado against PostgreSQL and MariaDB, through the OLE
                  DB provider for ODBC (MSDASQL) and the same data sources
  bench_oci8.lua  not a test but a benchmark of luasql.oci8: short queries
                  and large results, e.g. to compare values of the option
                  prefetch

A new driver gets a file of its own here, named after the driver, and a
line in this list.

Running a check
---------------

The head of each file describes how it is called, which environment
variables it reads (connection, user, password) and what else it needs,
e.g. the Lua module argparse or a client library. Run the checks from the
root of the repository, e.g.

  lua checks/sqlite3.lua
  lua checks/postgres.lua --scenario transactions

Passwords come from environment variables only; never put them on the
command line. Most checks run in scenarios: --scenario <name> runs only the
scenarios named, --keep keeps the test objects in the database.

A check ends with the exit code 0 if all cases passed. Any other exit code
means that a case failed or that the check could not run, e.g. after a
wrong call, missing environment variables, a driver that cannot be loaded
or a connect that fails; the output says which.
