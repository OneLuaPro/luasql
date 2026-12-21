/*
** LuaSQL, Oracle driver
** Authors: Tomas Guisasola, Leonardo Godinho
** See Copyright Notice in license.html
*/

/***
Oracle driver of LuaSQL.

`luasql.oci8` connects Lua to Oracle databases through OCI, the Oracle Call
Interface of the Oracle Instant Client. It implements the common LuaSQL
objects (@{environment}, @{connection}, @{cursor}) and prepared statements
(@{statement}), plus the additions of this fork: driver options, typed
parameters that stay bound and `statement:reset`.

The driver needs the DLLs of Oracle Instant Client 23 (64-bit). If they are
not found, `require` raises an error that names the missing `oci.dll`; on
Windows it also refuses an older Oracle client found first, unless the
environment variable `LUASQL_OCI8_CLIENTCHECK` is `warn`. The
@{03-oracle.md|Oracle topic} describes the setup, the data types and the
behavior of Oracle that is worth knowing.

All objects follow the same rules:

- A call that fails in the database returns `nil` (or `false`) and an error
  message. The message starts with `LuaSQL:`, except most messages of
  `close` (e.g. `There are open cursors`); errors of the server contain
  their `ORA-` code. A wrong use of the API raises an error instead: a closed
  object, an argument of the wrong type, an invalid parameter.
- An object is closed by its `close` method, by a to-be-closed variable
  (`<close>`) or by the garbage collector.
- An object can be closed only after the objects it created: an environment
  after its connections, a connection after its cursors and statements.

Besides the function @{oci8} and the table @{type}, the module holds the
strings `_VERSION` (e.g. `"LuaSQL 2.8.1 (for Lua 5.5)"`), `_COPYRIGHT` and
`_DESCRIPTION`.

@module luasql.oci8
@usage
local driver = require "luasql.oci8"
local env  = assert(driver.oci8())
local conn = assert(env:connect("dbhost:1521/FREEPDB1", "scott",
                                os.getenv("ORACLE_PASSWORD")))
local cur  = assert(conn:execute("SELECT id, name FROM emp ORDER BY id"))
local id, name = cur:fetch()
while id do
  print(id, name)
  id, name = cur:fetch()
end
conn:close()
env:close()
*/

/***
Creates an environment.

The environment holds the OCI environment of the driver. Create one per Lua
state, i.e. one per thread, and open any number of connections on it. It is
created with `OCI_THREADED`, so several Lua states (e.g. lanes of Lua Lanes)
can use the driver at the same time, each with its own environment.

@function oci8
@treturn[1] environment the new environment
@treturn[2] nil
@treturn[2] string error message
@usage local env = assert(require("luasql.oci8").oci8())
*/

/***
Type constants for parameters.

A parameter of @{statement:execute} or @{connection:execute} is a plain Lua
value or a pair `{value, type}` with one of these constants. A plain value is
bound by its Lua type only, never by its content: an integer as `int`, a
float as `number`, a string as `string`, a boolean as `boolean`. The pair is
for what the Lua type does not say: binary data, dates and times, or a type
wanted on purpose. `type.null` is NULL, alone or as the value of a pair
(`{T.null, T.binary}`). Reading a field that does not exist raises an error,
so a misspelled type is found at once. The
@{02-prepared-statements.md|topic on prepared statements} explains the rules.

@table type
@field int an integer; a float only if its value is integral, e.g.
`{3.0, T.int}`. Bound as a 64-bit integer, exact
@field number a float (or an integer), bound as a double; Oracle keeps 15
significant digits. Infinity and NaN are bound as `BINARY_DOUBLE`
@field string a string of any length, also into `CLOB` columns; an embedded
`"\0"` is kept
@field boolean `true` or `false`, bound as the text `'1'` or `'0'`; not
accepted by a `BOOLEAN` parameter in a PL/SQL block (`PLS-00306`)
@field date a string `"YYYY-MM-DD"` or `"YYYY-MM-DD HH24:MI:SS"`, with a
leading minus sign for years before Christ
@field time a string `"HH24:MI:SS"`, bound as text: Oracle has no `TIME`
type
@field timestamp a string `"YYYY-MM-DD HH24:MI:SS"` with an optional
fraction of a second, e.g. `".500000"`; without time zone
@field binary a string of bytes, bound unchanged as `RAW`, also into `BLOB`
columns
@field null NULL: a special value, not a number, the same in all drivers;
alone or as the value of a pair
@usage
local T = require("luasql.oci8").type
stmt:execute{ 42, "Grüße", {"2026-11-07", T.date}, {data, T.binary}, T.null }
*/


/***
An environment, created by @{oci8}.

It opens connections. It can be closed only after all of its connections.
@type environment
*/

/***
A connection to a database, created by @{environment:connect}.

It runs SQL statements, prepares statements and controls transactions. It can
be closed only after all of its cursors and statements.
@type connection
*/

/***
A cursor over the rows of a query, created by @{connection:execute} or
@{statement:execute}.

It is closed automatically after its last row.
@type cursor
*/

/***
A prepared statement, created by @{connection:prepare}.

It runs the same SQL statement many times, with parameters. Parameters stay
bound to the statement, as in OCI: a placeholder keeps its value until it is
bound again, @{statement:reset} is called or the statement is closed. The
@{02-prepared-statements.md|topic on prepared statements} explains this in
detail.
@type statement
*/

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <math.h>

#ifdef _WIN32
#define strdup _strdup
#include <windows.h>
#endif

#include "oci.h"
#include "oratypes.h"
#include "ociapr.h"
#include "ocidem.h"

#include "lua.h"
#include "lauxlib.h"

#include "luasql.h"

#define LUASQL_ENVIRONMENT_OCI8 "Oracle environment"
#define LUASQL_CONNECTION_OCI8 "Oracle connection"
#define LUASQL_CURSOR_OCI8 "Oracle cursor"
#define LUASQL_STATEMENT_OCI8 "Oracle statement"
/* client character set is AL32UTF8 (see create_environment):
   at most 4 bytes per character */
#define CLIENT_MAX_CHAR_BYTES 4
/* internal type code of UROWID columns; ocidfn.h has no SQLT_ name for it */
#define OCI8_UROWID 208
/* JSON columns (SQLT_JSON, Oracle 21c and later) are fetched as BLOB: OCI
   delivers the JSON text in UTF-8, read in bytes. As CLOB, OCI fails with
   ORA-22831 on text outside the BMP longer than its own prefetch. */
#ifdef SQLT_JSON
#define OCI8_IS_JSON(t) ((t) == SQLT_JSON)
#else
#define OCI8_IS_JSON(t) 0
#endif

typedef struct {
	short         closed;
	int           conn_counter;
	OCIEnv       *envhp;
	OCIError     *errhp; /* !!! */
} env_data;

/* values of the connection option "numbers"; index into number_modes[] */
#define NUMBER_FLOAT 0  /* legacy: NUMBER read as double */
#define NUMBER_EXACT 1  /* integer if integral and in range, else exact float */
static const char *const number_modes[] = { "float", "exact", NULL };

/* default of the connection option "prefetch": rows OCI fetches ahead per
   round trip; the OCI default is very small */
#define PREFETCH_DEFAULT 100
/* the largest value OCI accepts is MINSWORDMAXVAL (oratypes.h); above it
   every query fails with ORA-01063 */
/* default of the connection option "lobprefetch": size of the LOB data OCI
   sends with each row of a CLOB, NCLOB, JSON or BLOB column (UTF-16 units
   for CLOB and NCLOB, bytes for BLOB and JSON); a value that fits needs no
   read round trip of its own. Off by default: with a size, OCI fails with
   ORA-22831 reading a CLOB or NCLOB longer than the size whose prefetched
   part ends inside a surrogate pair (client 23.26). */
#define LOBPREFETCH_DEFAULT 0
/* OCI fetches the rows of a result with a LOB, JSON or VECTOR column one by
   one, whatever OCI_ATTR_PREFETCH_ROWS, so the driver fetches such results
   in blocks of rows (array fetch): as many rows per fetch call as the option
   "prefetch", but the define buffers of a block take at most BLOCK_BYTES, so
   a wide row gives fewer rows per block, at least one. Other results are
   fetched one row per call, as before. */
#define BLOCK_BYTES ((size_t)16 * 1024 * 1024)

typedef struct {
	short         closed;
	short         loggedon;
	short         auto_commit;        /* 0 for manual commit */
        int           number_mode;        /* NUMBER_FLOAT or NUMBER_EXACT */
	ub4           prefetch;           /* OCI_ATTR_PREFETCH_ROWS of queries */
	int           cur_counter;        /* number of open cursors */
	int           stmt_counter;       /* number of open statements */
	int           env;                /* reference to environment */
	OCISvcCtx    *svchp;              /* service handle */
	OCIError     *errhp;              /* !!! */
	OCIServer    *srvhp;              /* server handle (OCIServerAttach) */
	OCISession   *authp;              /* user session (OCISessionBegin) */
#ifdef OCI_ATTR_CALL_TIMEOUT
	ub4           calltimeout;        /* OCI_ATTR_CALL_TIMEOUT in ms, 0 = none */
#endif
#ifdef OCI_ATTR_LOBPREFETCH_SIZE
	ub4           lobprefetch;        /* option "lobprefetch", 0 = off */
#endif
} conn_data;

/*
** Handle for the OCIDateTime* conversions: with the user session handle
** OCI uses the session time zone (also after ALTER SESSION SET
** TIME_ZONE) for TIMESTAMP WITH LOCAL TIME ZONE; with the environment
** handle it uses the time zone the client had when the environment was
** created.
*/
#define OCI8_DTHNDL(conn, env) \
	((conn)->authp ? (dvoid *)(conn)->authp : (dvoid *)(env)->envhp)

typedef struct {
	short       closed;
    OCIStmt    *stmthp;      /* statement handle, OCIStmtPrepare2 */
    OCIError   *errhp;      
    int         conn;        /* reference to connection in registry */
    ub2         type;        /* OCI_STMT_SELECT or DML */
    int         cursor_open; /* bool: 1 = cursor active, 0 = none */
    int         sql;         /* reference to the SQL text (for reset) */
    int         binds;       /* reference to the table of bind slots */
} stmt_data;

typedef union {
	lua_Integer     i;
	char   *s;
	double  d;
	ub1     b;
	float   f;
        OCINumber num;
#ifdef SQLT_DAT
	OCIDate date;
#endif
#ifdef SQLT_TIMESTAMP
	OCIDateTime *datetime;
#endif
#ifdef SQLT_INTERVAL_YM
	OCIInterval *interval;
#endif
#ifdef SQLT_VEC
	OCIVector *vector;
#endif
} column_value;

/*
** One bound parameter. OCI keeps a binding on the statement handle until
** the same placeholder is bound again or the statement is released, and
** reads the value at every execute. So the slot lives as long as the
** binding: it is a Lua userdata in the statement's bind table
** (binds[key] = slot), and a Lua string it points to is anchored there
** too (binds[slot] = string).
*/
typedef struct {
	column_value val;
	sb2          ind;    /* indicator: 0 = value, -1 = NULL */
	ub2          type;   /* external type of the binding */
	OCIBind     *bindp;
} bind_slot;

/*
** What binding a parameter needs besides the parameter itself.
*/
typedef struct {
	OCIStmt    *stmthp;
	OCIError   *errhp;
	conn_data  *conn;
	env_data   *env;
	int         binds_idx;   /* stack index of the table of bind slots */
} bind_ctx;

static void free_bind_table (lua_State *L, int idx);
static int bind_table (lua_State *L, bind_ctx *ctx, int tbl_idx);
static int bind_args (lua_State *L, bind_ctx *ctx, int first, int last);


/*
** One column of a result. The define buffers hold a block of rows (see
** BLOCK_BYTES): buf has size bytes per row, a value or, for a descriptor
** column (dtype != 0), the pointer to its descriptor; null and rlen have
** one entry per row.
*/
typedef struct {
	ub2           type;    /* database type */
	text         *name;    /* column name */
	ub4           namelen; /* column name length */
	ub2           max;     /* maximum size */
	sb2          *null;    /* indicators, one per row of the block */
	ub2          *rlen;    /* returned lengths (text and RAW), one per row */
	ub1           lfprec;  /* interval: leading field precision */
	ub1           fsprec;  /* interval: fractional second precision */
	ub4           dtype;   /* OCI_DTYPE_ of a descriptor column, else 0 */
	sb4           size;    /* bytes of one value in buf */
	char         *buf;     /* the values of the block */
	OCIDefine    *define;  /* define handle */
} column_data;


typedef struct {
	short         closed;
	int           conn;               /* reference to connection */
	int           numcols;            /* number of columns */
	int           colnames, coltypes; /* reference to column info tables */
	int           curr_tuple;         /* next tuple to be read */
	char         *text;               /* text of SQL statement */
	OCIStmt      *stmthp;             /* statement handle */
	OCIError     *errhp;              /* !!! */
	column_data  *cols;               /* array of columns */
	int           stmt_ref;           /* registry ref to parent stmt_data when stmthp
	                                     is borrowed (stmt:execute path), else LUA_NOREF */
	int           number_mode;        /* copied from the connection at creation */
	short         has_lobs;           /* 1 if there is a CLOB, BLOB or JSON column */
	short         blocks;             /* 1 if fetched in blocks (LOB, JSON, VECTOR) */
	short         last_block;         /* 1 if OCI_NO_DATA came with the block */
	ub4           rows;               /* rows per fetch call (the block) */
	ub4           nrows;              /* rows in the current block */
	ub4           row;                /* current row in the block */
	ub4           freed;              /* rows of the block whose temporary
	                                     LOBs are freed */
	int           binds;              /* registry ref to the bind slots of a
	                                     conn:execute with parameters, else LUA_NOREF */
} cur_data;


static int checkerr (lua_State *L, sword status, OCIError *errhp);
/* OCI_SUCCESS_WITH_INFO is a success: the call did its work, the warning
   is not passed on (topic 4 of the decisions for all drivers) */
#define OCI8_FAILED(s) ((s) != OCI_SUCCESS && (s) != OCI_SUCCESS_WITH_INFO)
#define ASSERT(L,exp,err) {sword s = exp; if (OCI8_FAILED (s)) return checkerr (L, s, err);}


/*
** Check for valid environment.
*/
static env_data *getenvironment (lua_State *L) {
	env_data *env = (env_data *)luaL_checkudata (L, 1, LUASQL_ENVIRONMENT_OCI8);
	luaL_argcheck (L, env != NULL, 1, LUASQL_PREFIX"environment expected");
	if (env->closed)
		luaL_error (L, LUASQL_PREFIX"environment is closed");
	return env;
}


/*
** Check for valid connection.
*/
static conn_data *getconnection (lua_State *L) {
	conn_data *conn = (conn_data *)luaL_checkudata (L, 1, LUASQL_CONNECTION_OCI8);
	luaL_argcheck (L, conn != NULL, 1, LUASQL_PREFIX"connection expected");
	if (conn->closed)
		luaL_error (L, LUASQL_PREFIX"connection is closed");
	return conn;
}


/*
** Check for valid cursor.
*/
static cur_data *getcursor (lua_State *L) {
	cur_data *cur = (cur_data *)luaL_checkudata (L, 1, LUASQL_CURSOR_OCI8);
	luaL_argcheck (L, cur != NULL, 1, LUASQL_PREFIX"cursor expected");
	if (cur->closed)
		luaL_error (L, LUASQL_PREFIX"cursor is closed");
	return cur;
}

/*
** Check for valid statement.
*/
static stmt_data *getstatement (lua_State *L) {
	stmt_data *stmt = (stmt_data *)luaL_checkudata (L, 1, LUASQL_STATEMENT_OCI8);
	luaL_argcheck (L, stmt != NULL, 1, LUASQL_PREFIX"statement expected");
	if (stmt->closed)
		luaL_error (L, LUASQL_PREFIX"statement is closed");
	return stmt;
}


