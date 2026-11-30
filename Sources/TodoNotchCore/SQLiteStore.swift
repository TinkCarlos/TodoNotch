import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum EventInsertResult: Equatable, Sendable {
    case inserted
    case duplicate
    case failed
}

public enum DispatchFinishResult: Equatable, Sendable {
    /// The live row for this dispatch id moved to a terminal state. `notify` is true only the first time.
    case applied(notify: Bool)
    /// The live row belongs to a newer dispatch. Only the old event id was updated.
    case historyOnly(notify: Bool)
    case unchanged
    case failed
}

public final class SQLiteStore: @unchecked Sendable {
    public static let currentSchemaVersion = 3
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.libo.TodoNotch.db")
    private var failNextWrite = false
    public let path: String
    private static let webhookCredentialKey = "webhook_credential_id"

    private static let eventColumns = """
    event_id, task_key, task_name, source, status, summary, artifact_path, log_path,
    is_read, push_status, push_error, occurred_at, created_at,
    failure_code, failure_detail, retry_dispatch_id, retry_of_event_id
    """

    private static let dispatchColumns = """
    todo_key, dispatch_id, project, todo_text, agent, session_id, cwd,
    transcript_path, log_path, status, summary, dispatched_at, updated_at,
    last_transcript_mtime, pid, parent_event_id, failure_code, failure_detail, execution_started, waiting_reply_offset, todo_identity, stop_request_id
    """

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            let dir = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        if opened != SQLITE_OK {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw NSError(domain: "SQLiteStore", code: Int(opened), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle
        do {
            try migrate()
        } catch {
            sqlite3_close(handle)
            self.db = nil
            throw error
        }
    }

    public static func isCorrupt(_ error: Error) -> Bool {
        let value = error as NSError
        return value.domain == "SQLiteStore" && [Int(SQLITE_CORRUPT), Int(SQLITE_NOTADB)].contains(value.code)
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private func exec(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if result != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "sql error"
            sqlite3_free(errMsg)
            throw NSError(domain: "SQLiteStore", code: Int(result), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func migrate() throws {
        try queue.sync {
            try exec("PRAGMA busy_timeout=2000; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
            if userVersionLocked() >= Int32(Self.currentSchemaVersion) { return }
            try exec("BEGIN IMMEDIATE;")
            var committed = false
            defer { if !committed { try? exec("ROLLBACK;") } }
            if userVersionLocked() >= Int32(Self.currentSchemaVersion) {
                try exec("COMMIT;")
                committed = true
                return
            }
            // Strictly NO FOREIGN KEY constraints per engineering standard
            try exec("""
            CREATE TABLE IF NOT EXISTS monitored_tasks (
              task_key        TEXT PRIMARY KEY,
              source          TEXT NOT NULL,
              native_id       TEXT NOT NULL,
              display_name    TEXT NOT NULL,
              schedule_expr   TEXT NOT NULL DEFAULT '',
              source_status   TEXT NOT NULL DEFAULT 'active',
              notify_level    TEXT NOT NULL DEFAULT 'normal',
              config_path     TEXT NOT NULL,
              last_run_at     INTEGER,
              last_run_status TEXT NOT NULL DEFAULT 'unknown',
              next_due_at     INTEGER,
              updated_at      INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_tasks_source_status ON monitored_tasks (source, source_status);
            CREATE INDEX IF NOT EXISTS idx_tasks_due ON monitored_tasks (source_status, next_due_at);

            CREATE TABLE IF NOT EXISTS run_events (
              event_id        TEXT PRIMARY KEY,
              task_key        TEXT NOT NULL,
              task_name       TEXT NOT NULL,
              source          TEXT NOT NULL,
              status          TEXT NOT NULL,
              summary         TEXT NOT NULL,
              artifact_path   TEXT NOT NULL DEFAULT '',
              log_path        TEXT NOT NULL DEFAULT '',
              is_read         INTEGER NOT NULL DEFAULT 0,
              push_status     TEXT NOT NULL DEFAULT 'skipped',
              push_error      TEXT NOT NULL DEFAULT '',
              occurred_at     INTEGER NOT NULL,
              created_at      INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_events_occurred ON run_events (occurred_at DESC);
            CREATE INDEX IF NOT EXISTS idx_events_unread ON run_events (is_read, status, occurred_at DESC);
            CREATE INDEX IF NOT EXISTS idx_events_task ON run_events (task_key, occurred_at DESC);

            CREATE TABLE IF NOT EXISTS app_settings (
              key        TEXT PRIMARY KEY,
              value      TEXT NOT NULL,
              updated_at INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS audit_logs (
              id         INTEGER PRIMARY KEY AUTOINCREMENT,
              action     TEXT NOT NULL,
              target     TEXT NOT NULL,
              result     TEXT NOT NULL,
              detail     TEXT NOT NULL,
              created_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_audit_created ON audit_logs (created_at DESC);

            CREATE TABLE IF NOT EXISTS todo_dispatches (
              todo_key              TEXT PRIMARY KEY,
              dispatch_id           TEXT NOT NULL,
              project               TEXT NOT NULL,
              todo_text             TEXT NOT NULL,
              agent                 TEXT NOT NULL,
              session_id            TEXT NOT NULL,
              cwd                   TEXT NOT NULL,
              transcript_path       TEXT NOT NULL DEFAULT '',
              log_path              TEXT NOT NULL DEFAULT '',
              status                TEXT NOT NULL,
              summary               TEXT NOT NULL DEFAULT '',
              dispatched_at         INTEGER NOT NULL,
              updated_at            INTEGER NOT NULL,
              last_transcript_mtime INTEGER NOT NULL DEFAULT 0,
              pid                   INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_dispatches_status ON todo_dispatches (status, updated_at DESC);
            """)
            try migrateToV3Locked()
            try exec("COMMIT;")
            committed = true
        }
    }

    /// Test hook: the next claim or terminal write rolls back and dispatches nothing.
    public func setFailNextWriteForTest(_ fail: Bool) {
        queue.sync { failNextWrite = fail }
    }

    public func schemaVersion() -> Int {
        queue.sync { Int(userVersionLocked()) }
    }

    private func userVersionLocked() -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    private func columnNamesLocked(_ table: String) -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var names: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            names.insert(colText(stmt, 1))
        }
        return names
    }

    /// v2 databases gain nullable failure and retry columns. Older rows stay NULL.
    private func migrateToV3Locked() throws {
        let eventCols = columnNamesLocked("run_events")
        for (name, ddl) in [
            ("failure_code", "TEXT"),
            ("failure_detail", "TEXT"),
            ("retry_dispatch_id", "TEXT"),
            ("retry_of_event_id", "TEXT")
        ] where !eventCols.contains(name) {
            try exec("ALTER TABLE run_events ADD COLUMN \(name) \(ddl);")
        }
        let dispatchCols = columnNamesLocked("todo_dispatches")
        for (name, ddl) in [
            ("parent_event_id", "TEXT"),
            ("failure_code", "TEXT"),
            ("failure_detail", "TEXT"),
            ("execution_started", "INTEGER"),
            ("waiting_reply_offset", "INTEGER"),
            ("todo_identity", "TEXT"),
            ("stop_request_id", "TEXT")
        ] where !dispatchCols.contains(name) {
            try exec("ALTER TABLE todo_dispatches ADD COLUMN \(name) \(ddl);")
        }
        try exec("PRAGMA user_version = \(Self.currentSchemaVersion);")
    }

    // MARK: - Monitored Tasks

    public func upsertTask(_ task: MonitoredTask, preserveNotifyLevel: Bool = true) {
        queue.sync {
            let sql: String
            if preserveNotifyLevel {
                sql = """
                INSERT INTO monitored_tasks (
                  task_key, source, native_id, display_name, schedule_expr, source_status,
                  notify_level, config_path, last_run_at, last_run_status, next_due_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(task_key) DO UPDATE SET
                  display_name = excluded.display_name,
                  schedule_expr = excluded.schedule_expr,
                  source_status = excluded.source_status,
                  config_path = excluded.config_path,
                  last_run_at = COALESCE(excluded.last_run_at, monitored_tasks.last_run_at),
                  last_run_status = CASE WHEN excluded.last_run_status != 'unknown' THEN excluded.last_run_status ELSE monitored_tasks.last_run_status END,
                  next_due_at = COALESCE(excluded.next_due_at, monitored_tasks.next_due_at),
                  updated_at = excluded.updated_at;
                """
            } else {
                sql = """
                INSERT OR REPLACE INTO monitored_tasks (
                  task_key, source, native_id, display_name, schedule_expr, source_status,
                  notify_level, config_path, last_run_at, last_run_status, next_due_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, task.taskKey)
            bindText(stmt, 2, task.source.rawValue)
            bindText(stmt, 3, task.nativeId)
            bindText(stmt, 4, task.displayName)
            bindText(stmt, 5, task.scheduleExpr)
            bindText(stmt, 6, task.sourceStatus)
            bindText(stmt, 7, task.notifyLevel.rawValue)
            bindText(stmt, 8, task.configPath)
            if let lr = task.lastRunAt { sqlite3_bind_int64(stmt, 9, lr) } else { sqlite3_bind_null(stmt, 9) }
            bindText(stmt, 10, task.lastRunStatus.rawValue)
            if let nd = task.nextDueAt { sqlite3_bind_int64(stmt, 11, nd) } else { sqlite3_bind_null(stmt, 11) }
            sqlite3_bind_int64(stmt, 12, task.updatedAt)
            sqlite3_step(stmt)
        }
    }

    public func updateTaskNotifyLevel(taskKey: String, level: NotifyLevel) {
        queue.sync {
            let sql = "UPDATE monitored_tasks SET notify_level = ?, updated_at = ? WHERE task_key = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, level.rawValue)
            sqlite3_bind_int64(stmt, 2, Int64(Date().timeIntervalSince1970))
            bindText(stmt, 3, taskKey)
            sqlite3_step(stmt)
        }
    }

    public func listTasks() -> [MonitoredTask] {
        queue.sync {
            let sql = """
            SELECT task_key, source, native_id, display_name, schedule_expr, source_status,
                   notify_level, config_path, last_run_at, last_run_status, next_due_at, updated_at
            FROM monitored_tasks
            WHERE source_status != 'removed'
            ORDER BY CASE source_status WHEN 'active' THEN 0 ELSE 1 END,
                     CASE notify_level WHEN 'priority' THEN 0 WHEN 'normal' THEN 1 ELSE 2 END,
                     display_name ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [MonitoredTask] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(MonitoredTask(
                    taskKey: colText(stmt, 0),
                    source: TaskSource(rawValue: colText(stmt, 1)) ?? .custom,
                    nativeId: colText(stmt, 2),
                    displayName: colText(stmt, 3),
                    scheduleExpr: colText(stmt, 4),
                    sourceStatus: colText(stmt, 5),
                    notifyLevel: NotifyLevel(rawValue: colText(stmt, 6)) ?? .normal,
                    configPath: colText(stmt, 7),
                    lastRunAt: sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 8),
                    lastRunStatus: RunStatus(rawValue: colText(stmt, 9)) ?? .unknown,
                    nextDueAt: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 10),
                    updatedAt: sqlite3_column_int64(stmt, 11)
                ))
            }
            return out
        }
    }

    public func markRemovedExcept(source: TaskSource, activeKeys: Set<String>) {
        queue.sync {
            let existing = fetchKeys(source: source)
            let now = Int64(Date().timeIntervalSince1970)
            for key in existing where !activeKeys.contains(key) {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "UPDATE monitored_tasks SET source_status = 'removed', updated_at = ? WHERE task_key = ?;", -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_int64(stmt, 1, now)
                    bindText(stmt, 2, key)
                    sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }
            }
        }
    }

