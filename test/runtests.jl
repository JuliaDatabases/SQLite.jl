using SQLite
using Test, Dates, Random, WeakRefStrings, Tables, DBInterface

include("statement_lifetime.jl")
include("aggregate_state.jl")
include("blob.jl")

import Base: +, ==

mutable struct Point{T}
    x::T
    y::T
end

==(a::Point, b::Point) = a.x == b.x && a.y == b.y

mutable struct Point3D{T<:Number}
    x::T
    y::T
    z::T
end

==(a::Point3D, b::Point3D) = a.x == b.x && a.y == b.y && a.z == b.z
+(a::Point3D, b::Point3D) = Point3D(a.x + b.x, a.y + b.y, a.z + b.z)

triple(x) = 3x

function add4(q)
    q + 4
end

mult(args...) = *(args...)
str2arr(s) = Vector{UInt8}(s)
doublesum_step(persist, current) = persist + current
doublesum_final(persist) = 2 * persist
mycount(p, c) = p + 1
bigsum(p, c) = p + big(c)
sumpoint(p::Point3D, x, y, z) = p + Point3D(x, y, z)

"""
    setup_clean_test_db() do db
        @test db isa SQLite.DB
    end

Copy test sqlite file to temp directory, path `tmp_dir/test.sqlite`,
overwrite file if necessary and set permissions.
"""
function setup_clean_test_db(f::Function)
    dbfile = joinpath(dirname(pathof(SQLite)), "../test/Chinook_Sqlite.sqlite")
    tmp_dir = mktempdir()
    test_dbfile = joinpath(tmp_dir, "test.sqlite")

    cp(dbfile, test_dbfile; force = true)
    chmod(test_dbfile, 0o777)

    db = SQLite.DB(test_dbfile)
    try
        f(db)
    finally
        close(db)
        rm(tmp_dir; recursive = true)
    end
end

# UnknownSchemaTable is a minimal Tables.jl source used by the `load!`
# schema-handling tests; defined at top level so its method extensions are
# available to every testset below.
struct UnknownSchemaTable end

Tables.isrowtable(::Type{UnknownSchemaTable}) = true
Tables.rows(x::UnknownSchemaTable) = x
Base.length(x::UnknownSchemaTable) = 3
function Base.iterate(::UnknownSchemaTable, st = 1)
    st == 4 ? nothing : ((a = 1, b = 2 + st, c = 3 + st), st + 1)
end

# An AbstractString stored as UTF-16 code units, so its sizeof is not its UTF-8 byte count.
struct UTF16Str <: AbstractString
    units::Vector{UInt16}
end
UTF16Str(s::String) = UTF16Str(transcode(UInt16, s))
Base.ncodeunits(s::UTF16Str) = length(s.units)
Base.codeunit(::UTF16Str) = UInt16
Base.codeunit(s::UTF16Str, i::Integer) = s.units[i]
Base.isvalid(s::UTF16Str, i::Int) = checkbounds(Bool, s.units, i) && !(0xdc00 <= s.units[i] <= 0xdfff)
function Base.iterate(s::UTF16Str, i::Int = 1)
    i > length(s.units) && return nothing
    c = s.units[i]
    0xd800 <= c <= 0xdbff || return (Char(c), i + 1)
    return (Char(0x10000 + ((UInt32(c) - 0xd800) << 10) + (s.units[i+1] - 0xdc00)), i + 2)
end