/*
** Retrieve the environment from a connection's registry reference.
** The connection stores a Lua registry ref to its parent environment;
** this helper dereferences it and returns the env_data pointer.
*/
static env_data *getenvfromconn (lua_State *L, conn_data *conn) {
	env_data *env;
	lua_rawgeti (L, LUA_REGISTRYINDEX, conn->env);
	if (!lua_isuserdata (L, -1))
		luaL_error (L, LUASQL_PREFIX"invalid environment in connection!");
	env = (env_data *)lua_touserdata (L, -1);
	lua_pop (L, 1);
	return env;
}


/*
** Push the first error record of the error handle, with the LuaSQL
** prefix; return 0 and push nothing if the handle holds none.
*/
static int push_errorrecord (lua_State *L, OCIError *errhp) {
	text errbuf[OCI_ERROR_MAXMSG_SIZE2];
	sb4 errcode = 0;
	errbuf[0] = '\0';
	if (OCIErrorGet (errhp, (ub4) 1, (text *) NULL, &errcode, errbuf,
			(ub4) sizeof (errbuf), OCI_HTYPE_ERROR) != OCI_SUCCESS
			|| errcode == 0)
		return 0;
	lua_pushstring (L, LUASQL_PREFIX);
	lua_pushstring (L, (const char *)errbuf);
	lua_concat (L, 2);
	return 1;
}


/*
** Push nil plus an error message; always two values.
*/
static int checkerr (lua_State *L, sword status, OCIError *errhp) {
	lua_pushnil (L);
	switch (status) {
		case OCI_SUCCESS_WITH_INFO:
			lua_pushstring (L, LUASQL_PREFIX"Success with info!");
			break;
		case OCI_NEED_DATA:
			lua_pushstring (L, LUASQL_PREFIX"OCI_NEED_DATA");
			break;
		case OCI_NO_DATA:
			lua_pushstring (L, LUASQL_PREFIX"OCI_NODATA");
			break;
		case OCI_ERROR:
			if (!push_errorrecord (L, errhp))
				lua_pushstring (L, LUASQL_PREFIX);
			break;
		case OCI_INVALID_HANDLE:
			lua_pushstring (L, LUASQL_PREFIX"OCI_INVALID_HANDLE");
			break;
		case OCI_STILL_EXECUTING:
			lua_pushstring (L, LUASQL_PREFIX"OCI_STILL_EXECUTE");
			break;
		case OCI_CONTINUE:
			lua_pushstring (L, LUASQL_PREFIX"OCI_CONTINUE");
			break;
		default:
			/* A status that OCI does not document. After a lost
			   connection OCILobRead2 and OCILobFreeTemporary return 1041
			   (the code of ORA-01041), and the error handle holds the
			   error of the connection (ORA-03113 and the like): report
			   that record. Not OCI_SUCCESS: callers check for an error
			   first, so it does not come here. */
			if (!push_errorrecord (L, errhp))
				lua_pushfstring (L, LUASQL_PREFIX"unexpected OCI status %d",
					(int)status);
			break;
	}
	return 2;
}


/*
** Push false plus an error message, for the functions without a result
** of their own (commit, rollback, setautocommit), as the LuaSQL manual
** requires; all other functions return nil plus the message.
*/
static int checkerr_false (lua_State *L, sword status, OCIError *errhp) {
	int n = checkerr (L, status, errhp);   /* nil, message */
	lua_pushboolean (L, 0);
	lua_replace (L, -n - 1);
	return n;
}


/*
** Copy the column name to the column structure and convert it to lower case.
** Returns 0 if there is no memory for it.
*/
static int copy_column_name (column_data *col, text *name) {
	unsigned int i;
	col->name = (text *)malloc (col->namelen);
	if (col->name == NULL && col->namelen > 0)
		return 0;
	memcpy (col->name, name, col->namelen);
	for (i = 0; i < col->namelen; i++)
		col->name[i] = tolower (col->name[i]);
	return 1;
}

/*
** Push nil and the message for a buffer that could not be allocated.
*/
static int out_of_memory (lua_State *L) {
	lua_pushnil (L);
	lua_pushliteral (L, LUASQL_PREFIX"out of memory");
	return 2;
}

/*
** Describe one column: name, type and what one value takes in the define
** buffer (size, descriptor type). All columns are described before the
** rows of a block are known. Returns 0, or 2 (nil and message).
*/
static int describe_column (lua_State *L, cur_data *cur, int i, OCIParam *param) {
	/* column index ranges from 1 to numcols */
	/* C array index ranges from 0 to numcols-1 */
	column_data *col = &(cur->cols[i-1]);
	text *name;

	ASSERT (L, OCIAttrGet (param, OCI_DTYPE_PARAM,
		(dvoid *)&(name), (ub4 *)&(col->namelen),
		OCI_ATTR_NAME, cur->errhp), cur->errhp);
	if (!copy_column_name (col, name))
		return out_of_memory (L);

	ASSERT (L, OCIAttrGet (param, OCI_DTYPE_PARAM,
		(dvoid *)&(col->type), (ub4 *)0, OCI_ATTR_DATA_TYPE,
		cur->errhp), cur->errhp);

	col->dtype = 0;
	col->size = 0;
	switch (col->type) {
		case SQLT_VCS:
		case SQLT_AFC:
		case SQLT_AVC:
		case SQLT_CHR:
		case SQLT_RID:
		case SQLT_RDD:
		case OCI8_UROWID:
		case SQLT_STR:
			/* OCI_ATTR_DATA_SIZE counts bytes in the server's (national)
			   character set, so a value has at most that many characters;
			   each needs at most CLIENT_MAX_CHAR_BYTES on the client */
			ASSERT (L, OCIAttrGet (param, OCI_DTYPE_PARAM,
				(dvoid *)&(col->max), 0, OCI_ATTR_DATA_SIZE,
				cur->errhp), cur->errhp);
			col->size = (sb4)col->max * CLIENT_MAX_CHAR_BYTES;
			break;
		case SQLT_BIN:
			/* RAW: OCI_ATTR_DATA_SIZE is the maximum length in bytes;
			   no character set conversion */
			ASSERT (L, OCIAttrGet (param, OCI_DTYPE_PARAM,
				(dvoid *)&(col->max), 0, OCI_ATTR_DATA_SIZE,
				cur->errhp), cur->errhp);
			col->size = (sb4)col->max;
			break;
#ifdef SQLT_DAT
		case SQLT_DAT:
			col->size = (sb4)sizeof (OCIDate);
			break;
#endif
#ifdef SQLT_TIMESTAMP
		case SQLT_TIMESTAMP:
			col->dtype = OCI_DTYPE_TIMESTAMP;
			break;
#endif
#ifdef SQLT_TIMESTAMP_TZ
		case SQLT_TIMESTAMP_TZ:
			col->dtype = OCI_DTYPE_TIMESTAMP_TZ;
			break;
#endif
#ifdef SQLT_TIMESTAMP_LTZ
		case SQLT_TIMESTAMP_LTZ:
			col->dtype = OCI_DTYPE_TIMESTAMP_LTZ;
			break;
#endif
#ifdef SQLT_INTERVAL_YM
		case SQLT_INTERVAL_YM:
		case SQLT_INTERVAL_DS: {
			/* keep the precisions of the column, so pushvalue gives the same
			   text as TO_CHAR and SQL*Plus; in the select-list describe
			   OCI_ATTR_PRECISION is an sb2 and OCI_ATTR_SCALE an sb1 */
			sb2 prec = 0;
			sb1 scale = 0;
			ASSERT (L, OCIAttrGet (param, OCI_DTYPE_PARAM, (dvoid *)&prec,
				(ub4 *)0, OCI_ATTR_PRECISION, cur->errhp), cur->errhp);
			ASSERT (L, OCIAttrGet (param, OCI_DTYPE_PARAM, (dvoid *)&scale,
				(ub4 *)0, OCI_ATTR_SCALE, cur->errhp), cur->errhp);
			col->lfprec = (ub1)prec;
			col->fsprec = (ub1)scale;
			col->dtype = col->type == SQLT_INTERVAL_YM ? OCI_DTYPE_INTERVAL_YM
			                                           : OCI_DTYPE_INTERVAL_DS;
			break;
		}
#endif
		case SQLT_NUM:
		case SQLT_FLT:
		case SQLT_INT:
		        /* case SQLT_UIN: */
			col->size = cur->number_mode == NUMBER_EXACT
				? (sb4)sizeof (OCINumber) : (sb4)sizeof (double);
			break;
#ifdef SQLT_VEC
		case SQLT_VEC:
			/* VECTOR (Oracle 23ai): fetched natively into a descriptor and
			   converted to text on the client (push_vector); fetched as
			   CLOB it would cost a temporary LOB per row */
			col->dtype = OCI_DTYPE_VECTOR;
			cur->blocks = 1;
			break;
#endif
#ifdef SQLT_JSON
		case SQLT_JSON:
#endif
		case SQLT_BLOB:
		case SQLT_CLOB:
			col->dtype = OCI_DTYPE_LOB;
			cur->has_lobs = 1;
			cur->blocks = 1;
			break;
#ifdef SQLT_IBFLOAT
		case SQLT_IBFLOAT:
			col->size = (sb4)sizeof (float);
			break;
		case SQLT_IBDOUBLE:
			col->size = (sb4)sizeof (double);
			break;
#endif
#ifdef SQLT_BOL
		case SQLT_BOL:
			col->size = (sb4)sizeof (ub1);
			break;
#endif
		default:
			lua_pushnil (L);
			lua_pushfstring (L, LUASQL_PREFIX"unsupported column type %d (column %d)",
				(int)col->type, i);
			return 2;
	}
	if (col->dtype != 0)
		col->size = (sb4)sizeof (dvoid *);
	if (col->size < 1)
		col->size = 1;   /* a column of length 0, e.g. SELECT '' */
	return 0;
}

/*
** Rows per fetch call: 1, or for a result with a LOB, JSON or VECTOR column
** the option "prefetch", as far as the define buffers of the block stay
** within BLOCK_BYTES (see there).
*/
static ub4 block_rows (cur_data *cur, conn_data *conn) {
	size_t row = 0;
	size_t n;
	int i;

	if (!cur->blocks || conn->prefetch < 2)
		return 1;
	for (i = 0; i < cur->numcols; i++)
		row += (size_t)cur->cols[i].size + sizeof (sb2) + sizeof (ub2);
	n = row > 0 ? BLOCK_BYTES / row : 1;
	if (n < 1)
		n = 1;
	return n < (size_t)conn->prefetch ? (ub4)n : conn->prefetch;
}

/*
** Allocate the define buffers of one column for the rows of a block and
** define them: values or descriptors, indicators and, for text and RAW,
** the lengths.
*/
static int define_column (lua_State *L, cur_data *cur, int i, env_data *env,
                          conn_data *conn) {
	column_data *col = &(cur->cols[i-1]);
	ub4 n = cur->rows;
	ub4 r;
	ub2 ext;     /* external type of the define */
	int lengths = 0;

	switch (col->type) {
		case SQLT_BIN:
			ext = SQLT_BIN;
			lengths = 1;
			break;
#ifdef SQLT_DAT
		case SQLT_DAT:
			ext = SQLT_ODT;
			break;
#endif
		case SQLT_NUM:
		case SQLT_FLT:
		case SQLT_INT:
			ext = cur->number_mode == NUMBER_EXACT ? SQLT_VNU : SQLT_FLT;
			break;
#ifdef SQLT_JSON
		case SQLT_JSON:
			/* JSON: OCI delivers the text (UTF-8) in a BLOB */
			ext = SQLT_BLOB;
			break;
#endif
#ifdef SQLT_IBFLOAT
		case SQLT_IBFLOAT:
			ext = SQLT_BFLOAT;
			break;
		case SQLT_IBDOUBLE:
			ext = SQLT_BDOUBLE;
			break;
#endif
		default:
			if (col->dtype != 0)
				ext = col->type;   /* TIMESTAMP, INTERVAL, VECTOR, LOB */
#ifdef SQLT_BOL
			else if (col->type == SQLT_BOL)
				ext = SQLT_BOL;
#endif
			else {
				ext = SQLT_CHR;    /* text, ROWID */
				lengths = 1;
			}
			break;
	}
	col->null = (sb2 *)calloc (n, sizeof (sb2));
	col->buf = (char *)calloc (n, (size_t)col->size);
	if (lengths)
		col->rlen = (ub2 *)calloc (n, sizeof (ub2));
	if (col->null == NULL || col->buf == NULL || (lengths && col->rlen == NULL))
		return out_of_memory (L);
	for (r = 0; col->dtype != 0 && r < n; r++)
		ASSERT (L, OCIDescriptorAlloc (env->envhp, (dvoid **)col->buf + r,
			col->dtype, (size_t)0, (dvoid **)0), cur->errhp);
	ASSERT (L, OCIDefineByPos (cur->stmthp, &(col->define), cur->errhp,
		(ub4)i, (dvoid *)col->buf, col->size, ext, (dvoid *)col->null,
		col->rlen, (ub2 *)0, OCI_DEFAULT), cur->errhp);
#ifdef OCI_ATTR_LOBPREFETCH_SIZE
	/* LOB prefetch (option "lobprefetch" of the connection at this
	   execute): the length and up to that much data come with the row,
	   so a value that fits needs no read round trip of its own */
	if (col->dtype == OCI_DTYPE_LOB && conn->lobprefetch > 0) {
		ub4 size = conn->lobprefetch;
		boolean yes = TRUE;
		ASSERT (L, OCIAttrSet ((dvoid *)col->define,
			(ub4)OCI_HTYPE_DEFINE, (dvoid *)&size, (ub4)0,
			(ub4)OCI_ATTR_LOBPREFETCH_SIZE, cur->errhp), cur->errhp);
		ASSERT (L, OCIAttrSet ((dvoid *)col->define,
			(ub4)OCI_HTYPE_DEFINE, (dvoid *)&yes, (ub4)0,
			(ub4)OCI_ATTR_LOBPREFETCH_LENGTH, cur->errhp), cur->errhp);
	}
#else
	(void)conn;
#endif
	return 0;
}

/*
** Deallocate column buffers: the descriptors of all rows of the block, the
** values, indicators and lengths.
*/
static void free_column_buffers (lua_State *L, cur_data *cur, int i) {
	/* column index ranges from 1 to numcols */
	/* C array index ranges from 0 to numcols-1 */
	column_data *col = &(cur->cols[i-1]);
	(void)L;
	free (col->name);
	if (col->dtype != 0 && col->buf != NULL) {
		ub4 r;
		for (r = 0; r < cur->rows; r++) {
			dvoid *d = ((dvoid **)col->buf)[r];
			if (d != NULL)
				OCIDescriptorFree (d, col->dtype);
		}
	}
	free (col->buf);
	free (col->null);
	free (col->rlen);
}

/*
** Reading CLOBs: every OCILobRead2 call asks for at most LOB_CHUNK_CHARS
** characters and gets a buffer that holds them in any case, so Oracle never
** has to switch to polling mode. The client character set is AL32UTF8
** (see OCIEnvNlsCreate in create_environment), at most 4 bytes per character.
**
** The value of LOB_CHUNK_CHARS does not affect correctness, only performance:
** each OCILobRead2 call is one round trip to the server, and the result
** buffer grows in steps of at least LOB_CHUNK_BYTES. 16384 characters
** (64 KiB per step) is a compromise between few round trips for large LOBs
** (a 75000 character CLOB needs 5 calls) and little overallocation for short
** ones. Oracle recommends multiples of OCILobGetChunkSize for best
** performance; this has not been measured here and is not used.
**
** For CLOB/NCLOB, Oracle counts lengths and offsets in UTF-16 code units,
** so a surrogate pair counts as 2 and a chunk boundary can fall inside one.
** OCILobRead2 does not split the pair, and read_lob advances by the amount
** actually read (char_amt), not by the amount requested (tested with
** emojis across the 16384 boundary in test_oci8.lua).
*/
#define LOB_CHUNK_CHARS 16384
#define LOB_CHUNK_BYTES ((size_t)LOB_CHUNK_CHARS * CLIENT_MAX_CHAR_BYTES)

