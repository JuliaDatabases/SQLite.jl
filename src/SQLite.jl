module SQLite

using Random, Serialization
using WeakRefStrings, DBInterface

export DBInterface, SQLiteException

include("capi.jl")
import .C
struct SQLiteException <: Exception
    msg::AbstractString
end

# SQLite3 DB connection handle
const DBHandle = Ptr{C.sqlite3}
# SQLite3 statement handle
const StmtHandle = Ptr{C.sqlite3_stmt}

const StmtWrapper = Base.RefValue{StmtHandle}
const BlobHandle = Ptr{C.sqlite3_blob}
const BlobWrapper = Base.RefValue{BlobHandle}

# Normal constructor from filename
function sqliteexception(handle::DBHandle)
    isopen(handle) || throw(SQLiteException("DB is closed"))
    SQLiteException(unsafe_string(C.sqlite3_errmsg(handle)))
end
function sqliteexception(handle::DBHandle, stmt::StmtHandle)
    isopen(handle) || throw(SQLiteException("DB is closed"))
    errstr = unsafe_string(C.sqlite3_errmsg(handle))
    stmt_text_handle = C.sqlite3_expanded_sql(stmt)
    stmt_text = unsafe_string(stmt_text_handle)
    msg = "$errstr on statement \"$stmt_text\""
    C.sqlite3_free(stmt_text_handle)
    return SQLiteException(msg)
end

sqliteerror(args...) = throw(sqliteexception(args...))

include("base.jl")

"""
    `SQLite.DB()` => in-memory SQLite database
    `SQLite.DB(file)` => file-based SQLite database

Constructors for a representation of an sqlite database, either backed by an on-disk file or in-memory.

`SQLite.DB` requires the `file` string argument in the 2nd definition
as the name of either a pre-defined SQLite database to be opened,
or if the file doesn't exist, a database will be created.
Note that only sqlite 3.x version files are supported.

The `SQLite.DB` object represents a single connection to an SQLite database.
All other SQLite.jl functions take an `SQLite.DB` as the first argument as context.

To create an in-memory temporary database, call `SQLite.DB()`.

Call `close(db)` or `DBInterface.close!(db)` to close the connection, its BLOB
streams, and its registered prepared statements. Closing writable BLOB streams
can commit an implicit transaction; close errors are reported after all tracked
handles are closed. An open explicit transaction is rolled back by connection
teardown. A finalizer also closes an unreachable
connection, but its timing is not guaranteed. Leaving a function or scope does
not guarantee that the connection is closed. Use `try`/`finally` for deterministic
cleanup, including when an operation throws:

```jldoctest
julia> db = SQLite.DB();

julia> try
           DBInterface.execute(db, "CREATE TABLE results (value INTEGER)")
       finally
           close(db)
       end;

julia> isopen(db)
false
```
"""
mutable struct DB <: DBInterface.Connection
    file::String
    handle::DBHandle
    stmt_wrappers::IdDict{StmtWrapper,Nothing} # handles, including those with pending finalizers
    blob_handles::IdDict{BlobWrapper,Nothing} # retain handles until close, including pending finalizers
    lock::ReentrantLock # acquired before native calls that can invoke Julia callbacks
    registered_UDF_data::Vector{Any} # keep registered UDFs alive and not garbage collected

    function DB(f::AbstractString)
        handle_ptr = Ref{DBHandle}()
        f = String(isempty(f) ? f : expanduser(f))
        if @OK C.sqlite3_open(f, handle_ptr)
            db = new(f, handle_ptr[], IdDict{StmtWrapper,Nothing}(), IdDict{BlobWrapper,Nothing}(), ReentrantLock(), Any[])
            finalizer(_finalize!, db)
            return db
        else # error
            sqliteerror(handle_ptr[])
        end
    end
end
DB() = DB(":memory:")
DBInterface.connect(::Type{DB}) = DB()
DBInterface.connect(::Type{DB}, f::AbstractString) = DB(f)
DBInterface.close!(db::DB) = _close_db!(db, true)
Base.close(db::DB) = _close_db!(db, true)
Base.isopen(db::DB) = isopen(db.handle)
Base.isopen(handle::DBHandle) = handle != C_NULL

"""
    SQLite.intransaction(db::DB) -> Bool

Check if the database connection is currently in a transaction.
Returns `true` if in a transaction, `false` if in autocommit mode.
"""
intransaction(db::DB) = C.sqlite3_get_autocommit(db.handle) == 0