@testset "SQLite" begin
    @testset "type conversion" begin
        @testset "Integer parameters (issue #313)" begin
            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE integers (x INTEGER)")
            DBInterface.execute(db, "INSERT INTO integers VALUES (42)")
            for T in (Int8, Int16, Int32, Int64, Int128,
                      UInt8, UInt16, UInt32, UInt64, UInt128, BigInt)
                x = T(42)
                for params in ((x,), [x], (x = x,), Dict(:x => x))
                    result = DBInterface.execute(
                        columntable, db, "SELECT x FROM integers WHERE x = :x", params,
                    )
                    @test result.x == [42]
                end
                result = DBInterface.execute(
                    rowtable, db, "SELECT typeof(?1) AS storage, ?1 AS value", (x,),
                )
                @test only(result) === (storage = "integer", value = Int64(42))
                SQLite.load!((x = [x],), db, "loaded"; strict = true)
                result = DBInterface.execute(columntable, db, "SELECT x FROM loaded")
                @test result.x == [42]
                SQLite.drop!(db, "loaded")
            end
            stmt = SQLite.Stmt(db, "SELECT :x AS x")
            for x in (false, true, typemin(Int64), typemax(Int64),
                      UInt64(typemax(Int64)), Int128(typemin(Int64)),
                      UInt128(typemax(Int64)), BigInt(typemax(Int64)))
                @test only(DBInterface.execute(columntable, stmt, (x,)).x) === Int64(x)
            end
            for x in (UInt64(typemax(Int64)) + 1, typemax(UInt64),
                      Int128(typemin(Int64)) - 1, Int128(typemax(Int64)) + 1,
                      typemax(UInt128), BigInt(typemin(Int64)) - 1,
                      BigInt(typemax(Int64)) + 1)
                @test_throws InexactError DBInterface.execute(stmt, (x,))
            end
            DBInterface.close!(stmt)
            DBInterface.close!(db)
        end

        @testset "TEXT byte lengths" begin
            values = [missing, "", "plain", "é🚀", "\0", "\0lead", "tail\0", "a\0b\0c", "é\0🚀"]
            expected_bytes = [ismissing(v) ? missing : ncodeunits(v) for v in values]
            expected_hex = [ismissing(v) ? "" : uppercase(bytes2hex(codeunits(v))) for v in values]
            db = SQLite.DB()
            saved_values = []
            try
                SQLite.execute(db, "CREATE TABLE text_values (value TEXT)")
                insert = SQLite.Stmt(db, "INSERT INTO text_values VALUES (?)")
                for value in values
                    SQLite.execute(insert, (value,))
                end
                SQLite.register(db, v -> ismissing(v) ? missing : ncodeunits(v);
                    name = "text_bytes", nargs = 1)
                SQLite.register(db, 0, (n, v) -> n + (ismissing(v) ? 0 : ncodeunits(v));
                    name = "total_text_bytes", nargs = 1)
                select = SQLite.Stmt(db,
                    "SELECT value, hex(value) AS bytes, text_bytes(value) AS byte_count FROM text_values ORDER BY rowid")
                for strict in (false, true)
                    result = Tables.columntable(DBInterface.execute(select, (); strict = strict))
                    @test isequal(result.value, values)
                    @test result.bytes == expected_hex
                    @test isequal(result.byte_count, expected_bytes)
                    push!(saved_values, result.value)
                end
                result = DBInterface.execute(columntable, db,
                    "SELECT total_text_bytes(value) AS n FROM text_values")
                @test only(result.n) == sum(skipmissing(expected_bytes))
            finally
                close(db)
            end
            for result in saved_values
                @test isequal(result, values)
            end
        end

        @testset "TEXT from a string whose code units are not UTF-8 bytes" begin
            db = SQLite.DB()
            v = UTF16Str("héllo🚀")
            SQLite.register(db, () -> v; nargs = 0, name = "utf16")
            r = only(Tables.rowtable(DBInterface.execute(db, "SELECT ?1 AS bound, utf16() AS returned", (v,))))
            @test r.bound == "héllo🚀"
            @test r.returned == "héllo🚀"
            close(db)
        end

        @testset "Julia to SQLite3 type conversion" begin
            @test SQLite.sqlitetype(Int) == "INTEGER NOT NULL"
            @test SQLite.sqlitetype(Union{Float64,Missing}) == "REAL"
            @test SQLite.sqlitetype(String) == "TEXT NOT NULL"
            @test SQLite.sqlitetype(Symbol) == "BLOB NOT NULL"
            @test SQLite.sqlitetype(Missing) == "NULL"
            @test SQLite.sqlitetype(Nothing) == "NULL"
            @test SQLite.sqlitetype(Any) == "BLOB"
        end

        @testset "SQLite to Julia type conversion" begin
            binddb = SQLite.DB()
            DBInterface.execute(
                binddb,
                "CREATE TABLE temp (n NULL, i1 INT, i2 integer,
                                    f1 REAL, f2 FLOAT, f3 NUMERIC,
                                    s1 TEXT, s2 CHAR(10), s3 VARCHAR(15), s4 NVARCHAR(5),
                                    d1 DATETIME, ts1 TIMESTAMP,
                                    b BLOB,
                                    x1 UNKNOWN1, x2 UNKNOWN2)",
            )
            DBInterface.execute(
                binddb,
                "INSERT INTO temp VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                [
                    missing,
                    Int64(6),
                    Int64(4),
                    6.4,
                    6.3,
                    Int64(7),
                    "some long text",
                    "short text",
                    "another text",
                    "short",
                    "2021-02-21",
                    "2021-02-12::1532",
                    b"bytearray",
                    "actually known",
                    435,
                ],
            )
            rr = DBInterface.execute(rowtable, binddb, "SELECT * FROM temp")
            @test length(rr) == 1
            r = first(rr)
            @test typeof.(Tuple(r)) == (
                Missing,
                Int64,
                Int64,
                Float64,
                Float64,
                Int64,
                String,
                String,
                String,
                String,
                String,
                String,
                Base.CodeUnits{UInt8,String},
                String,
                Int64,
            )
        end
    end

    @testset "DB open/close" begin
        @testset "DB Connection" begin
            dbfile = joinpath(
                dirname(pathof(SQLite)),
                "../test/Chinook_Sqlite.sqlite",
            )
            @test SQLite.DB(dbfile) isa SQLite.DB
            con = DBInterface.connect(SQLite.DB, dbfile)
            @test con isa SQLite.DB
            DBInterface.close!(con)
        end

        @testset "Issue #158: Missing DB File" begin
            @test_throws SQLiteException SQLite.DB(
                "nonexistentdir/not_there.db",
            )
        end

        @testset "show(DB)" begin
            io = IOBuffer()
            db = SQLite.DB()

            show(io, db)
            @test String(take!(io)) == "SQLite.DB(\":memory:\")"

            DBInterface.close!(db)
        end

        @testset "Enable extension" begin
            db = SQLite.DB()
            @test SQLite.@OK SQLite.enable_load_extension(db)
        end

        @testset "Test busy_timeout" begin
            db = SQLite.DB()
            @test SQLite.busy_timeout(db, 300) == 0
        end

        @testset "SQLite Open Flags" begin
            rm("test.db"; force = true)
            @test_throws SQLiteException("unable to open database file") SQLite.DB(
                "file:test.db?mode=ro",
            )

            db = SQLite.DB("file:test.db?mode=rwc")
            @test db isa SQLite.DB
            close(db)
            rm("test.db"; force = true)
        end

        @testset "closed database errors" begin
            db_a = SQLite.DB(":memory:")
            db_b = SQLite.DB(":memory:")
            SQLite.register(db_a, x -> 2x; name = "myfunc")
            SQLite.register(db_b, x -> 10x; name = "myfunc")
            # https://github.com/JuliaDatabases/SQLite.jl/issues/331
            tbl_a =
                DBInterface.execute(db_a, "select myfunc(1) as x") |>
                columntable
            tbl_b =
                DBInterface.execute(db_b, "select myfunc(1) as x") |>
                columntable
            @test tbl_a.x == [2]
            @test tbl_b.x == [10]

            # Throw an error when interfacing with a closed database
            close(db_b)
            @test_throws SQLiteException("DB is closed") DBInterface.execute(
                db_b,
                "select myfunc(1) as x",
            )
        end
    end

    @testset "tables interface" begin
        @testset "SQLite.tables(db)" begin
            setup_clean_test_db() do db
                results1 = SQLite.tables(db)

                @test isa(results1, SQLite.DBTables)
                @test length(results1) == 11
                @test isa(results1[1], SQLite.DBTable)

                @test Tables.istable(results1)
                @test Tables.rowaccess(results1)
                @test Tables.rows(results1) == results1

                @test results1[1].name == "Album"
                @test results1[1].schema == Tables.schema(
                    DBInterface.execute(db, "SELECT * FROM Album LIMIT 0"),
                )

                @test SQLite.DBTable("Album") ==
                      SQLite.DBTable("Album", nothing)

                @test [t.name for t in results1] == [
                    "Album",
                    "Artist",
                    "Customer",
                    "Employee",
                    "Genre",
                    "Invoice",
                    "InvoiceLine",
                    "MediaType",
                    "Playlist",
                    "PlaylistTrack",
                    "Track",
                ]
            end

            @testset "#209: SQLite.tables response when no tables in DB" begin
                db = SQLite.DB()
                tables_v = SQLite.tables(db)
                @test String[] == [t.name for t in tables_v]
                DBInterface.close!(db)
            end

            @testset "#322: SQLite.tables should escape table name" begin
                db = SQLite.DB()
                DBInterface.execute(
                    db,
                    "CREATE TABLE 'I.Js' (i INTEGER, j INTEGER)",
                )
                tables_v = SQLite.tables(db)
                @test ["I.Js"] == [t.name for t in tables_v]
                DBInterface.close!(db)
            end
        end

        @testset "Escaping" begin
            @test SQLite.esc_id(["1", "2", "3"]) == "\"1\",\"2\",\"3\""
        end
    end

    @testset "execute / query" begin
        @testset "Issue #207: 32 bit integers" begin
            setup_clean_test_db() do db
                ds =
                    DBInterface.execute(
                        db,
                        "SELECT RANDOM() as a FROM Track LIMIT 1",
                    ) |> columntable
                @test ds.a[1] isa Int64
            end
        end

        @testset "Regular SQLite Tests" begin
            setup_clean_test_db() do db
                @test_throws SQLiteException DBInterface.execute(
                    db,
                    "just some syntax error",
                )
                # syntax correct, table missing
                @test_throws SQLiteException DBInterface.execute(
                    db,
                    "SELECT name FROM sqlite_nomaster WHERE type='table';",
                )
            end
        end

        @testset "close!(query)" begin
            setup_clean_test_db() do db
                qry = DBInterface.execute(
                    db,
                    "SELECT name FROM sqlite_master WHERE type='table';",
                )
                DBInterface.close!(qry)
                DBInterface.close!(qry) # test it doesn't throw on double-close
            end
        end

        @testset "Query tables" begin
            setup_clean_test_db() do db
                ds =
                    DBInterface.execute(
                        db,
                        "SELECT name FROM sqlite_master WHERE type='table';",
                    ) |> columntable
                @test length(ds) == 1
                @test keys(ds) == (:name,)
                @test length(ds.name) == 11

                results1 = SQLite.tables(db)
                @test isequal(ds.name, [t.name for t in results1])
            end
        end

        @testset "DBInterface.execute([f])" begin
            setup_clean_test_db() do db

                # pipe approach
                results =
                    DBInterface.execute(db, "SELECT * FROM Employee;") |>
                    columntable
                @test length(results) == 15
                @test length(results[1]) == 8
                # callable approach
                @test isequal(
                    DBInterface.execute(
                        columntable,
                        db,
                        "SELECT * FROM Employee",
                    ),
                    results,
                )
                employees_stmt =
                    DBInterface.prepare(db, "SELECT * FROM Employee")
                @test isequal(
                    columntable(DBInterface.execute(employees_stmt)),
                    results,
                )
                @test isequal(
                    DBInterface.execute(columntable, employees_stmt),
                    results,
                )
                @testset "throwing from f()" begin
                    f(::SQLite.Query) = error("I'm throwing!")
                    @test_throws ErrorException DBInterface.execute(
                        f,
                        employees_stmt,
                    )
                    @test_throws ErrorException DBInterface.execute(
                        f,
                        db,
                        "SELECT * FROM Employee",
                    )
                end
                DBInterface.close!(employees_stmt)
            end
        end

        @testset "Query is a DBInterface.Cursor" begin
            setup_clean_test_db() do db
                @test DBInterface.execute(db, "SELECT * FROM Employee") isa DBInterface.Cursor
            end
        end

        @testset "isempty(::Query)" begin
            setup_clean_test_db() do db
                @test !DBInterface.execute(
                    isempty,
                    db,
                    "SELECT * FROM Employee",
                )
                @test DBInterface.execute(
                    isempty,
                    db,
                    "SELECT * FROM Employee WHERE FirstName='Joanne'",
                )
            end
        end

        @testset "empty query has correct schema and return type" begin
            setup_clean_test_db() do db
                empty_scheme = DBInterface.execute(
                    Tables.schema,
                    db,
                    "SELECT * FROM Employee WHERE FirstName='Joanne'",
                )
                all_scheme = DBInterface.execute(
                    Tables.schema,
                    db,
                    "SELECT * FROM Employee WHERE FirstName='Joanne'",
                )
                @test empty_scheme.names == all_scheme.names
                @test all(
                    ea -> ea[1] <: ea[2],
                    zip(empty_scheme.types, all_scheme.types),
                )

                empty_tbl = DBInterface.execute(
                    columntable,
                    db,
                    "SELECT * FROM Employee WHERE FirstName='Joanne'",
                )
                all_tbl = DBInterface.execute(
                    columntable,
                    db,
                    "SELECT * FROM Employee",
                )
                @test propertynames(empty_tbl) == propertynames(all_tbl)
                @test all(
                    col ->
                        eltype(empty_tbl[col]) == Missing ||
                        eltype(empty_tbl[col]) >: eltype(all_tbl[col]),
                    propertynames(all_tbl),
                )
            end
        end

        @testset "Prepared Statements" begin
            setup_clean_test_db() do db
                DBInterface.execute(
                    db,
                    "CREATE TABLE temp AS SELECT * FROM Album",
                )
                r =
                    DBInterface.execute(
                        db,
                        "SELECT * FROM temp LIMIT ?",
                        [3],
                    ) |> columntable
                @test length(r) == 3 && length(r[1]) == 3
                r =
                    DBInterface.execute(
                        db,
                        "SELECT * FROM temp WHERE Title LIKE ?",
                        ["%time%"],
                    ) |> columntable
                @test r[1] == [76, 111, 187]
                DBInterface.execute(
                    db,
                    "INSERT INTO temp VALUES (?1, ?3, ?2)",
                    [0, 0, "Test Album"],
                )
                r =
                    DBInterface.execute(
                        db,
                        "SELECT * FROM temp WHERE AlbumId = 0",
                    ) |> columntable
                @test r[1][1] == 0
                @test r[2][1] == "Test Album"
                @test r[3][1] == 0
                SQLite.drop!(db, "temp")

                DBInterface.execute(
                    db,
                    "CREATE TABLE temp AS SELECT * FROM Album",
                )
                r =
                    DBInterface.execute(
                        db,
                        "SELECT * FROM temp LIMIT :a",
                        (a = 3,),
                    ) |> columntable
                @test length(r) == 3 && length(r[1]) == 3
                r =
                    DBInterface.execute(
                        db,
                        "SELECT * FROM temp LIMIT :a";
                        a = 3,
                    ) |> columntable
                @test length(r) == 3 && length(r[1]) == 3
                r =
                    DBInterface.execute(
                        db,
                        "SELECT * FROM temp WHERE Title LIKE @word",
                        (word = "%time%",),
                    ) |> columntable
                @test r[1] == [76, 111, 187]
                DBInterface.execute(
                    db,
                    "INSERT INTO temp VALUES (@lid, :title, \$rid)",
                    (rid = 1, lid = 0, title = "Test Album"),
                )
                DBInterface.execute(
                    db,
                    "INSERT INTO temp VALUES (@lid, :title, \$rid)";
                    rid = 3,
                    lid = 400,
                    title = "Test2 Album",
                )
                r =
                    DBInterface.execute(
                        db,
                        "SELECT * FROM temp WHERE AlbumId IN (0, 400)",
                    ) |> columntable
                @test r[1] == [0, 400]
                @test r[2] == ["Test Album", "Test2 Album"]
                @test r[3] == [1, 3]
                SQLite.drop!(db, "temp")
            end
        end

        @testset "Issue #104: bind!() fails with named parameters" begin
            db = SQLite.DB() #In case the order of tests is changed
            DBInterface.execute(
                db,
                "CREATE TABLE IF NOT EXISTS tbl(a  INTEGER);",
            )
            stmt = DBInterface.prepare(db, "INSERT INTO tbl (a) VALUES (@a);")
            SQLite.bind!(stmt, "@a", 1)
            SQLite.clear!(stmt)
        end

        @testset "Named values for a nameless placeholder" begin
            db = SQLite.DB()
            err = try
                DBInterface.execute(db, "SELECT ? AS a", Dict(:a => 1))
            catch e
                e
            end
            @test err isa SQLiteException && occursin("nameless parameters", err.msg)
            close(db)
        end

        @testset "Issue #180, Query" begin
            param = "Hello!"
            query = DBInterface.execute(
                SQLite.DB(),
                "SELECT ?1 UNION ALL SELECT ?1",
                [param],
            )
            param = "x"
            for row in query
                @test row[1] == "Hello!"
                GC.gc() # this must NOT garbage collect the "Hello!" bound value
            end

            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE T (a TEXT, PRIMARY KEY (a))")

            q = DBInterface.prepare(db, "INSERT INTO T VALUES(?)")
            DBInterface.execute(q, ["a"])

            SQLite.bind!(q, 1, "a")
            @test_throws SQLiteException DBInterface.execute(q)
        end

        @testset "SQLite.execute()" begin
            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE T (x INT UNIQUE)")

            q = DBInterface.prepare(db, "INSERT INTO T VALUES(?)")
            SQLite.execute(q, (1,))
            r = DBInterface.execute(db, "SELECT * FROM T") |> columntable
            @test r[1] == [1]

            SQLite.execute(q, [2])
            r = DBInterface.execute(db, "SELECT * FROM T") |> columntable
            @test r[1] == [1, 2]

            q = DBInterface.prepare(db, "INSERT INTO T VALUES(:x)")
            SQLite.execute(q, Dict(:x => 3))
            r = DBInterface.execute(columntable, db, "SELECT * FROM T")
            @test r[1] == [1, 2, 3]

            SQLite.execute(q; x = 4)
            r = DBInterface.execute(columntable, db, "SELECT * FROM T")
            @test r[1] == [1, 2, 3, 4]

            SQLite.execute(db, "INSERT INTO T VALUES(:x)"; x = 5)
            r = DBInterface.execute(columntable, db, "SELECT * FROM T")
            @test r[1] == [1, 2, 3, 4, 5]

            r =
                DBInterface.execute(db, strip("   SELECT * FROM T  ")) |>
                columntable
            @test r[1] == [1, 2, 3, 4, 5]

            SQLite.createindex!(db, "T", "x", "x_index"; unique = false)
            inds = SQLite.indices(db)
            @test last(inds.name) == "x"
            SQLite.dropindex!(db, "x")
            @test length(SQLite.indices(db).name) == 1

            cols = SQLite.columns(db, "T")
            @test cols.name == ["x"]

            @test SQLite.last_insert_rowid(db) == 5

            r = DBInterface.execute(db, "SELECT * FROM T")
            @test Tables.istable(r)
            @test Tables.rowaccess(r)
            @test Tables.rows(r) === r
            @test Base.IteratorSize(typeof(r)) == Base.SizeUnknown()
            @test eltype(r) == SQLite.Row
            row = first(r)
            SQLite.reset!(r)
            row2 = first(r)
            @test row[:x] == row2[:x]
            @test propertynames(row) == [:x]
            @test DBInterface.lastrowid(r) == 5

            r = DBInterface.execute(db, "SELECT * FROM T") |> columntable
            SQLite.load!(
                nothing,
                Tables.rows(r),
                db,
                "T2",
                SQLite.tableinfo(db, "T2"),
            )
            r2 = DBInterface.execute(db, "SELECT * FROM T2") |> columntable
            @test r == r2
        end

        @testset "Issue #253: Ensure query column names are unique by default" begin
            db = SQLite.DB()
            res =
                DBInterface.execute(
                    db,
                    "select 1 as x2, 2 as x2, 3 as x2, 4 as x2_2",
                ) |> columntable
            @test res == (x2 = [1], x2_1 = [2], x2_2 = [3], x2_2_1 = [4])
        end

        @testset "executemany" begin
            db = SQLite.DB()
            DBInterface.execute(
                db,
                "create table tmp (a integer, b integer, c integer)",
            )
            stmt = DBInterface.prepare(db, "INSERT INTO tmp VALUES(?, ?, ?)")
            tbl = (a = [1, 1, 1], b = [3, 4, 5], c = [4, 5, 6])
            DBInterface.executemany(stmt, tbl)
            tbl2 = DBInterface.execute(db, "select * from tmp") |> columntable
            @test tbl == tbl2
        end

        @testset "query iteration protocol" begin
            # https://github.com/JuliaDatabases/SQLite.jl/issues/251
            # A Query row is only valid while it is the current cursor position;
            # advancing the cursor invalidates the previously-returned row.
            # The table is recreated here (the original suite reused the table
            # built by the issue #259 test above) so this testset is self-contained.
            db = SQLite.DB()
            SQLite.load!(UnknownSchemaTable(), db, "tbl")

            q = DBInterface.execute(db, "select * from tbl")
            row, st = iterate(q)
            @test row.a == 1 && row.b == 3 && row.c == 4
            row2, st = iterate(q, st)
            @test_throws ArgumentError row.a
        end

        @testset "Issue #251: rows of a finished, closed, or re-run query are invalid" begin
            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE t (id INTEGER, x INTEGER)")
            DBInterface.executemany(db, "INSERT INTO t VALUES (?, ?)", ([1, 1, 2], [10, 11, 20]))
            @test_throws ArgumentError only(DBInterface.execute(db, "SELECT 123 AS x")).x
            @test_throws ArgumentError last(collect(DBInterface.execute(db, "SELECT x FROM t"))).x
            @test_throws ArgumentError DBInterface.execute(first, db, "SELECT x FROM t").x
            q = DBInterface.execute(db, "SELECT x FROM t")
            row = first(q)
            DBInterface.close!(q)
            @test_throws ArgumentError row.x

            stmt = DBInterface.prepare(db, "SELECT x FROM t WHERE id = ? ORDER BY x")
            q1 = DBInterface.execute(stmt, (1,))
            row = first(q1)
            q2 = DBInterface.execute(stmt, (2,))
            @test_throws ArgumentError row.x
            @test_throws ArgumentError columntable(q1)
            DBInterface.close!(q1)
            @test columntable(q2).x == [20]
            SQLite.reset!(q1)
            @test columntable(q1).x == [10, 11]

            q = DBInterface.execute(stmt, (1,))
            row = first(q)
            DBInterface.close!(stmt)
            @test_throws ArgumentError row.x
            q = DBInterface.execute(db, "SELECT x FROM t")
            row = first(q)
            close(db)
            @test_throws ArgumentError row.x
        end
    end

    @testset "transactions" begin
        @testset "Create table, run commit/rollback tests" begin
            setup_clean_test_db() do db
                DBInterface.execute(
                    db,
                    "create table temp as select * from album",
                )
                DBInterface.execute(
                    db,
                    "alter table temp add column colyear int",
                )
                DBInterface.execute(db, "update temp set colyear = 2014")
                r =
                    DBInterface.execute(db, "select * from temp limit 10") |>
                    columntable
                @test length(r) == 4 && length(r[1]) == 10
                @test all(==(2014), r[4])

                @test_throws SQLiteException SQLite.rollback(db)
                @test_throws SQLiteException SQLite.commit(db)

                SQLite.transaction(db)
                DBInterface.execute(db, "update temp set colyear = 2015")
                SQLite.rollback(db)
                r =
                    DBInterface.execute(db, "select * from temp limit 10") |>
                    columntable
                @test all(==(2014), r[4])

                SQLite.transaction(db)
                DBInterface.execute(db, "update temp set colyear = 2015")
                SQLite.commit(db)
                r =
                    DBInterface.execute(db, "select * from temp limit 10") |>
                    columntable
                @test all(==(2015), r[4])
            end
        end

        @testset "Transactions preserve synchronous setting" begin
            mktempdir() do dir
                for journal in ("DELETE", "WAL"), level in 0:3
                    db = SQLite.DB(joinpath(dir, "$journal-$level.sqlite"))
                    try
                        SQLite.execute(db, "PRAGMA journal_mode=$journal")
                        SQLite.execute(db, "PRAGMA synchronous=$level")
                        synchronous() = only(columntable(
                            DBInterface.execute(db, "PRAGMA synchronous"),
                        ).synchronous)
                        @test synchronous() == level
                        SQLite.execute(db, "CREATE TABLE durable (value INTEGER)")
                        result = SQLite.transaction(db) do
                            @test synchronous() == level
                            SQLite.execute(db, "INSERT INTO durable VALUES (1)")
                            DBInterface.transaction(db) do
                                @test synchronous() == level
                                SQLite.execute(db, "INSERT INTO durable VALUES (2)")
                            end
                            :committed
                        end
                        @test result === :committed
                        @test synchronous() == level
                        @test columntable(DBInterface.execute(
                            db, "SELECT value FROM durable ORDER BY rowid",
                        )).value == [1, 2]
                        @test_throws ErrorException DBInterface.transaction(db) do
                            @test synchronous() == level
                            SQLite.execute(db, "INSERT INTO durable VALUES (3)")
                            error("roll back insert")
                        end
                        @test synchronous() == level
                        @test columntable(DBInterface.execute(
                            db, "SELECT value FROM durable ORDER BY rowid",
                        )).value == [1, 2]
                        @test SQLite.load!((value = [3, 4],), db, "durable") == "durable"
                        @test synchronous() == level
                        @test columntable(DBInterface.execute(
                            db, "SELECT value FROM durable ORDER BY rowid",
                        )).value == [1, 2, 3, 4]
                    finally
                        close(db)
                    end
                end
            end
        end

        @testset "Issue #330: transactions preserve temporary tables" begin
            for temp_store in (0, 1, 2)
                db = SQLite.DB()
                try
                    SQLite.execute(db, "PRAGMA temp_store=$temp_store")
                    SQLite.createtable!(
                        db, "scratch", Tables.Schema((:x,), (Int,)); temp = true,
                    )
                    SQLite.execute(db, "INSERT INTO scratch VALUES (1)")
                    SQLite.transaction(db)
                    @test columntable(
                        DBInterface.execute(db, "SELECT x FROM scratch"),
                    ).x == [1]
                    SQLite.execute(db, "INSERT INTO scratch VALUES (2)")
                    SQLite.rollback(db)
                    @test columntable(
                        DBInterface.execute(db, "SELECT x FROM scratch"),
                    ).x == [1]
                    DBInterface.transaction(db) do
                        SQLite.execute(db, "INSERT INTO scratch VALUES (3)")
                        @test_throws ErrorException DBInterface.transaction(db) do
                            SQLite.execute(db, "INSERT INTO scratch VALUES (4)")
                            error("roll back nested insert")
                        end
                    end
                    @test columntable(
                        DBInterface.execute(db, "SELECT x FROM scratch ORDER BY x"),
                    ).x == [1, 3]
                    @test columntable(
                        DBInterface.execute(db, "PRAGMA temp_store"),
                    ).temp_store == [temp_store]
                finally
                    close(db)
                end
            end
        end

        @testset "Issue #330: load! on a fresh connection" begin
            db = SQLite.DB()
            try
                @test SQLite.load!(
                    (x = [1, 2],), db, "scratch"; temp = true,
                ) == "scratch"
                @test columntable(
                    DBInterface.execute(db, "SELECT x FROM temp.scratch ORDER BY x"),
                ).x == [1, 2]
                @test_throws SQLiteException DBInterface.execute(
                    db, "SELECT x FROM main.scratch",
                )
            finally
                close(db)
            end
        end

        @testset "Issue #341: load! inside transaction" begin
            db = SQLite.DB()
            # Test that load! works when called inside an existing transaction
            data = [(a = 1, b = "x"), (a = 2, b = "y"), (a = 3, b = "z")]

            # First verify load! works outside a transaction
            SQLite.load!(data, db, "test_outside")
            result =
                DBInterface.execute(db, "SELECT * FROM test_outside") |>
                columntable
            @test result.a == [1, 2, 3]
            @test result.b == ["x", "y", "z"]

            # Now test load! inside a transaction (this is what issue #341 reported as failing)
            DBInterface.transaction(db) do
                data2 = [(c = 10, d = "hello"), (c = 20, d = "world")]
                SQLite.load!(data2, db, "test_inside")
            end
            result2 =
                DBInterface.execute(db, "SELECT * FROM test_inside") |>
                columntable
            @test result2.c == [10, 20]
            @test result2.d == ["hello", "world"]

            # Test nested transaction with rollback
            DBInterface.transaction(db) do
                data3 = [(e = 100,)]
                SQLite.load!(data3, db, "test_rollback")
                # This table should exist within the transaction
                @test DBInterface.execute(db, "SELECT * FROM test_rollback") |>
                      columntable |>
                      x -> x.e == [100]
            end
            # Table should still exist after commit
            @test DBInterface.execute(db, "SELECT * FROM test_rollback") |>
                  columntable |>
                  x -> x.e == [100]

            # Test intransaction helper
            @test SQLite.intransaction(db) == false
            SQLite.transaction(db)
            @test SQLite.intransaction(db) == true
            SQLite.commit(db)
            @test SQLite.intransaction(db) == false
        end

        @testset "Failed transactions leave no open transaction" begin
            mktempdir() do dir
                path = joinpath(dir, "busy.sqlite")
                db = SQLite.DB(path)
                reader = SQLite.DB(path)
                try
                    SQLite.execute(db, "CREATE TABLE t (k INTEGER PRIMARY KEY)")
                    SQLite.execute(db, "INSERT INTO t VALUES (1)")
                    # ON CONFLICT ROLLBACK ends the transaction before the helper rolls back
                    err = try
                        SQLite.load!((k = [2, 1],), db, "t"; on_conflict = "ROLLBACK")
                    catch e
                        e
                    end
                    @test err isa SQLiteException && occursin("UNIQUE", err.msg)
                    err = try
                        DBInterface.transaction(db) do
                            SQLite.execute(db, "INSERT OR ROLLBACK INTO t VALUES (1)")
                        end
                    catch e
                        e
                    end
                    @test err isa SQLiteException && occursin("UNIQUE", err.msg)
                    @test !SQLite.intransaction(db)
                    # An unfinished read on another connection makes the commit fail with SQLITE_BUSY
                    q = DBInterface.execute(reader, "SELECT k FROM t")
                    @test first(q).k == 1
                    @test_throws SQLiteException DBInterface.transaction(db) do
                        SQLite.execute(db, "INSERT INTO t VALUES (10)")
                    end
                    @test !SQLite.intransaction(db)
                    @test_throws SQLiteException SQLite.load!((k = [11],), db, "t")
                    @test !SQLite.intransaction(db)
                    # load! finalized its INSERT statement
                    @test SQLite.C.sqlite3_next_stmt(db.handle, C_NULL) == C_NULL
                    DBInterface.close!(q)
                    SQLite.execute(db, "INSERT INTO t VALUES (20)")
                    @test columntable(
                        DBInterface.execute(reader, "SELECT k FROM t ORDER BY k"),
                    ).k == [1, 20]
                finally
                    close(reader)
                    close(db)
                end
            end
        end
    end

    @testset "load! / drop!" begin
        @testset "drop! keeps other rowids and works in a transaction" begin
            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE keep (v TEXT)")
            DBInterface.execute(db, "INSERT INTO keep VALUES ('a'), ('b'), ('c')")
            DBInterface.execute(db, "DELETE FROM keep WHERE v = 'a'")
            DBInterface.execute(db, "CREATE TABLE gone (x INT)")
            SQLite.drop!(db, "gone")
            @test columntable(DBInterface.execute(db, "SELECT rowid, v FROM keep")) ==
                  (rowid = [2, 3], v = ["b", "c"])

            DBInterface.execute(db, "CREATE TABLE gone_in_tx (x INT)")
            DBInterface.transaction(() -> SQLite.drop!(db, "gone_in_tx"), db)
            @test [t.name for t in SQLite.tables(db)] == ["keep"]
            close(db)
        end

        @testset "load! matches existing column names ignoring case" begin
            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE people (id INTEGER, name TEXT)")
            SQLite.load!((NAME = ["ann"], Id = [1]), db, "people")
            @test columntable(DBInterface.execute(db, "SELECT id, name FROM people")) ==
                  (id = [1], name = ["ann"])
            @test_throws SQLiteException SQLite.load!((nam = ["bob"], id = [2]), db, "people")
            close(db)
        end

        @testset "Issue #286: primarykey keyword" begin
            db = SQLite.DB()
            SQLite.load!((id = [10, 20], v = ["a", "b"]), db, "single"; primarykey = :id)
            @test columntable(DBInterface.execute(db, "SELECT rowid AS r, id FROM single ORDER BY id")) ==
                  (r = [10, 20], id = [10, 20])
            @test_throws SQLiteException SQLite.load!((id = [10], v = ["c"]), db, "single"; primarykey = "id")

            sch = Tables.Schema((:a, :b, :c), (Int, String, Union{Bool,Missing}))
            SQLite.createtable!(db, "pair", sch; primarykey = [:a, "b"])
            info = SQLite.columns(db, "pair")
            @test info.type == ["INTEGER", "TEXT", "INTEGER"]
            @test info.pk == [1, 2, 0]
            @test Tables.schema(DBInterface.execute(db, "SELECT a FROM pair")).types == (Union{Int64,Missing},)

            @test_throws ArgumentError SQLite.createtable!(db, "bad", sch; primarykey = :d)
            @test_throws ArgumentError SQLite.load!((a = [1],), db, "bad"; primarykey = [:a, :b])
            @test "bad" ∉ [t.name for t in SQLite.tables(db)]

            # appending checks the existing key, matching names ignoring case like SQLite
            SQLite.load!((id = [30], v = ["c"]), db, "single"; primarykey = :ID)
            @test_throws ArgumentError SQLite.load!((id = [40], v = ["d"]), db, "single"; primarykey = :v)
            DBInterface.execute(db, "CREATE TABLE nokey (id INTEGER)")
            @test_throws ArgumentError SQLite.load!((id = [1],), db, "nokey"; primarykey = :id)
            @test columntable(DBInterface.execute(db, "SELECT id FROM single")).id == [10, 20, 30]
            @test isempty(columntable(DBInterface.execute(db, "SELECT id FROM nokey")).id)
            close(db)
        end

        @testset "Issue #213: NaN is stored as NULL" begin
            db = SQLite.DB()
            @test_throws SQLiteException SQLite.load!((x = [1.0, NaN],), db, "required")
            @test isempty(columntable(DBInterface.execute(db, "SELECT x FROM required")).x)
            SQLite.load!((x = [1.0, NaN],), db, "ignored"; on_conflict = "IGNORE")
            @test columntable(DBInterface.execute(db, "SELECT x FROM ignored")).x == [1.0]
            SQLite.load!((x = Union{Float64,Missing}[1.0, NaN],), db, "nullable")
            @test isequal(columntable(DBInterface.execute(db, "SELECT x FROM nullable")).x, [1.0, missing])
            @test isequal(columntable(DBInterface.execute(db, "SELECT ? AS v", (NaN,))).v, [missing])
            close(db)
        end

        @testset "ANALYZE quotes table and index names" begin
            db = SQLite.DB()
            @test SQLite.load!((a = [1, 1, 2],), db, "my table"; analyze = true) == "my table"
            SQLite.createindex!(db, "my table", "my index", "a"; unique = false)
            SQLite.removeduplicates!(db, "my table", ["a"])
            @test columntable(
                DBInterface.execute(db, "SELECT a FROM \"my table\" ORDER BY a"),
            ).a == [1, 2]
            @test "my table" in columntable(DBInterface.execute(db, "SELECT tbl FROM sqlite_stat1")).tbl
            close(db)
        end

        @testset "Remove Duplicates" begin
            setup_clean_test_db() do db
                db = SQLite.DB() #In case the order of tests is changed
                dt = (
                    ints = Int64[1, 1, 2, 2, 3],
                    strs = ["A", "A", "B", "C", "C"],
                )
                tablename = dt |> SQLite.load!(db, "temp")
                SQLite.removeduplicates!(db, "temp", ["ints", "strs"]) #New format
                dt3 =
                    DBInterface.execute(db, "Select * from temp") |> columntable
                @test dt3[1][1] == 1
                @test dt3[2][1] == "A"
                @test dt3[1][2] == 2
                @test dt3[2][2] == "B"
                @test dt3[1][3] == 2
                @test dt3[2][3] == "C"
            end
        end

        @testset "Remove duplicates uses the requested keys and the real rowid" begin
            db = SQLite.DB()
            try
                ids(sql) = columntable(DBInterface.execute(db, sql)).id
                SQLite.execute(db, """CREATE TABLE t ("group", "a""b")""")
                SQLite.execute(db, "INSERT INTO t VALUES (1, 'x'), (1, 'y'), (1, 'y'), (2, 'x')")
                for keys in (["typo"], ["group", "typo"])
                    @test_throws SQLiteException SQLite.removeduplicates!(db, "t", keys)
                    @test ids("SELECT rowid AS id FROM t ORDER BY rowid") == 1:4
                end
                SQLite.removeduplicates!(db, "t", ["GROUP", "a\"b"])
                @test ids("SELECT rowid AS id FROM t ORDER BY rowid") == [1, 3, 4]

                # A user column named _rowid_ can repeat across distinct groups.
                SQLite.execute(db, "CREATE TABLE items (k, _RowId_)")
                SQLite.execute(db, "INSERT INTO items VALUES ('a', 4), ('a', 3), ('b', 5), ('b', 4)")
                SQLite.removeduplicates!(db, "items", ["k"])
                @test ids("SELECT rowid AS id FROM items ORDER BY rowid") == [2, 4]

                # Generated columns can also hide a rowid name.
                SQLite.execute(db, "CREATE TABLE generated (k, _rowid_ AS (0), rowid AS (0))")
                SQLite.execute(db, "INSERT INTO generated (k) VALUES (1), (1), (2)")
                SQLite.removeduplicates!(db, "generated", ["k"])
                @test ids("SELECT oid AS id FROM generated ORDER BY oid") == [2, 3]

                SQLite.execute(db, "CREATE TABLE hidden (k, _rowid_, rowid, oid)")
                SQLite.execute(db, "INSERT INTO hidden VALUES (1, 1, 1, 1), (1, 2, 2, 2)")
                @test_throws SQLiteException SQLite.removeduplicates!(db, "hidden", ["k"])
                @test ids("SELECT oid AS id FROM hidden ORDER BY oid") == [1, 2]
            finally
                close(db)
            end
        end

        @testset "Issue #193: Throw informative error on duplicate column names" begin
            db = SQLite.DB()
            @test_throws SQLiteException SQLite.load!(
                (a = [1, 2, 3], A = [1, 2, 3]),
                db,
            )
        end

        @testset "Issue #216: Table should map by name" begin
            db = SQLite.DB()

            tbl1 = (a = [1, 2, 3], b = [4, 5, 6])
            tbl2 = (b = [7, 8, 9], a = [4, 5, 6])
            SQLite.load!(tbl1, db, "data")
            SQLite.load!(tbl2, db, "data")

            res = DBInterface.execute(db, "SELECT * FROM data") |> columntable
            expected = (a = [1, 2, 3, 4, 5, 6], b = [4, 5, 6, 7, 8, 9])
            @test res == expected
        end

        @testset "Issue #216: Table should error if names don't match" begin
            db = SQLite.DB()

            tbl1 = (a = [1, 2, 3], b = [4, 5, 6])
            SQLite.load!(tbl1, db, "data")
            tbl3 = (c = [7, 8, 9], a = [4, 5, 6])
            @test_throws SQLiteException SQLite.load!(tbl3, db, "data")
        end

        @testset "load!() / drop!() table name escaping" begin
            db = SQLite.DB()
            tbl = (a = [1, 2, 3], b = ["a", "b", "c"])
            SQLite.load!(tbl, db, "escape 10.0%")
            r =
                DBInterface.execute(
                    db,
                    "SELECT * FROM $(SQLite.esc_id("escape 10.0%"))",
                ) |> columntable
            @test r == tbl
            SQLite.drop!(db, "escape 10.0%")
        end

        @testset "load!() column names escaping" begin
            db = SQLite.DB()
            tbl =
                NamedTuple{(:a, Symbol("50.0%"))}(([1, 2, 3], ["a", "b", "c"]))
            SQLite.load!(tbl, db, "escape_colnames")
            r =
                DBInterface.execute(db, "SELECT * FROM escape_colnames") |>
                columntable
            @test r == tbl
            SQLite.drop!(db, "escape_colnames")
        end

        @testset "Bool column data" begin
            db = SQLite.DB()
            tbl = (a = [true, false, false], b = [false, missing, true])
            SQLite.load!(tbl, db, "bool_data")
            r =
                DBInterface.execute(db, "SELECT * FROM bool_data") |>
                columntable
            @test isequal(r, (a = [1, 0, 0], b = [0, missing, 1]))
            SQLite.drop!(db, "bool_data")
        end

        @testset "load! with unknown schema source" begin
            # https://github.com/JuliaDatabases/SQLite.jl/issues/259
            db = SQLite.DB()
            SQLite.load!(UnknownSchemaTable(), db, "tbl")
            tbl = DBInterface.execute(db, "select * from tbl") |> columntable
            @test tbl == (a = [1, 1, 1], b = [3, 4, 5], c = [4, 5, 6])

            # https://github.com/JuliaDatabases/SQLite.jl/issues/243
            db = SQLite.DB()
            DBInterface.execute(
                db,
                "create table tmp ( a INTEGER NOT NULL PRIMARY KEY, b INTEGER, c INTEGER )",
            )
            @test_throws SQLite.SQLiteException SQLite.load!(
                UnknownSchemaTable(),
                db,
                "tmp",
            )
            SQLite.load!(UnknownSchemaTable(), db, "tmp"; replace = true)
            tbl = DBInterface.execute(db, "select * from tmp") |> columntable
            @test tbl == (a = [1], b = [5], c = [6])
        end

        @testset "PR #302: load! on_conflict clauses" begin
            # https://github.com/JuliaDatabases/SQLite.jl/pull/302
            db = SQLite.DB()
            DBInterface.execute(
                db,
                "create table tmp ( a INTEGER NOT NULL PRIMARY KEY, b INTEGER, c INTEGER )",
            )
            @test_throws SQLite.SQLiteException SQLite.load!(
                UnknownSchemaTable(),
                db,
                "tmp",
                on_conflict = "ROLLBACK",
            )
            tbl = DBInterface.execute(db, "select * from tmp") |> columntable
            @test tbl == (a = [], b = [], c = [])
            @test_throws SQLite.SQLiteException SQLite.load!(
                UnknownSchemaTable(),
                db,
                "tmp",
                on_conflict = "ABORT",
            )
            @test_throws SQLite.SQLiteException SQLite.load!(
                UnknownSchemaTable(),
                db,
                "tmp",
                on_conflict = "FAIL",
            )
            SQLite.load!(
                UnknownSchemaTable(),
                db,
                "tmp";
                on_conflict = "IGNORE",
            )
            tbl = DBInterface.execute(db, "select * from tmp") |> columntable
            @test tbl == (a = [1], b = [3], c = [4])
            SQLite.load!(
                UnknownSchemaTable(),
                db,
                "tmp";
                on_conflict = "REPLACE",
            )
            tbl = DBInterface.execute(db, "select * from tmp") |> columntable
            @test tbl == (a = [1], b = [5], c = [6])
        end
    end

    @testset "Non-strict values follow each value's storage class" begin
        db = SQLite.DB()
        DBInterface.execute(db, "CREATE TABLE mixed (x INTEGER)")
        for v in (1, 1.5, "abc", :sym, UInt8[0x01, 0x02], missing)
            DBInterface.execute(db, "INSERT INTO mixed VALUES (?)", (v,))
        end
        expected = [1, 1.5, "abc", :sym, UInt8[0x01, 0x02], missing]
        @test isequal([row.x for row in DBInterface.execute(db, "SELECT x FROM mixed")], expected)
        @test isequal(columntable(DBInterface.execute(db, "SELECT x FROM mixed")).x, expected)
        # strict rows read through each column's inferred type
        row = first(DBInterface.execute(DBInterface.prepare(db, "SELECT 1 AS i, 1.5 AS f"), (); strict = true))
        @test row.i === Int64(1) && row.f === 1.5
        close(db)
    end

    @testset "strict mode" begin
        @testset "Every execute form takes strict and allowduplicates" begin
            db = SQLite.DB()
            sql = "SELECT :x AS a, 2 AS a"
            stmt = DBInterface.prepare(db, sql)
            seen(q) = (Tables.columnnames(q), Tables.schema(q), Tables.getcolumn(first(q), 1))
            expected = ([:a, :a], Tables.Schema([:a, :a], [Union{Missing,Int64}, Union{Missing,Int64}]), 1)
            opts = (strict = true, allowduplicates = true)
            forms = (
                () -> seen(DBInterface.execute(db, sql; x = 1, opts...)),
                () -> seen(DBInterface.execute(db, sql, (x = 1,); opts...)),
                () -> seen(DBInterface.execute(stmt; x = 1, opts...)),
                () -> seen(DBInterface.execute(stmt, (x = 1,); opts...)),
                () -> DBInterface.execute(seen, db, sql; x = 1, opts...),
                () -> DBInterface.execute(seen, db, sql, (x = 1,); opts...),
                () -> DBInterface.execute(seen, stmt; x = 1, opts...),
                () -> DBInterface.execute(seen, stmt, (x = 1,); opts...),
            )
            for form in forms
                @test form() == expected
            end
            close(db)
        end

        @testset "Issue #353: ALTER TABLE on a STRICT table" begin
            for strict in (false, true)
                db = SQLite.DB()
                DBInterface.execute(db, "CREATE TABLE t (a INTEGER) STRICT")
                stmt = DBInterface.prepare(db, "ALTER TABLE t ADD COLUMN b INTEGER")
                query = DBInterface.execute(stmt, (); strict = strict)

                @test isempty(query)
                info = DBInterface.execute(db, "PRAGMA table_info(t)") |> columntable
                @test info.name == ["a", "b"]
            end
        end

        @testset "Type inference does not repeat writes" begin
            db = SQLite.DB()
            strict(sql) = columntable(
                DBInterface.execute(DBInterface.prepare(db, sql), (); strict = true),
            )
            DBInterface.execute(db, "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER, note TEXT, extra)")
            r = strict("INSERT INTO t (n) VALUES (1), (2) RETURNING id, note, extra")
            @test r.id == [1, 2]
            @test eltype(r.note) == Union{Missing,String}
            @test all(ismissing, r.note) && all(ismissing, r.extra)
            @test columntable(DBInterface.execute(db, "SELECT id FROM t")).id == [1, 2]
            r = strict("UPDATE t SET n = n + 1, extra = 2.5 WHERE id = 2 RETURNING n, note, extra")
            @test r.n == [3] && isequal(r.note, [missing]) && r.extra == [2.5]
            r = strict("UPDATE t SET n = n + 1, extra = NULL RETURNING extra")
            @test length(r.extra) == 2 && all(ismissing, r.extra)
            @test columntable(DBInterface.execute(db, "SELECT n FROM t ORDER BY id")).n == [2, 4]
        end

        @testset "Strict columns of type Any keep each value's storage class" begin
            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE b (x BLOB)")
            DBInterface.execute(db, "INSERT INTO b VALUES (1), ('txt'), (x'0102'), (NULL)")
            stmt = DBInterface.prepare(db, "SELECT x FROM b ORDER BY rowid")
            tbl = columntable(DBInterface.execute(stmt, (); strict = true))
            @test isequal(tbl.x, [1, "txt", UInt8[0x01, 0x02], missing])
        end

        @testset "Strict rows read each column type by index and by name" begin
            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE t (i INTEGER, f REAL, s TEXT, b BLOB, n NUMERIC, a BLOB)")
            DBInterface.execute(db, "INSERT INTO t VALUES (1, 1.5, 'x', x'01', 2, 7), (NULL, NULL, NULL, NULL, 3, 'any')")
            stmt = DBInterface.prepare(db, "SELECT * FROM t ORDER BY rowid")
            rows = [(Tables.getcolumn(r, 1), r.f, r.s, r.b, r.n, r.a) for r in DBInterface.execute(stmt, (); strict = true)]
            @test isequal(rows, [(1, 1.5, "x", UInt8[1], 2.0, 7), (missing, missing, missing, missing, 3.0, "any")])
            @test rows[1][1] isa Int64 && rows[1][5] isa Float64
            # a serialized Julia type takes the dynamically dispatched read
            SQLite.load!((d = [Date(2020, 1, 2), missing],), db, "dates")
            dq = DBInterface.execute(DBInterface.prepare(db, "SELECT d FROM dates ORDER BY rowid"), (); strict = true)
            @test isequal([r.d for r in dq], [Date(2020, 1, 2), missing])
            DBInterface.execute(db, "INSERT INTO t (i, f, s) VALUES (2.5, 'y', x'02')")
            for col in ("i", "f", "s")
                q = DBInterface.execute(DBInterface.prepare(db, "SELECT $col FROM t ORDER BY rowid"), (); strict = true)
                @test_throws ArgumentError [Tables.getcolumn(r, 1) for r in q]
            end
            close(db)
        end

        @testset "Strict values of another storage class convert only when exact" begin
            db = SQLite.DB()
            strict(sql) = columntable(DBInterface.execute(DBInterface.prepare(db, sql), (); strict = true))
            DBInterface.execute(db, "CREATE TABLE t (n NUMERIC, x)")
            DBInterface.execute(db, "INSERT INTO t VALUES (1.5, 1), (3, 2.0)")
            tbl = strict("SELECT n, x FROM t ORDER BY rowid")
            @test tbl.n == [1.5, 3.0] && eltype(tbl.n) == Union{Missing,Float64}
            @test tbl.x == [1, 2] && eltype(tbl.x) == Union{Missing,Int64}
            # non-STRICT tables store any value in any column; none may change silently
            DBInterface.execute(db, "CREATE TABLE bad (i INTEGER, n NUMERIC, s TEXT)")
            for (col, v) in (("i", 2.5), ("i", "abc"), ("i", ""), ("n", 2^53 + 1), ("s", UInt8[1]))
                DBInterface.execute(db, "DELETE FROM bad")
                DBInterface.execute(db, "INSERT INTO bad ($col) VALUES (?), (?)", (col == "s" ? "a" : 1, v))
                @test_throws ArgumentError strict("SELECT $col FROM bad ORDER BY rowid")
                @test isequal(columntable(DBInterface.execute(db, "SELECT $col FROM bad ORDER BY rowid"))[1][2], v)
            end
            close(db)
        end

        @testset "PR #343: strict (and only strict) tables should error if types don't match" begin
            db = SQLite.DB()

            tbl1 = (a = [1, 2, 3], b = [4, 5, 6])
            SQLite.load!(tbl1, db, "data_default")
            SQLite.load!(tbl1, db, "data_strict", strict = true)

            tbl2 = (a = ["a", "b", "c"], b = [7, 8, 9])
            SQLite.load!(tbl2, db, "data_default")
            @test_throws SQLiteException SQLite.load!(tbl2, db, "data_strict")
        end

        @testset "strict load! of Missing, Any, and Union columns" begin
            db = SQLite.DB()
            tbl = (m = [missing, missing], a = Any[1, "x"], u = Union{Int,Float64}[1, 2.5], d = [Date(2020), Date(2021)])
            SQLite.load!(tbl, db, "t"; strict = true)
            r = columntable(DBInterface.execute(db, "SELECT * FROM t"))
            @test isequal(r.m, tbl.m) && r.a == tbl.a && r.u == tbl.u && r.d == tbl.d
            @test only(columntable(DBInterface.execute(db, "SELECT strict FROM pragma_table_list('t')")).strict) == 1
            r = columntable(DBInterface.execute(DBInterface.prepare(db, "SELECT a, u FROM t"), (); strict = true))
            @test r.a == tbl.a && r.u == tbl.u
            close(db)
        end

        @testset "Symbol in TEXT column under strict mode" begin
            db = SQLite.DB()
            DBInterface.execute(db, "create table tmp ( x TEXT )")
            DBInterface.execute(db, "insert into tmp values (?)", (nothing,))
            DBInterface.execute(db, "insert into tmp values (?)", (:a,))
            tbl = DBInterface.execute(db, "select x from tmp") |> columntable
            @test isequal(tbl.x, [missing, :a])

            # Symbol in TEXT type now works even when strict and first row is NULL,
            # because juliatype scans multiple rows to find the actual stored type (BLOB)
            tbl =
                DBInterface.execute(
                    DBInterface.prepare(db, "select x from tmp"),
                    ();
                    strict = true,
                ) |> columntable
            @test tbl.x[1] === missing
            @test tbl.x[2] === :a
        end

        @testset "Symbol in BLOB column under strict mode" begin
            # Symbol in BLOB type does work strict
            db = SQLite.DB()
            DBInterface.execute(db, "create table tmp ( x BLOB )")
            DBInterface.execute(db, "insert into tmp values (?)", (nothing,))
            DBInterface.execute(db, "insert into tmp values (?)", (:a,))
            tbl = DBInterface.execute(db, "select x from tmp") |> columntable
            @test isequal(tbl.x, [missing, :a])

            tbl =
                DBInterface.execute(
                    DBInterface.prepare(db, "select x from tmp"),
                    ();
                    strict = true,
                ) |> columntable
            @test isequal(tbl.x, [missing, :a])
        end

        @testset "Symbol in TEXT column, non-NULL first row" begin
            # Symbol in TEXT always works when first row is not NULL
            db = SQLite.DB()
            DBInterface.execute(db, "create table tmp ( x TEXT )")
            DBInterface.execute(db, "insert into tmp values (?)", (:a,))
            DBInterface.execute(db, "insert into tmp values (?)", (nothing,))
            tbl = DBInterface.execute(db, "select x from tmp") |> columntable
            @test isequal(tbl.x, [:a, missing])

            tbl =
                DBInterface.execute(
                    DBInterface.prepare(db, "select x from tmp"),
                    ();
                    strict = true,
                ) |> columntable
            @test isequal(tbl.x, [:a, missing])
        end
    end

    @testset "UDF registration" begin
        @testset "Register functions via prepared statements" begin
            setup_clean_test_db() do db
                SQLite.register(db, SQLite.regexp; nargs = 2, name = "regexp")
                r =
                    DBInterface.execute(
                        db,
                        @raw_str(
                            "SELECT LastName FROM Employee WHERE BirthDate REGEXP '^\\d{4}-08'"
                        )
                    ) |> columntable
                @test r[1][1] == "Peacock"

                SQLite.register(db, identity; nargs = 1, name = "identity")
                r =
                    DBInterface.execute(
                        db,
                        """SELECT identity("abc") as x, "abc" == identity("abc") as cmp""",
                    ) |> columntable
                @test first(r.x) == "abc"
                @test first(r.cmp) == 1

                @test_throws AssertionError SQLite.register(
                    db,
                    triple,
                    nargs = 186,
                )
                SQLite.register(db, triple; nargs = 1)
                r =
                    DBInterface.execute(
                        db,
                        "SELECT triple(Total) FROM Invoice ORDER BY InvoiceId LIMIT 5",
                    ) |> columntable
                s =
                    DBInterface.execute(
                        db,
                        "SELECT Total FROM Invoice ORDER BY InvoiceId LIMIT 5",
                    ) |> columntable
                for (i, j) in zip(r[1], s[1])
                    @test abs(i - 3 * j) < 0.02
                end
            end
        end

        @testset "Register scalar and aggregate functions" begin
            setup_clean_test_db() do db
                SQLite.@register db add4
                r =
                    DBInterface.execute(
                        db,
                        "SELECT add4(AlbumId) FROM Album",
                    ) |> columntable
                s =
                    DBInterface.execute(db, "SELECT AlbumId FROM Album") |>
                    columntable
                @test r[1][1] == s[1][1] + 4

                SQLite.@register db mult
                r =
                    DBInterface.execute(
                        db,
                        "SELECT GenreId, UnitPrice FROM Track",
                    ) |> columntable
                s =
                    DBInterface.execute(
                        db,
                        "SELECT mult(GenreId, UnitPrice) FROM Track",
                    ) |> columntable
                @test (r[1][1] * r[2][1]) == s[1][1]
                t =
                    DBInterface.execute(
                        db,
                        "SELECT mult(GenreId, UnitPrice, 3, 4) FROM Track",
                    ) |> columntable
                @test (r[1][1] * r[2][1] * 3 * 4) == t[1][1]

                SQLite.@register db sin
                u =
                    DBInterface.execute(
                        db,
                        "select sin(milliseconds) from track limit 5",
                    ) |> columntable
                @test all(-1 .< convert(Vector{Float64}, u[1]) .< 1)

                SQLite.register(db, hypot; nargs = 2, name = "hypotenuse")
                v =
                    DBInterface.execute(
                        db,
                        "select hypotenuse(Milliseconds,bytes) from track limit 5",
                    ) |> columntable
                @test [round(Int, i) for i in v[1]] == [11175621, 5521062, 3997652, 4339106, 6301714]

                SQLite.@register db str2arr
                r =
                    DBInterface.execute(
                        db,
                        "SELECT str2arr(LastName) FROM Employee LIMIT 2",
                    ) |> columntable
                @test r[1][2] == UInt8[0x45, 0x64, 0x77, 0x61, 0x72, 0x64, 0x73]

                SQLite.@register db big
                r = DBInterface.execute(db, "SELECT big(5)") |> columntable
                @test r[1][1] == big(5)
                @test typeof(r[1][1]) == BigInt

                SQLite.register(
                    db,
                    0,
                    doublesum_step,
                    doublesum_final;
                    name = "doublesum",
                )
                r =
                    DBInterface.execute(
                        db,
                        "SELECT doublesum(UnitPrice) FROM Track",
                    ) |> columntable
                s =
                    DBInterface.execute(db, "SELECT UnitPrice FROM Track") |>
                    columntable
                @test abs(r[1][1] - 2 * sum(convert(Vector{Float64}, s[1]))) <
                      0.02

                SQLite.register(db, 0, mycount)
                r =
                    DBInterface.execute(
                        db,
                        "SELECT mycount(TrackId) FROM PlaylistTrack",
                    ) |> columntable
                s =
                    DBInterface.execute(
                        db,
                        "SELECT count(TrackId) FROM PlaylistTrack",
                    ) |> columntable
                @test r[1][1] == s[1][1]

                SQLite.register(db, big(0), bigsum)
                r =
                    DBInterface.execute(
                        db,
                        "SELECT bigsum(TrackId) FROM PlaylistTrack",
                    ) |> columntable
                s =
                    DBInterface.execute(
                        db,
                        "SELECT TrackId FROM PlaylistTrack",
                    ) |> columntable
                @test r[1][1] == big(sum(convert(Vector{Int}, s[1])))

                DBInterface.execute(
                    db,
                    "CREATE TABLE points (x INT, y INT, z INT)",
                )
                DBInterface.execute(
                    db,
                    "INSERT INTO points VALUES (?, ?, ?)",
                    (1, 2, 3),
                )
                DBInterface.execute(
                    db,
                    "INSERT INTO points VALUES (?, ?, ?)",
                    (4, 5, 6),
                )
                DBInterface.execute(
                    db,
                    "INSERT INTO points VALUES (?, ?, ?)",
                    (7, 8, 9),
                )

                SQLite.register(db, Point3D(0, 0, 0), sumpoint)
                r =
                    DBInterface.execute(
                        db,
                        "SELECT sumpoint(x, y, z) FROM points",
                    ) |> columntable
                @test r[1][1] == Point3D(12, 15, 18)
                SQLite.drop!(db, "points")

                db2 = DBInterface.connect(SQLite.DB)
                DBInterface.execute(db2, "CREATE TABLE tab1 (r REAL, s INT)")

                @test_throws SQLiteException SQLite.drop!(db2, "nonexistant")
                # should not throw anything
                SQLite.drop!(db2, "nonexistant"; ifexists = true)
                # should drop "tab2"
                SQLite.drop!(db2, "tab2"; ifexists = true)
                @test filter(x -> x.name == "tab2", SQLite.tables(db2)) |>
                      length == 0

                SQLite.drop!(db, "sqlite_stat1"; ifexists = true)
                tables = SQLite.tables(db)
                @test length(tables) == 11
            end
        end
    end

    include("udf_errors.jl")

    @testset "UDF value marshalling" begin
        # These tests pin down SQLite.sqlvalue, which unmarshals a C
        # sqlite3_value* into a Julia value on the UDF argument hot path. A
        # registered `identity` UDF forces every argument through sqlvalue on
        # the way in and sqlreturn on the way out, so `roundtrip(x)` exercises
        # both marshalling directions for a single value and lets us assert
        # exact round-trip equality. The Int64-boundary cases fail if sqlvalue
        # reads integers with sqlite3_value_int, which truncates anything outside
        # the Int32 range, on any platform.
        db = SQLite.DB()
        SQLite.register(db, identity; nargs = 1, name = "roundtrip")

        roundtrip(v) = first(
            DBInterface.execute(db, "SELECT roundtrip(?) AS v", (v,)) |>
            columntable |>
            t -> t.v,
        )

        @testset "Int64 boundary integers" begin
            for v in (
                typemax(Int64),
                typemin(Int64),
                Int64(2)^40,
                Int64(2)^31,        # first value past Int32 max
                Int64(2)^31 - 1,    # Int32 max itself
                -(Int64(2)^31) - 1, # first value below Int32 min
                0,
                1,
                -1,
                42,
                -42,
            )
                got = roundtrip(v)
                @test got isa Int64
                @test got == v
            end
        end

        @testset "Float64 values" begin
            for v in (0.0, 3.5, -2.25, 6.4, floatmax(Float64))
                got = roundtrip(v)
                @test got isa Float64
                @test got == v
            end
        end

        @testset "String values" begin
            # includes multi-byte UTF-8: sqlite3_value_text returns bytes, so
            # codeunit/character confusion would corrupt non-ASCII round-trips
            for v in ("", "abc", "a longer string with spaces", "příliš žluťoučký kůň 🐎 ∀x")
                got = roundtrip(v)
                @test got isa String
                @test got == v
            end
        end

        @testset "blob values" begin
            v = UInt8[0x00, 0x01, 0xfe, 0xff]
            got = roundtrip(v)
            @test got == v
        end

        @testset "NULL value" begin
            @test roundtrip(missing) === missing
        end

        @testset "Results store natively when every value of their type fits" begin
            for (v, storage, plus1) in ((Int8(-3), "integer", -2), (typemax(UInt32), "integer", 4294967296),
                                        (1.5f0, "real", 2.5), (Float16(0.5), "real", 1.5), (nothing, "null", missing))
                SQLite.register(db, () -> v; nargs = 0, name = "constant")
                r = only(Tables.rowtable(DBInterface.execute(db, "SELECT typeof(constant()) AS t, constant() + 1 AS p")))
                @test r.t == storage
                @test isequal(r.p, plus1)
            end
        end
    end

    @testset "serialization" begin
        @testset "serialization edgecases" begin
            db = SQLite.DB()
            r =
                DBInterface.execute(db, "SELECT zeroblob(2) as b") |>
                columntable
            @test first(r.b) == [0, 0]
            r =
                DBInterface.execute(db, "SELECT zeroblob(0) as b") |>
                columntable
            @test first(r.b) == []
        end

        @testset "Values serialized by another Julia version" begin
            db = SQLite.DB()
            DBInterface.execute(db, "CREATE TABLE s (v BLOB)")
            # Date(2020, 1, 2) as load! stored it on Julia 1.10 (Serialization format 24)
            jl110 = hex2bytes("374a4c18040000003410010a53657269616c697a65641f0bd994f24ac26b22a7f45f72b0cd19a80a010653514c6974654434100104446174651f0b6ae0329409dcfb984559913870cae2ad0105446174657344341001095554496e7374616e741f0b6ae0329409dcfb984559913870cae2ad0105446174657344010000001001034461791f0b6ae0329409dcfb984559913870cae2ad0105446174657344342c05003192400b00")
            # a format newer than any Julia reads
            future = SQLite.sqlserialize(:x)
            future[4] = 0xff
            for v in (jl110, future)
                DBInterface.execute(db, "INSERT INTO s VALUES (?)", (v,))
            end
            stmt = DBInterface.prepare(db, "SELECT v FROM s WHERE rowid = ?")
            @test only(columntable(DBInterface.execute(stmt, (1,))).v) === Date(2020, 1, 2)
            @test_throws SQLite.SerializeError columntable(DBInterface.execute(stmt, (2,)))
            close(db)
        end

        @testset "ReinterpretArray" begin
            binddb = SQLite.DB()
            DBInterface.execute(binddb, "CREATE TABLE temp (b BLOB)")
            DBInterface.execute(
                binddb,
                "INSERT INTO temp VALUES (?)",
                [reinterpret(UInt8, [0x6f46, 0x426f, 0x7261])],
            )
            rr = DBInterface.execute(rowtable, binddb, "SELECT b FROM temp")
            @test length(rr) == 1
            r = first(rr)
            @test r.b == codeunits("FooBar")
            @test typeof.(Tuple(r)) == (Vector{UInt8},)
        end
    end

    @testset "Dates" begin
        setup_clean_test_db() do db
            DBInterface.execute(db, "create table temp as select * from album")
            DBInterface.execute(db, "alter table temp add column dates blob")
            stmt = DBInterface.prepare(db, "update temp set dates = ?")
            DBInterface.execute(stmt, (Date(2014, 1, 1),))

            r =
                DBInterface.execute(db, "select * from temp limit 10") |>
                columntable
            @test length(r) == 4 && length(r[1]) == 10
            @test isa(r[4][1], Date)
            @test all(Bool[x == Date(2014, 1, 1) for x in r[4]])
            DBInterface.execute(db, "drop table temp")

            rng = Dates.Date(2013):Dates.Day(1):Dates.Date(2013, 1, 5)
            dt = (i = collect(rng), j = collect(rng))
            tablename = dt |> SQLite.load!(db, "temp")
            r =
                DBInterface.execute(db, "select * from $tablename") |>
                columntable
            @test length(r) == 2 && length(r[1]) == 5
            @test all([i for i in r[1]] .== collect(rng))
            @test all([isa(i, Dates.Date) for i in r[1]])
            SQLite.drop!(db, "$tablename")
        end
    end

    @testset "backup" begin
        db = SQLite.DB()
        DBInterface.execute(db, "CREATE TABLE backup_test (x INT)")
        DBInterface.execute(db, "INSERT INTO backup_test VALUES (1), (2)")
        tmp_path, tmp_io = mktemp()
        close(tmp_io)
        try
            @test SQLite.backup(db, tmp_path; sleep_ms = 1) == tmp_path
            db2 = SQLite.DB(tmp_path)
            try
                r =
                    DBInterface.execute(
                        db2,
                        "SELECT x FROM backup_test ORDER BY x",
                    ) |> columntable
                @test r.x == [1, 2]
            finally
                close(db2)
            end
        finally
            close(db)
            rm(tmp_path; force = true)
        end
    end

    @testset "Stmt scope" begin
        dbfile = joinpath(tempdir(), "test_stmt_scope.sqlite")
        db = SQLite.DB(dbfile)
        tbl = (a = [1, 2, 3], b = ["a", "b", "c"])

        @testset "explicit finalization by finalize_statements!(db)" begin
            SQLite.load!(tbl, db, "test_table")
            stmt = SQLite.Stmt(db, "SELECT a, b FROM test_table")
            @test SQLite.isready(stmt)
            @test SQLite.execute(stmt) == 100
            # test cannot drop the table locked by the statement
            @test_throws SQLiteException SQLite.drop!(db, "test_table")
            SQLite.finalize_statements!(db)
            @test !SQLite.isready(stmt)
            SQLite.drop!(db, "test_table")
            DBInterface.close!(stmt) # test can call close!() 2nd time
        end

        @testset "explicit finalization by close!(stmt)" begin
            SQLite.load!(tbl, db, "test_table2")
            stmt = SQLite.Stmt(db, "SELECT a, b FROM test_table2")
            @test SQLite.isready(stmt)
            @test SQLite.execute(stmt) == 100
            # test cannot drop the table locked by the statement
            @test_throws SQLiteException SQLite.drop!(db, "test_table2")
            DBInterface.close!(stmt)
            @test !SQLite.isready(stmt)
            SQLite.drop!(db, "test_table2")
            DBInterface.close!(stmt) # test can call close!() 2nd time
        end

        @testset "automatic close of implicit prepared statement" begin
            @testset "SQLite.execute() call" begin
                SQLite.load!(tbl, db, "test_table3")
                @test SQLite.execute(db, "SELECT a, b FROM test_table3") == 100
                # test can immediately drop the table, since no locks by the statement
                SQLite.drop!(db, "test_table3")
            end

            @testset "DBInterface.execute() call" begin
                SQLite.load!(tbl, db, "test_table4")
                @test SQLite.execute(db, "SELECT a, b FROM test_table4") == 100
                GC.gc() # close implicitly created statement
                # test can immediately drop the table, since no locks by the GC-ed statement
                SQLite.drop!(db, "test_table4")
            end
        end

        close(db)
        rm(dbfile)
    end