/*
** Read a whole LOB and push it as one Lua string. CLOB/NCLOB: length and
** offset count characters, each call asks for LOB_CHUNK_CHARS characters.
** BLOB (binary != 0): they count bytes, each call asks for LOB_CHUNK_BYTES
** bytes, and there is no character set form. In both cases the buffer
** holds the requested amount, so Oracle never switches to polling mode.
** Returns 1 on success, otherwise 2 (nil + message), like pushvalue.
*/
#ifdef SQLT_VEC
/*
** Pushes the text of a VECTOR value, as Oracle writes it (the same text as
** VECTOR_SERIALIZE), converted on the client by OCIVectorToText.
** OCI does not tell the length of the text beforehand; the buffer is
** estimated from the number of dimensions (VECTOR_TEXT_BYTES per
** dimension covers a FLOAT64 value with its comma and, for a SPARSE
** vector, its index) and enlarged if the conversion still fails.
** Returns 1, or 2 (nil and message) on error.
*/
#define VECTOR_TEXT_BYTES 40
#define VECTOR_TEXT_TRIES 3
/* OCIVectorToText (client 23 on) is called through this pointer only. On
   Windows oci.dll is delay-loaded and luaopen_luasql_oci8 resolves the
   function with GetProcAddress, so an older client (loaded with
   LUASQL_OCI8_CLIENTCHECK=warn) leaves it NULL instead of a call that the
   delay-load helper would end with an exception. */
typedef sword (*vectortotext_fn) (OCIVector *, OCIError *, OraText *, ub4 *,
                                  ub4);
#ifdef _WIN32
static vectortotext_fn vector_to_text = NULL;
#else
static vectortotext_fn vector_to_text = (vectortotext_fn)OCIVectorToText;
#endif
static int push_vector (lua_State *L, cur_data *cur, OCIVector *vec) {
	ub4 dim = 0;
	size_t cap;
	char *buf = NULL;
	sword status = OCI_ERROR;
	int tries;

	if (vector_to_text == NULL) {
		lua_pushnil (L);
		lua_pushfstring (L, LUASQL_PREFIX"VECTOR needs Oracle client %d or "
			"later", (int)OCI_MAJOR_VERSION);
		return 2;
	}
	if (OCI8_FAILED (OCIAttrGet ((dvoid *)vec, OCI_DTYPE_VECTOR,
			(dvoid *)&dim, (ub4 *)0, OCI_ATTR_VECTOR_DIMENSION, cur->errhp)))
		dim = 0;
	cap = (size_t)dim * VECTOR_TEXT_BYTES + 64;
	for (tries = 0; tries < VECTOR_TEXT_TRIES; tries++, cap *= 4) {
		ub4 len;
		if (cap > (size_t)UB4MAXVAL)
			break;
		buf = (char *)malloc (cap);
		if (buf == NULL)
			return out_of_memory (L);
		len = (ub4)cap;
		status = vector_to_text (vec, cur->errhp, (OraText *)buf, &len,
			OCI_DEFAULT);
		if (!OCI8_FAILED (status)) {
			lua_pushlstring (L, buf, (size_t)len);
			free (buf);
			return 1;
		}
		free (buf);
	}
	return checkerr (L, status, cur->errhp);
}
#endif

static int read_lob (lua_State *L, cur_data *cur, conn_data *conn,
                     env_data *env, OCILobLocator *loc, int binary) {
	oraub8 lob_len = 0;      /* length in characters (CLOB) or bytes (BLOB) */
	oraub8 offset = 1;       /* position in the same unit, 1-based */
	size_t total = 0;        /* bytes collected so far */
	size_t cap = 0;          /* bytes allocated in out */
	char *out = NULL;
	ub1 csfrm = SQLCS_IMPLICIT;
	sword status;

	status = OCILobGetLength2 (conn->svchp, cur->errhp, loc, &lob_len);
	if (OCI8_FAILED (status))
		return checkerr (L, status, cur->errhp);
	if (lob_len == 0) {
		/* nothing to read; OCILobCharSetForm rejects locators from
		   EMPTY_CLOB() with ORA-22275 */
		lua_pushliteral (L, "");
		return 1;
	}

	if (!binary) {
		status = OCILobCharSetForm (env->envhp, cur->errhp, loc, &csfrm);
		if (OCI8_FAILED (status))
			return checkerr (L, status, cur->errhp);
	}
	while (offset <= lob_len) {
		oraub8 byte_amt = binary ? (oraub8)LOB_CHUNK_BYTES : 0;
		oraub8 char_amt = binary ? 0 : LOB_CHUNK_CHARS;
		oraub8 step;

		if (cap - total < LOB_CHUNK_BYTES) {
			size_t newcap = cap ? cap : LOB_CHUNK_BYTES;
			char *tmp;
			while (newcap - total < LOB_CHUNK_BYTES)
				newcap *= 2;
			tmp = (char *)realloc (out, newcap);
			if (tmp == NULL) {
				free (out);
				lua_pushnil (L);
				lua_pushstring (L, LUASQL_PREFIX"out of memory");
				return 2;
			}
			out = tmp;
			cap = newcap;
		}

		status = OCILobRead2 (conn->svchp, cur->errhp, loc,
			&byte_amt, &char_amt, offset, out + total,
			(oraub8)LOB_CHUNK_BYTES, OCI_ONE_PIECE,
			(void *)0, (OCICallbackLobRead2)0, (ub2)0, csfrm);
		if (status == OCI_NEED_DATA) {
			/* should not happen; leave polling mode so that the session
			   stays usable */
			OCIBreak (conn->svchp, cur->errhp);
			OCIReset (conn->svchp, cur->errhp);
		}
		if (status) {
			free (out);
			return checkerr (L, status, cur->errhp);
		}
		step = binary ? byte_amt : char_amt;   /* progress in offset units */
		if (step == 0) {
			free (out);
			lua_pushnil (L);
			lua_pushstring (L, LUASQL_PREFIX"LOB read made no progress");
			return 2;
		}
		total += (size_t)byte_amt;
		offset += step;
	}

	lua_pushlstring (L, out ? out : "", total);
	free (out);
	return 1;
}


/*
** Push a NUMBER read in exact mode: a Lua integer if the value is integral
** and fits into lua_Integer, otherwise a float converted from the decimal
** text, which gives the correctly rounded double.
** Returns 1 on success, otherwise 2 (nil + message), like pushvalue.
*/
static int push_number_exact (lua_State *L, cur_data *cur,
                              const OCINumber *num) {
	/* fixed decimal point, independent of the session's NLS settings */
	static const char fmt[] = "TM9";
	static const char nls[] = "NLS_NUMERIC_CHARACTERS='.,'";
	text buf[65];                    /* TM9 yields at most 64 characters */
	ub4 buflen = sizeof(buf) - 1;
	boolean is_int = 0;

	ASSERT (L, OCINumberIsInt (cur->errhp, num, &is_int), cur->errhp);
	if (is_int) {
		lua_Integer iv;
		if (!OCI8_FAILED (OCINumberToInt (cur->errhp, num, (uword)sizeof(iv),
				OCI_NUMBER_SIGNED, (void *)&iv))) {
			lua_pushinteger (L, iv);
			return 1;
		}
		/* outside the integer range: continue with the text conversion */
	}
	ASSERT (L, OCINumberToText (cur->errhp, num,
		(const oratext *)fmt, (ub4)(sizeof(fmt) - 1),
		(const oratext *)nls, (ub4)(sizeof(nls) - 1),
		&buflen, buf), cur->errhp);
	buf[buflen] = '\0';
#if LUA_VERSION_NUM >= 503
	if (lua_stringtonumber (L, (const char *)buf) == 0) {
		lua_pushnil (L);
		lua_pushfstring (L, LUASQL_PREFIX"cannot convert NUMBER '%s'",
			(const char *)buf);
		return 2;
	}
#else
	lua_pushnumber (L, (lua_Number)strtod ((const char *)buf, NULL));
#endif
	return 1;
}


/*
** Push a value on top of the stack.
*/
static int pushvalue (lua_State *L, cur_data *cur, int i) {
	/* column index ranges from 1 to numcols */
	/* C array index ranges from 0 to numcols-1 */
	column_data *col = &(cur->cols[i-1]);
	/* the value of the current row of the block */
	char *v = col->buf + (size_t)cur->row * (size_t)col->size;
	if (col->null[cur->row]) {
		/* Oracle NULL => Lua nil */
		lua_pushnil (L);
		return 1;
	}
	switch (col->type) {
		case SQLT_NUM:
		case SQLT_INT:
		case SQLT_FLT:
			if (cur->number_mode == NUMBER_EXACT)
				return push_number_exact (L, cur, (const OCINumber *)v);
			lua_pushnumber (L, *(double *)v);
			break;
		case SQLT_CHR:
		case SQLT_RID:
		case SQLT_RDD:
		case OCI8_UROWID:
		case SQLT_BIN:
		case SQLT_STR:
		case SQLT_VCS:
		case SQLT_AFC:
		case SQLT_AVC:
			lua_pushlstring (L, v, col->rlen[cur->row]);
			break;
#ifdef SQLT_DAT
		case SQLT_DAT: {
			/* YYYY drops the sign of BC years, SYYYY adds a blank to AD
			   years, so SYYYY is used for BC years only */
			text buf[65];
			ub4 buflen = sizeof(buf);
			sb2 year;
			ub1 month, day;
			const char *fmt;
			OCIDateGetDate ((OCIDate *)v, &year, &month, &day);
			fmt = (year < 0) ? "SYYYY-MM-DD HH24:MI:SS"
			                 : "YYYY-MM-DD HH24:MI:SS";
			ASSERT (L, OCIDateToText (cur->errhp, (OCIDate *)v,
			        (const oratext *)fmt, (ub1)strlen (fmt), NULL, 0,
				&buflen, buf), cur->errhp);
			lua_pushstring (L, (char *)(buf));
			break;
		}
#endif
#ifdef SQLT_TIMESTAMP_LTZ
		case SQLT_TIMESTAMP_LTZ:
#endif
#ifdef SQLT_TIMESTAMP_TZ
		case SQLT_TIMESTAMP_TZ:
#endif
#ifdef SQLT_TIMESTAMP
		case SQLT_TIMESTAMP: {
			conn_data *conn;
			env_data *env;
			lua_rawgeti (L, LUA_REGISTRYINDEX, cur->conn);
			conn = lua_touserdata (L, -1);
			lua_pop (L, 1);
			env = getenvfromconn (L, conn);
			text buf[65];
			ub4 buflen = sizeof(buf);
			sb2 year = 0;
			ub1 month, day;
			const char *fmt;
			/* sign only for BC years, as for DATE */
			ASSERT (L, OCIDateTimeGetDate (OCI8_DTHNDL (conn, env), cur->errhp,
				*(OCIDateTime **)v, &year, &month, &day), cur->errhp);
			if (col->type == SQLT_TIMESTAMP_TZ)
				fmt = (year < 0) ? "SYYYY-MM-DD HH24:MI:SS.FF6 TZH:TZM"
				                 : "YYYY-MM-DD HH24:MI:SS.FF6 TZH:TZM";
			else
				fmt = (year < 0) ? "SYYYY-MM-DD HH24:MI:SS.FF6"
				                 : "YYYY-MM-DD HH24:MI:SS.FF6";
			ASSERT (L, OCIDateTimeToText (OCI8_DTHNDL (conn, env), cur->errhp, *(OCIDateTime **)v,
				(const oratext *)fmt, (ub1)strlen (fmt), 6, NULL, 0, &buflen, buf),
				cur->errhp);
			lua_pushstring (L, (char *)(buf));
			break;
		}
#endif
#ifdef SQLT_INTERVAL_YM
		case SQLT_INTERVAL_YM:
		case SQLT_INTERVAL_DS: {
			/* Oracle's own text form, e.g. +01-02 or +01 02:03:04.500000 */
			conn_data *conn;
			env_data *env;
			text buf[64] = { 0 };
			size_t len = 0;
			lua_rawgeti (L, LUA_REGISTRYINDEX, cur->conn);
			conn = lua_touserdata (L, -1);
			lua_pop (L, 1);
			env = getenvfromconn (L, conn);
			ASSERT (L, OCIIntervalToText (env->envhp, cur->errhp,
				*(OCIInterval **)v, col->lfprec, col->fsprec,
				buf, sizeof(buf) - 1, &len), cur->errhp);
			while (len > 0 && buf[len - 1] == '\0')
				len--;   /* in case resultlen counts a terminator */
			lua_pushlstring (L, (char *)buf, len);
			break;
		}
#endif
#ifdef SQLT_VEC
		case SQLT_VEC:
			return push_vector (L, cur, *(OCIVector **)v);
#endif
#ifdef SQLT_JSON
		case SQLT_JSON:
#endif
		case SQLT_BLOB:
		case SQLT_CLOB: {
			conn_data *conn;
			env_data *env;
			lua_rawgeti (L, LUA_REGISTRYINDEX, cur->conn);
			conn = lua_touserdata (L, -1);
			lua_pop (L, 1);
			env = getenvfromconn (L, conn);
			/* JSON is defined as BLOB: UTF-8 text, read in bytes */
			return read_lob (L, cur, conn, env, *(OCILobLocator **)v,
				col->type == SQLT_BLOB || OCI8_IS_JSON(col->type));
		}
#ifdef SQLT_IBFLOAT
		case SQLT_IBFLOAT:
			lua_pushnumber (L, (lua_Number)*(float *)v);
			break;
		case SQLT_IBDOUBLE:
			lua_pushnumber (L, (lua_Number)*(double *)v);
			break;
#endif
#ifdef SQLT_BOL
		case SQLT_BOL:
			lua_pushboolean (L, *(ub1 *)v != 0);
			break;
#endif
		default:
			luaL_error (L, LUASQL_PREFIX"unexpected error");
	}
	return 1;
}

/*
** Free the temporary LOBs of the rows of the block before row upto that are
** not freed yet. Expressions such as TO_CLOB(...) or RPAD(clob, ...) deliver
** temporary LOBs, which live until they are freed explicitly or the session
** ends; the next fetch would overwrite the locators and orphan them. A
** block holds up to one per row and LOB column. Best effort: errors are
** ignored.
*/
static void free_temp_lobs (lua_State *L, cur_data *cur, ub4 upto) {
	conn_data *conn;
	env_data *env;
	ub4 r, from;
	int i;

	if (!cur->has_lobs || cur->freed >= upto)
		return;
	from = cur->freed;
	cur->freed = upto;
	lua_rawgeti (L, LUA_REGISTRYINDEX, cur->conn);
	conn = (conn_data *)lua_touserdata (L, -1);
	lua_pop (L, 1);
	if (conn == NULL || conn->closed)
		return;   /* session gone: the server has dropped its temporary LOBs */
	env = getenvfromconn (L, conn);
	for (r = from; r < upto; r++)
		for (i = 0; i < cur->numcols; i++) {
			column_data *col = &(cur->cols[i]);
			OCILobLocator *loc;
			boolean is_temp = 0;
			/* JSON is fetched as BLOB; a stress test showed no temporary
			   LOBs piling up even without this release, it is kept as a
			   safeguard */
			if (col->dtype != OCI_DTYPE_LOB || col->null[r])
				continue;
			loc = ((OCILobLocator **)col->buf)[r];
			if (loc != NULL && OCILobIsTemporary (env->envhp, cur->errhp,
					loc, &is_temp) == OCI_SUCCESS && is_temp)
				OCILobFreeTemporary (conn->svchp, cur->errhp, loc);
		}
}

