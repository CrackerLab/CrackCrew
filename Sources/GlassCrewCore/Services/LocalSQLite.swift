import Foundation
import SQLite3

final class LocalSQLite {
    enum Value {
        case text(String), blob(Data), integer(Int64), real(Double), null

        static func textOrNull(_ value: String?) -> Self { value.map(Self.text) ?? .null }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let handle: OpaquePointer

    init(url: URL, readOnly: Bool = false) throws {
        var db: OpaquePointer?
        let access = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
        let code = sqlite3_open_v2(url.path, &db, access | SQLITE_OPEN_FULLMUTEX, nil)
        guard let db, code == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            throw Failure(message: "无法打开本地数据库（\(code)）")
        }
        handle = db
        sqlite3_busy_timeout(handle, 2_000)
    }

    deinit { sqlite3_close(handle) }

    func transaction<T>(immediate: Bool = true, _ body: () throws -> T) throws -> T {
        try run(immediate ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        try rows(sql, values) { _ in }
    }

    func changes(_ sql: String, _ values: [[Value]]) throws {
        guard !values.isEmpty else { return }
        try withStatement(sql) { statement in
            for row in values {
                try bind(row, to: statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
        }
    }

    func rows(_ sql: String, _ values: [Value] = [], _ step: (OpaquePointer) throws -> Void) throws {
        try withStatement(sql) { statement in
            try bind(values, to: statement)
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW {
                try step(statement)
                code = sqlite3_step(statement)
            }
            guard code == SQLITE_DONE else { throw failure() }
        }
    }

    static func data(_ row: OpaquePointer, _ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(row, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, column)))
    }

    private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func bind(_ values: [Value], to statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case .text(let string):
                code = string.withCString { sqlite3_bind_text(statement, index, $0, Int32(string.utf8.count), transient) }
            case .blob(let data):
                code = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient) }
            case .integer(let int): code = sqlite3_bind_int64(statement, index, int)
            case .real(let double): code = sqlite3_bind_double(statement, index, double)
            case .null: code = sqlite3_bind_null(statement, index)
            }
            guard code == SQLITE_OK else { throw failure() }
        }
    }

    private func failure() -> Failure { Failure(message: String(cString: sqlite3_errmsg(handle))) }
}
