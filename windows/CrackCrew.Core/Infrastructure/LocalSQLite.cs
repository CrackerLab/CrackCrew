using System.Runtime.InteropServices;
using System.Text;

namespace CrackCrew.Core;

public sealed class LocalSQLiteException(string message) : Exception(message);

/// <summary>A bound SQLite value (`LocalSQLite.Value`).</summary>
public readonly struct SqlValue
{
    public enum Kind { Text, Blob, Integer, Real, Null }

    public Kind Tag { get; private init; }
    public string TextValue { get; private init; } = "";
    public byte[]? BlobValue { get; private init; }
    public long IntegerValue { get; private init; }
    public double RealValue { get; private init; }

    public SqlValue() { }

    public static readonly SqlValue Null = new() { Tag = Kind.Null };

    public static SqlValue Text(string value) => new() { Tag = Kind.Text, TextValue = value ?? "" };
    public static SqlValue Blob(byte[]? value) => new() { Tag = Kind.Blob, BlobValue = value ?? [] };
    public static SqlValue Integer(long value) => new() { Tag = Kind.Integer, IntegerValue = value };
    public static SqlValue Real(double value) => new() { Tag = Kind.Real, RealValue = value };
    public static SqlValue Bool(bool value) => Integer(value ? 1 : 0);

    public static SqlValue TextOrNull(string? value) => value is null ? Null : Text(value);

    public bool IsNull => Tag == Kind.Null;
}

/// <summary>
/// Thin wrapper over the SQLite that ships with Windows (<c>winsqlite3.dll</c>, FTS5 included), the
/// counterpart of the Swift wrapper that links the system <c>sqlite3</c> library.
/// </summary>
public sealed class LocalSQLite : IDisposable
{
    private const string Library = "winsqlite3.dll";
    private const int SqliteOk = 0;
    private const int SqliteRow = 100;
    private const int SqliteDone = 101;
    private const int OpenReadOnly = 0x1;
    private const int OpenReadWrite = 0x2;
    private const int OpenCreate = 0x4;
    private const int OpenFullMutex = 0x10000;
    private static readonly IntPtr Transient = new(-1);

    /// <summary>The raw connection. A field, not a property: statements take it by value and
    /// disposal swaps it atomically.</summary>
    public IntPtr Handle;

    public LocalSQLite(string path, bool readOnly = false)
    {
        var access = readOnly ? OpenReadOnly : OpenCreate | OpenReadWrite;
        var code = sqlite3_open_v2(path, out var database, access | OpenFullMutex, IntPtr.Zero);
        if (database == IntPtr.Zero || code != SqliteOk)
        {
            if (database != IntPtr.Zero) sqlite3_close(database);
            throw new LocalSQLiteException($"无法打开本地数据库（{code}）");
        }
        Handle = database;
        sqlite3_busy_timeout(Handle, 2_000);
    }

    public void Dispose()
    {
        var handle = Interlocked.Exchange(ref Handle, IntPtr.Zero);
        if (handle != IntPtr.Zero) sqlite3_close(handle);
    }

    public T Transaction<T>(Func<T> body, bool immediate = true)
    {
        Run(immediate ? "BEGIN IMMEDIATE" : "BEGIN");
        try
        {
            var result = body();
            Run("COMMIT");
            return result;
        }
        catch
        {
            try
            {
                Run("ROLLBACK");
            }
            catch (LocalSQLiteException)
            {
            }
            throw;
        }
    }

    public void Transaction(Action body, bool immediate = true)
    {
        Transaction(() =>
        {
            body();
            return true;
        }, immediate);
    }

    public void Run(string sql, params SqlValue[] values)
    {
        Rows(sql, static _ => { }, values);
    }

    public void Changes(string sql, IReadOnlyList<SqlValue[]> rows)
    {
        if (rows.Count == 0) return;
        WithStatement(sql, statement =>
        {
            foreach (var row in rows)
            {
                Bind(row, statement);
                if (sqlite3_step(statement) != SqliteDone) throw Failure();
                sqlite3_reset(statement);
                sqlite3_clear_bindings(statement);
            }
            return true;
        });
    }

    public void Rows(string sql, Action<IntPtr> step, params SqlValue[] values)
    {
        WithStatement(sql, statement =>
        {
            Bind(values, statement);
            var code = sqlite3_step(statement);
            while (code == SqliteRow)
            {
                step(statement);
                code = sqlite3_step(statement);
            }
            if (code != SqliteDone) throw Failure();
            return true;
        });
    }

    // MARK: - Column readers (sqlite3_column_*)

    public static byte[] Blob(IntPtr row, int column)
    {
        var pointer = sqlite3_column_blob(row, column);
        if (pointer == IntPtr.Zero) return [];
        var count = checked((int)sqlite3_column_bytes(row, column));
        var bytes = new byte[count];
        if (count > 0) Marshal.Copy(pointer, bytes, 0, count);
        return bytes;
    }