"""
    SQLite.backup(db::SQLite.DB, path::AbstractString; sleep_ms::Integer=250)

Create a backup of `db` at `path` using the SQLite backup API.
`sleep_ms` controls the delay when the backup encounters `SQLITE_BUSY`
or `SQLITE_LOCKED`.
Returns `path`.
"""
function backup(db::DB, path::AbstractString; sleep_ms::Integer = 250)
    isopen(db) || throw(SQLiteException("DB is closed"))
    dest = DB(path)
    backup_handle = C.sqlite3_backup_init(dest.handle, "main", db.handle, "main")
    if backup_handle == C_NULL
        err = sqliteexception(dest)
        close(dest)
        throw(err)
    end
    rc = C.SQLITE_OK
    finish_rc = C.SQLITE_OK
    try
        while true
            rc = C.sqlite3_backup_step(backup_handle, -1)
            if rc == C.SQLITE_OK
                continue
            elseif rc == C.SQLITE_BUSY || rc == C.SQLITE_LOCKED
                C.sqlite3_sleep(Cint(sleep_ms))
                continue
            end
            break
        end
    finally
        finish_rc = C.sqlite3_backup_finish(backup_handle)
    end
    if rc != C.SQLITE_DONE || finish_rc != C.SQLITE_OK
        err = sqliteexception(dest)
        close(dest)
        throw(err)
    end
    close(dest)
    return path
end

function finalize_statements!(db::DB)
    Base.@lock db.lock begin
        # Native finalizers may register or close statements through Julia callbacks.
        while !isempty(db.stmt_wrappers)
            batch = db.stmt_wrappers
            db.stmt_wrappers = IdDict{StmtWrapper,Nothing}()
            for stmt_wrapper in keys(batch)
                handle = stmt_wrapper[]
                stmt_wrapper[] = C_NULL
                C.sqlite3_finalize(handle)
            end
        end
        return db.stmt_wrappers
    end
end

function _close_db!(db::DB, report_errors::Bool = false)
    Base.@lock db.lock begin
        finalize_statements!(db)
        errors = nothing
        while !isempty(db.blob_handles)
            batch = db.blob_handles
            db.blob_handles = IdDict{BlobWrapper,Nothing}()
            for handle in keys(batch)
                err = _close_blob_handle!(db, handle, report_errors)
                if err !== nothing
                    errors === nothing && (errors = Any[])
                    push!(errors, err)
                end
            end
        end
        C.sqlite3_close_v2(db.handle)
        db.handle = C_NULL
        if errors !== nothing
            length(errors) == 1 && throw(only(errors))
            throw(CompositeException(errors))
        end
    end
    return
end

function _finalize!(db::DB)
    # Finalizers must defer rather than wait for another task's cleanup.
    if islocked(db.lock) || !trylock(db.lock)
        finalizer(_finalize!, db)
        return
    end
    try
        _close_db!(db)
    finally
        unlock(db.lock)
    end
    return
end

sqliteexception(db::DB) = sqliteexception(db.handle)

include("blob.jl")

function Base.show(io::IO, db::DB)
    print(io, string("SQLite.DB(", "\"$(db.file)\"", ")"))
end

# prepare given sql statement
# Prepare the first statement in `sql` at or after byte `offset`. Returns its handle,
# or C_NULL if only whitespace and comments remain, and the offset just past it.
function prepare_next(db::DB, sql::String, offset::Int)
    handle = Ref{StmtHandle}(C_NULL)
    tail = Ref{Ptr{Cchar}}(C_NULL)
    GC.@preserve sql begin
        start = pointer(sql) + offset
        @CHECK db C.sqlite3_prepare_v2(db.handle, start, sizeof(sql) - offset, handle, tail)
        return handle[], Int(tail[] - pointer(sql))
    end
end

function prepare_stmt_wrapper(db::DB, sql::AbstractString)
    sql = String(sql)
    handle, offset = prepare_next(db, sql, 0)
    if offset < sizeof(sql)
        # Anything but whitespace and comments after the first statement would be ignored.
        next = try
            prepare_next(db, sql, offset)[1]
        catch
            nothing # a statement that can't be prepared yet, e.g. using a table the first creates
        end
        if next != C_NULL
            next === nothing || C.sqlite3_finalize(next)
            C.sqlite3_finalize(handle)
            throw(ArgumentError("SQL contains multiple statements; use `DBInterface.executemultiple` to run them all"))
        end
    end
    return StmtWrapper(handle)
end

"""
    SQLite.Stmt(db, sql; register = true) => SQL.Stmt

Prepares an optimized internal representation of SQL statement in
the context of the provided SQLite3 `db` and constructs the `SQLite.Stmt`
Julia object that holds a reference to the prepared statement.

*Note*: the `sql` statement is not actually executed, but only compiled
(mainly for usage where the same statement is executed multiple times
with different parameters bound as values).

Call `DBInterface.close!(stmt)` to immediately close the statement. A finalizer
also closes an unreachable statement, but its timing is not guaranteed by leaving
a function or scope. A statement keeps its database connection reachable.

The keyword argument `register` controls whether the created `Stmt` is registered in the
provided SQLite3 database `db`. All registered and unclosed statements of a given DB
connection are automatically closed when the DB is garbage collected or closed explicitly
after calling `close(db)` or `DBInterface.close!(db)`.
The DB retains handle references without keeping statement objects or bound values alive.
This includes unreachable statements whose finalizers have not run yet, so their native
cleanup is completed during explicit DB close. An unfinished write can commit an implicit
transaction when finalized; use an explicit transaction when rollback is required.
With `register=false`, the caller remains responsible for closing the statement.
"""
mutable struct Stmt <: DBInterface.Statement
    db::DB
    stmt_wrapper::StmtWrapper
    # bound text and BLOB values, kept alive while SQLite reads them in place
    params::Dict{Int,Any}
    # current row number of the newest query on this statement; -1 once its run has ended
    cursor::Base.RefValue{Int}

    function Stmt(db::DB, stmt_wrapper::StmtWrapper; register::Bool = true)
        if register
            Base.@lock db.lock db.stmt_wrappers[stmt_wrapper] = nothing
        end
        stmt = new(db, stmt_wrapper, Dict{Int,Any}(), Ref(-1))
        finalizer(_finalize!, stmt)
        return stmt
    end