/*
** Closes the cursor and nullify all structure fields.
*/
static void cur_nullify (lua_State *L, cur_data *cur) {
	int i;
	conn_data *conn;

	/* temporary LOBs need the connection, so free them first, also those
	   of the rows of the block not read */
	free_temp_lobs (L, cur, cur->nrows);

	/* Deallocate buffers. */
	for (i = 1; i <= cur->numcols; i++) {
		free_column_buffers (L, cur, i);
	}
	free (cur->cols);
	cur->cols = NULL;
	free (cur->text);
	cur->text = NULL;

	/* Nullify structure fields. */
	cur->closed = 1;
	if (cur->stmthp) {
		if (cur->stmt_ref != LUA_NOREF) {
			/*
			** This cursor was created by stmt:execute(): the stmthp is owned by the
			** parent stmt_data and must be released via OCIStmtRelease (New API)
			** during stmt:close(). Here we will clear the cursor_open flag on
			** the parent so it can be re-executed, then remove our reference.
			*/
			stmt_data *parent_stmt;
			lua_rawgeti(L, LUA_REGISTRYINDEX, cur->stmt_ref);
			parent_stmt = (stmt_data *)lua_touserdata(L, -1);
			lua_pop(L, 1);
			if (parent_stmt) parent_stmt->cursor_open = 0;
			luaL_unref(L, LUA_REGISTRYINDEX, cur->stmt_ref);
			cur->stmt_ref = LUA_NOREF;
		} else {
			/* conn:execute() path: cursor owns the handle, free it. */
			OCIHandleFree((dvoid *)cur->stmthp, OCI_HTYPE_STMT);
		}
		cur->stmthp = NULL;
	}
	/* parameters of conn:execute: the handle that used them is gone */
	if (cur->binds != LUA_NOREF) {
		lua_rawgeti (L, LUA_REGISTRYINDEX, cur->binds);
		free_bind_table (L, lua_gettop (L));
		lua_pop (L, 1);
		luaL_unref (L, LUA_REGISTRYINDEX, cur->binds);
		cur->binds = LUA_NOREF;
	}
	if (cur->errhp) {
		OCIHandleFree ((dvoid *)cur->errhp, OCI_HTYPE_ERROR);
		cur->errhp = NULL;
	}

	/* Decrement cursor counter on connection object */
	if (cur->conn != LUA_NOREF) {
		lua_rawgeti (L, LUA_REGISTRYINDEX, cur->conn);
		conn = lua_touserdata (L, -1);
		lua_pop (L, 1); /* Pop the connection object from the stack */
		if (conn) conn->cur_counter--;
		luaL_unref (L, LUA_REGISTRYINDEX, cur->conn);
		cur->conn = LUA_NOREF;
	}

	luaL_unref (L, LUA_REGISTRYINDEX, cur->colnames);
	cur->colnames = LUA_NOREF;
	luaL_unref (L, LUA_REGISTRYINDEX, cur->coltypes);
	cur->coltypes = LUA_NOREF;
}


/*** @type cursor */
/***
Fetches the next row.

Without a table, the values of the columns are returned as separate values.
With a table, they are stored in it and the table is returned: under the
column numbers (mode `"n"`, the default), under the column names (mode
`"a"`) or both (`"na"`). A NULL value is `nil`. The data types and their Lua
values are listed in the @{03-oracle.md|Oracle topic}.

At the end of the rows, `nil` is returned and the cursor is closed.

@function fetch
@tparam[opt] table row table to store the values in
@tparam[opt="n"] string mode `"n"`, `"a"` or `"na"`, see above
@return[1] the values of the columns, or the table
@treturn[2] nil after the last row
@treturn[3] nil
@treturn[3] string error message
@raise if the cursor is closed
@usage
local cur = assert(conn:execute("SELECT id, name FROM emp"))
local row = cur:fetch({}, "a")
while row do
  print(row.id, row.name)
  row = cur:fetch(row, "a")
end
*/
/*
** Get another row of the given cursor.
*/
static int cur_fetch (lua_State *L) {
	cur_data *cur = getcursor (L);
	int i;

	if (cur->row + 1 < cur->nrows)
		cur->row++;   /* the next row of the block */
	else {
		/* a new block (of one row for most results, see BLOCK_BYTES) */
		sword status;
		ub4 got = 0;
		/* the next fetch overwrites the locators of the block */
		free_temp_lobs (L, cur, cur->nrows);
		if (cur->last_block) {
			/* OCI_NO_DATA came with the last block: auto-close */
			cur_nullify (L, cur);
			lua_pushnil (L);
			return 1;
		}
		cur->nrows = 0;
		cur->row = 0;
		cur->freed = 0;
		status = OCIStmtFetch (cur->stmthp, cur->errhp, cur->rows,
			OCI_FETCH_NEXT, OCI_DEFAULT);
		if (status != OCI_NO_DATA && OCI8_FAILED (status))
			/* Error. OCI reports no row of the block, so the rows of
			   the block before a failing row are not delivered, and
			   their temporary LOBs stay until the session ends (SQL*Plus
			   with ARRAYSIZE behaves the same) */
			return checkerr (L, status, cur->errhp);
		/* OCI_NO_DATA may come with the last rows (a block not full) */
		ASSERT (L, OCIAttrGet ((dvoid *)cur->stmthp, (ub4)OCI_HTYPE_STMT,
			(dvoid *)&got, (ub4 *)0, (ub4)OCI_ATTR_ROWS_FETCHED,
			cur->errhp), cur->errhp);
		if (status == OCI_NO_DATA)
			cur->last_block = 1;
		if (got == 0) {
			/* No more rows: auto-close the cursor */
			cur_nullify (L, cur);
			lua_pushnil (L);
			return 1;
		}
		cur->nrows = got;
	}
	free_temp_lobs (L, cur, cur->row);   /* those of the rows before */

	/* A block fetched with OCI_SUCCESS_WITH_INFO is a success, its rows
	   come with a warning (e.g. ORA-24347, NULL in an aggregate
	   function), as SQL_SUCCESS_WITH_INFO in the ODBC driver. But a
	   truncated column value (ORA-01406) also comes this way: its
	   indicator is > 0 or -2, and pushvalue would give nil for it, so
	   that stays an error for its row. */
	for (i = 0; i < cur->numcols; i++) {
		sb2 ind = cur->cols[i].null[cur->row];
		if (ind > 0 || ind == -2) {
			lua_pushnil (L);
			lua_pushfstring (L, LUASQL_PREFIX"value of column %d was "
				"truncated (ORA-01406)", i + 1);
			return 2;
		}
	}

	if (lua_istable (L, 2)) {
		const char *opts = luaL_optstring (L, 3, "n");
		if (strchr (opts, 'n') != NULL)
			/* Copy values to numerical indices */
			for (i = 1; i <= cur->numcols; i++) {
				int ret = pushvalue (L, cur, i);
				if (ret != 1)
					return ret;
				lua_rawseti (L, 2, i);
			}
		if (strchr (opts, 'a') != NULL)
			/* Copy values to alphanumerical indices */
			for (i = 1; i <= cur->numcols; i++) {
				column_data *col = &(cur->cols[i-1]);
				int ret;
				lua_pushlstring (L, (const char *)col->name, col->namelen);
				if ((ret = pushvalue (L, cur, i)) != 1)
					return ret;
				lua_rawset (L, 2);
			}
		lua_pushvalue(L, 2);
		return 1; /* return table */
	}
	else {
		luaL_checkstack (L, cur->numcols, LUASQL_PREFIX"too many columns");
		for (i = 1; i <= cur->numcols; i++) {
			int ret = pushvalue (L, cur, i);
			if (ret != 1)
				return ret;
		}
		return cur->numcols; /* return #numcols values */
	}
}


/*** @type cursor */
/***
Closes the cursor before its last row.

The garbage collector and a to-be-closed variable call it as well.
@function close
@treturn[1] boolean `true`
@treturn[2] boolean `false` if the cursor is already closed
@treturn[2] string error message
*/
/*
** Close the cursor on top of the stack.
** Return 1
*/
static int cur_close (lua_State *L) {
	cur_data *cur = (cur_data *)luaL_checkudata (L, 1, LUASQL_CURSOR_OCI8);
	luaL_argcheck (L, cur != NULL, 1, LUASQL_PREFIX"cursor expected");
	if (cur->closed) {
		lua_pushboolean (L, 0);
		lua_pushstring (L, "Cursor is already closed");
		return 2;
	}

	cur_nullify (L, cur);

	lua_pushboolean (L, 1);
	return 1;
}

/*
** Cursor object collector function
*/
static int cur_gc (lua_State *L) {
	cur_data *cur = (cur_data *)luaL_checkudata (L, 1, LUASQL_CURSOR_OCI8);
	if (cur != NULL && !(cur->closed))
		cur_nullify (L, cur);
	return 0;
}


/*** @type cursor */
/***
Returns the names of the columns, in lower case.
@function getcolnames
@treturn table list of the names, in the order of the columns
@raise if the cursor is closed
*/
/*
** Return the list of field names as a table on top of the stack.
*/
static int cur_getcolnames (lua_State *L) {
	cur_data *cur = getcursor (L);
	if (cur->colnames != LUA_NOREF)
		lua_rawgeti (L, LUA_REGISTRYINDEX, cur->colnames);
	else {
		int i;
		lua_newtable (L);
		for (i = 1; i <= cur->numcols; i++) {
			column_data *col = &(cur->cols[i-1]);
			lua_pushlstring (L, (const char *)col->name, col->namelen);
			lua_rawseti (L, -2, i);
		}
		lua_pushvalue (L, -1);
		cur->colnames = luaL_ref (L, LUA_REGISTRYINDEX);
	}
	return 1;
}


/*
**
*/
static char *getcolumntype (column_data *col) {
	switch (col->type) {
		case SQLT_CHR:
		case SQLT_RID:
		case SQLT_RDD:
		case OCI8_UROWID:
		case SQLT_STR:
		case SQLT_VCS:
		case SQLT_AFC:
		case SQLT_AVC:
			return "string";
#ifdef SQLT_DAT
		case SQLT_DAT:
			return "date";
#endif
#ifdef SQLT_TIMESTAMP_LTZ
		case SQLT_TIMESTAMP_LTZ:
#endif
#ifdef SQLT_TIMESTAMP_TZ
		case SQLT_TIMESTAMP_TZ:
#endif
#ifdef SQLT_TIMESTAMP
		case SQLT_TIMESTAMP:
			return "timestamp";
#endif
#ifdef SQLT_INTERVAL_YM
		case SQLT_INTERVAL_YM:
		case SQLT_INTERVAL_DS:
			return "interval";
#endif
		case SQLT_NUM:
		case SQLT_FLT:
		case SQLT_INT:
		/* case SQLT_UIN: */
			return "number";
		case SQLT_BIN:
		case SQLT_BLOB:
			return "binary";
#ifdef SQLT_JSON
		case SQLT_JSON:
			return "json";
#endif
		case SQLT_CLOB:
			return "string";
#ifdef SQLT_VEC
		case SQLT_VEC:
			return "vector";
#endif
#ifdef SQLT_IBFLOAT
		case SQLT_IBFLOAT:
		case SQLT_IBDOUBLE:
			return "number";
#endif
#ifdef SQLT_BOL
		case SQLT_BOL:
			return "boolean";
#endif
		default:
			return "";
	}
}


/*** @type cursor */
/***
Returns the types of the columns.

The names are `"string"`, `"number"`, `"binary"`, `"boolean"`, `"date"`,
`"timestamp"`, `"interval"`, `"json"` and `"vector"`; the
@{03-oracle.md|Oracle topic} shows which Oracle types they stand for.
@function getcoltypes
@treturn table list of the type names, in the order of the columns
@raise if the cursor is closed
*/
/*
** Return the list of field types as a table on top of the stack.
*/
static int cur_getcoltypes (lua_State *L) {
	cur_data *cur = getcursor (L);
	if (cur->coltypes != LUA_NOREF)
		lua_rawgeti (L, LUA_REGISTRYINDEX, cur->coltypes);
	else {
		int i;
		lua_newtable (L);
		for (i = 1; i <= cur->numcols; i++) {
			column_data *col = &(cur->cols[i-1]);
			lua_pushinteger (L, i);
			lua_pushstring (L, getcolumntype (col));
			lua_rawset (L, -3);
		}
		lua_pushvalue (L, -1);
		cur->coltypes = luaL_ref (L, LUA_REGISTRYINDEX);
	}
	return 1;
}


/*** @type connection */
/***
Closes the connection: ends the session and detaches from the server.

An open transaction is rolled back first, so only explicitly committed
changes remain (Oracle itself would commit when the session ends). If that
rollback fails, the driver detaches from the server without ending the
session, so that the server rolls the transaction back instead of committing
it; the connection is closed all the same. Fails while cursors or
statements of the connection are open. The garbage collector and a
to-be-closed variable call it as well; a to-be-closed variable ignores the
failure, so close cursors and statements before the end of the block.

@function close
@treturn[1] boolean `true`
@treturn[2] boolean `false` if the connection is already closed or has open
cursors or statements
@treturn[2] string error message
*/
/*
** Close a Connection object.
*/
static int conn_close (lua_State *L) {
	env_data *env;
	conn_data *conn = (conn_data *)luaL_checkudata (L, 1, LUASQL_CONNECTION_OCI8);
	luaL_argcheck (L, conn != NULL, 1, LUASQL_PREFIX"connection expected");
	if (conn->closed) {
		lua_pushboolean (L, 0);
		lua_pushstring (L, "Connection is already closed");
		return 2;
	}
	if (conn->cur_counter > 0){
		lua_pushboolean (L, 0);
		lua_pushstring (L, "There are open cursors");
		return 2;
	}
	if (conn->stmt_counter > 0){
		lua_pushboolean (L, 0);
		lua_pushstring (L, "There are open statements");
		return 2;
	}

	/* Nullify structure fields. */
	conn->closed = 1;
	if (conn->svchp) {
		if (conn->loggedon) {
			/* Oracle commits an open transaction when the session ends;
			   roll it back first, so that only explicitly committed
			   changes are kept, as with the other LuaSQL drivers. Errors
			   are ignored: close (and __gc) must not stop halfway. */
			sword status = OCITransRollback (conn->svchp, conn->errhp,
				OCI_DEFAULT);
			if (OCI8_FAILED (status)) {
				/* ending the session would commit what the rollback
				   left: detach from the server instead, so that the
				   server rolls back (as at any end other than ending the
				   session) */
				OCIServerDetach (conn->srvhp, conn->errhp, OCI_DEFAULT);
			} else {
				OCISessionEnd (conn->svchp, conn->errhp, conn->authp,
					OCI_DEFAULT);
				OCIServerDetach (conn->srvhp, conn->errhp, OCI_DEFAULT);
			}
		}
		OCIHandleFree ((dvoid *)conn->svchp, OCI_HTYPE_SVCCTX);
	}
	if (conn->authp)
		OCIHandleFree ((dvoid *)conn->authp, OCI_HTYPE_SESSION);
	if (conn->srvhp)
		OCIHandleFree ((dvoid *)conn->srvhp, OCI_HTYPE_SERVER);
	conn->svchp = NULL;
	conn->authp = NULL;
	conn->srvhp = NULL;
	if (conn->errhp)
		OCIHandleFree ((dvoid *)conn->errhp, OCI_HTYPE_ERROR);
	/* Decrement connection counter on environment object */
	env = getenvfromconn (L, conn);
	env->conn_counter--;
	luaL_unref (L, LUA_REGISTRYINDEX, conn->env);

	lua_pushboolean (L, 1);
	return 1;
}

/*
** Allocate the error handle and the column buffers of a new cursor.
** Returns 0 on success, otherwise the number of values pushed on the
** stack (nil + message). On failure the caller must call cur_nullify.
*/
static int setup_cursor (lua_State *L, cur_data *cur, conn_data *conn,
                         OCIStmt *stmt) {
	int i;
	env_data *env = getenvfromconn (L, conn);

	/* error handler */
	ASSERT (L, OCIHandleAlloc((dvoid *) env->envhp,
		(dvoid **) &(cur->errhp), (ub4) OCI_HTYPE_ERROR, (size_t) 0,
		(dvoid **) 0), conn->errhp);
	/* get number of columns */
	ASSERT (L, OCIAttrGet ((dvoid *)stmt, (ub4)OCI_HTYPE_STMT,
		(dvoid *)&cur->numcols, (ub4 *)0, (ub4)OCI_ATTR_PARAM_COUNT,
		cur->errhp), cur->errhp);
	cur->cols = (column_data *)calloc (cur->numcols, sizeof (column_data));
	if (cur->numcols > 0 && cur->cols == NULL) {
		cur->numcols = 0; /* nothing to free in cur_nullify */
		lua_pushnil (L);
		lua_pushstring (L, LUASQL_PREFIX"out of memory");
		return 2;
	}
	/* describe all columns, then define them for a block of rows */
	/* Oracle and Lua column indices ranges from 1 to numcols */
	/* C array indices ranges from 0 to numcols-1 */
	for (i = 1; i <= cur->numcols; i++) {
		OCIParam *param = NULL;
		int ret;
		ASSERT (L, OCIParamGet (stmt, OCI_HTYPE_STMT, cur->errhp,
			(dvoid **)&param, i), cur->errhp);
		/* the parameter descriptor is released on every path; the
		   column name is copied in describe_column before that */
		ret = describe_column (L, cur, i, param);
		OCIDescriptorFree (param, OCI_DTYPE_PARAM);
		if (ret)
			return ret;
	}
	cur->rows = block_rows (cur, conn);
	for (i = 1; i <= cur->numcols; i++) {
		int ret = define_column (L, cur, i, env, conn);
		if (ret)
			return ret;
	}
	return 0;
}