    /// Text with U+FFFD in place of invalid UTF-8; null columns read as "".
    public static string Text(IntPtr row, int column)
    {
        var pointer = sqlite3_column_text(row, column);
        if (pointer == IntPtr.Zero) return "";
        // sqlite3_column_text is NUL-terminated; embedded NULs are not meaningful in text columns.
        return Marshal.PtrToStringUTF8(pointer) ?? "";
    }

    /// Null columns read as null.
    public static string? OptionalText(IntPtr row, int column)
    {
        var pointer = sqlite3_column_text(row, column);
        if (pointer == IntPtr.Zero) return null;
        return Marshal.PtrToStringUTF8(pointer) ?? "";
    }

    public static long Int64(IntPtr row, int column) => sqlite3_column_int64(row, column);

    public static int Int(IntPtr row, int column) => sqlite3_column_int(row, column);

    public static double Double(IntPtr row, int column) => sqlite3_column_double(row, column);

    public static bool IsNull(IntPtr row, int column) => sqlite3_column_type(row, column) == 5 /* SQLITE_NULL */;

    private T WithStatement<T>(string sql, Func<IntPtr, T> body)
    {
        if (sqlite3_prepare_v2(Handle, sql, -1, out var statement, IntPtr.Zero) != SqliteOk || statement == IntPtr.Zero)
        {
            throw Failure();
        }
        try
        {
            return body(statement);
        }
        finally
        {
            sqlite3_finalize(statement);
        }
    }

    private static void Bind(SqlValue[] values, IntPtr statement)
    {
        for (var offset = 0; offset < values.Length; offset++)
        {
            var index = offset + 1;
            var value = values[offset];
            int code;
            switch (value.Tag)
            {
                case SqlValue.Kind.Text:
                {
                    // A fixed empty array pins a null pointer, which SQLite would bind as NULL.
                    var bytes = value.TextValue.Length == 0 ? [0] : Encoding.UTF8.GetBytes(value.TextValue);
                    unsafe
                    {
                        fixed (byte* pointer = bytes)
                        {
                            code = sqlite3_bind_text(statement, index, pointer, bytes.Length == 1 && value.TextValue.Length == 0 ? 0 : bytes.Length, Transient);
                        }
                    }
                    break;
                }
                case SqlValue.Kind.Blob:
                {
                    var bytes = value.BlobValue is { Length: > 0 } existing ? existing : [0];
                    unsafe
                    {
                        fixed (byte* pointer = bytes)
                        {
                            code = sqlite3_bind_blob(statement, index, pointer, value.BlobValue?.Length ?? 0, Transient);
                        }
                    }
                    break;
                }
                case SqlValue.Kind.Integer:
                    code = sqlite3_bind_int64(statement, index, value.IntegerValue);
                    break;
                case SqlValue.Kind.Real:
                    code = sqlite3_bind_double(statement, index, value.RealValue);
                    break;
                default:
                    code = sqlite3_bind_null(statement, index);
                    break;
            }
            if (code != SqliteOk) throw Failure(statement);
        }
    }

    private LocalSQLiteException Failure() => Failure(Handle);

    private static LocalSQLiteException Failure(IntPtr connection) =>
        new(Marshal.PtrToStringUTF8(sqlite3_errmsg(connection)) ?? "SQLite error");

    // MARK: - winsqlite3

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_open_v2(string path, out IntPtr database, int flags, IntPtr vfs);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_close(IntPtr database);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_busy_timeout(IntPtr database, int milliseconds);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_prepare_v2(IntPtr database, string sql, int length, out IntPtr statement, IntPtr tail);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_step(IntPtr statement);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_reset(IntPtr statement);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_clear_bindings(IntPtr statement);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_finalize(IntPtr statement);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static unsafe extern int sqlite3_bind_text(IntPtr statement, int index, byte* value, int length, IntPtr destructor);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static unsafe extern int sqlite3_bind_blob(IntPtr statement, int index, byte* value, int length, IntPtr destructor);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_bind_int64(IntPtr statement, int index, long value);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_bind_double(IntPtr statement, int index, double value);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_bind_null(IntPtr statement, int index);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern IntPtr sqlite3_column_blob(IntPtr statement, int column);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern IntPtr sqlite3_column_text(IntPtr statement, int column);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_column_bytes(IntPtr statement, int column);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern long sqlite3_column_int64(IntPtr statement, int column);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_column_int(IntPtr statement, int column);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern double sqlite3_column_double(IntPtr statement, int column);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern int sqlite3_column_type(IntPtr statement, int column);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)] private static extern IntPtr sqlite3_errmsg(IntPtr database);
}