end

Stmt(db::DB, sql::AbstractString; register::Bool = true) =
    Stmt(db, prepare_stmt_wrapper(db, sql); register)

_get_stmt_handle(stmt::Stmt)::StmtHandle = stmt.stmt_wrapper[]
function _set_stmt_handle(stmt::Stmt, handle)
    stmt.stmt_wrapper[] = handle
end

# check if the statement is ready (not finalized due to _close_stmt!(Stmt) called)
isready(stmt::Stmt) = _get_stmt_handle(stmt) != C_NULL

function _close_stmt!(stmt::Stmt)
    Base.@lock stmt.db.lock begin
        stmt.cursor[] = -1
        handle = _get_stmt_handle(stmt)
        _set_stmt_handle(stmt, C_NULL)
        delete!(stmt.db.stmt_wrappers, stmt.stmt_wrapper)
        C.sqlite3_finalize(handle)
    end
    return C_NULL
end

function _finalize!(stmt::Stmt)
    if islocked(stmt.db.lock) || !trylock(stmt.db.lock)
        finalizer(_finalize!, stmt)
        return
    end
    try
        _close_stmt!(stmt)
    finally
        unlock(stmt.db.lock)
    end
    return
end

function sqliteexception(db::DB, stmt::Stmt)
    sqliteexception(db.handle, _get_stmt_handle(stmt))
end

"""
    DBInterface.prepare(db::SQLite.DB, sql::AbstractString)

Prepare an SQL statement given as a string in the sqlite database; returns an `SQLite.Stmt` compiled object.
See `DBInterface.execute`(@ref) for information on executing a prepared statement and passing parameters to bind.
A `SQLite.Stmt` object can be closed (resources freed) using `DBInterface.close!`(@ref).
"""
DBInterface.prepare(db::DB, sql::AbstractString) = Stmt(db, sql)

"""
    DBInterface.executemultiple(db::SQLite.DB, sql::AbstractString, [params]) -> Vector{SQLite.Query}

Run each statement in `sql` in order and return their result cursors. Each statement is
prepared after the previous one runs, so it can use tables created earlier in `sql`.
`params` are bound to every statement; use named parameters when statements take different ones.
Statements that ran before an error are not rolled back unless they're in a transaction.
"""
function DBInterface.executemultiple(db::DB, sql::AbstractString, params::DBInterface.StatementParams = ())
    sql = String(sql)
    results = Query[]
    offset = 0
    while offset < sizeof(sql)
        handle, offset = prepare_next(db, sql, offset)
        handle == C_NULL && break
        push!(results, DBInterface.execute(Stmt(db, StmtWrapper(handle)), params))
    end
    return results
end
DBInterface.getconnection(stmt::Stmt) = stmt.db
DBInterface.close!(stmt::Stmt) = _close_stmt!(stmt)

include("UDF.jl")
export @sr_str

"""
    SQLite.clear!(stmt::SQLite.Stmt)

Clears any bound values to a prepared SQL statement
"""
function clear!(stmt::Stmt)
    C.sqlite3_clear_bindings(_get_stmt_handle(stmt))
    empty!(stmt.params)
end

"""
    SQLite.bind!(stmt::SQLite.Stmt, values)

bind `values` to parameters in a prepared [`SQLite.Stmt`](@ref). Values can be:

* `Vector` or `Tuple`: where each element will be bound to an SQL parameter by index order
* `Dict` or `NamedTuple`; where values will be bound to named SQL parameters by the `Dict`/`NamedTuple` key

Additional methods exist for working individual SQL parameters:

* `SQLite.bind!(stmt, name, val)`: bind a single value to a named SQL parameter
* `SQLite.bind!(stmt, index, val)`: bind a single value to a SQL parameter by index number

Integer parameters use SQLite's signed 64-bit integer range.
Values outside the signed 64-bit range throw an `InexactError`.
SQLite stores a bound `NaN` as `NULL`, so it reads back as `missing` and fails a `NOT NULL` constraint.

From the [SQLite documentation](https://www3.sqlite.org/cintro.html):

> Usually, though,
> it is not useful to evaluate exactly the same SQL statement more than once.
> More often, one wants to evaluate similar statements.
> For example, you might want to evaluate an INSERT statement
> multiple times though with different values to insert.
> To accommodate this kind of flexibility,
> SQLite allows SQL statements to contain parameters
> which are "bound" to values prior to being evaluated.
> These values can later be changed and the same prepared statement
> can be evaluated a second time using the new values.
>
> In SQLite,
> wherever it is valid to include a string literal,
> one can use a parameter in one of the following forms:
>
> - `?`
> - `?NNN`
> - `:AAA`
> - `\$AAA`
> - `@AAA`
>
> In the examples above,
> `NNN` is an integer value and `AAA` is an identifier.
> A parameter initially has a value of `NULL`.
> Prior to calling `sqlite3_step()` for the first time
> or immediately after `sqlite3_reset()``,
> the application can invoke one of the `sqlite3_bind()` interfaces
> to attach values to the parameters.
> Each call to `sqlite3_bind()` overrides prior bindings on the same parameter.

"""
function bind! end