end # @testset "SQLite"

# https://github.com/JuliaDatabases/SQLite.jl/issues/303
@testset "multiple statements" begin
    db = SQLite.DB()
    @test_throws ArgumentError DBInterface.execute(db, "CREATE TABLE m(a); INSERT INTO m VALUES (1)")
    @test_throws ArgumentError DBInterface.execute(db, "SELECT 1; SELECT 2")
    @test_throws ArgumentError DBInterface.prepare(db, "SELECT 1; SELECT 2")
    @test_throws ArgumentError SQLite.execute(db, "SELECT 1; SELECT 2")
    @test isempty(SQLite.tables(db))                    # nothing ran
    # trailing whitespace, semicolons, and comments are fine
    for sql in ("SELECT 1 AS a;", "SELECT 1 AS a;  \n", "SELECT 1 AS a; -- note", "SELECT 1 AS a /* x */;;")
        @test Tables.columntable(DBInterface.execute(db, sql)).a == [1]
    end
    rs = DBInterface.executemultiple(db, "CREATE TABLE m(a); INSERT INTO m VALUES (1), (2);\n-- c\nSELECT sum(a) AS s FROM m; SELECT 'x' AS y")
    @test length(rs) == 4
    @test Tables.columntable(rs[3]).s == [3]
    @test Tables.columntable(rs[4]).y == ["x"]
    @test length(DBInterface.executemultiple(db, "SELECT 1")) == 1
    @test isempty(DBInterface.executemultiple(db, "  -- nothing\n"))
    rs = DBInterface.executemultiple(db, "INSERT INTO m VALUES (:v); SELECT count(*) AS n FROM m WHERE a = :v"; v = 7)
    @test Tables.columntable(rs[2]).n == [1]
    @test_throws SQLiteException DBInterface.executemultiple(db, "INSERT INTO m VALUES (9); SELEC oops")
    @test Tables.columntable(DBInterface.execute(db, "SELECT count(*) AS n FROM m WHERE a = 9")).n == [1] # first ran
end