/*
** Create a new Cursor object and push it on top of the stack.
**
** stmt_ref: This argument manages the ownership and lifecycle of the underlying 
**           OCIStmt handle (stmthp). It expects one of two values:
**           1) LUA_NOREF: Used when the cursor is created via `conn:execute()`. 
**              In this case, the cursor exclusively owns the statement handle 
**              and is responsible for freeing it (via OCIHandleFree) when closed.
**           2) A valid Lua registry reference (integer): Used when the cursor is 
**              created via `stmt:execute()`. Here, the statement handle is "borrowed" 
**              from a parent `stmt_data` object. The cursor does not free the handle; 
**              instead, when the cursor closes, it uses this reference to find the 
**              parent statement and resets its `cursor_open` flag to 0, allowing the 
**              parent statement to be executed again.
*/
static int create_cursor (lua_State *L, int o, conn_data *conn, OCIStmt *stmt,
                          const char *text, int stmt_ref) {
	int ret;
	cur_data *cur = (cur_data *)LUASQL_NEWUD(L, sizeof(cur_data));
	luasql_setmeta (L, LUASQL_CURSOR_OCI8);

	conn->cur_counter++;
	/* fill in structure */
	cur->closed = 0;
	cur->numcols = 0;
	cur->colnames = LUA_NOREF;
	cur->coltypes = LUA_NOREF;
	cur->curr_tuple = 0;
	cur->stmthp = stmt;
	cur->errhp = NULL;
	cur->cols = NULL;
	cur->stmt_ref = stmt_ref;  /* LUA_NOREF or ref to parent stmt_data */
	cur->number_mode = conn->number_mode;
	cur->text = strdup (text); /* Stores the statement. For prepared statement, 
	                              let's just pass empty string. */
	cur->has_lobs = 0;
	cur->blocks = 0;
	cur->last_block = 0;
	cur->rows = 0;
	cur->nrows = 0;
	cur->row = 0;
	cur->freed = 0;
	cur->binds = LUA_NOREF;
	lua_pushvalue (L, o);
	cur->conn = luaL_ref (L, LUA_REGISTRYINDEX);

	ret = setup_cursor (L, cur, conn, stmt);
	if (ret) {
		/* release everything now instead of waiting for the GC */
		cur_nullify (L, cur);
		return ret;
	}

	return 1;
}


/*** @type connection */
/***
Runs an SQL statement, with parameters if given.

The statement is given without a trailing `;`; a PL/SQL block ends with
`END;` as usual. Each call prepares the statement again; for a statement that
runs many times, use @{connection:prepare}.

Parameters are given as in @{statement:execute}: one table of parameters, or
variable arguments by position. With variable arguments, their number must be
the number of placeholders (in SQL every occurrence, in PL/SQL every name
once), else the result is `nil` and a message. Without parameters nothing is
bound.

@function execute
@tparam string sql the SQL statement or PL/SQL block
@param[opt] ... a table of parameters, or the parameters themselves
@treturn[1] cursor a cursor for a query
@treturn[2] integer the number of rows affected, for any other statement
@treturn[3] nil
@treturn[3] string error message
@raise if the connection is closed or a parameter is not valid, as in
@{statement:execute}
@usage
local n = assert(conn:execute("UPDATE emp SET sal = sal * 1.1 WHERE deptno = :1", 10))
print(n .. " rows updated")
local cur = assert(conn:execute("SELECT name FROM emp WHERE id = :id", { id = 7 }))
*/
/*
** Execute an SQL statement.
** Return a Cursor object if the statement is a query, otherwise
** return the number of tuples affected by the statement.
*/
static int conn_execute (lua_State *L) {
	env_data *env;
	conn_data *conn = getconnection (L);
	const char *statement = luaL_checkstring (L, 2);
	sword status;
	ub4 iters;
	ub4 mode;
	ub2 type;
	OCIStmt *stmthp;
	/* parameters as in stmt:execute: one table, or variable arguments */
	int nargs = lua_gettop (L) - 2;
	int is_table = (nargs == 1 && lua_istable (L, 3));
	int num_params = 0;
	int binds_idx = 0;   /* stack index of the bind slots, 0 if none */

	/* check the parameters before anything is allocated (raises an
	   error if one is invalid) */
	if (is_table) {
		int is_named;
		luasql_validate_params (L, 3, &is_named, &num_params);
	} else
		num_params = luasql_validate_args (L, 3, nargs + 2);

	/* get environment */
	env = getenvfromconn (L, conn);
	/* statement handle */
	ASSERT (L, OCIHandleAlloc ((dvoid *)env->envhp, (dvoid **)&stmthp,
		OCI_HTYPE_STMT, (size_t)0, (dvoid **)0), conn->errhp);
	/* from here on, every failure frees stmthp (e.g. ORA-24373 for an
	   empty statement would otherwise leak the handle) */
	status = OCIStmtPrepare (stmthp, conn->errhp, (text *)statement,
		(ub4) strlen(statement), (ub4) OCI_NTV_SYNTAX, (ub4) OCI_DEFAULT);
	/* statement type */
	if (!OCI8_FAILED (status))
		status = OCIAttrGet ((dvoid *)stmthp, (ub4) OCI_HTYPE_STMT,
			(dvoid *)&type, (ub4 *)0, (ub4)OCI_ATTR_STMT_TYPE, conn->errhp);
	if (OCI8_FAILED (status)) {
		int ret = checkerr (L, status, conn->errhp);
		OCIHandleFree ((dvoid *)stmthp, OCI_HTYPE_STMT);
		return ret;
	}
	/* bind the parameters; the slots stay in a table until OCI no
	   longer needs them: with the cursor of a query, else after the
	   execute */
	if (num_params > 0) {
		int ret;
		bind_ctx ctx;
		lua_newtable (L);
		binds_idx = lua_gettop (L);
		ctx.stmthp = stmthp;
		ctx.errhp = conn->errhp;
		ctx.conn = conn;
		ctx.env = env;
		ctx.binds_idx = binds_idx;
		ret = is_table ? bind_table (L, &ctx, 3)
		               : bind_args (L, &ctx, 3, nargs + 2);
		if (ret) {
			OCIHandleFree ((dvoid *)stmthp, OCI_HTYPE_STMT);
			free_bind_table (L, binds_idx);
			return ret;
		}
	}
	if (type == OCI_STMT_SELECT)
		iters = 0;
	else
		iters = 1;
	if (conn->auto_commit)
		mode = OCI_COMMIT_ON_SUCCESS;
	else
		mode = OCI_DEFAULT;
	/* rows fetched ahead per round trip (option "prefetch") */
	if (type == OCI_STMT_SELECT) {
		status = OCIAttrSet ((dvoid *)stmthp, (ub4)OCI_HTYPE_STMT,
			(dvoid *)&conn->prefetch, (ub4)0, (ub4)OCI_ATTR_PREFETCH_ROWS,
			conn->errhp);
		if (OCI8_FAILED (status)) {
			int ret = checkerr (L, status, conn->errhp);
			OCIHandleFree ((dvoid *)stmthp, OCI_HTYPE_STMT);
			if (binds_idx)
				free_bind_table (L, binds_idx);
			return ret;
		}
	}
	/* execute statement */
	status = OCIStmtExecute (conn->svchp, stmthp, conn->errhp, iters,
		(ub4)0, (CONST OCISnapshot *)NULL, (OCISnapshot *)NULL, mode);
	/* OCI_SUCCESS_WITH_INFO (e.g. ORA-24344, success with compilation
	   error) is a success, as in the ODBC driver */
	if (status != OCI_SUCCESS && status != OCI_SUCCESS_WITH_INFO
			&& status != OCI_NO_DATA) {
		int ret = checkerr (L, status, conn->errhp);
		OCIHandleFree ((dvoid *)stmthp, OCI_HTYPE_STMT);
		if (binds_idx)
			free_bind_table (L, binds_idx);
		return ret;
	}
	if (type == OCI_STMT_SELECT) {
		/* create cursor — cursor owns the handle (conn:execute path) */
		int ret = create_cursor (L, 1, conn, stmthp, statement, LUA_NOREF);
		if (binds_idx) {
			if (ret == 1) {
				/* the cursor keeps the slots until it is closed */
				cur_data *cur = (cur_data *)lua_touserdata (L, -1);
				lua_pushvalue (L, binds_idx);
				cur->binds = luaL_ref (L, LUA_REGISTRYINDEX);
			} else
				free_bind_table (L, binds_idx); /* handle already freed */
		}
		return ret;
	} else {
		/* return number of rows */
		ub4 rows_affected = 0;
		status = OCIAttrGet ((dvoid *)stmthp, (ub4)OCI_HTYPE_STMT,
			(dvoid *)&rows_affected, (ub4 *)0,
			(ub4)OCI_ATTR_ROW_COUNT, conn->errhp);
		if (OCI8_FAILED (status)) {
			int ret = checkerr (L, status, conn->errhp);
			OCIHandleFree ((dvoid *)stmthp, OCI_HTYPE_STMT);
			if (binds_idx)
				free_bind_table (L, binds_idx);
			return ret;
		}
		OCIHandleFree ((dvoid *)stmthp, OCI_HTYPE_STMT);
		if (binds_idx)
			free_bind_table (L, binds_idx);
#if LUA_VERSION_NUM >= 503
		lua_pushinteger (L, (lua_Integer)rows_affected);
#else
		lua_pushnumber (L, (lua_Number)rows_affected);
#endif
		return 1;
	}
}

/*
** Close a prepared statement.
*/
/*
** Free what a bind slot owns besides its own memory, which Lua collects.
** Call only after OCI no longer uses the slot (rebound or released).
*/
static void free_bind_slot (bind_slot *slot) {
#ifdef SQLT_TIMESTAMP
	if (slot->type == SQLT_TIMESTAMP && slot->val.datetime) {
		OCIDescriptorFree (slot->val.datetime, OCI_DTYPE_TIMESTAMP);
		slot->val.datetime = NULL;
	}
#endif
}

/*
** Free all bind slots in the bind table at stack index idx.
*/
static void free_bind_table (lua_State *L, int idx) {
	lua_pushnil (L);
	while (lua_next (L, idx) != 0) {
		if (lua_type (L, -1) == LUA_TUSERDATA)
			free_bind_slot ((bind_slot *)lua_touserdata (L, -1));
		lua_pop (L, 1);
	}
}

/*
** Free all bind slots of a statement and drop its bind table.
*/
static void stmt_free_binds (lua_State *L, stmt_data *stmt) {
	if (stmt->binds == LUA_NOREF)
		return;
	lua_rawgeti (L, LUA_REGISTRYINDEX, stmt->binds);
	free_bind_table (L, lua_gettop (L));
	lua_pop (L, 1);
	luaL_unref (L, LUA_REGISTRYINDEX, stmt->binds);
	stmt->binds = LUA_NOREF;
}

/*** @type statement */
/***
Closes the statement.

Returns `false` while a cursor of the statement is open, as `close` of a
connection with open statements does. If Oracle fails to release the
statement, the error is ignored and the statement is closed all the same.
The garbage collector and a to-be-closed variable call it as well.
@function close
@treturn[1] boolean `true`
@treturn[2] boolean `false`
@treturn[2] string error message, if a cursor is open or the statement is
already closed
*/
static int stmt_close (lua_State *L) {
	conn_data *conn;
	stmt_data *stmt = (stmt_data *)luaL_checkudata (L, 1, LUASQL_STATEMENT_OCI8);
	luaL_argcheck (L, stmt != NULL, 1, LUASQL_PREFIX"statement expected");
	if (stmt->closed) {
		lua_pushboolean (L, 0);
		lua_pushstring (L, "Statement is already closed");
		return 2;
	}
	if (stmt->cursor_open) {
		lua_pushboolean (L, 0);
		lua_pushstring (L, LUASQL_PREFIX"cannot close statement with open cursor");
		return 2;
	}

	if (stmt->stmthp) {
		/* Errors are ignored: close (and __gc) must not stop halfway,
		   and the handle must never be released twice. */
		OCIStmtRelease (stmt->stmthp, stmt->errhp, NULL, 0, OCI_DEFAULT);
		stmt->stmthp = NULL;
	}
	stmt->closed = 1;
	stmt_free_binds (L, stmt);
	luaL_unref (L, LUA_REGISTRYINDEX, stmt->sql);
	stmt->sql = LUA_NOREF;

	if (stmt->errhp) {
		OCIHandleFree ((dvoid *)stmt->errhp, OCI_HTYPE_ERROR);
		stmt->errhp = NULL;
	}

	/* Decrement statement counter on connection object */
	lua_rawgeti (L, LUA_REGISTRYINDEX, stmt->conn);
	conn = lua_touserdata (L, -1);
	conn->stmt_counter--;
	luaL_unref (L, LUA_REGISTRYINDEX, stmt->conn);

	lua_pushboolean (L, 1);
	return 1;
}


/*** @type connection */
/***
Prepares a statement for execution with parameters.

The statement is parsed once and can then be executed many times, with
parameters given as placeholders `:1`, `:2`, ... or `:name`.

@function prepare
@tparam string sql the SQL statement or PL/SQL block
@treturn[1] statement the prepared statement
@treturn[2] nil
@treturn[2] string error message
@raise if the connection is closed
@usage
local stmt = assert(conn:prepare("INSERT INTO emp (id, name) VALUES (:1, :2)"))
assert(stmt:execute(1, "Smith"))
assert(stmt:execute{ {2, T.int}, {"Jones", T.string} })
stmt:close()
@see statement
*/
/*
** Prepares an SQL statement.
** Returns the statement object.
*/
static int conn_prepare (lua_State *L) {
	env_data *env;
	conn_data *conn = getconnection (L);
	const char *statement = luaL_checkstring (L, 2);
	ub2 type;
	OCIStmt *stmthp;
	OCIError *errhp = NULL;

	/* get environment */
	env = getenvfromconn (L, conn);

	/* Allocate userdata before OCI allocations so it doesn't leak on out of memory.
	   Do NOT set the metatable yet to prevent __gc on uninitialized data. */
	stmt_data *stmt = (stmt_data *)LUASQL_NEWUD(L, sizeof(stmt_data));
	stmt->closed = 1;
	stmt->stmthp = NULL;
	stmt->errhp = NULL;
	stmt->type = 0;
	stmt->cursor_open = 0;
	stmt->conn = LUA_NOREF;
	stmt->sql = LUA_NOREF;
	stmt->binds = LUA_NOREF;

	/* prepare statement via OCIStmtPrepare2 (allocates handle internally) */
	ASSERT (L, OCIStmtPrepare2 (conn->svchp, &stmthp, conn->errhp,
		(text *)statement, (ub4) strlen(statement),
		(text *)NULL, (ub4) 0,
		(ub4) OCI_NTV_SYNTAX, (ub4) OCI_DEFAULT),
		conn->errhp);

	/* get statement type. If it fails, release stmthp */
	{
		sword s = OCIAttrGet ((dvoid *)stmthp, (ub4) OCI_HTYPE_STMT,
			(dvoid *)&type, (ub4 *)0, (ub4)OCI_ATTR_STMT_TYPE, conn->errhp);
		if (OCI8_FAILED (s)) {
			OCIStmtRelease (stmthp, conn->errhp, NULL, 0, OCI_DEFAULT);
			return checkerr (L, s, conn->errhp);
		}
	}

	/* allocate error handle. If it fails, release stmthp */
	{
		sword s = OCIHandleAlloc ((dvoid *)env->envhp,
			(dvoid **)&errhp, (ub4) OCI_HTYPE_ERROR, (size_t) 0,
			(dvoid **) 0);
		if (OCI8_FAILED (s)) {
			OCIStmtRelease (stmthp, conn->errhp, NULL, 0, OCI_DEFAULT);
			return checkerr (L, s, conn->errhp);
		}
	}

	/* All OCI resources ready. Attach metatable and finalize fields. */
	luasql_setmeta (L, LUASQL_STATEMENT_OCI8);

	stmt->closed = 0;
	stmt->stmthp = stmthp;
	stmt->errhp = errhp;
	stmt->type = type;
	lua_pushvalue (L, 2);
	stmt->sql = luaL_ref (L, LUA_REGISTRYINDEX);
	lua_pushvalue (L, 1);
	stmt->conn = luaL_ref (L, LUA_REGISTRYINDEX);

	conn->stmt_counter++;

	return 1;
}


