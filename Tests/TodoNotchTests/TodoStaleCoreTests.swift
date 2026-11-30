import Foundation
import SQLite3
import XCTest
@testable import TodoNotchCore

final class TodoStaleCoreTests: XCTestCase {
    private let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    private func withTempDir(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("todo-stale-core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private func utcTimestamp(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Int64 {
        let comps = DateComponents(calendar: utcCalendar, year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        return Int64(utcCalendar.date(from: comps)!.timeIntervalSince1970)
    }

    func testDefaultsAndClamping() {
        let defaults = AppConfig()
        XCTAssertTrue(defaults.todoAutoCompleteEnabled)
        XCTAssertEqual(defaults.todoAutoCompleteDays, 2)
        XCTAssertEqual(TodoStalePolicy.defaultDays, 2)
        XCTAssertEqual(TodoStalePolicy.minDays, 1)
        XCTAssertEqual(TodoStalePolicy.maxDays, 7)

        XCTAssertEqual(TodoStalePolicy.clampDays(-5), 1)
        XCTAssertEqual(TodoStalePolicy.clampDays(0), 1)
        XCTAssertEqual(TodoStalePolicy.clampDays(1), 1)
        XCTAssertEqual(TodoStalePolicy.clampDays(4), 4)
        XCTAssertEqual(TodoStalePolicy.clampDays(7), 7)
        XCTAssertEqual(TodoStalePolicy.clampDays(8), 7)
        XCTAssertEqual(TodoStalePolicy.clampDays(99), 7)

        XCTAssertNil(TodoStalePolicy.validateDays(1))
        XCTAssertNil(TodoStalePolicy.validateDays(7))
        XCTAssertEqual(TodoStalePolicy.validateDays(0, lang: .zhHans), L10n.todoAutoCompleteDaysError(.zhHans))
        XCTAssertEqual(TodoStalePolicy.validateDays(8, lang: .en), L10n.todoAutoCompleteDaysError(.en))
    }

    func testParseDaysBoundaryCases() {
        for (raw, expected) in [("1", 1), ("2", 2), ("7", 7), (" 3 \n", 3)] {
            let parsed = TodoStalePolicy.parseDays(raw)
            XCTAssertEqual(parsed.days, expected, "Failed for \(raw)")
            XCTAssertNil(parsed.error)
        }

        for bad in ["0", "8", "-1", "1.5", "", "   ", "abc", "+2", "2a"] {
            let parsedZh = TodoStalePolicy.parseDays(bad, lang: .zhHans)
            XCTAssertNil(parsedZh.days, "Expected nil for '\(bad)'")
            XCTAssertEqual(parsedZh.error, L10n.todoAutoCompleteDaysError(.zhHans))

            let parsedEn = TodoStalePolicy.parseDays(bad, lang: .en)
            XCTAssertNil(parsedEn.days)
            XCTAssertEqual(parsedEn.error, L10n.todoAutoCompleteDaysError(.en))
        }
    }

    func testLatestSourceDateIgnoresBodyAndValidatesCalendar() {
        XCTAssertNil(TodoStalePolicy.latestSourceDate(in: "跟进 2026-11-30 发布任务", calendar: utcCalendar))
        XCTAssertNil(TodoStalePolicy.latestSourceDate(in: "跟进 2026-11-30 发布任务 — 来源：codex (abcd1234)", calendar: utcCalendar))

        let onlyOlderSource = "跟进 2026-11-30 发布任务 — 来源：2026-11-20 codex (abcd1234)"
        XCTAssertEqual(
            TodoStalePolicy.latestSourceDate(in: onlyOlderSource, calendar: utcCalendar),
            Date(timeIntervalSince1970: TimeInterval(utcTimestamp(2026, 11, 20)))
        )

        let unorderedMulti = "排查问题 — 来源：2026-11-25 codex (aaaa1111)、2026-11-27 antigravity (bbbb2222)、2026-11-22 claude (cccc3333)"
        XCTAssertEqual(
            TodoStalePolicy.latestSourceDate(in: unorderedMulti, calendar: utcCalendar),
            Date(timeIntervalSince1970: TimeInterval(utcTimestamp(2026, 11, 27)))
        )

        let invalidDates = "测试 — 来源：2026-02-30 codex (aaaa1111)、2026-13-01 claude (bbbb2222)、2025-02-29 antigravity (cccc3333)"
        XCTAssertNil(TodoStalePolicy.latestSourceDate(in: invalidDates, calendar: utcCalendar))

        let leapValid = "闰年 — 来源：2024-02-29 codex (aaaa1111)"
        XCTAssertEqual(
            TodoStalePolicy.latestSourceDate(in: leapValid, calendar: utcCalendar),
            Date(timeIntervalSince1970: TimeInterval(utcTimestamp(2024, 2, 29)))
        )
    }

    func testMultiSourceSessionMtimeAndPrecedence() throws {
        try withTempDir { dir in
            let vault = dir.appendingPathComponent("vault")
            let excerptDir = vault.appendingPathComponent("05 时间日志/会话摘录")
            let codexDir = dir.appendingPathComponent(".codex/sessions/2026/11/28")
            try FileManager.default.createDirectory(at: excerptDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)

            let codexSid = "aaaa1111-0000-0000-0000-000000000001"
            let codexTranscript = codexDir.appendingPathComponent("rollout-2026-11-28T09-00-00-\(codexSid).jsonl")
            try "{\"timestamp\":\"2026-11-28T09:00:00Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"\(codexSid)\"}}\n"
                .write(to: codexTranscript, atomically: true, encoding: .utf8)
            let codexMtime = Date(timeIntervalSince1970: TimeInterval(utcTimestamp(2026, 11, 26, 10, 0, 0)))
            try FileManager.default.setAttributes([.modificationDate: codexMtime], ofItemAtPath: codexTranscript.path)

            // First source (not .last) has newer excerpt mtime when no native transcript exists
            let claudeExcerpt = excerptDir.appendingPathComponent("2026-11-28-bbbb2222.md")
            try """
            ---
            agent: claude-code
            session: bbbb2222-0000-0000-0000-000000000002
            ---
            """.write(to: claudeExcerpt, atomically: true, encoding: .utf8)
            let claudeMtime = Date(timeIntervalSince1970: TimeInterval(utcTimestamp(2026, 11, 28, 15, 30, 0)))
            try FileManager.default.setAttributes([.modificationDate: claudeMtime], ofItemAtPath: claudeExcerpt.path)

            let text = "多来源任务 — 来源：2026-11-27 claude (bbbb2222)、2026-11-25 codex (aaaa1111)"
            let item = TodoItem(
                id: 0,
                section: "project",
                project: "Demo",
                text: text,
                done: false,
                sources: TodoMarkdownParser.parseSources(from: text)
            )

            let resolvedMtime = TodoStaleExpiration.resolveLatestSessionMtime(item: item, vaultPath: vault.path, homeDir: dir)
            XCTAssertEqual(resolvedMtime, Int64(claudeMtime.timeIntervalSince1970))

            // Session mtime on 2026-11-28 >= latest source date 2026-11-27 -> exact session mtime wins
            let activityFromSession = TodoStalePolicy.resolveLastActivityTimestamp(
                item: item,
                dispatch: nil,
                sessionMtime: resolvedMtime,
                firstSeenAt: nil,
                now: utcTimestamp(2026, 11, 30, 12, 0, 0),
                calendar: utcCalendar
            )
            XCTAssertEqual(activityFromSession.timestamp, utcTimestamp(2026, 11, 28, 15, 30, 0))
            XCTAssertFalse(activityFromSession.recordedFirstSeen)

            // Older session mtime (2026-11-26) < latest source date (2026-11-27) -> source end-of-day (2026-11-28 00:00) wins
            let activityFromSource = TodoStalePolicy.resolveLastActivityTimestamp(
                item: item,
                dispatch: nil,
                sessionMtime: Int64(codexMtime.timeIntervalSince1970),
                firstSeenAt: nil,
                now: utcTimestamp(2026, 11, 30, 12, 0, 0),
                calendar: utcCalendar
            )
            XCTAssertEqual(activityFromSource.timestamp, utcTimestamp(2026, 11, 28, 0, 0, 0))
            XCTAssertFalse(activityFromSource.recordedFirstSeen)

            // Dispatch mtime precedence when project matches
            let newerDispatch = TodoDispatchRecord(
                todoKey: item.todoKey,
                dispatchId: UUID().uuidString,
                project: "Demo",
                todoText: "多来源任务",
                agent: "codex",
                sessionId: codexSid,
                cwd: dir.path,
                status: .completed,
                dispatchedAt: utcTimestamp(2026, 11, 28, 12, 0, 0),
                updatedAt: utcTimestamp(2026, 11, 29, 8, 0, 0),
                lastTranscriptMtime: utcTimestamp(2026, 11, 29, 9, 15, 0)
            )
            let activityFromDispatch = TodoStalePolicy.resolveLastActivityTimestamp(
                item: item,
                dispatch: newerDispatch,
                sessionMtime: resolvedMtime,
                firstSeenAt: nil,
                now: utcTimestamp(2026, 11, 30, 12, 0, 0),
                calendar: utcCalendar
            )
            XCTAssertEqual(activityFromDispatch.timestamp, utcTimestamp(2026, 11, 29, 9, 15, 0))
            XCTAssertFalse(activityFromDispatch.recordedFirstSeen)

            // Mismatched dispatch project is ignored
            let wrongProjectDispatch = TodoDispatchRecord(
                todoKey: item.todoKey,
                dispatchId: UUID().uuidString,
                project: "Other",
                todoText: "多来源任务",
                agent: "codex",
                sessionId: codexSid,
                cwd: dir.path,
                status: .completed,
                dispatchedAt: utcTimestamp(2026, 11, 29, 20, 0, 0),
                updatedAt: utcTimestamp(2026, 11, 29, 20, 0, 0)
            )
            let ignoredDispatch = TodoStalePolicy.resolveLastActivityTimestamp(
                item: item,
                dispatch: wrongProjectDispatch,
                sessionMtime: resolvedMtime,
                firstSeenAt: nil,
                now: utcTimestamp(2026, 11, 30, 12, 0, 0),
                calendar: utcCalendar
            )
            XCTAssertEqual(ignoredDispatch.timestamp, utcTimestamp(2026, 11, 28, 15, 30, 0))
        }
    }

    func testManualDatelessFirstSeenLifecycleAndPruning() throws {
        try withTempDir { dir in
            let mdURL = dir.appendingPathComponent("每日待办.md")
            let content = """
            ## 待处理
            - [ ] **[个人]** 手动无日期事项（内容提及 2026-12-31 也不算来源日期）
            """
            try content.write(to: mdURL, atomically: true, encoding: .utf8)
            let item = try XCTUnwrap(TodoMarkdownParser.parse(content).items.first)

            let t0 = utcTimestamp(2026, 11, 25, 10, 0, 0)
            // First observation records firstSeenAt and does not expire
            let r1 = try TodoStaleExpiration.expireStaleTodos(
                path: mdURL.path,
                enabled: true,
                days: 2,
                dispatchesByKey: [:],
                firstSeenByKey: ["stale_removed_key": t0 - 999_999],
                vaultPath: dir.path,
                homeDir: dir,
                now: t0,
                calendar: utcCalendar,
                sessionMtimeResolver: { _, _, _ in nil },
                runningTodoKeys: { [] }
            )
            XCTAssertTrue(r1.completedKeys.isEmpty)
            XCTAssertEqual(r1.updatedFirstSeen, [item.todoKey: t0])
            XCTAssertTrue(r1.firstSeenChanged)

            // Before 2 days -> unchanged, not expired
            let r2 = try TodoStaleExpiration.expireStaleTodos(
                path: mdURL.path,
                enabled: true,
                days: 2,
                dispatchesByKey: [:],
                firstSeenByKey: r1.updatedFirstSeen,
                vaultPath: dir.path,
                homeDir: dir,
                now: t0 + 2 * 86_400 - 1,
                calendar: utcCalendar,
                sessionMtimeResolver: { _, _, _ in nil },
                runningTodoKeys: { [] }
            )
            XCTAssertTrue(r2.completedKeys.isEmpty)
            XCTAssertFalse(r2.firstSeenChanged)

            // Disabled guard returns input unchanged
            let disabled = try TodoStaleExpiration.expireStaleTodos(
                path: mdURL.path,
                enabled: false,
                days: 2,
                dispatchesByKey: [:],
                firstSeenByKey: r1.updatedFirstSeen,
                vaultPath: dir.path,
                homeDir: dir,
                now: t0 + 2 * 86_400,
                calendar: utcCalendar,
                sessionMtimeResolver: { _, _, _ in nil },
                runningTodoKeys: { [] }
            )
            XCTAssertTrue(disabled.completedKeys.isEmpty)
            XCTAssertEqual(disabled.updatedFirstSeen, r1.updatedFirstSeen)
            XCTAssertFalse(disabled.firstSeenChanged)

            // At exact threshold -> expires, writes back, removes completed key from firstSeen
            let r3 = try TodoStaleExpiration.expireStaleTodos(
                path: mdURL.path,
                enabled: true,
                days: 2,
                dispatchesByKey: [:],
                firstSeenByKey: r1.updatedFirstSeen,
                vaultPath: dir.path,
                homeDir: dir,
                now: t0 + 2 * 86_400,
                calendar: utcCalendar,
                sessionMtimeResolver: { _, _, _ in nil },
                runningTodoKeys: { [] }
            )
            XCTAssertEqual(r3.completedKeys, [item.todoKey])
            XCTAssertTrue(r3.updatedFirstSeen.isEmpty)
            XCTAssertTrue(r3.firstSeenChanged)
            let updatedText = try String(contentsOf: mdURL, encoding: .utf8)
            XCTAssertTrue(updatedText.contains("- [x] **[个人]** 手动无日期事项"))
        }
    }

    func testSkipsRunningStoppingDoneAmbiguousAndPreservesCRLFWithLockRace() throws {
        try withTempDir { dir in
            let mdURL = dir.appendingPathComponent("每日待办.md")
            let rawLF = """
            ## 待处理
            - [ ] **[Alpha]** 过期个人待办 — 来源：2026-11-20 codex (11110001)
            - [ ] **[Alpha]** 运行中待办 — 来源：2026-11-20 codex (11110002)
            - [ ] **[Alpha]** 停止中待办 — 来源：2026-11-20 codex (11110003)
            - [ ] **[Alpha]** 锁前突然开跑 — 来源：2026-11-20 codex (11110004)
            ## 进行中 / 未收尾项目任务
            - [ ] **[Beta]** 过期项目待办 — 来源：2026-11-20 claude (22220001)
            - [ ] **[Beta]** 重复键待办 — 来源：2026-11-20 codex (22220002)
            - [ ] **[Beta]** 重复键待办 — 来源：2026-11-21 codex (22220003)
            - [x] **[Beta]** 已勾选待办 — 来源：2026-11-20 codex (22220004)
            ## 近期已自动消项
            - [ ] **[Gamma]** 已归档区域忽略 — 来源：2026-11-20 codex (33330001)
            """
            let original = rawLF.replacingOccurrences(of: "\n", with: "\r\n")
            try original.write(to: mdURL, atomically: true, encoding: .utf8)

            let parsed = TodoMarkdownParser.parse(original).items
            let personalExpired = parsed[0]
            let runningItem = parsed[1]
            let stoppingItem = parsed[2]
            let raceRunningItem = parsed[3]
            let projectExpired = parsed[4]

            let dispatches: [String: TodoDispatchRecord] = [
                stoppingItem.todoKey: TodoDispatchRecord(
                    todoKey: stoppingItem.todoKey,
                    dispatchId: UUID().uuidString,
                    project: "Alpha",
                    todoText: "停止中待办",
                    agent: "codex",
                    sessionId: "11110003",
                    cwd: dir.path,
                    status: .stopping,
                    dispatchedAt: utcTimestamp(2026, 11, 20),
                    updatedAt: utcTimestamp(2026, 11, 20)
                )
            ]

            var runningPollCount = 0
            let result = try TodoStaleExpiration.expireStaleTodos(
                path: mdURL.path,
                enabled: true,
                days: 2,
                dispatchesByKey: dispatches,
                firstSeenByKey: [:],
                vaultPath: dir.path,
                homeDir: dir,
                now: utcTimestamp(2026, 11, 25, 12, 0, 0),
                calendar: utcCalendar,
                sessionMtimeResolver: { _, _, _ in nil },
                runningTodoKeys: {
                    runningPollCount += 1
                    if runningPollCount == 1 {
                        return [runningItem.todoKey]
                    }
                    // raceRunningItem starts running when entering TodoMarkdownFile.update lock
                    return [runningItem.todoKey, raceRunningItem.todoKey]
                }
            )

            XCTAssertEqual(result.completedKeys, [personalExpired.todoKey, projectExpired.todoKey])

            let persisted = try String(contentsOf: mdURL, encoding: .utf8)
            XCTAssertEqual(persisted.components(separatedBy: "\n").dropLast().filter { !$0.hasSuffix("\r") }.count, 0)
            let updatedItems = TodoMarkdownParser.parse(persisted, includeArchived: true).items
            XCTAssertTrue(updatedItems[0].done)
            XCTAssertFalse(updatedItems[1].done)
            XCTAssertFalse(updatedItems[2].done)
            XCTAssertFalse(updatedItems[3].done)
            XCTAssertTrue(updatedItems[4].done)
            XCTAssertFalse(updatedItems[5].done)
            XCTAssertFalse(updatedItems[6].done)
            XCTAssertTrue(updatedItems[7].done)
            XCTAssertFalse(updatedItems[8].done)
        }
    }

    func testSQLiteStoreConfigPersistenceValidationAndRollback() throws {
        try withTempDir { dir in
            let dbPath = dir.appendingPathComponent("state.sqlite3").path
            let store = try SQLiteStore(path: dbPath)

            // Fresh store defaults
            let initial = store.loadConfig()
            XCTAssertTrue(initial.todoAutoCompleteEnabled)
            XCTAssertEqual(initial.todoAutoCompleteDays, 2)

            // Save valid config
            var updated = initial
            updated.todoAutoCompleteEnabled = false
            updated.todoAutoCompleteDays = 5
            XCTAssertTrue(store.saveConfig(updated))

            let reloadedStore = try SQLiteStore(path: dbPath)
            let reloaded = reloadedStore.loadConfig()
            XCTAssertFalse(reloaded.todoAutoCompleteEnabled)
            XCTAssertEqual(reloaded.todoAutoCompleteDays, 5)

            // Out-of-range days rejected before transaction
            var invalidLow = reloaded
            invalidLow.todoAutoCompleteDays = 0
            XCTAssertFalse(reloadedStore.saveConfig(invalidLow))

            var invalidHigh = reloaded
            invalidHigh.todoAutoCompleteDays = 8
            XCTAssertFalse(reloadedStore.saveConfig(invalidHigh))
            XCTAssertEqual(reloadedStore.loadConfig().todoAutoCompleteDays, 5)

            // Atomic rollback on write failure (trigger aborts after earlier keys were written)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let trigger = """
            CREATE TRIGGER reject_stale_days BEFORE INSERT ON app_settings WHEN NEW.key = 'todo_auto_complete_days'
            BEGIN SELECT RAISE(ABORT, 'test settings write failure'); END;
            """
            XCTAssertEqual(sqlite3_exec(db, trigger, nil, nil, nil), SQLITE_OK)

            var rolledBack = reloaded
            rolledBack.todoAutoCompleteEnabled = true
            rolledBack.todoAutoCompleteDays = 7
            XCTAssertFalse(reloadedStore.saveConfig(rolledBack))

            let afterRollback = reloadedStore.loadConfig()
            XCTAssertFalse(afterRollback.todoAutoCompleteEnabled)
            XCTAssertEqual(afterRollback.todoAutoCompleteDays, 5)
            XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER reject_stale_days;", nil, nil, nil), SQLITE_OK)

            // Out-of-range raw setting clamped on load
            XCTAssertTrue(reloadedStore.setSetting("todo_auto_complete_days", value: "99"))
            XCTAssertEqual(reloadedStore.loadConfig().todoAutoCompleteDays, 7)
            XCTAssertTrue(reloadedStore.setSetting("todo_auto_complete_days", value: "0"))
            XCTAssertEqual(reloadedStore.loadConfig().todoAutoCompleteDays, 1)
        }
    }
}