    private func fetchKeys(source: TaskSource) -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT task_key FROM monitored_tasks WHERE source = ?;", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, source.rawValue)
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(colText(stmt, 0)) }
        return out
    }

    // MARK: - Run Events (Idempotent + Rolling Retention)

    public func persistEvent(_ ev: RunEvent) -> EventInsertResult {
        var external = ev
        external.failureCode = ev.status == .error ? LocalFailureCode.sourceOmitted.rawValue : nil
        external.failureDetail = nil
        external.retryDispatchId = nil
        external.retryOfEventId = nil
        return queue.sync {
            switch writeEventLocked(external) {
            case .some(true): return .inserted
            case .some(false): return .duplicate
            case .none: return .failed
            }
        }
    }

    /// An existing event ID produces no duplicate notification.
    @discardableResult
    public func insertEventIfNew(_ ev: RunEvent) -> Bool {
        persistEvent(ev) == .inserted
    }

    private func writeEventLocked(_ ev: RunEvent, replacingUnconfirmed: Bool = false) -> Bool? {
        let conflict = replacingUnconfirmed ? """
            DO UPDATE SET status = excluded.status, summary = excluded.summary,
                artifact_path = excluded.artifact_path, log_path = excluded.log_path,
                occurred_at = excluded.occurred_at, failure_code = excluded.failure_code,
                failure_detail = excluded.failure_detail
            WHERE run_events.task_key = excluded.task_key AND run_events.source = excluded.source
                AND \(Self.unconfirmedHistoryPredicate)
            """ : "DO NOTHING"
        let sql = """
        INSERT INTO run_events (
          event_id, task_key, task_name, source, status, summary,
          artifact_path, log_path, is_read, push_status, push_error, occurred_at, created_at,
          failure_code, failure_detail, retry_dispatch_id, retry_of_event_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(event_id) \(conflict);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, ev.eventId)
        bindText(stmt, 2, ev.taskKey)
        bindText(stmt, 3, ev.taskName)
        bindText(stmt, 4, ev.source.rawValue)
        bindText(stmt, 5, ev.status.rawValue)
        bindText(stmt, 6, ev.summary)
        bindText(stmt, 7, ev.artifactPath)
        bindText(stmt, 8, ev.logPath)
        sqlite3_bind_int(stmt, 9, ev.isRead ? 1 : 0)
        bindText(stmt, 10, ev.pushStatus)
        bindText(stmt, 11, ev.pushError)
        sqlite3_bind_int64(stmt, 12, ev.occurredAt)
        sqlite3_bind_int64(stmt, 13, ev.createdAt)
        bindTextOrNull(stmt, 14, ev.failureCode)
        bindTextOrNull(stmt, 15, failureDetail(for: ev.failureCode))
        bindTextOrNull(stmt, 16, ev.retryDispatchId)
        bindTextOrNull(stmt, 17, ev.retryOfEventId)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return nil }
        let changed = sqlite3_changes(db) > 0
        if changed { pruneEventsLocked(now: ev.createdAt) }
        return changed
    }

    private static let legacyUnconfirmedSQL = RetryRules.legacyUnconfirmedSummaries
        .map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ", ")

    private static let unconfirmedHistoryPredicate = """
    event_id GLOB 'dispatch:*' AND status IN ('error', 'attention')
      AND (failure_code = 'pending_confirmation'
        OR (failure_code IS NULL AND summary IN (\(SQLiteStore.legacyUnconfirmedSQL))))
    """

    /// Pending-confirmation rows and in-flight retry links survive both history limits.
    private static let protectedHistory = """
    (
      COALESCE((\(SQLiteStore.unconfirmedHistoryPredicate)), 0)
      OR (status = 'error' AND failure_code IS NULL AND source = 'antigravity' AND EXISTS (
        SELECT 1 FROM todo_dispatches d WHERE 'dispatch:' || d.dispatch_id = run_events.event_id
          AND d.agent = 'antigravity' AND d.status = 'failed' AND d.failure_code IS NULL
      ))
      OR (
        retry_dispatch_id IS NOT NULL AND EXISTS (
          SELECT 1 FROM todo_dispatches d
          WHERE d.dispatch_id = run_events.retry_dispatch_id
            AND d.status IN ('running', 'stopping', 'needs_attention')
        )
      )
      OR status IN ('running', 'attention') AND event_id GLOB 'dispatch:*' AND EXISTS (
        SELECT 1 FROM todo_dispatches d WHERE 'dispatch:' || d.dispatch_id = run_events.event_id
          AND d.status IN ('running', 'stopping', 'needs_attention')
      )
    )
    """

    private func pruneEventsLocked(now: Int64) {
        let pending = Self.protectedHistory
        let sql = """
        DELETE FROM run_events
        WHERE NOT (\(pending))
          AND (occurred_at < ?1 OR event_id NOT IN (
            SELECT event_id FROM run_events
            WHERE NOT (\(pending)) AND occurred_at >= ?1
            ORDER BY occurred_at DESC, event_id DESC LIMIT 500
          ));
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, now - 30 * 86400)
        sqlite3_step(stmt)
    }

    public func listUnconfirmedAntigravityHistory() -> [RunEvent] {
        queue.sync {
            let sql = """
            SELECT \(Self.eventColumns)
            FROM run_events
            WHERE source = 'antigravity' AND \(Self.unconfirmedHistoryPredicate);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            return readEventRows(stmt)
        }
    }

    public func repairUnconfirmedAntigravityHistory(_ event: RunEvent) -> Bool {
        guard event.source == .antigravity, event.eventId.hasPrefix("dispatch:") else { return false }
        return queue.sync {
            // An old run may no longer occupy the task's latest-dispatch row.
            guard let prior = eventLocked(event.eventId), RetryRules.isUnconfirmed(prior) else { return false }
            return writeEventLocked(event, replacingUnconfirmed: true) == true
        }
    }

    public func updateEventPush(eventId: String, status: String, error: String) {
        queue.sync {
            let sql = "UPDATE run_events SET push_status = ?, push_error = ? WHERE event_id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, status)
            bindText(stmt, 2, error)
            bindText(stmt, 3, eventId)
            sqlite3_step(stmt)
        }
    }

    public func markEventRead(eventId: String) {
        queue.sync {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE run_events SET is_read = 1 WHERE event_id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, eventId)
            sqlite3_step(stmt)
        }
    }

    public func markAllEventsRead() {
        queue.sync {
            try? exec("UPDATE run_events SET is_read = 1 WHERE is_read = 0;")
        }
    }

    public func listUnreadAlertEvents() -> [RunEvent] {
        queue.sync {
            let sql = """
            SELECT \(Self.eventColumns)
            FROM run_events
            WHERE is_read = 0 AND status IN ('error', 'missed', 'attention')
            ORDER BY CASE status WHEN 'missed' THEN 0 WHEN 'error' THEN 1 ELSE 2 END, occurred_at DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            return readEventRows(stmt)
        }
    }

    public func listEvents(limit: Int = 60) -> [RunEvent] {
        queue.sync {
            let sql = """
            SELECT \(Self.eventColumns)
            FROM run_events ORDER BY occurred_at DESC LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))
            return readEventRows(stmt)
        }
    }

    public func listRecentWeekEvents(taskKey: String, now: Int64 = Int64(Date().timeIntervalSince1970)) -> [RunEvent] {
        queue.sync {
            let cutoff = now - 7 * 86400
            let sql = """
            SELECT \(Self.eventColumns)
            FROM run_events
            WHERE task_key = ? AND occurred_at >= ?
            ORDER BY occurred_at DESC LIMIT 30;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, taskKey)
            sqlite3_bind_int64(stmt, 2, cutoff)
            return readEventRows(stmt)
        }
    }

    public func listAllRecentWeekEvents(now: Int64 = Int64(Date().timeIntervalSince1970)) -> [RunEvent] {
        queue.sync {
            let cutoff = now - 7 * 86400
            let sql = """
            SELECT \(Self.eventColumns)
            FROM run_events
            WHERE occurred_at >= ?
            ORDER BY occurred_at DESC LIMIT 400;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, cutoff)
            return readEventRows(stmt)
        }
    }

    private func readEventRows(_ stmt: OpaquePointer?) -> [RunEvent] {
        var out: [RunEvent] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(RunEvent(
                eventId: colText(stmt, 0),
                taskKey: colText(stmt, 1),
                taskName: colText(stmt, 2),
                source: TaskSource(rawValue: colText(stmt, 3)) ?? .custom,
                status: RunStatus(rawValue: colText(stmt, 4)) ?? .unknown,
                summary: colText(stmt, 5),
                artifactPath: colText(stmt, 6),
                logPath: colText(stmt, 7),
                isRead: sqlite3_column_int(stmt, 8) != 0,
                pushStatus: colText(stmt, 9),
                pushError: colText(stmt, 10),
                occurredAt: sqlite3_column_int64(stmt, 11),
                createdAt: sqlite3_column_int64(stmt, 12),
                failureCode: colTextOrNil(stmt, 13),
                failureDetail: colTextOrNil(stmt, 14),
                retryDispatchId: colTextOrNil(stmt, 15),
                retryOfEventId: colTextOrNil(stmt, 16)
            ))
        }
        return out
    }

    public func unreadCounts() -> [RunStatus: Int] {
        queue.sync {
            let sql = "SELECT status, COUNT(*) FROM run_events WHERE is_read = 0 GROUP BY status;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
            defer { sqlite3_finalize(stmt) }
            var out: [RunStatus: Int] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let st = RunStatus(rawValue: colText(stmt, 0)) {
                    out[st] = Int(sqlite3_column_int(stmt, 1))
                }
            }
            return out
        }
    }

    // MARK: - Settings & Audit Logs

    @discardableResult
    public func setSetting(_ key: String, value: String) -> Bool {
        queue.sync { setSettingLocked(key, value: value) }
    }

    private func setSettingLocked(_ key: String, value: String) -> Bool {
        execUpdate("INSERT OR REPLACE INTO app_settings (key, value, updated_at) VALUES (?, ?, ?);") { stmt in
            bindText(stmt, 1, key)
            bindText(stmt, 2, value)
            sqlite3_bind_int64(stmt, 3, Int64(Date().timeIntervalSince1970))
        }
    }

    public func getAllSettings() -> [String: String] {
        queue.sync {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT key, value FROM app_settings;", -1, &stmt, nil) == SQLITE_OK else { return [:] }
            defer { sqlite3_finalize(stmt) }
            var out: [String: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                out[colText(stmt, 0)] = colText(stmt, 1)
            }
            return out
        }
    }

    public func loadConfig() -> AppConfig {
        let m = getAllSettings()
        return AppConfig(
            vaultPath: m["vault_path"] ?? "",
            onboardingDone: m["onboarding_done"] == "1",
            screenMode: m["screen_mode"] ?? "all",
            dndEnabled: m["dnd_enabled"] == "1",
            dndStart: m["dnd_start"] ?? "22:00",
            dndEnd: m["dnd_end"] ?? "08:30",
            focusMode: m["focus_mode"] == "1",
            webhookEnabled: m["webhook_enabled"] == "1",
            webhookKind: WebhookKind(rawValue: m["webhook_kind"] ?? "") ?? .feishu,
            languageMode: LanguageMode(rawValue: m["language_mode"] ?? "") ?? .auto,
            detectedIPCountry: m["detected_ip_country"] ?? "",
            todoAutoCompleteEnabled: m["todo_auto_complete_enabled"] != "0",
            todoAutoCompleteDays: m["todo_auto_complete_days"].flatMap(Int.init).map(TodoStalePolicy.clampDays) ?? TodoStalePolicy.defaultDays
        )
    }

    /// Resolve the committed credential. Old configurations still select the original account.
    public func loadWebhookURL(from secrets: SecretStoreProtocol) -> String? {
        queue.sync {
            guard let account = webhookSettingsLocked()?.account else { return nil }
            return secrets.loadSecret(account: account)
        }
    }

    /// One SQL snapshot selects all three values used to send a notification.
    func loadWebhookTarget(from secrets: SecretStoreProtocol) -> (enabled: Bool, kind: WebhookKind, url: String?)? {
        queue.sync {
            guard let settings = webhookSettingsLocked() else { return nil }
            let url = settings.enabled ? settings.account.flatMap { secrets.loadSecret(account: $0) } : nil
            return (settings.enabled, settings.kind, url)
        }
    }

    private func webhookSettingsLocked() -> (enabled: Bool, kind: WebhookKind, account: String?)? {
        var statement: OpaquePointer?
        let sql = """
            SELECT (SELECT value FROM app_settings WHERE key = 'webhook_enabled'),
                   (SELECT value FROM app_settings WHERE key = 'webhook_kind'),
                   (SELECT value FROM app_settings WHERE key = ?);
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        bindText(statement, 1, Self.webhookCredentialKey)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        let enabled = colText(statement, 0) == "1"
        let kind = WebhookKind(rawValue: colText(statement, 1)) ?? .feishu
        let account = sqlite3_column_type(statement, 2) == SQLITE_NULL
            ? SecretAccount.webhookURL
            : UUID(uuidString: colText(statement, 2)).map { SecretAccount.webhookURL(for: $0) }
        return (enabled, kind, account)
    }

    @discardableResult
    public func saveConfig(_ cfg: AppConfig) -> Bool {
        queue.sync { (try? saveConfigLocked(cfg)) ?? false }
    }

    /// Publish the staged Keychain item together with the settings. Until commit, readers select the old item.
    public func saveConfig(_ cfg: AppConfig, webhookURL: String, secrets: SecretStoreProtocol) throws -> Bool {
        try queue.sync { try saveConfigLocked(cfg, credential: (webhookURL, secrets)) }
    }

    private func saveConfigLocked(
        _ cfg: AppConfig, credential: (url: String, secrets: SecretStoreProtocol)? = nil
    ) throws -> Bool {
        guard (TodoStalePolicy.minDays...TodoStalePolicy.maxDays).contains(cfg.todoAutoCompleteDays) else {
            return false
        }
        let values = [
            ("vault_path", cfg.vaultPath),
            ("onboarding_done", cfg.onboardingDone ? "1" : "0"),
            ("screen_mode", cfg.screenMode),
            ("dnd_enabled", cfg.dndEnabled ? "1" : "0"),
            ("dnd_start", cfg.dndStart),
            ("dnd_end", cfg.dndEnd),
            ("focus_mode", cfg.focusMode ? "1" : "0"),
            ("webhook_enabled", cfg.webhookEnabled ? "1" : "0"),
            ("webhook_kind", cfg.webhookKind.rawValue),
            ("language_mode", cfg.languageMode.rawValue),
            ("detected_ip_country", cfg.detectedIPCountry),
            ("todo_auto_complete_enabled", cfg.todoAutoCompleteEnabled ? "1" : "0"),
            ("todo_auto_complete_days", String(cfg.todoAutoCompleteDays))
        ]
        do { try exec("BEGIN IMMEDIATE;") } catch { return false }
        var committed = false
        var stagedAccount: String?
        var previousAccount: String?
        defer {
            if !committed {
                try? exec("ROLLBACK;")
                if let stagedAccount { credential?.secrets.deleteSecret(account: stagedAccount) }
            } else if let previousAccount, previousAccount != SecretAccount.webhookURL {
                credential?.secrets.deleteSecret(account: previousAccount)
            }
        }
        guard values.allSatisfy({ setSettingLocked($0.0, value: $0.1) }) else { return false }
        if let credential {
            previousAccount = webhookSettingsLocked()?.account
            let id = UUID()
            let account = SecretAccount.webhookURL(for: id)
            guard setSettingLocked(Self.webhookCredentialKey, value: id.uuidString) else { return false }
            stagedAccount = account
            try credential.secrets.saveSecret(credential.url, account: account)
        }
        do {
            try exec("COMMIT;")
            committed = true
            return true
        } catch {
            // A failed commit can be ambiguous after I/O errors. Never delete a selected item.
            try? exec("ROLLBACK;")
            if let account = webhookSettingsLocked()?.account, account != stagedAccount {
                return false
            }
            stagedAccount = nil
            return false
        }
    }

    public func appendAudit(action: String, target: String, result: String, detail: String) {
        queue.sync {
            let now = Int64(Date().timeIntervalSince1970)
            let sql = "INSERT INTO audit_logs (action, target, result, detail, created_at) VALUES (?, ?, ?, ?, ?);"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, action)
            bindText(stmt, 2, target)
            bindText(stmt, 3, result)
            bindText(stmt, 4, String(detail.prefix(500)))
            sqlite3_bind_int64(stmt, 5, now)
            sqlite3_step(stmt)
            try? exec("DELETE FROM audit_logs WHERE created_at < \(now - 30 * 86400);")
        }
    }

    public func listAuditCount() -> Int {
        queue.sync {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM audit_logs;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
        }
    }

    // MARK: - Todo Dispatches

    public func upsertTodoDispatch(_ rec: TodoDispatchRecord) {
        queue.sync { _ = upsertTodoDispatchLocked(rec) }
    }

    private func upsertTodoDispatchLocked(_ rec: TodoDispatchRecord) -> Bool {
        let sql = """
        INSERT OR REPLACE INTO todo_dispatches (
          todo_key, dispatch_id, project, todo_text, agent, session_id, cwd,
          transcript_path, log_path, status, summary, dispatched_at, updated_at,
          last_transcript_mtime, pid, parent_event_id, failure_code, failure_detail, execution_started, waiting_reply_offset, todo_identity, stop_request_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindDispatch(stmt, rec)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        try? exec("""
            DELETE FROM todo_dispatches WHERE updated_at < \(rec.updatedAt - 30 * 86400)
              AND status IN ('completed', 'failed', 'stopped')
              AND (failure_code IS NOT NULL OR (agent != 'antigravity' AND summary NOT IN (\(Self.legacyUnconfirmedSQL))));
            """)
        return true
    }

    /// Keep state and a pending or final history entry together, keyed by the native dispatch.
    public func saveAntigravityDispatchAndHistory(_ rec: TodoDispatchRecord, event: RunEvent) -> Bool {
        guard rec.agent == "antigravity", event.source == .antigravity,
              event.eventId == "dispatch:\(rec.dispatchId)",
              event.taskKey == rec.todoKey || event.taskKey == "dispatch:\(rec.todoKey)" else { return false }
        return queue.sync {
            do {
                try exec("BEGIN IMMEDIATE;")
            } catch {
                return false
            }
            var committed = false
            defer { if !committed { try? exec("ROLLBACK;") } }
            var stmt: OpaquePointer?
            let sql = "SELECT 1 FROM todo_dispatches WHERE todo_key = ? AND dispatch_id = ?;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            bindText(stmt, 1, rec.todoKey)
            bindText(stmt, 2, rec.dispatchId)
            let current = sqlite3_step(stmt) == SQLITE_ROW
            sqlite3_finalize(stmt)
            guard current, upsertTodoDispatchLocked(rec), writeEventLocked(event, replacingUnconfirmed: true) != nil else {
                return false
            }
            do {
                try exec("COMMIT;")
                committed = true
                return true
            } catch {
                return false
            }
        }
    }

    public func listTodoDispatches() -> [TodoDispatchRecord] {
        listTodoDispatchesChecked() ?? []
    }

    /// A failed read cannot establish that no todos are running.
    public func listTodoDispatchesChecked() -> [TodoDispatchRecord]? {
        queue.sync {
            let sql = """
            SELECT \(Self.dispatchColumns)
            FROM todo_dispatches
            ORDER BY updated_at DESC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            var out: [TodoDispatchRecord] = []
            var step = sqlite3_step(stmt)
            while step == SQLITE_ROW {
                out.append(readDispatchRow(stmt))
                step = sqlite3_step(stmt)
            }
            return step == SQLITE_DONE ? out : nil
        }
    }

    public func getTodoDispatch(todoKey: String) -> TodoDispatchRecord? {
        queue.sync {
            let sql = """
            SELECT \(Self.dispatchColumns)
            FROM todo_dispatches WHERE todo_key = ? LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, todoKey)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return readDispatchRow(stmt)
        }
    }

    public func deleteTodoDispatch(todoKey: String) {
        queue.sync {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM todo_dispatches WHERE todo_key = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, todoKey)
            sqlite3_step(stmt)
        }
    }

    private func readDispatchRow(_ stmt: OpaquePointer?) -> TodoDispatchRecord {
        TodoDispatchRecord(
            todoKey: colText(stmt, 0),
            dispatchId: colText(stmt, 1),
            project: colText(stmt, 2),
            todoText: colText(stmt, 3),
            agent: colText(stmt, 4),
            sessionId: colText(stmt, 5),
            cwd: colText(stmt, 6),
            transcriptPath: colText(stmt, 7),
            logPath: colText(stmt, 8),
            status: TodoDispatchStatus(rawValue: colText(stmt, 9)) ?? .failed,
            summary: colText(stmt, 10),
            dispatchedAt: sqlite3_column_int64(stmt, 11),
            updatedAt: sqlite3_column_int64(stmt, 12),
            lastTranscriptMtime: sqlite3_column_int64(stmt, 13),
            pid: sqlite3_column_int(stmt, 14),
            parentEventId: colText(stmt, 15),
            failureCode: colText(stmt, 16),
            failureDetail: colText(stmt, 17),
            executionStarted: sqlite3_column_int(stmt, 18) != 0,
            waitingReplyOffset: sqlite3_column_type(stmt, 19) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 19),
            todoIdentity: colText(stmt, 20),
            stopRequestId: colText(stmt, 21)
        )
    }

    private func bindDispatch(_ stmt: OpaquePointer?, _ rec: TodoDispatchRecord) {
        bindText(stmt, 1, rec.todoKey)
        bindText(stmt, 2, rec.dispatchId)
        bindText(stmt, 3, rec.project)
        bindText(stmt, 4, String(rec.todoText.prefix(500)))
        bindText(stmt, 5, rec.agent)
        bindText(stmt, 6, rec.sessionId)
        bindText(stmt, 7, rec.cwd)
        bindText(stmt, 8, rec.transcriptPath)
        bindText(stmt, 9, rec.logPath)
        bindText(stmt, 10, rec.status.rawValue)
        bindText(stmt, 11, String(rec.summary.prefix(500)))
        sqlite3_bind_int64(stmt, 12, rec.dispatchedAt)
        sqlite3_bind_int64(stmt, 13, rec.updatedAt)
        sqlite3_bind_int64(stmt, 14, rec.lastTranscriptMtime)
        sqlite3_bind_int(stmt, 15, rec.pid)
        bindTextOrNull(stmt, 16, rec.parentEventId.isEmpty ? nil : rec.parentEventId)
        bindTextOrNull(stmt, 17, rec.failureCode.isEmpty ? nil : rec.failureCode)
        bindTextOrNull(stmt, 18, failureDetail(for: rec.failureCode))
        sqlite3_bind_int(stmt, 19, rec.executionStarted ? 1 : 0)
        if let offset = rec.waitingReplyOffset { sqlite3_bind_int64(stmt, 20, offset) }
        else { sqlite3_bind_null(stmt, 20) }
        bindTextOrNull(stmt, 21, rec.todoIdentity.isEmpty ? nil : rec.todoIdentity)
        bindTextOrNull(stmt, 22, rec.stopRequestId.isEmpty ? nil : rec.stopRequestId)
    }

    // MARK: - Claim, finish, and recovery

    public func event(eventId: String) -> RunEvent? {
        queue.sync { eventLocked(eventId) }
    }

    /// Atomically claim a local run. A busy database or a failed write leaves zero new dispatches.
    public func admitLocalRun(_ request: LocalAdmitRequest) -> LocalAdmitResult {
        queue.sync { admitLocked(request) }
    }

    /// Only recorded local dispatches may offer an event retry.
    public func isLocalDispatchEvent(_ event: RunEvent) -> Bool {
        queue.sync { isLocalDispatchEventLocked(event) }
    }

    private func isLocalDispatchEventLocked(_ event: RunEvent) -> Bool {
        guard let id = RetryRules.dispatchId(for: event),
              event.taskKey.hasPrefix("dispatch:") || RetryRules.supportedSources.contains(event.source),
              event.failureCode != LocalFailureCode.sourceOmitted.rawValue else { return false }
        if let code = event.failureCode.flatMap(LocalFailureCode.init(rawValue:)),
           code != .sourceOmitted { return true }
        guard let dispatch = dispatchByIdLocked(id),
              (TaskSource(rawValue: dispatch.agent) ?? .custom) == event.source else { return false }
        return event.taskKey == dispatch.todoKey || event.taskKey == "dispatch:\(dispatch.todoKey)"
    }

    func rejectRunningPlaceholder(_ request: LocalAdmitRequest) -> Bool {
        var record = request.placeholder
        record.status = .failed
        record.parentEventId = request.parentEventId ?? ""
        record = record.recordingFailure(.rejected)
        let event = RunEvent(
            eventId: "dispatch:\(record.dispatchId)", taskKey: request.taskKey,
            taskName: record.project, source: TaskSource(rawValue: record.agent) ?? .custom,
            status: .error, summary: record.summary, isRead: true, occurredAt: record.updatedAt,
            failureCode: record.failureCode, failureDetail: record.failureDetail,
            retryOfEventId: request.parentEventId
        )
        for _ in 0..<3 {
            switch finishDispatch(record, event: event) {
            case .applied, .historyOnly, .unchanged: return true
            case .failed: continue
            }
        }
        return false
    }

    /// Save receipt/session metadata without reviving a finished or replaced dispatch.
    @discardableResult
    public func updateRunningDispatch(_ record: TodoDispatchRecord, stopRejected: Bool = false, stopRequestId: String? = nil) -> Bool {
        queue.sync {
            execUpdate(
                """
                UPDATE todo_dispatches SET agent = ?, session_id = ?, cwd = ?, transcript_path = ?, log_path = ?,
                  last_transcript_mtime = ?, pid = ?, execution_started = MAX(COALESCE(execution_started, 0), ?),
                  status = CASE WHEN ? THEN 'running' ELSE status END,
                  project = ?, todo_text = ?, stop_request_id = CASE WHEN ? THEN NULL ELSE stop_request_id END
                WHERE todo_key = ? AND dispatch_id = ? AND status IN ('running', 'stopping')
                  AND (? IS NULL OR (status = 'stopping' AND stop_request_id = ?));
                """,
                binds: {
                    bindText($0, 1, record.agent)
                    bindText($0, 2, record.sessionId)
                    bindText($0, 3, record.cwd)
                    bindText($0, 4, record.transcriptPath)
                    bindText($0, 5, record.logPath)
                    sqlite3_bind_int64($0, 6, record.lastTranscriptMtime)
                    sqlite3_bind_int($0, 7, record.pid)
                    sqlite3_bind_int($0, 8, record.executionStarted ? 1 : 0)
                    sqlite3_bind_int($0, 9, stopRejected ? 1 : 0)
                    bindText($0, 10, record.project)
                    bindText($0, 11, String(record.todoText.prefix(500)))
                    sqlite3_bind_int($0, 12, stopRejected ? 1 : 0)
                    bindText($0, 13, record.todoKey)
                    bindText($0, 14, record.dispatchId)
                    bindTextOrNull($0, 15, stopRequestId)
                    bindTextOrNull($0, 16, stopRequestId)
                }
            )
        }
    }

    public func saveWaitingReplyOffset(_ record: TodoDispatchRecord, offset: Int64) -> Bool {
        queue.sync {
            execUpdate(
                "UPDATE todo_dispatches SET waiting_reply_offset = ? WHERE todo_key = ? AND dispatch_id = ? AND status = 'needs_attention' AND waiting_reply_offset IS NULL;",
                binds: {
                    sqlite3_bind_int64($0, 1, offset)
                    bindText($0, 2, record.todoKey)
                    bindText($0, 3, record.dispatchId)
                }
            )
        }
    }

    @discardableResult
    public func markDispatchStopping(
        todoKey: String, dispatchId: String, now: Int64 = Int64(Date().timeIntervalSince1970), stopRequestId: String? = nil
    ) -> Bool {
        queue.sync {
            execUpdate(
                "UPDATE todo_dispatches SET status = 'stopping', updated_at = ?, stop_request_id = ? WHERE todo_key = ? AND dispatch_id = ? AND status = 'running';",
                binds: {
                    sqlite3_bind_int64($0, 1, now)
                    bindTextOrNull($0, 2, stopRequestId)
                    bindText($0, 3, todoKey)
                    bindText($0, 4, dispatchId)
                }
            )
        }
    }

    @discardableResult
    public func revertDispatchStopping(todoKey: String, dispatchId: String) -> Bool {
        queue.sync {
            execUpdate(
                "UPDATE todo_dispatches SET status = 'running', stop_request_id = NULL WHERE todo_key = ? AND dispatch_id = ? AND status = 'stopping';",
                binds: {
                    bindText($0, 1, todoKey)
                    bindText($0, 2, dispatchId)
                }
            )
        }
    }

    /// Restore the current unconfirmed dispatch after the caller verifies its owned running receipt.
    public func restoreUnconfirmedAntigravityRun(
        _ receipt: TodoDispatchRecord, rejectedStopRequestId: String?
    ) -> (record: TodoDispatchRecord, stopRejected: Bool)? {
        guard receipt.agent == "antigravity", receipt.executionStarted else { return nil }
        return queue.sync {
            do { try exec("BEGIN IMMEDIATE;") } catch { return nil }
            var committed = false
            defer { if !committed { try? exec("ROLLBACK;") } }
            guard var current = dispatchForKeyLocked(receipt.todoKey),
                  current.dispatchId == receipt.dispatchId, current.agent == "antigravity",
                  current.status == .needsAttention || current.status == .failed,
                  RetryRules.isUnconfirmed(current) else { return nil }
            let eventId = "dispatch:\(current.dispatchId)"
            let prior = eventLocked(eventId)
            if let prior {
                guard prior.taskKey == current.todoKey || prior.taskKey == "dispatch:\(current.todoKey)",
                      prior.status == .running || RetryRules.isUnconfirmed(prior) else { return nil }
            }

            let stopRejected = !current.stopRequestId.isEmpty && current.stopRequestId == rejectedStopRequestId
            if stopRejected { current.stopRequestId = "" }
            current.status = current.stopRequestId.isEmpty ? .running : .stopping
            current.summary = ""
            current.sessionId = receipt.sessionId
            current.transcriptPath = receipt.transcriptPath
            current.lastTranscriptMtime = receipt.lastTranscriptMtime
            current.updatedAt = max(current.updatedAt, receipt.updatedAt)
            current.executionStarted = true
            current.failureCode = ""
            current.failureDetail = ""
            current.waitingReplyOffset = nil
            guard updateDispatchStateLocked(current) else { return nil }
            if prior != nil {
                guard execUpdate(
                    """
                    UPDATE run_events SET status = 'running', summary = '', artifact_path = ?,
                        failure_code = NULL, failure_detail = NULL
                    WHERE event_id = ?;
                    """,
                    binds: {
                        bindText($0, 1, current.transcriptPath)
                        bindText($0, 2, eventId)
                    }
                ) else { return nil }
            }
            do {
                try exec("COMMIT;")
                committed = true
                return (current, stopRejected)
            } catch {
                return nil
            }
        }
    }

    /// Move one dispatch id to a terminal state and write its history in the same transaction.
    public func finishDispatch(_ record: TodoDispatchRecord, event: RunEvent) -> DispatchFinishResult {
        queue.sync { finishLocked(record, event: event) }
    }

    private func admitLocked(_ request: LocalAdmitRequest) -> LocalAdmitResult {
        var placeholder = request.placeholder
        guard UUID(uuidString: placeholder.dispatchId) != nil, placeholder.status == .running,
              request.taskKey == placeholder.todoKey || request.taskKey == "dispatch:\(placeholder.todoKey)" else {
            return .rejected
        }
        do { try exec("BEGIN IMMEDIATE;") } catch { return .rejected }
        var committed = false
        defer { if !committed { try? exec("ROLLBACK;") } }
        if failNextWrite {
            failNextWrite = false
            return .rejected
        }
        let current = dispatchForKeyLocked(placeholder.todoKey)
        if let current, current.status == .failed, current.failureCode.isEmpty,
           request.hasUnconfirmedReceipt(current) { return .blocked(.pendingConfirmation) }
        var parent: RunEvent?
        if let id = request.parentEventId {
            guard let failed = eventLocked(id), failed.taskKey == request.taskKey,
                  failed.status == .error, isLocalDispatchEventLocked(failed) else {
                return .blocked(.notLocalFailure)
            }
            if let claimed = failed.retryDispatchId {
                if let child = dispatchByIdLocked(claimed), RetryRules.occupiesRunSlot(child) {
                    return .alreadyRunning(dispatchId: claimed)
                }
                return .stale
            }
            if let current, "dispatch:\(current.dispatchId)" != id {
                return .stale
            }
            if RetryRules.isUnconfirmed(failed) {
                return .blocked(.pendingConfirmation)
            }
            if let current, RetryRules.occupiesRunSlot(current) {
                return .alreadyRunning(dispatchId: current.dispatchId)
            }
            if current == nil && newerLocalRoundLocked(than: failed) { return .stale }
            parent = failed
        } else if let current, RetryRules.occupiesRunSlot(current) {
            return .alreadyRunning(dispatchId: current.dispatchId)
        }
        let target = request.validateTarget()
        guard target.available, request.matchesOriginalTarget(current) else { return .blocked(.targetUnavailable) }
        if target.externalBusy { return .blocked(.externalBusy) }
        if let parent {
            if let message = RetryRules.requiresConfirmation(
                event: parent, scheduledExternalRisk: target.scheduledExternalRisk, lang: request.lang
            ), request.confirmedRiskMessage != message { return .needsRiskConfirm(message: message) }
            guard claimParentLocked(eventId: parent.eventId, childDispatchId: placeholder.dispatchId) else {
                return .rejected
            }
            placeholder.parentEventId = parent.eventId
        }
        guard upsertTodoDispatchLocked(placeholder) else { return .rejected }
        let childEvent = RunEvent(
            eventId: "dispatch:\(placeholder.dispatchId)", taskKey: request.taskKey,
            taskName: placeholder.project, source: TaskSource(rawValue: placeholder.agent) ?? .custom,
            status: .running, summary: "", isRead: true, occurredAt: placeholder.updatedAt,
            createdAt: placeholder.updatedAt, retryOfEventId: parent?.eventId
        )
        guard writeEventLocked(childEvent) == true else { return .rejected }
        do {
            try exec("COMMIT;")
            committed = true
            return .admitted(dispatchId: placeholder.dispatchId)
        } catch {
            return .rejected
        }
    }

    private func finishLocked(_ record: TodoDispatchRecord, event: RunEvent) -> DispatchFinishResult {
        guard event.eventId == "dispatch:\(record.dispatchId)",
              event.taskKey == record.todoKey || event.taskKey == "dispatch:\(record.todoKey)",
              record.status != .running, record.status != .stopping else { return .failed }
        do { try exec("BEGIN IMMEDIATE;") } catch { return .failed }
        var committed = false
        defer { if !committed { try? exec("ROLLBACK;") } }
        if failNextWrite {
            failNextWrite = false
            return .failed
        }
        let live = dispatchForKeyLocked(record.todoKey)
        let matches = live?.dispatchId == record.dispatchId
        let prior = eventLocked(event.eventId)
        if let prior {
            guard prior.taskKey == event.taskKey else { return .failed }
            if prior.status != .running && !RetryRules.isUnconfirmed(prior) &&
                !(matches && live?.status == .needsAttention && event.status != .attention) {
                return .unchanged
            }
            if RetryRules.isUnconfirmed(prior) && RetryRules.isUnconfirmed(event) { return .unchanged }
        } else if !matches {
            return .unchanged
        }
        if matches {
            guard let live, RetryRules.occupiesRunSlot(live) else { return .unchanged }
            guard updateDispatchStateLocked(record) else { return .failed }
        }
        guard writeTerminalEventLocked(event, prior: prior) else { return .failed }
        let notify = !RetryRules.isUnconfirmed(event) && event.status != .stopped
            && (prior == nil || prior?.status == .running
                || (prior?.status == .attention && prior.map(RetryRules.isUnconfirmed) == true))
        do {
            try exec("COMMIT;")
            committed = true
            return matches ? .applied(notify: notify) : .historyOnly(notify: notify)
        } catch {
            return .failed
        }
    }

    private func failureDetail(for raw: String?) -> String? {
        guard let code = raw.flatMap(LocalFailureCode.init(rawValue:)), code != .sourceOmitted else { return nil }
        return LocalFailureCatalog.sentence(code, lang: .zhHans)
    }

    private func claimParentLocked(eventId: String, childDispatchId: String) -> Bool {
        execUpdate(
            """
            UPDATE run_events SET retry_dispatch_id = ?
            WHERE event_id = ? AND retry_dispatch_id IS NULL AND status = 'error';
            """,
            binds: {
                bindText($0, 1, childDispatchId)
                bindText($0, 2, eventId)
            }
        )
    }

    private func updateDispatchStateLocked(_ record: TodoDispatchRecord) -> Bool {
        execUpdate(
            """
            UPDATE todo_dispatches SET
              status = ?, summary = ?, session_id = ?, cwd = ?, transcript_path = ?, log_path = ?,
              updated_at = ?, last_transcript_mtime = ?, pid = ?,
              failure_code = ?, failure_detail = ?, execution_started = MAX(COALESCE(execution_started, 0), ?),
              agent = ?, project = ?, todo_text = ?, waiting_reply_offset = ?,
              stop_request_id = CASE WHEN ? THEN stop_request_id ELSE ? END
            WHERE todo_key = ? AND dispatch_id = ?
              AND (status IN ('running', 'stopping', 'needs_attention') OR (
                status = 'failed' AND (failure_code = 'pending_confirmation'
                  OR (failure_code IS NULL AND summary IN (\(Self.legacyUnconfirmedSQL))))
              ));
            """,
            binds: {
                bindText($0, 1, record.status.rawValue)
                bindText($0, 2, String(record.summary.prefix(500)))
                bindText($0, 3, record.sessionId)
                bindText($0, 4, record.cwd)
                bindText($0, 5, record.transcriptPath)
                bindText($0, 6, record.logPath)
                sqlite3_bind_int64($0, 7, record.updatedAt)
                sqlite3_bind_int64($0, 8, record.lastTranscriptMtime)
                sqlite3_bind_int($0, 9, record.pid)
                bindTextOrNull($0, 10, record.failureCode.isEmpty ? nil : record.failureCode)
                bindTextOrNull($0, 11, failureDetail(for: record.failureCode))
                sqlite3_bind_int($0, 12, record.executionStarted ? 1 : 0)
                bindText($0, 13, record.agent)
                bindText($0, 14, record.project)
                bindText($0, 15, String(record.todoText.prefix(500)))
                if let offset = record.waitingReplyOffset { sqlite3_bind_int64($0, 16, offset) }
                else { sqlite3_bind_null($0, 16) }
                sqlite3_bind_int($0, 17, RetryRules.isUnconfirmed(record) ? 1 : 0)
                let activeStopId = record.status == .stopping && !record.stopRequestId.isEmpty ? record.stopRequestId : nil
                bindTextOrNull($0, 18, activeStopId)
                bindText($0, 19, record.todoKey)
                bindText($0, 20, record.dispatchId)
            }
        )
    }

    private func writeTerminalEventLocked(_ event: RunEvent, prior: RunEvent?) -> Bool {
        guard let prior else { return writeEventLocked(event) == true }
        return execUpdate(
            """
            UPDATE run_events SET
              status = ?, source = ?, summary = ?, artifact_path = ?, log_path = ?, is_read = ?,
              occurred_at = ?, failure_code = ?, failure_detail = ?
            WHERE event_id = ?;
            """,
            binds: {
                bindText($0, 1, event.status.rawValue)
                bindText($0, 2, event.source.rawValue)
                bindText($0, 3, event.summary)
                bindText($0, 4, event.artifactPath)
                bindText($0, 5, event.logPath)
                sqlite3_bind_int($0, 6, (prior.status == .running ? event.isRead : prior.isRead) ? 1 : 0)
                sqlite3_bind_int64($0, 7, event.occurredAt)
                bindTextOrNull($0, 8, event.failureCode)
                bindTextOrNull($0, 9, failureDetail(for: event.failureCode))
                bindText($0, 10, event.eventId)
            }
        )
    }

    private func newerLocalRoundLocked(than event: RunEvent) -> Bool {
        var stmt: OpaquePointer?
        let sql = """
        SELECT \(Self.eventColumns) FROM run_events
        WHERE task_key = ? AND event_id != ?
          AND (occurred_at > ? OR created_at > ?
            OR (occurred_at = ? AND rowid > (SELECT rowid FROM run_events WHERE event_id = ?)));
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return true }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, event.taskKey)
        bindText(stmt, 2, event.eventId)
        sqlite3_bind_int64(stmt, 3, event.occurredAt)
        sqlite3_bind_int64(stmt, 4, event.createdAt)
        sqlite3_bind_int64(stmt, 5, event.occurredAt)
        bindText(stmt, 6, event.eventId)
        return readEventRows(stmt).contains(where: isLocalDispatchEventLocked)
    }

    private func eventLocked(_ eventId: String) -> RunEvent? {
        var stmt: OpaquePointer?
        let sql = "SELECT \(Self.eventColumns) FROM run_events WHERE event_id = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, eventId)
        return readEventRows(stmt).first
    }

    private func dispatchForKeyLocked(_ todoKey: String) -> TodoDispatchRecord? {
        var stmt: OpaquePointer?
        let sql = "SELECT \(Self.dispatchColumns) FROM todo_dispatches WHERE todo_key = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, todoKey)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readDispatchRow(stmt)
    }

    private func dispatchByIdLocked(_ dispatchId: String) -> TodoDispatchRecord? {
        var stmt: OpaquePointer?
        let sql = "SELECT \(Self.dispatchColumns) FROM todo_dispatches WHERE dispatch_id = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, dispatchId)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readDispatchRow(stmt)
    }

    private func execUpdate(_ sql: String, binds: (OpaquePointer?) -> Void) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        binds(stmt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        return sqlite3_changes(db) > 0
    }

    // MARK: - Helpers

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ val: String) {
        sqlite3_bind_text(stmt, idx, val, -1, SQLITE_TRANSIENT)
    }

    private func bindTextOrNull(_ stmt: OpaquePointer?, _ idx: Int32, _ val: String?) {
        if let val {
            bindText(stmt, idx, val)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func colTextOrNil(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        if sqlite3_column_type(stmt, idx) == SQLITE_NULL { return nil }
        let text = colText(stmt, idx)
        return text.isEmpty ? nil : text
    }

    private func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cstr)
    }
}
