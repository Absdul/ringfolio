import Foundation
import SQLite3

/// What the shared core says may be written to Health (`health_items_json`).
struct HealthItem: Codable, Equatable {
    var id: String
    var type: String
    var start: Int64
    var end: Int64
    var value: Double
    var source: String
    var group: String? = nil
    var kind: String? = nil

    /// Everything Health would show. A change here is what makes a correction.
    var content: String { "\(type)|\(start)|\(end)|\(value)|\(kind ?? "")" }
}

struct HealthPayload: Codable {
    var items: [HealthItem] = []
    /// Groups whose item list is complete, so other members are obsolete.
    var groups: [String] = []
    var remove: [String] = []
    var error: String? = nil
}

struct HealthEntry: Equatable { var id: String; var type: String; var version: Int64 }

/// Remembers what this app wrote to Health, because Health cannot be read while the phone
/// is locked. It is an optimisation and a to-do list, not the authority: versions never go
/// backwards even if this file is lost, so Health still replaces rather than duplicates.
final class HealthLedger {
    enum State: Int32 { case pending = 0, saved = 1, deleting = 2, deleted = 3 }
    struct LedgerError: LocalizedError { let errorDescription: String? }

    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else { throw failure("open") }
        sqlite3_busy_timeout(db, 5000)
        try exec("""
            CREATE TABLE IF NOT EXISTS items(id TEXT PRIMARY KEY, type TEXT NOT NULL, version INTEGER NOT NULL,
                content TEXT NOT NULL, grp TEXT, state INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS items_grp ON items(grp);
            CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT NOT NULL);
            """)
    }
    deinit { sqlite3_close(db) }

    private func failure(_ step: String) -> LedgerError {
        LedgerError(errorDescription: "Export record \(step) failed: \(String(cString: sqlite3_errmsg(db)))")
    }
    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure("write") }
    }
    private func query(_ sql: String, _ args: [Any?] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else { throw failure("prepare") }
        defer { sqlite3_finalize(st) }
        for (i, arg) in args.enumerated() {
            let n = Int32(i + 1)
            switch arg {
            case let v as Int64: sqlite3_bind_int64(st, n, v)
            case let v as String: sqlite3_bind_text(st, n, v, -1, Self.transient)
            default: sqlite3_bind_null(st, n)
            }
        }
        while true {
            switch sqlite3_step(st) {
            case SQLITE_ROW: row(st)
            case SQLITE_DONE: return
            default: throw failure("write")
            }
        }
    }
    private func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do { try body(); try exec("COMMIT") } catch { try? exec("ROLLBACK"); throw error }
    }
    private static func text(_ st: OpaquePointer, _ i: Int32) -> String {
        sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
    }

    func meta(_ key: String) throws -> String? {
        var out: String?
        try query("SELECT v FROM meta WHERE k=?1", [key]) { out = Self.text($0, 0) }
        return out
    }
    func setMeta(_ key: String, _ value: String) throws {
        try query("INSERT INTO meta VALUES(?1,?2) ON CONFLICT(k) DO UPDATE SET v=?2", [key, value])
    }
    func clear() throws { try exec("DELETE FROM items; DELETE FROM meta") }

    /// Refill from Health's own copy after the file was lost. The blank content makes the
    /// next export send each item once more, at a higher version, which settles any doubt.
    func adopt(_ found: [HealthEntry]) throws {
        try transaction {
            for e in found {
                let parts = e.id.split(separator: ".")
                let group: String? = e.id.hasPrefix("sleep.") ? parts.dropLast().joined(separator: ".") : nil
                try query("""
                    INSERT INTO items VALUES(?1,?2,?3,'',?4,1)
                    ON CONFLICT(id) DO UPDATE SET version=MAX(version, ?3)
                    """, [e.id, e.type, e.version, group])
            }
        }
    }

    /// Record what must change before touching Health, so an interruption at any point is
    /// finished by the next export. Returns the items to write, each with a new version.
    func plan(_ payload: HealthPayload, now: Date = Date()) throws -> (save: [(HealthItem, Int64)], delete: [HealthEntry]) {
        let clock = Int64(now.timeIntervalSince1970)
        var save: [(HealthItem, Int64)] = []
        var delete: [HealthEntry] = []
        try transaction {
            var wanted = Set<String>()
            for item in payload.items where wanted.insert(item.id).inserted {
                var known: (version: Int64, content: String, state: Int32)?
                try query("SELECT version, content, state FROM items WHERE id=?1", [item.id]) {
                    known = (sqlite3_column_int64($0, 0), Self.text($0, 1), sqlite3_column_int($0, 2))
                }
                if let known, known.content == item.content, known.state == State.saved.rawValue { continue }
                let version = max((known?.version ?? 0) + 1, clock)
                try query("""
                    INSERT INTO items VALUES(?1,?2,?3,?4,?5,0)
                    ON CONFLICT(id) DO UPDATE SET type=?2, version=?3, content=?4, grp=?5, state=0
                    """, [item.id, item.type, version, item.content, item.group])
                save.append((item, version))
            }
            let live = "state IN (0,1)"
            for group in payload.groups {
                var stale: [String] = []
                try query("SELECT id FROM items WHERE grp=?1 AND \(live)", [group]) { stale.append(Self.text($0, 0)) }
                for id in stale where !wanted.contains(id) { try query("UPDATE items SET state=2 WHERE id=?1", [id]) }
            }
            for id in payload.remove where !wanted.contains(id) {
                try query("UPDATE items SET state=2 WHERE id=?1 AND \(live)", [id])
            }
            try query("SELECT id, type, version FROM items WHERE state=2") {
                delete.append(HealthEntry(id: Self.text($0, 0), type: Self.text($0, 1), version: sqlite3_column_int64($0, 2)))
            }
        }
        return (save, delete)
    }

    func markSaved(_ batch: [(HealthItem, Int64)]) throws {
        try transaction {
            for (item, version) in batch { try query("UPDATE items SET state=1 WHERE id=?1 AND version=?2", [item.id, version]) }
        }
    }
    func markDeleted(_ id: String) throws { try query("UPDATE items SET state=3 WHERE id=?1 AND state=2", [id]) }
}