function bind!(stmt::Stmt, params::DBInterface.NamedStatementParams)
    handle = _get_stmt_handle(stmt)
    nparams = C.sqlite3_bind_parameter_count(handle)
    (nparams <= length(params)) || throw(
        SQLiteException("values should be provided for all query placeholders"),
    )
    for i in 1:nparams
        # a nameless `?` parameter has a NULL name
        nameptr = C.sqlite3_bind_parameter_name(handle, i)
        nameptr == C_NULL && throw(
            SQLiteException("nameless parameters should be passed as a Vector"),
        )
        name = unsafe_string(nameptr)
        # name is returned with the ':', '@' or '$' at the start
        sym = Symbol(name[2:end])
        haskey(params, sym) || throw(
            SQLiteException(
                "`$name` not found in values keyword arguments to bind to sql statement",
            ),
        )
        bind!(stmt, i, params[sym])
    end
end

function bind!(stmt::Stmt, values::DBInterface.PositionalStatementParams)
    nparams = C.sqlite3_bind_parameter_count(_get_stmt_handle(stmt))
    (nparams == length(values)) || throw(
        SQLiteException("values should be provided for all query placeholders"),
    )
    for i in 1:nparams
        @inbounds bind!(stmt, i, values[i])
    end
end

bind!(stmt::Stmt; kwargs...) = bind!(stmt, kwargs.data)

# Binding parameters to SQL statements
function bind!(stmt::Stmt, name::AbstractString, val::Any)
    i::Int = C.sqlite3_bind_parameter_index(_get_stmt_handle(stmt), name)
    if i == 0
        throw(SQLiteException("SQL parameter $name not found in $stmt"))
    end
    bind!(stmt, i, val)
end

# binding method for internal _Stmt class
function bind!(stmt::Stmt, i::Integer, val::AbstractFloat)
    @CHECK stmt.db C.sqlite3_bind_double(
        _get_stmt_handle(stmt),
        i,
        Float64(val),
    )
end
function bind!(stmt::Stmt, i::Integer, val::Int32)
    @CHECK stmt.db C.sqlite3_bind_int(_get_stmt_handle(stmt), i, val)
end
function bind!(stmt::Stmt, i::Integer, val::Int64)
    @CHECK stmt.db C.sqlite3_bind_int64(_get_stmt_handle(stmt), i, val)
end
bind!(stmt::Stmt, i::Integer, val::Integer) = bind!(stmt, i, Int64(val))
function bind!(stmt::Stmt, i::Integer, val::Missing)
    @CHECK stmt.db C.sqlite3_bind_null(_get_stmt_handle(stmt), i)
end
function bind!(stmt::Stmt, i::Integer, val::Nothing)
    @CHECK stmt.db C.sqlite3_bind_null(_get_stmt_handle(stmt), i)
end
# `val` converted for a `Ptr{Cchar}` argument, and the length of its UTF-8 text in bytes.
# `sizeof(val)` counts code units, which are UTF-8 bytes only for UTF-8 string types;
# others convert to a `String`.
function cstring(val::AbstractString)
    cval = Base.cconvert(Ptr{Cchar}, val)
    return cval, cval isa String ? sizeof(cval) : sizeof(val)
end

function bind!(stmt::Stmt, i::Integer, val::AbstractString)
    cval, nbytes = cstring(val)
    stmt.params[i] = cval
    @CHECK stmt.db C.sqlite3_bind_text(
        _get_stmt_handle(stmt),
        i,
        cval,
        nbytes,
        C_NULL,
    )
end
function bind!(stmt::Stmt, i::Integer, val::WeakRefString{UInt8})
    stmt.params[i] = val
    @CHECK stmt.db C.sqlite3_bind_text(
        _get_stmt_handle(stmt),
        i,
        val.ptr,
        val.len,
        C_NULL,
    )
end
function bind!(stmt::Stmt, i::Integer, val::WeakRefString{UInt16})
    stmt.params[i] = val
    @CHECK stmt.db C.sqlite3_bind_text16(
        _get_stmt_handle(stmt),
        i,
        val.ptr,
        val.len * 2,
        C_NULL,
    )
end
function bind!(stmt::Stmt, i::Integer, val::Bool)
    @CHECK stmt.db C.sqlite3_bind_int(_get_stmt_handle(stmt), i, Int32(val))
