import Foundation
import SQLite3
import XCTest
@testable import TodoNotchCore

final class RetryExecutionTests: XCTestCase {
    private let now = Int64(Date().timeIntervalSince1970)

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func rawDB(_ path: String) throws -> OpaquePointer {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        return try XCTUnwrap(db)
    }

    private func sql(_ db: OpaquePointer, _ statement: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(sqlite3_exec(db, statement, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)), file: file, line: line)
    }

    private func request(
        key: String = "todo-a", parent: RunEvent? = nil, confirmed: Bool = false, timestamp: Int64? = nil,
        available: Bool = true, busy: Bool = false, externalRisk: Bool = false
    ) -> LocalAdmitRequest {
        let time = timestamp ?? now
        let record = TodoDispatchRecord(
            todoKey: key, dispatchId: UUID().uuidString.lowercased(), project: "Sample", todoText: "Current item",
            agent: "codex", sessionId: "", cwd: "", status: .running, dispatchedAt: time, updatedAt: time
        )
        return LocalAdmitRequest(
            placeholder: record, taskKey: parent?.taskKey ?? "dispatch:\(key)", parentEventId: parent?.eventId,
            confirmedRiskMessage: confirmed ? parent.flatMap {
                RetryRules.requiresConfirmation(event: $0, scheduledExternalRisk: externalRisk, lang: .zhHans)
            } : nil
        ) { (available, busy, externalRisk) }
    }

    private func completion(
        _ request: LocalAdmitRequest, status: TodoDispatchStatus, code: LocalFailureCode? = nil,
        time: Int64? = nil
    ) -> (TodoDispatchRecord, RunEvent) {
        var record = request.placeholder
        record.status = status
        record.updatedAt = time ?? record.updatedAt
        record.summary = status == .completed ? "Completed" : "sample"
        if let code { record = record.recordingFailure(code) }
        let historyStatus: RunStatus
        switch record.status {
        case .completed: historyStatus = .success
        case .stopped: historyStatus = .stopped
        case .needsAttention: historyStatus = .attention
        default: historyStatus = .error
        }
        let event = RunEvent(
            eventId: "dispatch:\(record.dispatchId)", taskKey: request.taskKey,
            taskName: record.project, source: .codex, status: historyStatus, summary: record.summary,
            isRead: code == .pendingConfirmation || status == .stopped,
            occurredAt: record.updatedAt, createdAt: record.updatedAt, failureCode: code?.rawValue,
            failureDetail: record.failureDetail, retryOfEventId: request.parentEventId
        )
        return (record, event)
    }

    private func seedFailure(
        _ store: SQLiteStore, key: String = "todo-a", code: LocalFailureCode = .runtimeUnavailable,
        time: Int64? = nil
    ) throws -> RunEvent {
        let claim = request(key: key, timestamp: time)
        XCTAssertEqual(store.admitLocalRun(claim), .admitted(dispatchId: claim.placeholder.dispatchId))
        let (record, event) = completion(claim, status: .failed, code: code)
        XCTAssertEqual(store.finishDispatch(record, event: event), .applied(notify: true))
        return try XCTUnwrap(store.event(eventId: event.eventId))
    }

    func testV2MigrationKeepsLegacyRowsAndSupportsConfirmedRetry() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let db = try rawDB(path)
        let id = UUID().uuidString.lowercased()
        sql(db, """
            CREATE TABLE run_events (
              event_id TEXT PRIMARY KEY, task_key TEXT NOT NULL, task_name TEXT NOT NULL, source TEXT NOT NULL,
              status TEXT NOT NULL, summary TEXT NOT NULL, artifact_path TEXT NOT NULL DEFAULT '',
              log_path TEXT NOT NULL DEFAULT '', is_read INTEGER NOT NULL DEFAULT 0,
              push_status TEXT NOT NULL DEFAULT 'skipped', push_error TEXT NOT NULL DEFAULT '',
              occurred_at INTEGER NOT NULL, created_at INTEGER NOT NULL
            );
            CREATE TABLE todo_dispatches (
              todo_key TEXT PRIMARY KEY, dispatch_id TEXT NOT NULL, project TEXT NOT NULL, todo_text TEXT NOT NULL,
              agent TEXT NOT NULL, session_id TEXT NOT NULL, cwd TEXT NOT NULL,
              transcript_path TEXT NOT NULL DEFAULT '', log_path TEXT NOT NULL DEFAULT '',
              status TEXT NOT NULL, summary TEXT NOT NULL DEFAULT '', dispatched_at INTEGER NOT NULL,
              updated_at INTEGER NOT NULL, last_transcript_mtime INTEGER NOT NULL DEFAULT 0, pid INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO run_events(event_id, task_key, task_name, source, status, summary, occurred_at, created_at)
              VALUES ('dispatch:\(id)', 'dispatch:todo-a', 'Sample', 'codex', 'error', 'old detail', \(now), \(now));
            INSERT INTO todo_dispatches(todo_key, dispatch_id, project, todo_text, agent, session_id, cwd, status, dispatched_at, updated_at)
              VALUES ('todo-a', '\(id)', 'Sample', 'Old content', 'codex', '', '', 'failed', \(now), \(now));
            PRAGMA user_version=2;
            """)
        sqlite3_close(db)
        let store = try SQLiteStore(path: path)
        XCTAssertEqual(store.schemaVersion(), 3)
        let legacy = try XCTUnwrap(store.event(eventId: "dispatch:\(id)"))
        XCTAssertNil(legacy.failureCode)
        XCTAssertNil(legacy.failureDetail)
        XCTAssertNil(legacy.retryDispatchId)
        XCTAssertNil(legacy.retryOfEventId)
        XCTAssertEqual(legacy.summary, "old detail")
        XCTAssertTrue(store.isLocalDispatchEvent(legacy))
        XCTAssertEqual(FailurePresentation.sentence(for: legacy, local: true, lang: .zhHans), LocalFailureCatalog.sentence(.unrecorded, lang: .zhHans))
        guard case .needsRiskConfirm = store.admitLocalRun(request(parent: legacy)) else { return XCTFail("Legacy start is unknown") }
        let retry = request(parent: legacy, confirmed: true)
        XCTAssertEqual(store.admitLocalRun(retry), .admitted(dispatchId: retry.placeholder.dispatchId))
        XCTAssertEqual(try SQLiteStore(path: path).getTodoDispatch(todoKey: "todo-a")?.parentEventId, legacy.eventId)
    }

    func testLegacyUnconfirmedFailureBlocksManualAndRetryAndSurvivesTrim() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let legacy = request(timestamp: now - 31 * 86400)
        var record = legacy.placeholder
        record.status = .failed
        record.summary = "Codex exited without confirming the interruption"
        store.upsertTodoDispatch(record)
        let db = try rawDB(path)
        defer { sqlite3_close(db) }
        sql(db, """
            INSERT INTO run_events(event_id,task_key,task_name,source,status,summary,occurred_at,created_at)
              VALUES ('dispatch:\(record.dispatchId)', 'dispatch:todo-a', 'Sample', 'codex', 'error',
                      'Codex exited without confirming the interruption', \(record.updatedAt), \(record.updatedAt));
            """)
        let event = try XCTUnwrap(store.event(eventId: "dispatch:\(record.dispatchId)"))
        XCTAssertTrue(RetryRules.isUnconfirmed(event))
        XCTAssertEqual(store.admitLocalRun(request(parent: event, confirmed: true)), .blocked(.pendingConfirmation))
        XCTAssertEqual(store.admitLocalRun(request()), .alreadyRunning(dispatchId: record.dispatchId))
        let unrelated = request(key: "unrelated")
        XCTAssertEqual(store.admitLocalRun(unrelated), .admitted(dispatchId: unrelated.placeholder.dispatchId))
        XCTAssertNotNil(store.getTodoDispatch(todoKey: record.todoKey))
        XCTAssertNotNil(store.event(eventId: event.eventId))
        XCTAssertNil(store.event(eventId: event.eventId)?.failureCode)
    }

    func testLegacyAntigravityTimeoutAcceptsOnlyItsOwnLateReceipt() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let id = UUID().uuidString.lowercased()
        let task = "antigravity:job"
        let legacy = TodoDispatchRecord(
            todoKey: task, dispatchId: id, project: "Sample", todoText: "Sample",
            agent: "antigravity", sessionId: "", cwd: "", status: .failed,
            summary: "Timed out waiting for conversation to become idle", dispatchedAt: now, updatedAt: now
        )
        store.upsertTodoDispatch(legacy)
        let db = try rawDB(path)
        sql(db, """
            INSERT INTO run_events(event_id,task_key,task_name,source,status,summary,push_status,is_read,occurred_at,created_at)
              VALUES ('dispatch:\(id)', '\(task)', 'Sample', 'antigravity', 'error',
                      'Timed out waiting for conversation to become idle', 'failed', 1, \(now), \(now));
            """)
        sqlite3_close(db)
        XCTAssertEqual(store.listUnconfirmedAntigravityHistory().map(\.eventId), ["dispatch:\(id)"])
        var recovered = legacy
        recovered.status = .completed
        recovered.summary = "Completed"
        let late = RunEvent(
            eventId: "dispatch:\(id)", taskKey: task, taskName: "Sample", source: .antigravity, status: .success, summary: "Completed"
        )
        XCTAssertEqual(store.finishDispatch(recovered, event: late), .applied(notify: false))
        XCTAssertEqual(store.finishDispatch(recovered, event: late), .unchanged)
        XCTAssertTrue(store.listUnconfirmedAntigravityHistory().isEmpty)
        XCTAssertEqual(store.event(eventId: late.eventId)?.pushStatus, "failed")
        XCTAssertEqual(store.event(eventId: late.eventId)?.isRead, true)
        XCTAssertEqual(store.getTodoDispatch(todoKey: task)?.status, .completed)
    }

    func testFailureUsesWhitelistInsteadOfLongSensitiveSummary() throws {
        let store = try SQLiteStore(path: ":memory:")
        let claim = request()
        XCTAssertEqual(store.admitLocalRun(claim), .admitted(dispatchId: claim.placeholder.dispatchId))
        let (record, normal) = completion(claim, status: .failed, code: .executionError)
        let raw = "private-password abc123 /Users/example/private --prompt " + String(repeating: "敏感", count: 400)
        let event = RunEvent(
            eventId: normal.eventId, taskKey: normal.taskKey, taskName: normal.taskName, source: normal.source,
            status: .error, summary: record.summary, occurredAt: now, createdAt: now,
            failureCode: record.failureCode, failureDetail: raw
        )
        var tampered = record
        tampered.failureDetail = raw
        XCTAssertTrue(record.executionStarted)
        XCTAssertEqual(store.finishDispatch(tampered, event: event), .applied(notify: true))
        let stored = try XCTUnwrap(store.event(eventId: event.eventId))
        let phrase = try XCTUnwrap(stored.failureDetail)
        XCTAssertEqual(phrase, LocalFailureCatalog.sentence(.executionError, lang: .zhHans))
        XCTAssertLessThanOrEqual(phrase.count, 240)
        XCTAssertEqual(store.getTodoDispatch(todoKey: record.todoKey)?.failureDetail, phrase)
        XCTAssertFalse(phrase.contains("abc123"))
        XCTAssertFalse(phrase.contains("/Users"))
    }

    func testSameParentAcrossConnectionsAndEntrypointsLaunchesOnce() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let stores = try (0..<5).map { _ in try SQLiteStore(path: path) }
        let parent = try seedFailure(stores[0])
        DispatchQueue.concurrentPerform(iterations: stores.count) { index in
            let contender = LocalAdmitRequest(
                placeholder: TodoDispatchRecord(
                    todoKey: "todo-a", dispatchId: UUID().uuidString.lowercased(), project: "Sample", todoText: "Current item",
                    agent: "codex", sessionId: "", cwd: "", status: .running, dispatchedAt: parent.createdAt,
                    updatedAt: parent.createdAt
                ),
                taskKey: parent.taskKey, parentEventId: parent.eventId
            ) { (true, false, false) }
            let outcome = LocalRunCoordinator.begin(store: stores[index], request: contender) {
                // A committed claim is visible from a separate connection before dispatch.
                XCTAssertEqual(stores[(index + 1) % stores.count].event(eventId: parent.eventId)?.retryDispatchId, contender.placeholder.dispatchId)
                XCTAssertEqual(stores[index].appendOneLaunchForTest(), 1)
                return true
            }
            if case .alreadyRunning(let id) = outcome {
                XCTAssertEqual(id, stores[index].event(eventId: parent.eventId)?.retryDispatchId)
            } else {
                XCTAssertEqual(outcome, .admitted(dispatchId: contender.placeholder.dispatchId))
            }
        }
        let child = try XCTUnwrap(stores[0].event(eventId: parent.eventId)?.retryDispatchId)
        XCTAssertEqual(stores[0].listEvents().filter { $0.retryOfEventId == parent.eventId }.map(\.eventId), ["dispatch:\(child)"])
        XCTAssertEqual(stores[0].listAuditCount(), 1)
        let manual = request()
        XCTAssertEqual(LocalRunCoordinator.begin(store: stores[1], request: manual) {
            XCTFail("Manual and batch entry must share the slot"); return true
        }, .alreadyRunning(dispatchId: child))
    }

    func testDifferentParentsOfSameTaskAreStaleButOtherTasksAreIndependent() throws {
        let store = try SQLiteStore(path: ":memory:")
        let older = try seedFailure(store, time: now)
        // Both events have the same second. Dispatch identity determines which run is newer.
        let latest = try seedFailure(store, time: now)
        let independent = try seedFailure(store, key: "todo-b", time: now)
        let second = request(parent: latest)
        let other = request(key: "todo-b", parent: independent)
        let candidates: [(LocalAdmitRequest, LocalAdmitResult)] = [
            (request(parent: older), .stale),
            (second, .admitted(dispatchId: second.placeholder.dispatchId)),
            (other, .admitted(dispatchId: other.placeholder.dispatchId))
        ]
        // Each request value is built on the queue entering SQLite, as the application does.
        let staleKey = older.eventId
        let records = candidates.map { ($0.0.placeholder, $0.0.taskKey, $0.0.parentEventId, $0.1) }
        DispatchQueue.concurrentPerform(iterations: records.count) { index in
            let (record, taskKey, parent, expected) = records[index]
            let candidate = LocalAdmitRequest(placeholder: record, taskKey: taskKey, parentEventId: parent) {
                (true, false, false)
            }
            XCTAssertEqual(LocalRunCoordinator.begin(store: store, request: candidate) {
                XCTAssertNotEqual(parent, staleKey)
                return true
            }, expected)
        }
        XCTAssertEqual(store.getTodoDispatch(todoKey: "todo-a")?.dispatchId, second.placeholder.dispatchId)
        XCTAssertEqual(store.getTodoDispatch(todoKey: "todo-b")?.dispatchId, other.placeholder.dispatchId)
        XCTAssertNil(store.event(eventId: older.eventId)?.retryDispatchId)
    }

    func testInvalidExternalAndDatabaseFailuresDispatchNothing() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let parent = try seedFailure(store)
        let never = { XCTFail("Rejected admission invoked the runner"); return true }
        XCTAssertEqual(LocalRunCoordinator.begin(store: store, request: request(parent: parent, available: false), launch: never), .blocked(.targetUnavailable))
        XCTAssertEqual(LocalRunCoordinator.begin(store: store, request: request(parent: parent, busy: true), launch: never), .blocked(.externalBusy))
        store.setFailNextWriteForTest(true)
        XCTAssertEqual(LocalRunCoordinator.begin(store: store, request: request(parent: parent), launch: never), .rejected)
        let raw = try rawDB(path)
        defer { sqlite3_close(raw) }
        sql(raw, """
            CREATE TRIGGER reject_running BEFORE INSERT ON run_events
            WHEN NEW.status = 'running' BEGIN SELECT RAISE(ABORT, 'simulated write failure'); END;
            """)
        XCTAssertEqual(LocalRunCoordinator.begin(store: store, request: request(parent: parent), launch: never), .rejected)
        XCTAssertNil(store.event(eventId: parent.eventId)?.retryDispatchId)
        XCTAssertEqual(store.getTodoDispatch(todoKey: "todo-a")?.dispatchId, RetryRules.dispatchId(for: parent))
        sql(raw, "DROP TRIGGER reject_running; BEGIN IMMEDIATE;")
        XCTAssertEqual(LocalRunCoordinator.begin(store: store, request: request(parent: parent), launch: never), .rejected)
        sql(raw, "ROLLBACK;")
        XCTAssertNil(store.event(eventId: parent.eventId)?.retryDispatchId)
    }

    func testOnlyTrustedTerminalFailuresAndExplicitRiskConfirmationCanLaunch() throws {
        let store = try SQLiteStore(path: ":memory:")
        let external = RunEvent(
            eventId: "dispatch:\(UUID().uuidString.lowercased())", taskKey: "dispatch:todo-a", taskName: "External",
            source: .codex, status: .error, summary: "Failed outside TodoNotch",
            failureCode: LocalFailureCode.runtimeUnavailable.rawValue
        )
        XCTAssertEqual(store.persistEvent(external), .inserted)
        let externalSaved = try XCTUnwrap(store.event(eventId: external.eventId))
        XCTAssertFalse(store.isLocalDispatchEvent(externalSaved))
        XCTAssertEqual(externalSaved.failureCode, LocalFailureCode.sourceOmitted.rawValue)
        XCTAssertEqual(store.admitLocalRun(request(parent: externalSaved, confirmed: true)), .blocked(.notLocalFailure))

        let beforeStart = try seedFailure(store)
        guard case .needsRiskConfirm(let scheduler) = store.admitLocalRun(request(parent: beforeStart, externalRisk: true)) else {
            return XCTFail("Scheduler risk is independent of whether the earlier execution started")
        }
        XCTAssertTrue(scheduler.contains("当前配置"))
        XCTAssertTrue(scheduler.contains("外部调度器"))
        let retry = request(parent: beforeStart, externalRisk: false)
        XCTAssertEqual(store.admitLocalRun(retry), .admitted(dispatchId: retry.placeholder.dispatchId))
        let (failed, event) = completion(retry, status: .failed, code: .executionError)
        XCTAssertEqual(store.finishDispatch(failed, event: event), .applied(notify: true))
        let child = try XCTUnwrap(store.event(eventId: event.eventId))
        guard case .needsRiskConfirm(let afterStart) = store.admitLocalRun(request(parent: child)) else {
            return XCTFail("A run that already started must ask")
        }
        XCTAssertTrue(afterStart.contains("副作用"))
        let confirmed = request(parent: child, confirmed: true)
        XCTAssertEqual(store.admitLocalRun(confirmed), .admitted(dispatchId: confirmed.placeholder.dispatchId))
    }

    func testChangedSchedulerRiskMustBeConfirmedAgain() throws {
        let store = try SQLiteStore(path: ":memory:")
        let parent = try seedFailure(store, code: .executionError)
        let confirmed = try XCTUnwrap(RetryRules.requiresConfirmation(event: parent, scheduledExternalRisk: false, lang: .zhHans))
        let prototype = request(parent: parent)
        let nowActive = LocalAdmitRequest(
            placeholder: prototype.placeholder, taskKey: parent.taskKey, parentEventId: parent.eventId,
            confirmedRiskMessage: confirmed
        ) { (true, false, true) }
        guard case .needsRiskConfirm(let combined) = store.admitLocalRun(nowActive) else {
            return XCTFail("The prior confirmation did not mention the active scheduler")
        }
        XCTAssertTrue(combined.contains("外部调度器"))
        XCTAssertNil(store.event(eventId: parent.eventId)?.retryDispatchId)
    }

    func testBridgeTerminalEvidenceKeepsLostReceiptPending() throws {
        let root = try temporaryDirectory()
        let results = root.appendingPathComponent("results")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let path = results.appendingPathComponent("\(id).json")
        let receipts: [([String: Any], LocalFailureCode)] = [
            (["status": "failed", "run_state": "TIMEOUT"], .pendingConfirmation),
            (["status": "failed", "run_state": "ERROR"], .pendingConfirmation),
            (["status": "unconfirmed", "execution_started": true], .pendingConfirmation),
            (["status": "failed", "failure_code": "rejected"], .rejected),
            (["status": "failed", "failure_code": "execution_error"], .executionError)
        ]
        for (fields, expected) in receipts {
            var receipt = fields
            receipt["dispatch_id"] = id
            try JSONSerialization.data(withJSONObject: receipt).write(to: path, options: .atomic)
            XCTAssertEqual(TodoDispatchRunner.readBridgeResult(bridgeDir: root, dispatchId: id)?.terminalFailure, expected)
        }
        try JSONSerialization.data(withJSONObject: ["dispatch_id": "other", "status": "failed"]).write(to: path)
        XCTAssertNil(TodoDispatchRunner.readBridgeResult(bridgeDir: root, dispatchId: id))
    }

    func testRoundTripLinksAndNotificationAreWrittenOnce() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let parent = try seedFailure(store)
        store.markEventRead(eventId: parent.eventId)
        let retry = request(parent: parent)
        XCTAssertEqual(store.admitLocalRun(retry), .admitted(dispatchId: retry.placeholder.dispatchId))
        let (done, child) = completion(retry, status: .completed)
        XCTAssertEqual(store.finishDispatch(done, event: child), .applied(notify: true))
        XCTAssertEqual(store.finishDispatch(done, event: child), .unchanged)

        let reopened = try SQLiteStore(path: path)
        let original = try XCTUnwrap(reopened.event(eventId: parent.eventId))
        XCTAssertEqual(original.retryDispatchId, done.dispatchId)
        XCTAssertEqual(original.occurredAt, parent.occurredAt)
        XCTAssertEqual(original.status, parent.status)
        XCTAssertEqual(original.failureDetail, parent.failureDetail)
        XCTAssertTrue(original.isRead)
        XCTAssertEqual(reopened.event(eventId: child.eventId)?.retryOfEventId, parent.eventId)
        XCTAssertEqual(reopened.event(eventId: child.eventId)?.status, .success)
        XCTAssertEqual(reopened.listRecentWeekEvents(taskKey: child.taskKey, now: now).count, 2)
        XCTAssertEqual(reopened.listAllRecentWeekEvents(now: now).count, 2)
        XCTAssertEqual(reopened.admitLocalRun(request(parent: original)), .stale)
        XCTAssertEqual(reopened.admitLocalRun(request(parent: child)), .blocked(.notLocalFailure))
    }

    func testOrphanedBeforeAndAfterStartStayPendingAndNeverResend() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let before = request(key: "prestart", timestamp: now - 90)
        let after = request(key: "poststart", timestamp: now - 90)
        for claim in [before, after] {
            XCTAssertEqual(store.admitLocalRun(claim), .admitted(dispatchId: claim.placeholder.dispatchId))
        }
        var active = after.placeholder
        active.pid = 12345
        active.executionStarted = true
        XCTAssertTrue(store.updateRunningDispatch(active))
        XCTAssertTrue(store.markDispatchStopping(todoKey: active.todoKey, dispatchId: active.dispatchId))
        let reopened = try SQLiteStore(path: path)
        for claim in [before, after] {
            let persisted = try XCTUnwrap(reopened.getTodoDispatch(todoKey: claim.placeholder.todoKey))
            let orphan = try XCTUnwrap(persisted.recoveringOrphan(now: now) { _ in false })
            XCTAssertEqual(orphan.failureCode, LocalFailureCode.pendingConfirmation.rawValue)
            XCTAssertEqual(orphan.status, .needsAttention)
            XCTAssertEqual(orphan.executionStarted, claim.placeholder.todoKey == "poststart")
            let (_, event) = completion(claim, status: .needsAttention, code: .pendingConfirmation, time: now)
            XCTAssertEqual(reopened.finishDispatch(orphan, event: event), .applied(notify: false))
            XCTAssertTrue(reopened.event(eventId: event.eventId)?.isRead == true)
            let replacement = request(key: orphan.todoKey)
            XCTAssertEqual(LocalRunCoordinator.begin(store: reopened, request: replacement) {
                XCTFail("A replacement would resend an unconfirmed execution"); return true
            }, .alreadyRunning(dispatchId: orphan.dispatchId))
            XCTAssertEqual(reopened.admitLocalRun(request(key: orphan.todoKey, parent: event, confirmed: true)), .blocked(.notLocalFailure))
        }
        XCTAssertEqual(reopened.listEvents().count, 2)
    }

    func testLateReceiptChangesOnlyTheOriginalPendingEventAndRetainsReadAndPush() throws {
        let store = try SQLiteStore(path: ":memory:")
        let first = request(timestamp: now - 3)
        XCTAssertEqual(store.admitLocalRun(first), .admitted(dispatchId: first.placeholder.dispatchId))
        let (unconfirmed, pending) = completion(first, status: .needsAttention, code: .pendingConfirmation)
        XCTAssertEqual(store.finishDispatch(unconfirmed, event: pending), .applied(notify: false))
        store.updateEventPush(eventId: pending.eventId, status: "failed", error: "existing")
        // Reproduce a pre-v3 database where earlier versions allowed a second manual round.
        let newer = request()
        store.upsertTodoDispatch(newer.placeholder)
        let (late, stopped) = completion(first, status: .stopped)
        XCTAssertEqual(store.finishDispatch(late, event: stopped), .historyOnly(notify: false))
        XCTAssertEqual(store.finishDispatch(late, event: stopped), .unchanged)
        XCTAssertEqual(store.getTodoDispatch(todoKey: newer.placeholder.todoKey)?.dispatchId, newer.placeholder.dispatchId)
        let recovered = try XCTUnwrap(store.event(eventId: pending.eventId))
        XCTAssertEqual(recovered.status, .stopped)
        XCTAssertEqual(recovered.pushStatus, "failed")
        XCTAssertTrue(recovered.isRead)
        XCTAssertFalse(store.markDispatchStopping(todoKey: late.todoKey, dispatchId: late.dispatchId))
        XCTAssertTrue(store.markDispatchStopping(todoKey: newer.placeholder.todoKey, dispatchId: newer.placeholder.dispatchId))
    }

    func testPruningKeepsOldPendingAndInFlightParentAndChild() throws {
        let store = try SQLiteStore(path: ":memory:")
        let old = now - 31 * 86400
        let parent = try seedFailure(store, time: old)
        let retry = request(parent: parent, timestamp: old)
        XCTAssertEqual(store.admitLocalRun(retry), .admitted(dispatchId: retry.placeholder.dispatchId))
        let pendingClaim = request(key: "other", timestamp: old)
        XCTAssertEqual(store.admitLocalRun(pendingClaim), .admitted(dispatchId: pendingClaim.placeholder.dispatchId))
        let (pending, event) = completion(pendingClaim, status: .needsAttention, code: .pendingConfirmation)
        XCTAssertEqual(store.finishDispatch(pending, event: event), .applied(notify: false))

        for index in 0..<501 {
            XCTAssertTrue(store.insertEventIfNew(RunEvent(
                eventId: "external-\(index)", taskKey: "external", taskName: "Sample", source: .custom,
                status: .success, summary: "", occurredAt: now + Int64(index), createdAt: now + Int64(index)
            )))
        }
        XCTAssertNil(store.event(eventId: "external-0"))
        XCTAssertNotNil(store.event(eventId: "external-1"))
        XCTAssertEqual(store.event(eventId: parent.eventId)?.retryDispatchId, retry.placeholder.dispatchId)
        XCTAssertEqual(store.event(eventId: "dispatch:\(retry.placeholder.dispatchId)")?.retryOfEventId, parent.eventId)
        XCTAssertEqual(store.event(eventId: event.eventId)?.failureCode, LocalFailureCode.pendingConfirmation.rawValue)
        XCTAssertEqual(store.listEvents(limit: 1000).count, 503)
    }

    func testRunnerLockRejectsExplicitlyAndReleasesDatabaseSlot() throws {
        let store = try SQLiteStore(path: ":memory:")
        let parent = try seedFailure(store)
        let retry = request(parent: parent)
        let runner = TodoDispatchRunner()
        let id = retry.placeholder.dispatchId
        XCTAssertTrue(runner.reserveRun(recordKey: "todo-a", dispatchId: "already-registered"))
        defer { runner.releaseReservedRun(recordKey: "todo-a", dispatchId: "already-registered") }
        let target = TodoItem(id: 0, section: "personal", project: "Sample", text: "Current item", done: false, todoKey: "todo-a")
        let logDir = try temporaryDirectory()
        let result = LocalRunCoordinator.begin(store: store, request: retry) {
            store.setFailNextWriteForTest(true)
            return runner.dispatch(item: target, vaultPath: "", logDir: logDir, dispatchId: id, onStarted: { _ in
                XCTFail("Duplicate runner registration started")
            }, onCompleted: { _ in XCTFail("Duplicate runner registration completed asynchronously") })
        }
        XCTAssertEqual(result, .runnerRejected)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: logDir.path).isEmpty)
        XCTAssertEqual(store.getTodoDispatch(todoKey: "todo-a")?.status, .failed)
        XCTAssertEqual(store.event(eventId: "dispatch:\(id)")?.failureCode, LocalFailureCode.rejected.rawValue)
        XCTAssertEqual(store.event(eventId: parent.eventId)?.retryDispatchId, id)
    }

    func testFreshExternalSnapshotRejectsQueuedRunAndMissingTarget() throws {
        let home = try temporaryDirectory()
        let watcher = TaskDiscoveryService(homeDir: home)
        let directory = home.appendingPathComponent(".codex/automations/job")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = directory.appendingPathComponent("automation.toml")
        try "id = \"job\"\nname = \"Job\"\nstatus = \"ACTIVE\"\nprompt = \"Current\"\n".write(to: config, atomically: true, encoding: .utf8)
        let cached = try XCTUnwrap(watcher.scanCodex().0.first)
        XCTAssertNotEqual(cached.lastRunStatus, .running)
        XCTAssertNil(watcher.scheduledTaskForAdmission(cached))
        let dbDir = home.appendingPathComponent(".codex/sqlite")
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let provider = try rawDB(dbDir.appendingPathComponent("codex.db").path)
        sql(provider, """
            CREATE TABLE automation_runs (automation_id TEXT, thread_id TEXT, status TEXT, inbox_summary TEXT, inbox_title TEXT, updated_at INTEGER);
            INSERT INTO automation_runs VALUES ('job','queued-turn','queued','','',\(now - 1));
            INSERT INTO automation_runs VALUES ('job','older-turn','completed','','',\(now));
            """)
        sqlite3_close(provider)
        let fresh = try XCTUnwrap(watcher.scheduledTaskForAdmission(cached))
        XCTAssertTrue(fresh.busy)
        let changed = try rawDB(dbDir.appendingPathComponent("codex.db").path)
        sql(changed, "UPDATE automation_runs SET status='in-progress' WHERE thread_id='queued-turn';")
        XCTAssertTrue(watcher.scheduledTaskForAdmission(cached)?.busy == true)
        sql(changed, "UPDATE automation_runs SET status='completed';")
        XCTAssertTrue(watcher.scheduledTaskForAdmission(cached)?.busy == false)
        sqlite3_close(changed)
        try FileManager.default.removeItem(at: config)
        XCTAssertNil(watcher.scheduledTaskForAdmission(cached))
    }

    func testAntigravityRealScheduleLogMarksRunningUntilFinishedOrRestarted() throws {
        let home = try temporaryDirectory()
        let watcher = TaskDiscoveryService(homeDir: home)
        let sidecar = home.appendingPathComponent(".gemini/config/sidecars/daily")
        let logs = home.appendingPathComponent(".gemini/antigravity/sidecar_data/daily/logs")
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try #"{"builtin":"schedule","display_name":"Daily","args":["CRON_TZ=Asia/Shanghai 0 9 * * *","agentapi","new-conversation","--","Run daily"]}"#
            .write(to: sidecar.appendingPathComponent("sidecar.json"), atomically: true, encoding: .utf8)
        let log = logs.appendingPathComponent("sidecar.log")
        // Line shapes copied from a real Antigravity schedule sidecar.log.
        var text = """
        2026-11-26 00:18:06 [schedule] Scheduler started for schedule: "CRON_TZ=Asia/Shanghai 0 9 * * *"
        2026-11-26 00:18:06 [schedule] Calculated jitter: 34.439094838s
        2026-11-26 00:18:06 [schedule] Next execution scheduled in 41m54s (at 2026-11-26 01:00:00 UTC), will run by 2026-11-26 01:01:34 UTC
        2026-11-26 01:00:34 [schedule] Triggering command: "agentapi" [new-conversation -- Run daily:

        1. Scan every project.]

        """
        func status() throws -> (RunStatus, Bool?) {
            try text.write(to: log, atomically: true, encoding: .utf8)
            let task = try XCTUnwrap(watcher.scanAntigravity().0.first)
            return (task.lastRunStatus, watcher.scheduledTaskForAdmission(task)?.busy)
        }

        var (current, busy) = try status()
        XCTAssertEqual(current, .running)
        XCTAssertEqual(busy, true)

        text += """
        2026-11-26 01:07:12 [schedule] Command completed successfully
        2026-11-26 01:07:12 [schedule] Next execution scheduled in 23h52m48s (at 2026-11-27 01:00:00 UTC), will run by 2026-11-27 01:01:34 UTC
        2026-11-27 01:00:34 [schedule] Triggering command: "agentapi" [new-conversation -- Run daily]

        """
        (current, busy) = try status()
        XCTAssertEqual(current, .running)
        XCTAssertEqual(busy, true)

        text += """
        2026-11-27 01:02:00 [schedule] Shutting down cleanly on signal: interrupt
        2026-11-27 01:02:04 [schedule] Scheduler started for schedule: "CRON_TZ=Asia/Shanghai 0 9 * * *"
        2026-11-27 01:02:04 [schedule] Next execution scheduled in 23h57m56s (at 2026-11-28 01:00:00 UTC), will run by 2026-11-28 01:01:34 UTC

        """
        (current, busy) = try status()
        XCTAssertEqual(current, .success)
        XCTAssertEqual(busy, false)
    }

    func testAntigravityAsyncNewConversationRemainsRunningUntilTranscriptCompletes() throws {
        let home = try temporaryDirectory()
        let watcher = TaskDiscoveryService(homeDir: home)
        let sidecar = home.appendingPathComponent(".gemini/config/sidecars/evening")
        let logs = home.appendingPathComponent(".gemini/antigravity/sidecar_data/evening/logs")
        let convId = "53f361c7-2486-4d15-aeda-3503dee0fd4f"
        let brainLogs = home.appendingPathComponent(".gemini/antigravity/brain/\(convId)/.system_generated/logs")
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try #"{"builtin":"schedule","display_name":"Evening","args":["CRON_TZ=Asia/Shanghai 0 17 * * *","agentapi","new-conversation","--","Run evening"]}"#
            .write(to: sidecar.appendingPathComponent("sidecar.json"), atomically: true, encoding: .utf8)

        let utcFmt = DateFormatter()
        utcFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        utcFmt.timeZone = TimeZone(secondsFromGMT: 0)

        // 1. Exact production sequence: agentapi new-conversation returns conversationId and exits 0 in <1s.
        let recentTrigger = utcFmt.string(from: Date(timeIntervalSince1970: TimeInterval(now - 5)))
        let nextDue = utcFmt.string(from: Date(timeIntervalSince1970: TimeInterval(now + 86_000)))
        let logURL = logs.appendingPathComponent("sidecar.log")
        func writeScheduleLog(triggeredAt stamp: String) throws {
            try """
            \(stamp) [schedule] Triggering command: "agentapi" [new-conversation -- Run evening]
            \(stamp) [schedule] Next execution scheduled in 23h59m51s (at \(nextDue) UTC)
            {
              "response": {
                "newConversation": {
                  "conversationId": "\(convId)"
                }
              }
            }
            \(stamp) [schedule] Command completed successfully

            """.write(to: logURL, atomically: true, encoding: .utf8)
        }
        try writeScheduleLog(triggeredAt: recentTrigger)

        let phase1 = watcher.scanAntigravity()
        let task1 = try XCTUnwrap(phase1.0.first)
        XCTAssertEqual(task1.lastRunStatus, .running)
        XCTAssertTrue(phase1.1.isEmpty)
        XCTAssertEqual(watcher.scheduledTaskForAdmission(task1)?.busy, true)

        let store = try SQLiteStore(path: ":memory:")
        store.upsertTask(task1, preserveNotifyLevel: false)
        var launches = 0
        let manualBlocked = LocalRunCoordinator.begin(
            store: store,
            request: LocalAdmitRequest(
                placeholder: TodoDispatchRecord(
                    todoKey: task1.taskKey, dispatchId: UUID().uuidString.lowercased(),
                    project: task1.displayName, todoText: task1.displayName, agent: "antigravity",
                    sessionId: "", cwd: "", status: .running, dispatchedAt: now, updatedAt: now
                ),
                taskKey: task1.taskKey,
                validateTarget: {
                    guard let s = watcher.scheduledTaskForAdmission(task1) else { return (false, false, false) }
                    return (true, s.busy, true)
                }
            ),
            launch: { launches += 1; return true }
        )
        XCTAssertEqual(manualBlocked, .blocked(.externalBusy))
        XCTAssertEqual(launches, 0)

        // 2. 2 minutes into the run: sidecar.log completedAt is >30s ago, transcript has active tool steps.
        let twoMinAgo = utcFmt.string(from: Date(timeIntervalSince1970: TimeInterval(now - 120)))
        try writeScheduleLog(triggeredAt: twoMinAgo)
        try FileManager.default.createDirectory(at: brainLogs, withIntermediateDirectories: true)
        let transcript = brainLogs.appendingPathComponent("transcript.jsonl")
        let inFlightSteps = [
            #"{"step_index":0,"type":"USER_INPUT","status":"DONE","content":"Run evening"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run"}],"content":""}"#,
            #"{"step_index":2,"type":"GENERIC","status":"DONE","content":"tool output"}"#
        ].joined(separator: "\n")
        try inFlightSteps.write(to: transcript, atomically: true, encoding: .utf8)

        let target = ResolvedTodoTarget(
            agent: "antigravity", sessionId: convId, sessionExists: true,
            cwd: home.path, transcriptPath: transcript.path, excerptPath: ""
        )
        XCTAssertTrue(watcher.conversationIsInFlight(target))
        let phase2 = watcher.scanAntigravity()
        XCTAssertEqual(phase2.0.first?.lastRunStatus, .running)
        XCTAssertTrue(phase2.1.isEmpty)
        XCTAssertEqual(watcher.scheduledTaskForAdmission(task1)?.busy, true)

        // Retry of an earlier local failure on the same scheduled task must also block with externalBusy.
        let priorClaim = LocalAdmitRequest(
            placeholder: TodoDispatchRecord(
                todoKey: task1.taskKey, dispatchId: UUID().uuidString.lowercased(),
                project: task1.displayName, todoText: task1.displayName, agent: "antigravity",
                sessionId: "", cwd: home.path, status: .running, dispatchedAt: now - 600, updatedAt: now - 600
            ),
            taskKey: task1.taskKey,
            validateTarget: { (true, false, true) }
        )
        XCTAssertEqual(store.admitLocalRun(priorClaim), .admitted(dispatchId: priorClaim.placeholder.dispatchId))
        var oldFailed = priorClaim.placeholder
        oldFailed.status = .failed
        oldFailed.updatedAt = now - 590
        oldFailed = oldFailed.recordingFailure(.runtimeUnavailable)
        let parentEvent = RunEvent(
            eventId: "dispatch:\(oldFailed.dispatchId)", taskKey: task1.taskKey, taskName: task1.displayName,
            source: .antigravity, status: .error, summary: oldFailed.summary, occurredAt: now - 590, createdAt: now - 590,
            failureCode: oldFailed.failureCode, failureDetail: oldFailed.failureDetail
        )
        XCTAssertEqual(store.finishDispatch(oldFailed, event: parentEvent), .applied(notify: true))
        let retryBlocked = LocalRunCoordinator.begin(
            store: store,
            request: LocalAdmitRequest(
                placeholder: TodoDispatchRecord(
                    todoKey: task1.taskKey, dispatchId: UUID().uuidString.lowercased(),
                    project: task1.displayName, todoText: task1.displayName, agent: "antigravity",
                    sessionId: "", cwd: "", status: .running, dispatchedAt: now, updatedAt: now
                ),
                taskKey: task1.taskKey,
                parentEventId: parentEvent.eventId,
                confirmedRiskMessage: RetryNotices.confirmMessage(started: false, externalScheduler: true, lang: .zhHans),
                validateTarget: {
                    guard let s = watcher.scheduledTaskForAdmission(task1) else { return (false, false, false) }
                    return (true, s.busy, true)
                }
            ),
            launch: { launches += 1; return true }
        )
        XCTAssertEqual(retryBlocked, .blocked(.externalBusy))
        XCTAssertEqual(launches, 0)

        // 3. Final PLANNER_RESPONSE with empty tool_calls finishes the run and releases the completion event.
        let finalReply = #"{"step_index":3,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[],"content":"Published evening post."}"#
        try (inFlightSteps + "\n" + finalReply).write(to: transcript, atomically: true, encoding: .utf8)
        XCTAssertFalse(watcher.conversationIsInFlight(target))
        let phase3 = watcher.scanAntigravity()
        XCTAssertEqual(phase3.0.first?.lastRunStatus, .success)
        XCTAssertEqual(phase3.1.count, 1)
        XCTAssertEqual(phase3.1.first?.status, .success)
        XCTAssertEqual(watcher.scheduledTaskForAdmission(task1)?.busy, false)

        // 4. Stale interrupted transcript (>10m old) does not stay stuck in running forever.
        try inFlightSteps.write(to: transcript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(now - 900))],
            ofItemAtPath: transcript.path
        )
        XCTAssertFalse(watcher.conversationIsInFlight(target))
        XCTAssertEqual(watcher.scanAntigravity().0.first?.lastRunStatus, .success)
    }

    func testCurrentTodoDoesNotPickDifferentItemWithSameKey() throws {
        let prefix = String(repeating: "a", count: 90)
        let first = "- [ ] **[work]** \(prefix) first"
        let second = "- [ ] **[work]** \(prefix) second"
        let markdown = "## 待你亲自处理\n" + first + "\n" + second
        let items = TodoMarkdownParser.parse(markdown).items
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].todoKey, items[1].todoKey)
        XCTAssertEqual(TodoMarkdownParser.currentOpenTodo(in: markdown, todoKey: items[1].todoKey, selection: items[1])?.text, items[1].text)
        XCTAssertNil(TodoMarkdownParser.currentOpenTodo(in: markdown, todoKey: items[1].todoKey))
        XCTAssertNil(TodoMarkdownParser.currentOpenTodo(in: "## 待你亲自处理\n" + first, todoKey: items[1].todoKey, selection: items[1]))
    }

    func testRetryCannotReplaceCompletedTodoWithSameKey() throws {
        let prefix = String(repeating: "a", count: 90)
        let original = TodoItem(id: 1, section: "personal", project: "Sample", text: prefix + " original", done: false)
        let replacement = TodoItem(id: 2, section: "personal", project: "Sample", text: prefix + " replacement", done: false)
        XCTAssertEqual(original.todoKey, replacement.todoKey)
        let store = try SQLiteStore(path: ":memory:")
        let initial = request(key: original.todoKey)
        var placeholder = initial.placeholder
        placeholder.todoIdentity = TodoMarkdownParser.retryIdentity(original)
        let admitted = LocalAdmitRequest(placeholder: placeholder, taskKey: initial.taskKey) { (true, false, false) }
        XCTAssertEqual(store.admitLocalRun(admitted), .admitted(dispatchId: placeholder.dispatchId))
        let (failure, parent) = completion(admitted, status: .failed, code: .rejected)
        XCTAssertEqual(store.finishDispatch(failure, event: parent), .applied(notify: true))
        let next = request(key: replacement.todoKey, parent: parent)
        let blocked = LocalAdmitRequest(
            placeholder: next.placeholder, taskKey: parent.taskKey, parentEventId: parent.eventId,
            matchesOriginalTarget: { TodoMarkdownParser.isOriginalTodo(replacement, dispatch: $0) }
        ) { (true, false, false) }
        XCTAssertEqual(LocalRunCoordinator.begin(store: store, request: blocked) {
            XCTFail("A different to-do must not be dispatched"); return true
        }, .blocked(.targetUnavailable))
        XCTAssertNil(store.event(eventId: parent.eventId)?.retryDispatchId)
    }

    func testStopRejectionRequiresThePersistedRequestAfterReopening() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let claim = request()
        XCTAssertEqual(store.admitLocalRun(claim), .admitted(dispatchId: claim.placeholder.dispatchId))
        let record = claim.placeholder
        let token = UUID().uuidString
        XCTAssertTrue(store.markDispatchStopping(todoKey: record.todoKey, dispatchId: record.dispatchId, stopRequestId: token))
        let reopened = try SQLiteStore(path: path)
        XCTAssertEqual(reopened.getTodoDispatch(todoKey: record.todoKey)?.stopRequestId, token)
        XCTAssertFalse(reopened.updateRunningDispatch(record, stopRejected: true, stopRequestId: UUID().uuidString))
        XCTAssertEqual(reopened.getTodoDispatch(todoKey: record.todoKey)?.status, .stopping)
        XCTAssertTrue(reopened.updateRunningDispatch(record, stopRejected: true, stopRequestId: token))
        XCTAssertEqual(reopened.getTodoDispatch(todoKey: record.todoKey)?.status, .running)
        XCTAssertEqual(reopened.getTodoDispatch(todoKey: record.todoKey)?.stopRequestId, "")
    }

    func testLegacyBridgeReceiptCanBlockUnclassifiedFailedDispatch() throws {
        let path = try temporaryDirectory().appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let older = now - 31 * 86400
        let id = UUID().uuidString.lowercased()
        let original = TodoDispatchRecord(
            todoKey: "antigravity:job", dispatchId: id, project: "Sample", todoText: "Sample",
            agent: "antigravity", sessionId: "", cwd: "", status: .failed,
            summary: "Old error without a stable code", dispatchedAt: older, updatedAt: older
        )
        store.upsertTodoDispatch(original)
        let db = try rawDB(path)
        sql(db, """
            INSERT INTO run_events(event_id,task_key,task_name,source,status,summary,occurred_at,created_at)
              VALUES ('dispatch:\(id)', 'antigravity:job', 'Sample', 'antigravity', 'error',
                      'Old error without a stable code', \(older), \(older));
            """)
        sqlite3_close(db)
        let other = request(key: "unrelated")
        XCTAssertEqual(store.admitLocalRun(other), .admitted(dispatchId: other.placeholder.dispatchId))
        XCTAssertNotNil(store.event(eventId: "dispatch:\(id)"))
        XCTAssertNotNil(store.getTodoDispatch(todoKey: original.todoKey))
        let candidate = request(key: original.todoKey)
        let blocked = LocalAdmitRequest(
            placeholder: candidate.placeholder, taskKey: original.todoKey,
            hasUnconfirmedReceipt: { record in
                XCTAssertEqual(record.dispatchId, id)
                return TodoDispatchRunner.BridgeResult(
                    status: "failed", conversationId: "", error: "", runState: "ERROR"
                ).terminalFailure == .pendingConfirmation
            }
        ) { (true, false, false) }
        XCTAssertEqual(LocalRunCoordinator.begin(store: store, request: blocked) {
            XCTFail("The legacy source reported an unknown submission outcome")
            return true
        }, .blocked(.pendingConfirmation))
        XCTAssertEqual(store.getTodoDispatch(todoKey: original.todoKey)?.status, .failed)
    }

    func testOrdinaryTodoChecksExplicitNativeBusyMarkers() throws {
        let home = try temporaryDirectory()
        let path = home.appendingPathComponent("transcript.jsonl")
        let watcher = TaskDiscoveryService(homeDir: home)
        let target = ResolvedTodoTarget(
            agent: "codex", sessionId: "example", sessionExists: true, cwd: home.path,
            transcriptPath: path.path, excerptPath: ""
        )
        let start = #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"current"}}"#
        let finish = #"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"current"}}"#
        try start.write(to: path, atomically: true, encoding: .utf8)
        XCTAssertTrue(watcher.conversationIsInFlight(target))
        try (start + "\n" + finish).write(to: path, atomically: true, encoding: .utf8)
        XCTAssertFalse(watcher.conversationIsInFlight(target))
    }

    func testWaitingForUserCanFinishFromOriginalTranscriptButLostReceiptCannot() throws {
        let home = try temporaryDirectory()
        let file = home.appendingPathComponent("original.jsonl")
        let recentReply = #"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"The requested work is complete."}}"#
        let input = #"{"type":"event_msg","payload":{"type":"user_message","message":"Yes, continue."}}"#
        let prior = recentReply + "\n"
        try prior.write(to: file, atomically: true, encoding: .utf8)
        let claim = request()
        let (waitRecord, storedWait) = completion(claim, status: .needsAttention, code: .awaitingUser)
        var waiting = waitRecord
        waiting.transcriptPath = file.path
        waiting = waiting.recordingFailure(.awaitingUser)
        XCTAssertEqual(waiting.waitingReplyOffset, Int64(prior.utf8.count))
        try (prior + recentReply + "\n").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(waiting.recoveringUserReply(now: now))
        try ([recentReply, input, recentReply].joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        let answered = try XCTUnwrap(waiting.recoveringUserReply(now: now))
        XCTAssertEqual(answered.status, .completed)
        XCTAssertTrue(answered.failureCode.isEmpty)
        let uncertain = waiting.recordingFailure(.pendingConfirmation)
        XCTAssertNil(uncertain.recoveringUserReply(now: now))

        let store = try SQLiteStore(path: ":memory:")
        XCTAssertEqual(store.admitLocalRun(claim), .admitted(dispatchId: claim.placeholder.dispatchId))
        XCTAssertEqual(store.finishDispatch(waiting, event: storedWait), .applied(notify: true))
        XCTAssertEqual(store.getTodoDispatch(todoKey: waiting.todoKey)?.waitingReplyOffset, waiting.waitingReplyOffset)
        XCTAssertEqual(store.admitLocalRun(request()), .alreadyRunning(dispatchId: waiting.dispatchId))
        let (_, completionEvent) = completion(claim, status: .completed)
        XCTAssertEqual(store.finishDispatch(answered, event: completionEvent), .applied(notify: false))
    }

    func testLegacyWaitingRunCanUseNewTimestampedUserMessage() throws {
        let home = try temporaryDirectory()
        let file = home.appendingPathComponent("original.jsonl")
        let old = #"{"timestamp":"2026-11-27T00:00:00Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Old progress."}}"#
        let input = #"{"timestamp":"2026-11-27T00:01:00Z","type":"event_msg","payload":{"type":"user_message","message":"Continue."}}"#
        let done = #"{"timestamp":"2026-11-27T00:01:01Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"The requested work is complete."}}"#
        try [old, input, done].joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let cutoff = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-27T00:00:00Z"))
        var legacy = request(timestamp: Int64(cutoff.timeIntervalSince1970)).placeholder
        legacy.status = .needsAttention
        legacy.transcriptPath = file.path
        legacy.waitingReplyOffset = ConversationTracker.legacyWaitingReplyOffset(for: legacy)
        XCTAssertEqual(legacy.waitingReplyOffset, Int64(old.utf8.count + 1))
        XCTAssertEqual(legacy.recoveringUserReply(now: now)?.status, .completed)
    }

    func testAntigravityToolCallIsNotACompletedUserReply() throws {
        let home = try temporaryDirectory()
        let file = home.appendingPathComponent("reply.jsonl")
        let user = #"{"type":"USER_INPUT","content":"Continue."}"#
        let tool = #"{"type":"PLANNER_RESPONSE","status":"DONE","content":"Checking configuration","tool_calls":[{}],"step_index":1}"#
        let done = #"{"type":"PLANNER_RESPONSE","status":"DONE","content":"The requested work is complete.","tool_calls":[],"step_index":2}"#
        try [user, tool].joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(ConversationTracker.replyToNewUserMessage(path: file.path, agent: "antigravity", after: 0))
        try [user, tool, done].joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(ConversationTracker.replyToNewUserMessage(path: file.path, agent: "antigravity", after: 0), "The requested work is complete.")
    }

    func testCLIInterruptedBySignalKeepsResultUnconfirmed() throws {
        try checkCLIWithInheritedPipe(finalCommand: "kill -TERM $$")
    }

    func testCLIWithAnUnfinishedChildIsUnconfirmedEvenWithNonzeroExit() throws {
        try checkCLIWithInheritedPipe(finalCommand: "exit 7")
    }

    private func checkCLIWithInheritedPipe(finalCommand: String) throws {
        let home = try temporaryDirectory()
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let binary = bin.appendingPathComponent("claude")
        let childPID = home.appendingPathComponent("child.pid")
        try """
        #!/bin/sh
        /bin/sleep 30 &
        printf '%s' "$!" > '\(childPID.path)'
        /bin/sleep 0.1
        \(finalCommand)
        """.write(to: binary, atomically: true, encoding: .utf8)
        defer {
            if let value = try? String(contentsOf: childPID, encoding: .utf8), let pid = Int32(value),
               ConversationTracker.isProcessAlive(pid) { _ = TodoDispatchRunner.terminateProcessTreeAndWait(pid) }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let config = home.appendingPathComponent("SKILL.md")
        try "Sample task.".write(to: config, atomically: true, encoding: .utf8)
        let task = MonitoredTask(taskKey: "claude:signal", source: .claude, nativeId: "signal", displayName: "Sample", configPath: config.path)
        let terminal = expectation(description: "CLI completion")
        let runner = TodoDispatchRunner()
        XCTAssertTrue(runner.dispatchScheduledTask(
            task: task, logDir: home, homeDir: home, onStarted: { _ in }, onCompleted: { record in
                XCTAssertEqual(record.status, .needsAttention)
                XCTAssertEqual(record.failureCode, LocalFailureCode.pendingConfirmation.rawValue)
                XCTAssertTrue(record.executionStarted)
                terminal.fulfill()
            }
        ))
        wait(for: [terminal], timeout: 5)
    }

    func testNotificationResendOnlyUpdatesPushAndDoesNotCreateRun() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let parent = try seedFailure(store)
        store.updateEventPush(eventId: parent.eventId, status: "failed", error: "old error")
        let dispatcher = PushDispatcher(store: store, secrets: InMemorySecretStore())
        var config = AppConfig()
        config.webhookEnabled = true
        XCTAssertTrue(store.saveConfig(config))
        // No secret exists. This exercises the resend path without opening a connection.
        await dispatcher.resend(eventId: parent.eventId)
        let event = try XCTUnwrap(store.event(eventId: parent.eventId))
        XCTAssertNotEqual(event.pushError, "old error")
        XCTAssertEqual(event.pushStatus, "failed")
        XCTAssertNil(event.retryDispatchId)
        XCTAssertEqual(store.listEvents().count, 1)
        XCTAssertEqual(store.getTodoDispatch(todoKey: "todo-a")?.dispatchId, RetryRules.dispatchId(for: parent))
    }
}

private extension SQLiteStore {
    func appendOneLaunchForTest() -> Int {
        appendAudit(action: "runner_spy", target: "retry", result: "called", detail: "")
        return listAuditCount()
    }
}
