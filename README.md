# LuaSQL (fork of lunarmodules/luasql)

This repository is a fork of [LuaSQL](https://github.com/lunarmodules/luasql) by the Lunar Modules project. It follows upstream closely and is merged with it regularly; the plain `README` next to this file is the one of upstream and stays unchanged. Most of the work on the fork was done with the help of an AI coding assistant (Claude, by Anthropic): a human reviewed, built and tested every change, and the commits name the assistant in their trailers.

LuaSQL is a simple interface from Lua to a DBMS (Database Management System). It enables a Lua program to:

- connect to ODBC, ADO, Oracle, MySQL/MariaDB, SQLite, DuckDB, Firebird and PostgreSQL databases;
- execute arbitrary SQL statements;
- retrieve results in a row-by-row cursor fashion.

The [upstream documentation](https://lunarmodules.github.io/luasql/) describes the common API. The fork reworks all these drivers: following upstream pull request [#209](https://github.com/lunarmodules/luasql/pull/209), it adds prepared statements (`conn:prepare`) with typed parameters to every driver except ADO, which on purpose binds no parameters. Each driver uses the client library of its DBMS correctly and covers it well, but does not try to improve it: where the DBMS or its client library behaves unexpectedly, the documentation says so instead of the driver hiding it. The fork also adds a `CMakeLists.txt` for Windows, with the paths of the client libraries as CMake cache variables, and is shipped with the [OneLuaPro](https://github.com/OneLuaPro) distribution for Windows. This file gives an overview of the fork; the details are in its manual (see [Documentation](#documentation)).


## Differences from lunarmodules/luasql

The fork changes the behavior of the drivers where this makes the LuaSQL API as uniform as possible across them. Common to all drivers:

- **Errors** follow the section "Error handling" of the LuaSQL manual: a wrong use of the API raises an error, a failure in the database or the client library returns `nil` and a message; `commit`, `rollback` and `setautocommit` return `false` and a message on failure; `close` returns `false` only if the object is already closed or still has open objects of its own.
- **The number of rows a statement has changed is an integer** (LuaSQL mostly returns a float).

Each driver lists its own differences, those without an error message first, at the end of its topic in the manual: [Oracle](doc/ldoc/manual/03-oracle.md), [SQLite](doc/ldoc/manual/04-sqlite3.md), [DuckDB](doc/ldoc/manual/05-duckdb.md), [Firebird](doc/ldoc/manual/06-firebird.md), [PostgreSQL](doc/ldoc/manual/07-postgres.md), [MySQL/MariaDB](doc/ldoc/manual/08-mysql.md), [ODBC](doc/ldoc/manual/09-odbc.md) and [ADO](doc/ldoc/manual/10-ado.md); the changes common to all drivers are in the [introduction](doc/ldoc/manual/01-introduction.md).


## Testing

- [`checks/`](checks/README.txt): functional tests of the fork, one file per driver; the head of each file describes its call and the environment variables it reads.
- [`tests/`](tests/): the test bench of upstream LuaSQL, still in use and extended by the fork; run it in `tests/` as `lua test.lua <driver> [<arguments>]`, for most drivers with the connection taken from the same environment variables as `checks/`.
- [`stress/`](stress/README.md): a long-running test of the robustness of the drivers, with backends for all drivers of the fork.


## Documentation

The documentation is published at [oneluapro.github.io/luasql](https://oneluapro.github.io/luasql/) and built anew on every push to `master`.

The reference and the manual are written for [LDoc](https://github.com/lunarmodules/LDoc): the doc comments in the sources under `src/` describe the API, and [`doc/ldoc/`](doc/ldoc/) holds the topics of the manual, the examples, the configuration and the style. With the CMake option `LUASQL_BUILD_DOC` (on by default) the build generates the HTML and installs it to `share/doc/luasql`; to generate it by hand, run from the root of the repository:

```CMD
ldoc -c doc/ldoc/config.ld -d <output directory> .
```

The HTML pages under `doc/us/` and its translations are the documentation of upstream LuaSQL and stay unchanged.


## License

LuaSQL is free software under the MIT license, see [`LICENSE`](LICENSE); its authors are listed in [`AUTHORS`](AUTHORS). The license text of upstream is in [`doc/us/license.html`](doc/us/license.html).
