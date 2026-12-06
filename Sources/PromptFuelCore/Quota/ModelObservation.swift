import Foundation
import SQLite3

/// This projection records the model on a completed turn, independently of the model selected for its thread.
enum ModelObservation {
    static func latest(instance: String, driver: String, database: URL, now: Date) -> (model: String?, date: Date)? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        var deadline = ProcessInfo.processInfo.systemUptime + 0.4
        return withUnsafeMutablePointer(to: &deadline) { stopAt in
            sqlite3_progress_handler(db, 1_000, { pointer in
                guard let pointer else { return 1 }
                return ProcessInfo.processInfo.systemUptime >= pointer.assumingMemoryBound(to: Double.self).pointee ? 1 : 0
            }, stopAt)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            let sql = """
            SELECT json_extract(t.payload_json,'$.model'), t.completed_at
            FROM orchestration_v2_projection_provider_threads h
            JOIN orchestration_v2_projection_provider_turns t ON t.provider_thread_id=h.provider_thread_id
            WHERE h.provider_instance_id=? AND h.driver=? AND t.status='completed'
              AND (h.driver='cursor' OR (json_type(t.payload_json,'$.model')='text' AND length(json_extract(t.payload_json,'$.model')) BETWEEN 1 AND 80))
            ORDER BY t.completed_at DESC LIMIT 1
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, instance, -1, transient)
            sqlite3_bind_text(stmt, 2, driver, -1, transient)
            guard sqlite3_step(stmt) == SQLITE_ROW, let dateText = sqlite3_column_text(stmt, 1),
                  let date = QuotaDate.parse(String(cString: dateText)), date <= now else { return nil }
            let model = sqlite3_column_text(stmt, 0).map { String(cString: $0) }.flatMap { text in
                text.range(of: "^[A-Za-z0-9][A-Za-z0-9./_-]{0,79}$", options: .regularExpression) != nil ? text : nil
            }
            guard model != nil || driver == "cursor" else { return nil }
            return (model, date)
        }
    }
}