end
function bind!(stmt::Stmt, i::Integer, val::Vector{UInt8})
    stmt.params[i] = val
    @CHECK stmt.db C.sqlite3_bind_blob(
        _get_stmt_handle(stmt),
        i,
        val,
        sizeof(val),
        C.SQLITE_STATIC,
    )
end
function bind!(stmt::Stmt, i::Integer, val::Base.ReinterpretArray{UInt8, 1, T, <:DenseVector{T}, false}) where T
    stmt.params[i] = val
    @CHECK stmt.db C.sqlite3_bind_blob(
        _get_stmt_handle(stmt),
        i,
        Ref(val, 1),
        sizeof(eltype(val)) * length(val),
        C.SQLITE_STATIC,
    )
end
# Fallback is BLOB and defaults to serializing the julia value

# internal wrapper mutable struct to, in-effect, mark something which has been serialized
struct Serialized
    object::Any
end

function sqlserialize(x)
    buffer = IOBuffer()
    # deserialize will sometimes return a random object when called on an array
    # which has not been previously serialized, we can use this mutable struct to check
    # that the array has been serialized
    s = Serialized(x)
    Serialization.serialize(buffer, s)
    return take!(buffer)
end
# fallback method to bind arbitrary julia `val` to the parameter at index `i` (object is serialized)
bind!(stmt::Stmt, i::Integer, val::Any) = bind!(stmt, i, sqlserialize(val))

struct SerializeError <: Exception
    msg::String
end

# magic bytes that indicate that a value is in fact a serialized julia value, instead of just a byte vector
# these bytes depend on the julia version and other things, so they are determined using an actual serialization
const SERIALIZATION = sqlserialize(0)[1:18]

# Bytes 4 and 5 of the header hold the Serialization format version and the word size. A value
# written by another Julia version still matches, then deserializes or throws a SerializeError.
function isserialized(r)
    n = length(SERIALIZATION)
    return length(r) >= n && @views r[1:3] == SERIALIZATION[1:3] && r[6:n] == SERIALIZATION[6:n]
end

function sqldeserialize(r)
    if isserialized(r)
        try
            v = Base.invokelatest(Serialization.deserialize, IOBuffer(r))
            return v.object
        catch e
            throw(
                SerializeError(
                    "Error deserializing non-primitive value out of database; this is probably due to using SQLite.jl with a different Julia version than was used to originally serialize the database values. The same Julia version that was used to serialize should be used to extract the database values into a different format (csv file, feather file, etc.) and then loaded back into the sqlite database with the current Julia version.",
                ),
            )
        end
    else
        return r
    end
end
#TODO:
#int sqlite3_bind_zeroblob(sqlite3_stmt*, int, int n);
#int sqlite3_bind_value(sqlite3_stmt*, int, const sqlite3_value*);

# get julia type for given column of the given statement
function juliatype(handle, col, scanrows::Bool = false)
    stored_typeid = C.sqlite3_column_type(handle, col - 1)
    # Rewinding after a scan re-runs the statement, which would repeat the writes of
    # e.g. `INSERT ... RETURNING`; such a column gets its declared type or `Any`.
    if scanrows && stored_typeid == C.SQLITE_NULL && C.sqlite3_stmt_readonly(handle) == 0
        decl_typestr = C.sqlite3_column_decltype(handle, col - 1)
        return decl_typestr == C_NULL ? Any : juliatype(unsafe_string(decl_typestr), Any)
    end
    did_row_scan = false
    while scanrows && stored_typeid == C.SQLITE_NULL
        # Scan forward through the rows until we find a non-NULL value for this column
        st = C.sqlite3_step(handle)
        did_row_scan = true
        st == C.SQLITE_ROW || break
        stored_typeid = C.sqlite3_column_type(handle, col - 1)
        if stored_typeid != C.SQLITE_NULL
            break
        end
    end
    if stored_typeid == C.SQLITE_BLOB
        # blobs are serialized julia types, so just try to deserialize it
        # when forward scanning we need to use the current step to deserialize
        deser_val = sqlitevalue(Any, handle, col)
        # FIXME deserialized type have priority over declared type, is it fine?
        if did_row_scan
            C.sqlite3_reset(handle)
            C.sqlite3_step(handle)
        end
        return typeof(deser_val)
    else
        stored_type = juliatype(stored_typeid)
    end
    if did_row_scan
        C.sqlite3_reset(handle)
        C.sqlite3_step(handle)
    end
    decl_typestr = C.sqlite3_column_decltype(handle, col - 1)
    if decl_typestr != C_NULL
        return juliatype(unsafe_string(decl_typestr), stored_type)
    else
        return stored_type
    end
end

# convert SQLite stored type into Julia equivalent
function juliatype(x::Integer)
    x == C.SQLITE_INTEGER ? Int64 :
    x == C.SQLITE_FLOAT ? Float64 :
    x == C.SQLITE_TEXT ? String : x == C.SQLITE_NULL ? Missing : Any
end