/*
** Binds the parameter at stack index val_idx (checked before with
** luasql_check_param) to the placeholder named by the string, or at the
** position given by the integer, at key_idx. The binding gets a new
** slot; it replaces the slot of the same key only after OCI accepted
** the new binding, so on error the old binding stays.
** Returns 0 on success with the stack unchanged, or the number of
** values pushed for an error (nil + message).
*/
static int bind_param (lua_State *L, bind_ctx *ctx, int key_idx, int val_idx) {
    int is_null;
    int luasql_type = luasql_check_param(L, val_idx, &is_null);
    int value_idx = lua_gettop(L);   /* the value to bind, nil for NULL */
    dvoid *bind_ptr = NULL;
    sb4 bind_size = 0;
    ub2 bind_type = 0;
    sword status;

    /* new slot; stack: value, slot */
    bind_slot *slot = (bind_slot *)LUASQL_NEWUD(L, sizeof(bind_slot));
    memset(slot, 0, sizeof(bind_slot));

    if (is_null) {
        /* Oracle needs no type for NULL: a type given with
           {luasql.type.null, type} is ignored */
        slot->ind = -1;
        bind_type = SQLT_STR;
    } else {
        slot->ind = 0;
        switch (luasql_type) {
            case LUASQL_TYPE_INT:
                slot->val.i = (lua_Integer)lua_tointeger(L, value_idx);
                bind_ptr = &slot->val.i;
                bind_size = sizeof(lua_Integer);
                bind_type = SQLT_INT;
                break;
            case LUASQL_TYPE_NUMBER:
                slot->val.d = (double)lua_tonumber(L, value_idx);
                bind_ptr = &slot->val.d;
                bind_size = sizeof(double);
                bind_type = SQLT_FLT;
                if (isnan(slot->val.d) || isinf(slot->val.d)) {
#ifdef SQLT_BDOUBLE
                    /* SQLT_FLT is converted to NUMBER on the client,
                       which stores NaN as an invalid NUMBER; SQLT_BDOUBLE
                       carries NaN and infinity, and the server converts
                       them: exact for BINARY_DOUBLE, ORA-03087 (NaN) or
                       ORA-01426 (infinity) for NUMBER */
                    bind_type = SQLT_BDOUBLE;
#else
                    return luasql_faildirect(L, "NaN and infinity cannot be bound as number");
#endif
                }
                break;
            case LUASQL_TYPE_BOOLEAN:
                slot->val.s = lua_toboolean(L, value_idx) ? "1" : "0";
                bind_ptr = slot->val.s;
                bind_size = 1;
                bind_type = SQLT_CHR;
                break;
            case LUASQL_TYPE_STRING:
            case LUASQL_TYPE_TIME: {
                size_t len;
                slot->val.s = (char *)lua_tolstring(L, value_idx, &len);
                if (len >= (size_t)MINSB4MAXVAL)
                    return luasql_faildirect(L, "value too large to bind");
                bind_ptr = slot->val.s;
                if (memchr(slot->val.s, '\0', len) != NULL) {
                    /* embedded zero: SQLT_STR would stop there,
                       SQLT_AFC passes the buffer unchanged */
                    bind_size = (sb4)len;
                    bind_type = SQLT_AFC;
                } else {
                    bind_size = (sb4)len + 1;
                    bind_type = SQLT_STR;
                }
                break;
            }
            case LUASQL_TYPE_BINARY: {
                size_t len;
                slot->val.s = (char *)lua_tolstring(L, value_idx, &len);
                if (len > (size_t)MINSB4MAXVAL)
                    return luasql_faildirect(L, "value too large to bind");
                bind_ptr = slot->val.s;
                bind_size = (sb4)len;
                /* bytes as they are, never converted: SQLT_BIN (RAW) up
                   to the largest RAW of PL/SQL, SQLT_LBI (LONG RAW)
                   above; both go into BLOB columns as well (data
                   interface for LOBs) */
                bind_type = (len > 32767) ? SQLT_LBI : SQLT_BIN;
                break;
            }
            case LUASQL_TYPE_TIMESTAMP: {
                const char *date_str = lua_tostring(L, value_idx);
#ifdef SQLT_TIMESTAMP
                sword rc;
                bind_type = SQLT_TIMESTAMP;
                slot->type = bind_type;
                if (!ctx->env)
                    return luasql_faildirect(L, "missing environment handle for timestamp");
                rc = OCIDescriptorAlloc(ctx->env->envhp, (dvoid **)&slot->val.datetime,
                                        OCI_DTYPE_TIMESTAMP, 0, (void **)0);
                if (OCI8_FAILED(rc))
                    return luasql_faildirect(L, "failed to allocate timestamp descriptor");
                rc = OCIDateTimeFromText(
                    OCI8_DTHNDL(ctx->conn, ctx->env),
                    ctx->errhp,
                    (const oratext *)date_str, (size_t)strlen(date_str),
                    /* same form as read; fraction and time
                       may be left out, S takes a minus sign */
                    (const oratext *)"SYYYY-MM-DD HH24:MI:SS.FF", 25,
                    NULL, 0,
                    slot->val.datetime
                );
                if (OCI8_FAILED(rc)) {
                    int ret = checkerr(L, rc, ctx->errhp);
                    free_bind_slot(slot);
                    return ret;
                }
                bind_ptr  = &slot->val.datetime;
                bind_size = sizeof(OCIDateTime *);
#else
                slot->val.s = (char *)date_str;
                bind_ptr  = slot->val.s;
                bind_size = strlen(slot->val.s) + 1;
                bind_type = SQLT_STR;
#endif
                break;
            }
            case LUASQL_TYPE_DATE: {
                const char *date_str = lua_tostring(L, value_idx);
#ifdef SQLT_ODT
                sword rc = OCIDateFromText(
                    ctx->errhp,
                    (const oratext *)date_str, (ub4)strlen(date_str),
                    /* same form as read; the time may be left
                       out, S takes a minus sign */
                    (const oratext *)"SYYYY-MM-DD HH24:MI:SS", 22,
                    NULL, 0,
                    &slot->val.date
                );
                if (OCI8_FAILED(rc))
                    return luasql_faildirect(L, "invalid date format, expected YYYY-MM-DD [HH24:MI:SS]");
                bind_ptr  = &slot->val.date;
                bind_size = sizeof(OCIDate);
                bind_type = SQLT_ODT;
#else
                slot->val.s = (char *)date_str;
                bind_ptr  = slot->val.s;
                bind_size = strlen(slot->val.s) + 1;
                bind_type = SQLT_STR;
#endif
                break;
            }
        }
    }

    /* bind data: by name for a string key, by position otherwise */
    if (lua_type(L, key_idx) == LUA_TSTRING) {
        size_t nlen;
        const char *name = lua_tolstring(L, key_idx, &nlen);
        status = OCIBindByName(ctx->stmthp, &slot->bindp, ctx->errhp,
                               (text *)name, (sb4)nlen,
                               bind_ptr, bind_size, bind_type,
                               (dvoid *)&slot->ind, (ub2 *)0, (ub2 *)0,
                               (ub4)0, (ub4 *)0, OCI_DEFAULT);
    } else {
        ub4 pos = (ub4)lua_tointeger(L, key_idx); /* OCI counts from 1 too */
        status = OCIBindByPos(ctx->stmthp, &slot->bindp, ctx->errhp,
                              pos, bind_ptr, bind_size, bind_type,
                              (dvoid *)&slot->ind, (ub2 *)0, (ub2 *)0,
                              (ub4)0, (ub4 *)0, OCI_DEFAULT);
    }
    if (OCI8_FAILED(status)) {
        int ret = checkerr(L, status, ctx->errhp);
        free_bind_slot(slot);
        return ret;
    }
    slot->type = bind_type;

    /* OCI now uses the new slot: release the old one of this key */
    lua_pushvalue(L, key_idx);
    lua_rawget(L, ctx->binds_idx);
    if (lua_type(L, -1) == LUA_TUSERDATA) {
        free_bind_slot((bind_slot *)lua_touserdata(L, -1));
        lua_pushnil(L);
        lua_rawset(L, ctx->binds_idx);   /* binds[old slot] = nil */
    } else {
        lua_pop(L, 1);
    }
    lua_pushvalue(L, key_idx);
    lua_pushvalue(L, -2);
    lua_rawset(L, ctx->binds_idx);       /* binds[key] = slot */
    if (!lua_isnil(L, value_idx)) {
        lua_pushvalue(L, -1);
        lua_pushvalue(L, value_idx);
        lua_rawset(L, ctx->binds_idx);   /* binds[slot] = value (anchor) */
    }
    lua_pop(L, 2); /* pop slot and value */
    return 0;
}

/*
** Binds the parameters of the table at tbl_idx (checked before with
** luasql_validate_params). Keys not given keep their binding from an
** earlier execute (OCI behaviour).
** Returns 0 on success, or the number of values pushed for an error.
*/
static int bind_table (lua_State *L, bind_ctx *ctx, int tbl_idx) {
    lua_pushnil(L);
    while (lua_next(L, tbl_idx) != 0) {
        /* key at -2, value at -1 */
        int top = lua_gettop(L);
        int ret = bind_param(L, ctx, top - 1, top);
        if (ret)
            return ret;
        lua_pop(L, 1); /* pop value, keep key for lua_next */
    }
    return 0;
}

/*
** Binds the variable arguments first..last (checked before with
** luasql_validate_args) by position. Their number must be the number
** of bind positions OCI reports: in SQL every occurrence of a
** placeholder, in PL/SQL every name once. Without this check a
** position not given would keep its value from an earlier execute.
** Returns 0 on success, or the number of values pushed for an error.
*/
static int bind_args (lua_State *L, bind_ctx *ctx, int first, int last) {
    int i, ret, given = last - first + 1;
    ub4 count = 0;
    sword status = OCIAttrGet((dvoid *)ctx->stmthp, (ub4)OCI_HTYPE_STMT,
                              (dvoid *)&count, (ub4 *)0,
                              (ub4)OCI_ATTR_BIND_COUNT, ctx->errhp);
    if (OCI8_FAILED(status))
        return checkerr(L, status, ctx->errhp);
    if (count != (ub4)given) {
        lua_pushnil(L);
        lua_pushfstring(L, LUASQL_PREFIX"statement has %d parameter%s, %d given",
                        (int)count, (count == 1) ? "" : "s", given);
        return 2;
    }
    for (i = first; i <= last; i++) {
        lua_pushinteger(L, (lua_Integer)(i - first + 1));
        ret = bind_param(L, ctx, lua_gettop(L), i);
        if (ret)
            return ret;
        lua_pop(L, 1); /* pop position */
    }
    return 0;
}

/*** @type statement */
/***
Drops all parameters bound to the statement, as in the ODBC driver.

Afterwards, an execute without a value for a placeholder fails with
`ORA-01008`.

@function reset
@treturn[1] boolean `true`
@treturn[2] nil
@treturn[2] string error message
@raise if the statement is closed or a cursor of the statement is open
*/
/*
** Drop all bindings of a statement, like stmt:reset() of the ODBC
** driver. OCI has no call to remove a binding, so the statement is
** prepared again on a new handle; the old handle is released only when
** the new one is ready, so on error the statement stays as it was.
*/
static int stmt_reset (lua_State *L) {
    stmt_data *stmt = getstatement (L);
    conn_data *conn;
    OCIStmt *stmthp = NULL;
    const char *sql;
    size_t len;
    sword status;

    if (stmt->cursor_open)
        return luaL_error(L, LUASQL_PREFIX"cannot reset statement with open cursor");
    if (stmt->binds == LUA_NOREF) {    /* nothing bound */
        lua_pushboolean(L, 1);
        return 1;
    }
    lua_rawgeti(L, LUA_REGISTRYINDEX, stmt->conn);
    conn = (conn_data *)lua_touserdata(L, -1);
    lua_pop(L, 1);
    lua_rawgeti(L, LUA_REGISTRYINDEX, stmt->sql);
    sql = lua_tolstring(L, -1, &len);
    status = OCIStmtPrepare2(conn->svchp, &stmthp, stmt->errhp,
                             (const OraText *)sql, (ub4)len,
                             (const OraText *)NULL, (ub4)0,
                             (ub4)OCI_NTV_SYNTAX, (ub4)OCI_DEFAULT);
    lua_pop(L, 1);
    if (OCI8_FAILED(status))
        return checkerr(L, status, stmt->errhp);
    /* the driver uses no statement cache (a cached handle would keep
       its bindings, against stmt:reset and B4), so OCI_DEFAULT
       deallocates the old handle with its bindings and its cursor, as in
       stmt_close; OCI_STRLS_CACHE_DELETE is only valid with a cache */
    status = OCIStmtRelease(stmt->stmthp, stmt->errhp, NULL, 0, OCI_DEFAULT);
    if (OCI8_FAILED(status)) {
        /* read the error first, then keep the statement as it was and
           drop the new handle */
        int ret = checkerr(L, status, stmt->errhp);
        OCIStmtRelease(stmthp, stmt->errhp, NULL, 0, OCI_DEFAULT);
        return ret;
    }
    stmt->stmthp = stmthp;
    stmt_free_binds(L, stmt);
    lua_pushboolean(L, 1);
    return 1;
}

/*** @type statement */
/***
Executes the statement.

It is called in one of three forms:

- `stmt:execute()` runs with the values bound last.
- `stmt:execute(params)` with one table binds the values in it: a list for
  `:1`, `:2`, ... (by position) or a table with the names of the
  placeholders as keys (by name), never both. Placeholders not given keep
  the value bound last.
- `stmt:execute(v1, v2, ...)` binds all values by position; `nil` is NULL.
  Their number must be the number of placeholders (in SQL every occurrence,
  in PL/SQL every name once), else the result is `nil` and a message.

Each value is a plain Lua value or a pair `{value, type}` with a constant of
@{type}; `type.null` is NULL. A single typed value therefore goes into a
table: `stmt:execute{ {"2026-11-07", T.date} }`.

Only one cursor of a statement can be open at a time: close it, or fetch
its last row, before the next execute.

@function execute
@param[opt] ... a table of parameters, or the parameters themselves
@treturn[1] cursor a cursor for a query
@treturn[2] integer the number of rows affected, for any other statement
@treturn[3] nil
@treturn[3] string error message, e.g. with `ORA-01008` if a placeholder has
no value, `ORA-01036` for an unknown name, or a wrong number of variable
arguments
@raise if the statement is closed, if a cursor of the statement is open,
or if a parameter is not valid: mixed keys, a Lua type that cannot be bound
(e.g. a function), a table that is not a pair, an unknown type constant, or
a value that does not match its type
@usage
local stmt = assert(conn:prepare("SELECT name FROM emp WHERE id = :id"))
local cur = assert(stmt:execute(7))
print(cur:fetch())
cur:close()
cur = assert(stmt:execute{ id = 8 })
print(cur:fetch())
cur:close()
stmt:close()
*/
/*
** Validates the Params table (bind_data)  
** bind the data with the Prepared Statement [ Upto this part is done! ]
** execute the Prepared Statement
** return a Cursor object if the statement is a query, otherwise
** return the number of tuples affected by the statement.
*/
static int stmt_execute (lua_State *L) {
    stmt_data *stmt = getstatement (L);

    if (stmt->cursor_open)
        return luaL_error(L, LUASQL_PREFIX"cannot execute: cursor still open");

    /* stmt:execute() runs with the values bound last; one table is a
       table of parameters; anything else are variable arguments, by
       position (stmt:execute(nil) binds NULL to the first) */
    int nargs = lua_gettop(L) - 1;
    int is_table = (nargs == 1 && lua_istable(L, 2));
    int num_params = 0;

    /* check the parameters; raises an error if one is invalid, before
       anything is bound or allocated */
    if (is_table) {
        int is_named;
        luasql_validate_params(L, 2, &is_named, &num_params);
    } else {
        num_params = luasql_validate_args(L, 2, nargs + 1);
    }

    if (num_params > 0) {
        int ret;
        bind_ctx ctx;
        lua_rawgeti(L, LUA_REGISTRYINDEX, stmt->conn);
        ctx.conn = (conn_data *)lua_touserdata(L, -1);
        ctx.env = ctx.conn ? getenvfromconn(L, ctx.conn) : NULL;
        lua_pop(L, 1);
        ctx.stmthp = stmt->stmthp;
        ctx.errhp = stmt->errhp;
        if (stmt->binds == LUA_NOREF) {
            lua_newtable(L);
            stmt->binds = luaL_ref(L, LUA_REGISTRYINDEX);
        }
        lua_rawgeti(L, LUA_REGISTRYINDEX, stmt->binds);
        ctx.binds_idx = lua_gettop(L);
        ret = is_table ? bind_table(L, &ctx, 2)
                       : bind_args(L, &ctx, 2, nargs + 1);
        if (ret)
            return ret;
        lua_pop(L, 1); /* pop bind table */
    }

    /*
    ** Execute the prepared statement.
    ** Retrieve the connection from the Lua registry so we can access
    ** svchp and the auto_commit flag.
    */
    lua_rawgeti(L, LUA_REGISTRYINDEX, stmt->conn);
    conn_data *conn = (conn_data *)lua_touserdata(L, -1);
    int conn_idx = lua_gettop(L);   /* stack: [stmt, params..., conn] */

    ub4 iters = (stmt->type == OCI_STMT_SELECT) ? 0 : 1;
    ub4 mode  = conn->auto_commit ? OCI_COMMIT_ON_SUCCESS : OCI_DEFAULT;
    sword status;

    /* rows fetched ahead per round trip: the value of the option
       "prefetch" at the time of this execute */
    if (stmt->type == OCI_STMT_SELECT) {
        status = OCIAttrSet((dvoid *)stmt->stmthp, (ub4)OCI_HTYPE_STMT,
                            (dvoid *)&conn->prefetch, (ub4)0,
                            (ub4)OCI_ATTR_PREFETCH_ROWS, stmt->errhp);
        if (OCI8_FAILED(status)) {
            lua_pop(L, 1); /* pop conn */
            return checkerr(L, status, stmt->errhp);
        }
    }

    status = OCIStmtExecute(conn->svchp, stmt->stmthp, stmt->errhp,
                                  iters, (ub4)0,
                                  (CONST OCISnapshot *)NULL,
                                  (OCISnapshot *)NULL, mode);

    /* OCI_SUCCESS_WITH_INFO is a success, as in conn:execute */
    if (status != OCI_SUCCESS && status != OCI_SUCCESS_WITH_INFO
            && status != OCI_NO_DATA) {
        lua_pop(L, 1); /* pop conn */
        return checkerr(L, status, stmt->errhp);
    }

    if (stmt->type == OCI_STMT_SELECT) {
        /*
        ** For a SELECT, create a Cursor object. We pass a fresh Lua registry ref 
        ** to the stmt itself.
        */
        lua_pushvalue(L, 1); /* push stmt userdata */
        int stmt_ref_for_cur = luaL_ref(L, LUA_REGISTRYINDEX);
        stmt->cursor_open = 1;
        int ret = create_cursor(L, conn_idx, conn, stmt->stmthp, "", stmt_ref_for_cur);
	/* on failure create_cursor has already cleaned up the cursor
           (cursor_open reset, stmt_ref released) */
        lua_remove(L, conn_idx); /* pop conn */
        return ret;
    } else {
        /* DML: return the number of rows affected. */
        lua_pop(L, 1); /* pop conn */
        ub4 rows_affected = 0;
        ASSERT(L, OCIAttrGet((dvoid *)stmt->stmthp, (ub4)OCI_HTYPE_STMT,
                             (dvoid *)&rows_affected, (ub4 *)0,
                             (ub4)OCI_ATTR_ROW_COUNT, stmt->errhp),
               stmt->errhp);
#if LUA_VERSION_NUM >= 503
        lua_pushinteger(L, (lua_Integer)rows_affected);
#else
        lua_pushnumber(L, (lua_Number)rows_affected);
#endif
        return 1;
    }
}


/*** @type connection */
/***
Commits the current transaction.
@function commit
@treturn[1] boolean `true`
@treturn[2] boolean `false`
@treturn[2] string error message
@raise if the connection is closed
*/
/*
** Commit the current transaction.
*/
static int conn_commit (lua_State *L) {
	conn_data *conn = getconnection (L);
	sword status = OCITransCommit (conn->svchp, conn->errhp, OCI_DEFAULT);
	if (OCI8_FAILED (status))   /* with info the commit is done */
		return checkerr_false (L, status, conn->errhp);
/*
	if (conn->auto_commit == 0)
		ASSERT (L, OCITransStart (conn->svchp, conn->errhp...
*/
	lua_pushboolean (L, 1);
	return 1;
}


/*** @type connection */
/***
Rolls back the current transaction.
@function rollback
@treturn[1] boolean `true`
@treturn[2] boolean `false`
@treturn[2] string error message
@raise if the connection is closed
*/
/*
** Rollback the current transaction.
*/
static int conn_rollback (lua_State *L) {
	conn_data *conn = getconnection (L);
	sword status = OCITransRollback (conn->svchp, conn->errhp, OCI_DEFAULT);
	if (OCI8_FAILED (status))   /* with info the rollback is done */
		return checkerr_false (L, status, conn->errhp);
/*
	if (conn->auto_commit == 0)
		sql_begin(conn);
*/
	lua_pushboolean (L, 1);
	return 1;
}


/*** @type connection */
/***
Turns autocommit on or off.

A new connection has autocommit on: each statement is committed when it
succeeds. With autocommit off, changes stay in a transaction until
@{connection:commit} or @{connection:rollback}. Turning autocommit on rolls
back an open transaction. Oracle commits an open transaction implicitly at
every DDL statement (e.g. `CREATE TABLE`), also with autocommit off.

@function setautocommit
@tparam boolean on `true` to turn autocommit on, `false` to turn it off
@treturn[1] boolean `true`
@treturn[2] boolean `false`
@treturn[2] string error message, if the rollback fails; autocommit then
stays as it was
@raise if the connection is closed
*/
/*
** Set "auto commit" property of the connection.
** If 'true', then rollback current transaction.
** If 'false', then start a new transaction.
*/
static int conn_setautocommit (lua_State *L) {
	conn_data *conn = getconnection (L);
	if (lua_toboolean (L, 2)) {
		/* Undo active transaction; autocommit is on only if that worked */
		sword status = OCITransRollback (conn->svchp, conn->errhp,
			OCI_DEFAULT);
		if (OCI8_FAILED (status))   /* with info the rollback is done */
			return checkerr_false (L, status, conn->errhp);
		conn->auto_commit = 1;
	}
	else {
		conn->auto_commit = 0;
		/* sql_begin(conn);*/
	}
	lua_pushboolean(L, 1);
	return 1;
}


/*** @type connection */
/***
Sets a driver option of the connection.

Option `numbers` decides how `NUMBER` columns are read and affects cursors
opened afterwards:

- `"float"` (default): as a float, converted by OCI. Integers above 2^53 and
  some decimal fractions are not exact.
- `"exact"`: integral values in the integer range as Lua integers, all others
  as correctly rounded floats.

`BINARY_FLOAT` and `BINARY_DOUBLE` columns are always read as floats.

Option `prefetch` is the number of rows OCI fetches ahead in one round trip
to the server, an integer from 0 to 2147483647 (default 100). It applies to
queries executed afterwards, by `conn:execute` and by prepared statements.
Larger values read large results faster, but OCI allocates the buffer for
that many rows at every query, whatever the size of the result; very large
values fail with `ORA-01019`. Values from 100 to a few thousand are
sensible; 0 fetches each row on its own. When a query fails in the middle of
its result, the rows fetched ahead with the failing row are not delivered.
A result with a `LOB`, `JSON` or `VECTOR` column is fetched in blocks of up
to that many rows by the driver itself; a wide row gives fewer rows per
block (the buffers of a block take at most 16 MB), 0 and 1 a block of one
row.

Option `lobprefetch` is the amount of data of a `CLOB`, `NCLOB`, `JSON` or
`BLOB` value that OCI sends with its row, an integer from 0 to 2147483647
(default 0 = off). It applies to queries executed afterwards. It counts
UTF-16 units for `CLOB` and `NCLOB`, like `DBMS_LOB.GETLENGTH` (a character
outside the BMP, such as an emoji, counts two), and bytes for `BLOB` and
`JSON`. A value that fits needs no read round trip of its own; a larger one
is read as without the option. It is off by default because of a defect of
OCI: reading a `CLOB` or `NCLOB` longer than the size fails with
`ORA-22831` if the part sent with the row ends inside a character outside
the BMP.

Option `calltimeout` limits the time of each later call to the server
(execute, fetch, commit and so on), in milliseconds, an integer from 0 to
4294967295; 0 (default) means no limit. A call over the limit fails with
`ORA-03156`. OCI then has another `calltimeout` to clean up: if the server
stops the call in time (e.g. a loop in PL/SQL), the connection stays usable
and an open transaction stays open; if not (e.g. `DBMS_SESSION.SLEEP`), OCI
closes the connection, later calls fail with `ORA-03114` and the server rolls
the open transaction back. Close such a connection and open a new one.

@function setoption
@tparam string name name of the option
@param value new value: a string for `numbers`, an integer for `prefetch`,
`lobprefetch` and `calltimeout`
@treturn boolean `true`
@raise if the connection is closed, or for an unknown option or an
invalid value
@usage
assert(conn:setoption("numbers", "exact"))
local cur = conn:execute("SELECT COUNT(*) FROM emp")
print(math.type(cur:fetch()))   --> integer
cur:close()
assert(conn:setoption("prefetch", 1000))   -- for a large result
assert(conn:setoption("lobprefetch", 32767))   -- LOB data with the row
assert(conn:setoption("calltimeout", 5000))   -- no call longer than 5 s
*/
/*
** Set a driver option of the connection. Affects cursors created afterwards.
** Returns true; raises an error for an unknown option or value.
*/
static int conn_setoption (lua_State *L) {
	conn_data *conn = getconnection (L);
	const char *name = luaL_checkstring (L, 2);
	if (strcmp (name, "prefetch") == 0) {
		lua_Number n = lua_tonumber (L, 3);
		if (lua_type (L, 3) != LUA_TNUMBER || n != floor (n)
				|| n < 0 || n > (lua_Number) MINSWORDMAXVAL)
			return luaL_error (L, LUASQL_PREFIX"invalid value for option 'prefetch', "
				"expected an integer from 0 to 2147483647");
		conn->prefetch = (ub4) n;
		lua_pushboolean (L, 1);
		return 1;
	}
#ifdef OCI_ATTR_LOBPREFETCH_SIZE
	if (strcmp (name, "lobprefetch") == 0) {
		lua_Number n = lua_tonumber (L, 3);
		if (lua_type (L, 3) != LUA_TNUMBER || n != floor (n)
				|| n < 0 || n > (lua_Number) MINSWORDMAXVAL)
			return luaL_error (L, LUASQL_PREFIX"invalid value for option 'lobprefetch', "
				"expected an integer from 0 to 2147483647");
		conn->lobprefetch = (ub4) n;
		lua_pushboolean (L, 1);
		return 1;
	}
#endif
#ifdef OCI_ATTR_CALL_TIMEOUT
	if (strcmp (name, "calltimeout") == 0) {
		lua_Number n = lua_tonumber (L, 3);
		ub4 ms;
		sword status;
		if (lua_type (L, 3) != LUA_TNUMBER || n != floor (n)
				|| n < 0 || n > (lua_Number) UB4MAXVAL)
			return luaL_error (L, LUASQL_PREFIX"invalid value for option 'calltimeout', "
				"expected an integer from 0 to 4294967295");
		ms = (ub4) n;
		status = OCIAttrSet ((dvoid *)conn->svchp, (ub4)OCI_HTYPE_SVCCTX,
			(dvoid *)&ms, (ub4)0, (ub4)OCI_ATTR_CALL_TIMEOUT, conn->errhp);
		if (OCI8_FAILED (status))
			return checkerr (L, status, conn->errhp);
		conn->calltimeout = ms;
		lua_pushboolean (L, 1);
		return 1;
	}
#endif
	if (strcmp (name, "numbers") == 0) {
		const char *value = luaL_checkstring (L, 3);
		int i;
		for (i = 0; number_modes[i] != NULL; i++) {
			if (strcmp (value, number_modes[i]) == 0) {
				conn->number_mode = i;
				lua_pushboolean (L, 1);
				return 1;
			}
		}
		return luaL_error (L, LUASQL_PREFIX"invalid value '%s' for option 'numbers'",
			value);
	}
	return luaL_error (L, LUASQL_PREFIX"unknown option '%s'", name);
}


/*** @type connection */
/***
Reads a driver option of the connection.
@function getoption
@tparam string name name of the option, see @{connection:setoption}
@treturn string|integer current value
@raise if the connection is closed, or for an unknown option
*/
/*
** Return the current value of a driver option of the connection;
** raises an error for an unknown option.
*/
static int conn_getoption (lua_State *L) {
	conn_data *conn = getconnection (L);
	const char *name = luaL_checkstring (L, 2);
	if (strcmp (name, "numbers") == 0) {
		lua_pushstring (L, number_modes[conn->number_mode]);
		return 1;
	}
	if (strcmp (name, "prefetch") == 0) {
		lua_pushinteger (L, (lua_Integer) conn->prefetch);
		return 1;
	}
#ifdef OCI_ATTR_LOBPREFETCH_SIZE
	if (strcmp (name, "lobprefetch") == 0) {
		lua_pushinteger (L, (lua_Integer) conn->lobprefetch);
		return 1;
	}
#endif
#ifdef OCI_ATTR_CALL_TIMEOUT
	if (strcmp (name, "calltimeout") == 0) {
		lua_pushinteger (L, (lua_Integer) conn->calltimeout);
		return 1;
	}
#endif
	return luaL_error (L, LUASQL_PREFIX"unknown option '%s'", name);
}