# convert SQLite declared type into Julia equivalent,
# fall back to default (stored type), if no good match
function juliatype(decl_typestr::AbstractString, default::Type = Any)
    typeuc = uppercase(decl_typestr)
    # try to match the type affinities described in the "Affinity Name Examples" section
    # of https://www.sqlite.org/datatype3.html
    if typeuc in (
        "INTEGER",
        "INT",
        "TINYINT",
        "SMALLINT",
        "MEDIUMINT",
        "BIGINT",
        "UNSIGNED BIG INT",
        "INT2",
        "INT8",
    )
        return Int64
    elseif typeuc in ("NUMERIC", "REAL", "FLOAT", "DOUBLE", "DOUBLE PRECISION")
        return Float64
    elseif typeuc == "TEXT"
        return String
    elseif typeuc == "BLOB" || typeuc == "ANY" # ANY: a STRICT table column of any storage class
        return Any
    elseif typeuc == "DATETIME"
        return default # FIXME
    elseif typeuc == "TIMESTAMP"
        return default # FIXME
    elseif occursin(
        r"^N?V?A?R?Y?I?N?G?\s*CHARA?C?T?E?R?T?E?X?T?\s*\(?\d*\)?$"i,
        typeuc,
    )
        return String
    elseif occursin(r"^NUMERIC\(\d+,\d+\)$", typeuc)
        return Float64
    else
        return default
    end
end

function sqlitevalue(
    ::Type{T},
    handle,
    col,
)::T where {T<:Union{Base.BitSigned,Base.BitUnsigned}}
    convert(T, C.sqlite3_column_int64(handle, col - 1))
end
const FLOAT_TYPES = Union{Float16,Float32,Float64} # exclude BigFloat
function sqlitevalue(::Type{T}, handle, col)::T where {T<:FLOAT_TYPES}
    convert(T, C.sqlite3_column_double(handle, col - 1))
end
#TODO: test returning a WeakRefString instead of calling `unsafe_string`
function sqlitevalue(::Type{T}, handle, col)::T where {T<:AbstractString}
    text = C.sqlite3_column_text(handle, col - 1)
    nbytes = C.sqlite3_column_bytes(handle, col - 1)
    convert(T, unsafe_string(text, nbytes))
end
function sqlitevalue(::Type{T}, handle, col) where {T}
    blob = convert(Ptr{UInt8}, C.sqlite3_column_blob(handle, col - 1))
    b = C.sqlite3_column_bytes(handle, col - 1)
    buf = zeros(UInt8, b) # global const?
    unsafe_copyto!(pointer(buf), blob, b)
    r = sqldeserialize(buf)
    return r
end

# conversion from Julia to SQLite3 types
# `INTEGER`, not `INT`, so that a single integer primary key is SQLite's rowid alias
sqlitetype_(::Type{<:Integer}) = "INTEGER"
sqlitetype_(::Type{<:AbstractFloat}) = "REAL"
sqlitetype_(::Type{<:AbstractString}) = "TEXT"
sqlitetype_(::Type) = "BLOB" # fallback

sqlitetype(::Type{Missing}) = "NULL"
sqlitetype(::Type{Nothing}) = "NULL"
sqlitetype(::Type{Union{T,Missing}}) where {T} = sqlitetype_(T)
sqlitetype(::Type{T}) where {T} = string(sqlitetype_(T), " NOT NULL")

"""
    SQLite.execute(db::SQLite.DB, sql::AbstractString, [params]) -> Int
    SQLite.execute(stmt::SQLite.Stmt, [params]) -> Int

An internal method that executes the SQL statement (provided either as a `db` connection and `sql` command,
or as an already prepared `stmt` (see [`SQLite.Stmt`](@ref))) with given `params` parameters
(either positional (`Vector` or `Tuple`), named (`Dict` or `NamedTuple`), or specified as keyword arguments).

Returns the SQLite status code of operation.

*Note*: this is a low-level method that just executes the SQL statement,
but does not retrieve any data from `db`.
To get the results of a SQL query, it is recommended to use [`DBInterface.execute`](@ref).
"""
function execute end

function execute(db::DB, stmt::Stmt, params::DBInterface.StatementParams = ())
    Base.@lock db.lock begin
        stmt.cursor[] = -1 # a new run ends the previous query's rows
        handle = _get_stmt_handle(stmt)
        C.sqlite3_reset(handle)
        bind!(stmt, params)
        r = C.sqlite3_step(handle)
        if r == C.SQLITE_DONE
            C.sqlite3_reset(handle)
        elseif r != C.SQLITE_ROW
            e = sqliteexception(db)
            C.sqlite3_reset(handle)
            throw(e)
        end
        return r
    end
end

function execute(stmt::Stmt, params::DBInterface.StatementParams)
    execute(stmt.db, stmt, params)
end

execute(stmt::Stmt; kwargs...) = execute(stmt.db, stmt, NamedTuple(kwargs))

function execute(
    db::DB,
    sql::AbstractString,
    params::DBInterface.StatementParams,
)
    # prepare without registering Stmt in DB
    stmt = Stmt(db, sql; register = false)
    try
        return execute(db, stmt, params)
    finally
        _close_stmt!(stmt) # immediately close, don't wait for GC
    end
end

function execute(db::DB, sql::AbstractString; kwargs...)
    execute(db, sql, NamedTuple(kwargs))
end

"""
    SQLite.esc_id(x::Union{AbstractString,Vector{AbstractString}})

Escape SQLite identifiers
(e.g. column, table or index names).
Can be either a string or a vector of strings
(note does not check for null characters).
A vector of identifiers will be separated by commas.

Example:

```julia
julia> using SQLite, DataFrames

julia> df = DataFrame(label=string.(rand("abcdefg", 10)), value=rand(10));

julia> db = SQLite.DB(mktemp()[1]);

julia> tbl |> SQLite.load!(db, "temp");

julia> DBInterface.execute(db,"SELECT * FROM temp WHERE label IN ('a','b','c')") |> DataFrame
4×2 DataFrame
│ Row │ label   │ value    │
│     │ String⍰ │ Float64⍰ │
├─────┼─────────┼──────────┤
│ 1   │ c       │ 0.603739 │
│ 2   │ c       │ 0.429831 │
│ 3   │ b       │ 0.799696 │
│ 4   │ a       │ 0.603586 │

julia> q = ['a','b','c'];

julia> DBInterface.execute(db,"SELECT * FROM temp WHERE label IN (\$(SQLite.esc_id(q)))") |> DataFrame
4×2 DataFrame
│ Row │ label   │ value    │
│     │ String⍰ │ Float64⍰ │
├─────┼─────────┼──────────┤
│ 1   │ c       │ 0.603739 │
│ 2   │ c       │ 0.429831 │
│ 3   │ b       │ 0.799696 │
│ 4   │ a       │ 0.603586 │
```
"""
function esc_id end

esc_id(x::AbstractString) = "\"" * replace(x, "\"" => "\"\"") * "\""
function esc_id(X::AbstractVector{S}) where {S<:AbstractString}
    join(map(esc_id, X), ',')
end

# Transaction-based commands
"""
    SQLite.transaction(db, mode="DEFERRED")
    SQLite.transaction(func, db)

Begin a transaction in the specified `mode`, default = "DEFERRED".

If `mode` is one of "", "DEFERRED", "IMMEDIATE" or "EXCLUSIVE" then a
transaction of that (or the default) mutable struct is started. Otherwise a savepoint
is created whose name is `mode` converted to AbstractString.

In the second method, `func` is executed within a transaction, committed upon
successful execution and rolled back if `func` throws. The connection's
`PRAGMA synchronous` setting is used unchanged.
"""
function transaction end

function transaction(db::DB, mode = "DEFERRED")
    already_in_transaction = intransaction(db)
    if uppercase(mode) in ["", "DEFERRED", "IMMEDIATE", "EXCLUSIVE"]
        if already_in_transaction
            # If already in a transaction, use a savepoint instead
            execute(db, "SAVEPOINT $(mode);")
        else
            execute(db, "BEGIN $(mode) TRANSACTION;")
        end
    else
        execute(db, "SAVEPOINT $(mode);")
    end
end

DBInterface.transaction(f, db::DB) = transaction(f, db)

@inline function transaction(f::Function, db::DB)
    # generate a random name for the savepoint
    name = string("SQLITE", Random.randstring(10))
    outermost = !intransaction(db)
    transaction(db, name)
    try
        result = f()
        commit(db, name)
        return result
    catch
        # A failed statement can end the whole transaction (`ON CONFLICT ROLLBACK`,
        # `SQLITE_FULL`), and a failed outermost RELEASE (`SQLITE_BUSY`) leaves it open.
        if intransaction(db)
            if outermost
                rollback(db)
            else
                rollback(db, name)
                commit(db, name) # savepoints are not released on rollback
            end
        end
        rethrow()
    end
end

"""
    SQLite.commit(db)
    SQLite.commit(db, name)

commit a transaction or named savepoint
"""
function commit end

commit(db::DB) = execute(db, "COMMIT TRANSACTION;")
commit(db::DB, name::AbstractString) = execute(db, "RELEASE SAVEPOINT $(name);")

"""
    SQLite.rollback(db)
    SQLite.rollback(db, name)

rollback transaction or named savepoint
"""
function rollback end

rollback(db::DB) = execute(db, "ROLLBACK TRANSACTION;")
function rollback(db::DB, name::AbstractString)
    execute(db, "ROLLBACK TRANSACTION TO SAVEPOINT $(name);")
end

"""
    SQLite.drop!(db, table; ifexists::Bool=false)

drop the SQLite table `table` from the database `db`; `ifexists=true` will prevent an error being thrown if `table` doesn't exist

The database file keeps its size. Run `VACUUM` outside a transaction to reclaim the
space; it can renumber the rowids of tables without an `INTEGER PRIMARY KEY`.
"""
function drop!(db::DB, table::AbstractString; ifexists::Bool = false)
    exists = ifexists ? "IF EXISTS" : ""
    transaction(db) do
        execute(db, "DROP TABLE $exists $(esc_id(table))")
    end