/*** @type environment */
/***
Opens a connection to an Oracle database.

Without user and password (both `nil` or empty) the driver logs on with
external credentials, which Oracle Net takes from its configuration: the
operating system user (Windows with `SQLNET.AUTHENTICATION_SERVICES = (NTS)`
and a user `OPS$...` identified externally) or a wallet with the stored
password for the connect string. A missing user or password variable thus
does not fail by itself; see the
@{03-oracle.md|topic on Oracle} for the setup and the risk. A user name
`"proxy[user]"` logs on as `user` with the password of `proxy`.

A failing connect frees everything it allocated. A logon that succeeds with a
warning, e.g. a password in its grace period, counts as success. A connect
that cannot reach the server can take a few seconds; a net service name that
`tnsnames.ora` does not have can take about two minutes before `ORA-12154`.

@function connect
@tparam string source the database: an Easy Connect string
`"host[:port]/service"`, e.g. `"dbhost:1521/FREEPDB1"`, a net service name
of `tnsnames.ora` or a full connect descriptor
@tparam[opt] string user user name; without user and password: external
credentials
@tparam[opt] string password password of the user
@treturn[1] connection the new connection, with autocommit on
@treturn[2] nil
@treturn[2] string error message, e.g. with `ORA-01017` (invalid user name or
password) or `ORA-12541` (no listener); the text of logon errors is in the
language of the client
@raise if the environment is closed
@usage
local conn, err = env:connect("dbhost:1521/FREEPDB1", "scott",
                              os.getenv("ORACLE_PASSWORD"))
if not conn then error(err) end
local ext = assert(env:connect("LSQ_FREEPDB1"))   -- wallet or OS user
*/
/*
** Connects to a data source.
*/
static int env_connect (lua_State *L) {
	env_data *env = getenvironment (L);
	const char *sourcename = luaL_checkstring(L, 2);
	const char *username = luaL_optstring(L, 3, NULL);
	const char *password = luaL_optstring(L, 4, NULL);
	/* Sizes of strings */
	size_t snlen = strlen(sourcename);
	size_t userlen = (username) ? strlen(username) : 0;
	size_t passlen = (password) ? strlen(password) : 0;
	/* Alloc connection object */
	conn_data *conn = (conn_data *)LUASQL_NEWUD(L, sizeof(conn_data));

	/* fill in structure */
	luasql_setmeta (L, LUASQL_CONNECTION_OCI8);
	conn->env = LUA_NOREF;
	conn->closed = 1;
	conn->auto_commit = 1;
	conn->number_mode = NUMBER_FLOAT;
	conn->prefetch = PREFETCH_DEFAULT;
	conn->cur_counter = 0;
	conn->stmt_counter = 0;
	conn->loggedon = 0;
	conn->svchp = NULL;
	conn->errhp = NULL;
	conn->srvhp = NULL;
	conn->authp = NULL;
#ifdef OCI_ATTR_CALL_TIMEOUT
	conn->calltimeout = 0;
#endif
#ifdef OCI_ATTR_LOBPREFETCH_SIZE
	conn->lobprefetch = LOBPREFETCH_DEFAULT;
#endif

	/* error handler */
	ASSERT (L, OCIHandleAlloc((dvoid *) env->envhp,
		(dvoid **) &(conn->errhp), /* !!! */
		(ub4) OCI_HTYPE_ERROR, (size_t) 0, (dvoid **) 0), env->errhp);
	/* server, service context and session: explicit handles, so that
	   close can detach from the server (conn_close); without user and
	   password the session uses external credentials (OCI_CRED_EXT) */
	{
		OCIServer *srvhp = NULL;
		OCISvcCtx *svchp = NULL;
		OCISession *usrhp = NULL;
		int attached = 0, begun = 0;
		ub4 cred = (userlen == 0 && passlen == 0) ? OCI_CRED_EXT
		                                          : OCI_CRED_RDBMS;
		sword s = OCIHandleAlloc ((dvoid *)env->envhp, (dvoid **)&srvhp,
			(ub4)OCI_HTYPE_SERVER, (size_t)0, (dvoid **)0);
		if (!OCI8_FAILED (s)) {
			s = OCIServerAttach (srvhp, conn->errhp, (CONST text *)sourcename,
				(sb4)snlen, (ub4)OCI_DEFAULT);
			attached = !OCI8_FAILED (s);
		}
		if (!OCI8_FAILED (s))
			s = OCIHandleAlloc ((dvoid *)env->envhp, (dvoid **)&svchp,
				(ub4)OCI_HTYPE_SVCCTX, (size_t)0, (dvoid **)0);
		if (!OCI8_FAILED (s))
			s = OCIAttrSet ((dvoid *)svchp, (ub4)OCI_HTYPE_SVCCTX,
				(dvoid *)srvhp, (ub4)0, (ub4)OCI_ATTR_SERVER, conn->errhp);
		if (!OCI8_FAILED (s))
			s = OCIHandleAlloc ((dvoid *)env->envhp, (dvoid **)&usrhp,
				(ub4)OCI_HTYPE_SESSION, (size_t)0, (dvoid **)0);
		if (!OCI8_FAILED (s) && cred == OCI_CRED_RDBMS)
			s = OCIAttrSet ((dvoid *)usrhp, (ub4)OCI_HTYPE_SESSION,
				(dvoid *)username, (ub4)userlen, (ub4)OCI_ATTR_USERNAME,
				conn->errhp);
		if (!OCI8_FAILED (s) && cred == OCI_CRED_RDBMS)
			s = OCIAttrSet ((dvoid *)usrhp, (ub4)OCI_HTYPE_SESSION,
				(dvoid *)password, (ub4)passlen, (ub4)OCI_ATTR_PASSWORD,
				conn->errhp);
		/* OCI_SUCCESS_WITH_INFO (e.g. ORA-28002, password expires soon)
		   is a successful logon */
		if (!OCI8_FAILED (s)) {
			s = OCISessionBegin (svchp, conn->errhp, usrhp, cred,
				(ub4)OCI_DEFAULT);
			begun = !OCI8_FAILED (s);
		}
		if (!OCI8_FAILED (s))
			s = OCIAttrSet ((dvoid *)svchp, (ub4)OCI_HTYPE_SVCCTX,
				(dvoid *)usrhp, (ub4)0, (ub4)OCI_ATTR_SESSION, conn->errhp);
		if (OCI8_FAILED (s)) {
			/* read the error first, then free what this connect made;
			   the connection stays closed, so its finalizer does
			   nothing more */
			int ret = checkerr (L, s, conn->errhp);
			if (begun)
				OCISessionEnd (svchp, conn->errhp, usrhp, OCI_DEFAULT);
			if (attached)
				OCIServerDetach (srvhp, conn->errhp, OCI_DEFAULT);
			if (usrhp)
				OCIHandleFree ((dvoid *)usrhp, OCI_HTYPE_SESSION);
			if (svchp)
				OCIHandleFree ((dvoid *)svchp, OCI_HTYPE_SVCCTX);
			if (srvhp)
				OCIHandleFree ((dvoid *)srvhp, OCI_HTYPE_SERVER);
			OCIHandleFree ((dvoid *)conn->errhp, OCI_HTYPE_ERROR);
			conn->errhp = NULL;
			return ret;
		}
		conn->srvhp = srvhp;
		conn->svchp = svchp;
		/* the session handle also serves the datetime conversions
		   (OCI8_DTHNDL) */
		conn->authp = usrhp;
	}
	/* only a logged on connection keeps its environment alive */
	lua_pushvalue (L, 1);
	conn->env = luaL_ref (L, LUA_REGISTRYINDEX);
	conn->closed = 0;
	env->conn_counter++;
	conn->loggedon = 1;

	return 1;
}


/*** @type environment */
/***
Closes the environment and frees its OCI resources.

Fails while connections of the environment are open. The garbage collector
and a to-be-closed variable call it as well.

@function close
@treturn[1] boolean `true`
@treturn[2] boolean `false` if the environment is already closed or has open
connections
@treturn[2] string error message
*/
/*
** Close environment object.
*/
static int env_close (lua_State *L) {
	env_data *env = (env_data *)luaL_checkudata (L, 1, LUASQL_ENVIRONMENT_OCI8);
	luaL_argcheck (L, env != NULL, 1, LUASQL_PREFIX"environment expected");
	if (env->closed) {
		lua_pushboolean (L, 0);
		lua_pushstring (L, "Environment is already closed");
		return 2;
	}
	if (env->conn_counter > 0){
		lua_pushboolean (L, 0);
		lua_pushstring (L, "There are open connections");
		return 2;
	}

	env->closed = 1;
	/* release resources */
	if (env->errhp) {
		OCIHandleFree ((dvoid *)env->errhp, OCI_HTYPE_ERROR);
		env->errhp = NULL;
	}
	if (env->envhp) {
		OCIHandleFree ((dvoid *)env->envhp, OCI_HTYPE_ENV);
		env->envhp = NULL;
	}
	lua_pushboolean (L, 1);
	return 1;
}


/*
** Creates an Environment and returns it.
*/
static int create_environment (lua_State *L) {
	env_data *env = (env_data *)LUASQL_NEWUD(L, sizeof(env_data));
	sword status;
	luasql_setmeta (L, LUASQL_ENVIRONMENT_OCI8);
	/* fill in structure */
	env->closed = 0;
	env->conn_counter = 0;
	env->envhp = NULL;
	env->errhp = NULL;
	/* OCI_THREADED: several Lua states (e.g. lanes) may use OCI in
	   different threads at the same time, each with its own environment */
	status = OCIEnvNlsCreate ( &(env->envhp), (ub4)OCI_THREADED, (dvoid *)0,
			(dvoid * (*)(dvoid *, size_t)) 0,
			(dvoid * (*)(dvoid *, dvoid *, size_t)) 0,
			(void (*)(dvoid *, dvoid *)) 0,
			(size_t) 0,
			(dvoid **) 0,
			(ub2) 873, (ub2) 873);
	if (status != OCI_SUCCESS && status != OCI_SUCCESS_WITH_INFO)
		return luasql_faildirect (L, "couldn't create environment");
	/* error handler; without it the error is read from the environment
	   handle */
	status = OCIHandleAlloc ((dvoid *) env->envhp,
		(dvoid **) &(env->errhp),
		(ub4) OCI_HTYPE_ERROR, (size_t) 0, (dvoid **) 0);
	if (OCI8_FAILED (status)) {
		text errbuf[OCI_ERROR_MAXMSG_SIZE2];
		sb4 errcode = 0;
		errbuf[0] = '\0';
		env->errhp = NULL;
		/* errcode 0 (ORA-00000) means the handle holds no error */
		if (OCIErrorGet ((dvoid *)env->envhp, (ub4) 1, (text *) NULL,
				&errcode, errbuf, (ub4) sizeof (errbuf), OCI_HTYPE_ENV)
				!= OCI_SUCCESS)
			errcode = 0;
		lua_pushnil (L);
		if (errcode != 0)
			lua_pushfstring (L, LUASQL_PREFIX"%s", (const char *)errbuf);
		else
			lua_pushfstring (L, LUASQL_PREFIX"couldn't create the error "
				"handle (OCI status %d)", (int)status);
		return 2;
	}
	return 1;
}


/*
** Create metatables for each class of object.
*/
static void create_metatables (lua_State *L) {
	struct luaL_Reg environment_methods[] = {
		{"__gc", env_close}, /* Should this method be changed? */
		{"__close", env_close},
		{"close", env_close},
		{"connect", env_connect},
		{NULL, NULL},
	};
	struct luaL_Reg connection_methods[] = {
		{"__gc", conn_close}, /* Should this method be changed? */
		{"__close", conn_close},
		{"close", conn_close},
		{"execute", conn_execute},
		{"prepare", conn_prepare},
		{"commit", conn_commit},
		{"rollback", conn_rollback},
		{"setautocommit", conn_setautocommit},
		{"setoption", conn_setoption},
		{"getoption", conn_getoption},
		{NULL, NULL},
	};
	struct luaL_Reg cursor_methods[] = {
		{"__gc", cur_gc},
		{"__close", cur_gc},
		{"close", cur_close},
		{"getcolnames", cur_getcolnames},
		{"getcoltypes", cur_getcoltypes},
		{"fetch", cur_fetch},
		{NULL, NULL},
	};
	struct luaL_Reg statement_methods[] = {
		{"__gc", stmt_close},
		{"__close", stmt_close},
		{"execute", stmt_execute},
		{"reset", stmt_reset},
		{"close", stmt_close},
		{NULL, NULL},
	};
	luasql_createmeta (L, LUASQL_ENVIRONMENT_OCI8, environment_methods);
	luasql_createmeta (L, LUASQL_CONNECTION_OCI8, connection_methods);
	luasql_createmeta (L, LUASQL_CURSOR_OCI8, cursor_methods);
	luasql_createmeta (L, LUASQL_STATEMENT_OCI8, statement_methods);
	lua_pop (L, 4);
}


#ifdef _WIN32
/*
** The client check at require. oci.dll is delay-loaded (see
** CMakeLists.txt), so a missing or an older client would only fail at the
** first call of a function it lacks, with an exception of the delay-load
** helper. Here oci.dll is loaded, the functions newer than old clients are
** resolved, and the version of the client (OCIClientVersion, client 10.2
** on) is compared with the major version of the SDK the driver is built
** with. Raises if oci.dll is missing, if the client is older (unless
** LUASQL_OCI8_CLIENTCHECK is "warn") or if that variable has another value.
** With "warn" an older client is loaded with a warning (lua_warning from
** Lua 5.4 on, else stderr). Elsewhere the dynamic loader binds all
** functions at require (Lua loads C modules with RTLD_NOW).
*/
typedef void (*clientversion_fn) (sword *, sword *, sword *, sword *,
                                  sword *);
static void check_client (lua_State *L) {
	const char *mode = getenv ("LUASQL_OCI8_CLIENTCHECK");
	int warn = 0;
	HMODULE oci;
	clientversion_fn client_version;
	sword major = 0, minor = 0, update = 0, increment = 0, ext = 0;
	wchar_t wpath[MAX_PATH];
	char path[4 * MAX_PATH];

	if (mode != NULL && *mode != '\0') {
		if (strcmp (mode, "warn") == 0)
			warn = 1;
		else if (strcmp (mode, "error") != 0)
			luaL_error (L, "luasql.oci8: LUASQL_OCI8_CLIENTCHECK must be "
				"'error' or 'warn', got '%s'", mode);
	}
	oci = LoadLibraryA ("oci.dll");
	if (oci == NULL)
		luaL_error (L, "luasql.oci8: Oracle Instant Client not found "
			"(oci.dll, error %d). Copy the DLLs of Oracle Instant Client %d "
			"(64-bit) into the folder 'lib\\3rdparty' of your OneLuaPro "
			"installation or add its folder to PATH.", (int)GetLastError (),
			(int)OCI_MAJOR_VERSION);
#ifdef SQLT_VEC
	vector_to_text = (vectortotext_fn)GetProcAddress (oci, "OCIVectorToText");
#endif
	client_version = (clientversion_fn)GetProcAddress (oci,
		"OCIClientVersion");
	if (client_version != NULL) {
		client_version (&major, &minor, &update, &increment, &ext);
		if (major >= OCI_MAJOR_VERSION)
			return;
	}
	/* an older client: its version and the file actually loaded */
	wpath[0] = L'\0';
	path[0] = '\0';
	if (GetModuleFileNameW (oci, wpath, MAX_PATH) == 0
			|| WideCharToMultiByte (CP_UTF8, 0, wpath, -1, path,
				(int)sizeof (path), NULL, NULL) == 0)
		strcpy (path, "oci.dll");
	if (client_version != NULL)
		lua_pushfstring (L, "%d.%d.%d.%d.%d", (int)major, (int)minor,
			(int)update, (int)increment, (int)ext);
	else
		lua_pushliteral (L, "a version before 10.2");
	lua_pushfstring (L, "luasql.oci8: Oracle client %d or later required, "
		"found %s (%s)", (int)OCI_MAJOR_VERSION, lua_tostring (L, -1), path);
	lua_remove (L, -2);
	if (!warn) {
		lua_pushfstring (L, ". Copy the DLLs of Oracle Instant Client %d "
			"(64-bit) into the folder 'lib\\3rdparty' of your OneLuaPro "
			"installation or put its folder in front of PATH. "
			"LUASQL_OCI8_CLIENTCHECK=warn loads it anyway (not tested).",
			(int)OCI_MAJOR_VERSION);
		lua_concat (L, 2);
		lua_error (L);
	}
	lua_pushliteral (L, " (loaded anyway)");
	lua_concat (L, 2);
#if LUA_VERSION_NUM >= 504
	lua_warning (L, lua_tostring (L, -1), 0);
#else
	fprintf (stderr, "%s\n", lua_tostring (L, -1));
	fflush (stderr);
#endif
	lua_pop (L, 1);
}
#endif


/*
** Creates the metatables for the objects and registers the
** driver open method.
*/
LUASQL_API int luaopen_luasql_oci8 (lua_State *L) {
#ifdef _WIN32
	check_client (L);
#endif
	struct luaL_Reg driver[] = {
		{"oci8", create_environment},
		{NULL, NULL},
	};
	create_metatables (L);
	lua_newtable (L);
	luaL_setfuncs (L, driver, 0);
	luasql_set_info (L);
	luasql_set_types (L);
	return 1;
}