end

"""
    SQLite.dropindex!(db, index; ifexists::Bool=false)

drop the SQLite index `index` from the database `db`; `ifexists=true` will not return an error if `index` doesn't exist
"""
function dropindex!(db::DB, index::AbstractString; ifexists::Bool = false)
    exists = ifexists ? "IF EXISTS" : ""
    transaction(db) do
        execute(db, "DROP INDEX $exists $(esc_id(index))")
    end
end

"""
    SQLite.createindex!(db, table, index, cols; unique=true, ifnotexists=false)

create the SQLite index `index` on the table `table` using `cols`,
which may be a single column or vector of columns.
`unique` specifies whether the index will be unique or not.
`ifnotexists=true` will not throw an error if the index already exists
"""
function createindex!(
    db::DB,
    table::AbstractString,
    index::AbstractString,
    cols::Union{S,AbstractVector{S}};
    unique::Bool = true,
    ifnotexists::Bool = false,
) where {S<:AbstractString}
    u = unique ? "UNIQUE" : ""
    exists = ifnotexists ? "IF NOT EXISTS" : ""
    transaction(db) do
        execute(
            db,
            "CREATE $u INDEX $exists $(esc_id(index)) ON $(esc_id(table)) ($(esc_id(cols)))",
        )
    end
    execute(db, "ANALYZE $(esc_id(index))")
    return
end

# Declared columns take precedence over SQLite's built-in rowid names.
# table_xinfo includes generated and hidden columns that table_info omits.
function rowidname(db::DB, table::AbstractString)
    names = DBInterface.execute(db, "PRAGMA table_xinfo($(esc_id(table)))") do rows
        [row.name for row in rows]
    end
    for alias in ("_rowid_", "rowid", "oid")
        any(name -> C.sqlite3_stricmp(name, alias) == 0, names) || return alias
    end
    throw(SQLiteException("Columns in $(esc_id(table)) hide all three SQLite rowid names"))
end

"""
    SQLite.removeduplicates!(db, table, cols)

Keep the row with the largest SQLite rowid for each distinct combination of
values in `cols`, an array of column names. An unknown column raises a
`SQLiteException` without deleting any rows.

The table must have a rowid accessible through at least one of `_rowid_`,
`rowid`, or `oid` that is not a declared column.
"""
function removeduplicates!(
    db::DB,
    table::AbstractString,
    cols::AbstractArray{T},
) where {T<:AbstractString}
    # An unqualified, double-quoted unknown name can be a string literal in
    # SQLite, grouping unrelated rows together. Qualification requires a column.
    colsstr = join(("src.$(esc_id(c))" for c in cols), ", ")
    transaction(db) do
        id = rowidname(db, table)
        execute(
            db,
            "DELETE FROM $(esc_id(table)) WHERE $id NOT IN " *
            "(SELECT max(src.$id) FROM $(esc_id(table)) AS src GROUP BY $colsstr)",
        )
    end
    execute(db, "ANALYZE $(esc_id(table))")
end

include("tables.jl")

"""
    SQLite.tables(db, sink=columntable)

returns a list of tables in `db`
"""
function tables(db::DB, sink = columntable)
    tblnames = DBInterface.execute(
        sink,
        db,
        "SELECT name FROM sqlite_master WHERE type='table';",
    )
    return [
        DBTable(
            tbl,
            Tables.schema(
                DBInterface.execute(db, "SELECT * FROM $(esc_id(tbl)) LIMIT 0"),
            ),
        ) for tbl in tblnames.name
    ]
end

"""
    SQLite.indices(db, sink=columntable)

returns a list of indices in `db`
"""
function indices(db::DB, sink = columntable)
    DBInterface.execute(
        sink,
        db,
        "SELECT name FROM sqlite_master WHERE type='index';",
    )
end

"""
    SQLite.columns(db, table, sink=columntable)

returns a list of columns in `table`
"""
function columns(db::DB, table::AbstractString, sink = columntable)
    DBInterface.execute(sink, db, "PRAGMA table_info($(esc_id(table)))")
end

"""
    SQLite.last_insert_rowid(db)

returns the auto increment id of the last row
"""
last_insert_rowid(db::DB) = C.sqlite3_last_insert_rowid(db.handle)

"""
    SQLite.enable_load_extension(db, enable::Bool=true)

Enables extension loading (off by default) on the sqlite database `db`. Pass `false` as the second argument to disable.
"""
function enable_load_extension(db::DB, enable::Bool = true)
    C.sqlite3_enable_load_extension(db.handle, enable)
end

"""
    SQLite.busy_timeout(db, ms::Integer=0)

Set a busy handler that sleeps for a specified amount of milliseconds  when a table is locked. After at least ms milliseconds of sleeping, the handler will return 0, causing sqlite to return SQLITE_BUSY.
"""
busy_timeout(db::DB, ms::Integer = 0) = C.sqlite3_busy_timeout(db.handle, ms)

end # module
