import Foundation
import CryptoKit
import XCTest
@testable import TodoNotchCore

final class TodoCrossSessionPollTests: XCTestCase {
    private var scanner: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scan_todos.py")
    }

    private func withDirectory(_ use: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("todo-cross-session-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try use(dir)
    }

    private func checked(_ packets: [TodoEvidencePacket], _ verdicts: [TodoCompletionVerdict]) -> TodoCompletionPollResult {
        TodoCompletionPollResult(
            checkedFingerprints: Dictionary(uniqueKeysWithValues: packets.map { ($0.item.todoKey, $0.fingerprint) }),
            verdicts: verdicts
        )
    }

    func testManagedProgressPreservesMainKeyAndMovesLatestSource() throws {
        try withDirectory { dir in
            let path = dir.appendingPathComponent("每日待办.md")
            let main = "复合事项（保留这里）和原文 - [ ] 示例"
            let markdown = """
            ## 待处理
            - [ ] **[Alpha]** 单项关闭 — 来源：2026-11-25 codex (12340000)
            ## 进行中 / 未收尾项目任务
            - [ ] **[Beta]** \(main) 〔进展：旧注记〕 — 来源：2026-11-25 codex (abcd1002 / abcd1003)、2026-11-27 antigravity (a1b2c3d4)、codex (abcd1002)
            """
            let original = markdown.replacingOccurrences(of: "\n", with: "\r\n")
            try original.write(to: path, atomically: true, encoding: .utf8)
            let rows = TodoMarkdownParser.parse(original).items
            XCTAssertEqual(rows.count, 2)
            let latest = TodoEvidenceSession(agent: "codex", sessionId: "abcd1002-0000-0000-0000-000000000000",
                                             mtime: 1_795_999_999, relation: "project", turns: [], canResume: true)
            let packets = rows.map { TodoEvidencePacket(item: $0, fingerprint: "evidence\($0.id)", sessions: [latest]) }
            let decisions = [
                TodoCompletionVerdict(todoKey: rows[0].todoKey, action: .complete, confidence: "high", reason: "已关闭"),
                TodoCompletionVerdict(todoKey: rows[1].todoKey, action: .progress, confidence: "high", reason: "未验收",
                                      progressNote: "已提交 cf39e17，待 17:00 实机验收", latestSource: latest.reference)
            ]
            let result = try TodoCompletionPoller.writeVerifiedPoll(path: path.path, candidates: packets,
                                                                 result: checked(packets, decisions), runningTodoKeys: { [] })
            let persisted = try String(contentsOf: path, encoding: .utf8)
            let newRows = TodoMarkdownParser.parse(persisted).items
            XCTAssertTrue(newRows[0].done)
            XCTAssertFalse(newRows[1].done)
            XCTAssertEqual(result.completedKeys, [rows[0].todoKey])
            XCTAssertEqual(result.progressCount, 1)
            XCTAssertTrue(persisted.contains("**[Beta]** \(main) 〔进展：已提交 cf39e17，待 17:00 实机验收〕 — 来源："))
            XCTAssertTrue(persisted.hasSuffix(try XCTUnwrap(latest.sourceLabel)))
            XCTAssertEqual(persisted.components(separatedBy: "abcd1002").count, 2)
            XCTAssertEqual(newRows[1].sources.map(\.sessionPrefix), ["abcd1003", "a1b2c3d4", "abcd1002"])
            XCTAssertEqual(newRows[1].todoKey, rows[1].todoKey)
            XCTAssertNotEqual(TodoMarkdownParser.retryIdentity(newRows[1]), TodoMarkdownParser.retryIdentity(rows[1]))
            XCTAssertEqual(TodoMarkdownParser.todoMainText(newRows[1].text), main)
            XCTAssertEqual(persisted.components(separatedBy: "\n").dropLast().filter { !$0.hasSuffix("\r") }.count, 0)
        }
    }

    private func writeConversation(home: URL, project: String, prefix: String, timestamp: String, request: String,
                                   suffix: String = "000000000001") throws {
        let projectDir = home.appendingPathComponent("projects/\(project)")
        try FileManager.default.createDirectory(at: projectDir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let logDir = home.appendingPathComponent(".codex/sessions/2025/02/03")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let sid = "\(prefix)-0000-0000-0000-\(suffix)"
        let file = logDir.appendingPathComponent("rollout-2025-02-03T10-00-00-\(sid).jsonl")
        let lines: [[String: Any]] = [
            ["timestamp": timestamp, "type": "session_meta",
             "payload": ["id": sid, "cwd": projectDir.path, "originator": "Codex Desktop", "timestamp": timestamp]],
            ["timestamp": timestamp, "type": "event_msg", "payload": ["type": "user_message", "message": request]],
            ["timestamp": timestamp, "type": "event_msg",
             "payload": ["type": "agent_message", "phase": "final_answer", "message": "实现已开始，仍需补回归"]]
        ]
        let log = try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        try log.write(to: file, atomically: true, encoding: .utf8)
    }

    func testEmptyChecklistDiscoversAndUnchangedSecondPollInvokesNoCLI() throws {
        try withDirectory { dir in
            let vault = dir.appendingPathComponent("vault")
            try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
            let file = vault.appendingPathComponent("每日待办.md")
            let baseline = Int64(Date().timeIntervalSince1970) - 120
            let time = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(baseline + 60)))
            try writeConversation(home: dir, project: "NewRepo", prefix: "abc10001", timestamp: time, request: "新增通知回收功能，完成前还需补回归")
            try writeConversation(home: dir, project: "DoneRepo", prefix: "abc20001", timestamp: time, request: "已经有来源的工作")
            let markdown = """
            ## 待处理
            ## 近期已自动消项
            - [x] **[DoneRepo]** 已确认的工作 — 来源：2026-11-25 codex (abc20001)
            """
            try markdown.write(to: file, atomically: true, encoding: .utf8)

            func collect(_ markdown: String, fingerprints: [String: String]) throws -> [TodoEvidencePacket] {
                try TodoCompletionPoller.collectPollCandidates(markdown: markdown, runningTodoKeys: [], baselineTs: baseline,
                    discoverySince: baseline, previousFingerprints: fingerprints, vaultPath: vault.path,
                    scanner: scanner.path, homeDir: dir)
            }
            XCTAssertTrue(TodoMarkdownParser.parse(markdown).items.isEmpty)
            let candidates = try collect(markdown, fingerprints: [:])
            XCTAssertEqual(candidates.map(\.item.project), ["NewRepo"])
            let packet = try XCTUnwrap(candidates.first)
            let evidenceKey = packet.item.todoKey
            let response = #"{"results":[],"newItems":[{"candidateKey":"\#(evidenceKey)","action":"add","confidence":"high","reason":"明确待回归","text":"补齐通知回收功能的回归验证"}]}"#
            final class Calls: @unchecked Sendable { var count = 0 }
            let calls = Calls()
            func verify(_ candidates: [TodoEvidencePacket]) -> TodoCompletionPollResult {
                TodoCompletionPoller.verifyCandidates(candidates: candidates, cliOrder: ["codex"],
                    executableResolver: { _, _ in "/test/codex" }, commandRunner: { _, _, _, _, _, _ in
                        calls.count += 1
                        return TodoCLIExecutionOutput(exitCode: 0, output: response)
                    })
            }

            let verified = verify(candidates)
            let written = try TodoCompletionPoller.writeVerifiedPoll(path: file.path, candidates: candidates,
                                                                       result: verified, runningTodoKeys: { [] })
            XCTAssertEqual(written.newCount, 1)
            let updated = try String(contentsOf: file, encoding: .utf8)
            let rows = TodoMarkdownParser.parse(updated).items
            XCTAssertEqual(rows.map(\.section), ["project"])
            XCTAssertTrue(updated.contains("- [ ] **[NewRepo]** 补齐通知回收功能的回归验证 — 来源："))
            XCTAssertTrue(updated.contains("codex (abc10001)"))
            XCTAssertEqual(written.fingerprints.count, 2)
            XCTAssertTrue(try collect(updated, fingerprints: written.fingerprints).isEmpty)
            XCTAssertTrue(verify(try collect(updated, fingerprints: written.fingerprints)).attemptedCLIs.isEmpty)
            XCTAssertEqual(calls.count, 1)

            let replay = try TodoCompletionPoller.writeVerifiedPoll(path: file.path, candidates: candidates,
                                                                      result: verified, runningTodoKeys: { [] })
            XCTAssertEqual(replay.newCount, 0)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), updated)
        }
    }

    func testWritebackSkipsStaleAmbiguousManualAndRunningRows() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("todos.md")
            let lead = String(repeating: "实", count: 85)
            let initial = """
            ## 进行中
            - [ ] **[A]** 手动完成 — 来源：codex (abc00001)
            - [ ] **[A]** \(lead)核验之前 — 来源：codex (abc00002)
            - [ ] **[A]** 无来源但正文提到 codex (abc00003)
            - [ ] **[A]** 执行中 — 来源：codex (abc00004)
            - [ ] **[A]** 停止中 — 来源：codex (abc00005)
            - [ ] **[A]** 同键冲突 — 来源：codex (abc00006)
            - [ ] **[A]** 保留原样 — 来源：codex (abc00007)
            """
            let rows = TodoMarkdownParser.parse(initial).items
            let packets = rows.map { TodoEvidencePacket(item: $0, fingerprint: "fp\($0.id)", sessions: []) }
            let decisions = rows.enumerated().map { i, row in
                TodoCompletionVerdict(todoKey: row.todoKey, action: i == 6 ? .keep : .complete, confidence: "high", reason: "核验")
            }
            let fresh = initial.replacingOccurrences(of: "[ ] **[A]** 手动完成", with: "[x] **[A]** 手动完成")
                .replacingOccurrences(of: "核验之前", with: "用户刚改") + "\n- [ ] **[A]** 同键冲突 — 来源：codex (abc00008)"
            try fresh.write(to: file, atomically: true, encoding: .utf8)
            var checks = 0
            let running = Set([rows[3].todoKey, rows[4].todoKey])
            let applied = try TodoCompletionPoller.writeVerifiedPoll(path: file.path, candidates: packets,
                                                                       result: checked(packets, decisions)) {
                checks += 1
                return checks == 1 ? [rows[3].todoKey] : running
            }
            XCTAssertEqual(checks, 3)
            XCTAssertEqual(applied.fingerprints, [rows[6].todoKey: packets[6].fingerprint])
            XCTAssertTrue(applied.completedKeys.isEmpty)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), fresh)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + ".lock"))
            XCTAssertThrowsError(try TodoCompletionPoller.writeVerifiedPoll(path: dir.appendingPathComponent("missing").path,
                candidates: packets, result: checked(packets, decisions), runningTodoKeys: { [] }))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("missing").path))
        }
    }

    func testTouchingUnchangedConversationDoesNotChangeEvidenceFingerprint() throws {
        try withDirectory { dir in
            let baseline = Int64(Date().timeIntervalSince1970) - 120
            let start = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(baseline - 60)))
            for i in 1...6 {
                try writeConversation(home: dir, project: "TestRepo", prefix: "abcd100\(i)", timestamp: start, request: "任务进展 \(i)")
            }
            let markdown = "- [ ] **[TestRepo]** 更新进行中事项 — 来源：codex (abcd1006)"
            func collect(_ fingerprints: [String: String]) throws -> [TodoEvidencePacket] {
                try TodoCompletionPoller.collectPollCandidates(markdown: markdown, runningTodoKeys: [], baselineTs: baseline,
                    discoverySince: baseline, previousFingerprints: fingerprints, vaultPath: dir.path,
                    scanner: scanner.path, homeDir: dir)
            }
            let initial = try XCTUnwrap(collect([:]).first)
            XCTAssertEqual(initial.sessions.count, 4)
            let omitted = try XCTUnwrap((1...6).map { "abcd100\($0)" }.first { prefix in
                !initial.sessions.contains { $0.sessionId.hasPrefix(prefix) }
            })
            let oldLog = dir.appendingPathComponent(".codex/sessions/2025/02/03/rollout-2025-02-03T10-00-00-\(omitted)-0000-0000-0000-000000000001.jsonl")
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: oldLog.path)
            XCTAssertTrue(try collect([initial.item.todoKey: initial.fingerprint]).isEmpty)
        }
    }

    func testOldCodexPrefixCollisionPreventsAutomaticResumeSource() throws {
        try withDirectory { dir in
            let now = Date()
            let baseline = Int64(now.timeIntervalSince1970) - 120
            let timestamp = ISO8601DateFormatter().string(from: now)
            try writeConversation(home: dir, project: "TestRepo", prefix: "abcd2001", timestamp: timestamp, request: "已开始补验")
            try writeConversation(home: dir, project: "TestRepo", prefix: "abcd2001", timestamp: timestamp,
                                  request: "同前缀旧会话", suffix: "000000000002")
            let old = dir.appendingPathComponent(".codex/sessions/2025/02/03/rollout-2025-02-03T10-00-00-abcd2001-0000-0000-0000-000000000002.jsonl")
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: old.path)
            let markdown = "## 进行中\n- [ ] **[TestRepo]** 原待办 — 来源：codex (abcd9999)"
            let candidates = try TodoCompletionPoller.collectPollCandidates(markdown: markdown, runningTodoKeys: [],
                baselineTs: baseline, discoverySince: baseline, previousFingerprints: [:], vaultPath: dir.path,
                scanner: scanner.path, homeDir: dir)
            XCTAssertEqual(candidates.count, 1)
            XCTAssertFalse(try XCTUnwrap(candidates.first).isDiscovery)
            let evidence = try XCTUnwrap(candidates.first?.sessions.first)
            XCTAssertTrue(evidence.sessionId.hasSuffix("000000000001"))
            XCTAssertNil(evidence.sourceLabel)
        }
    }

    func testRunningFirstSeenAfterWriteWithdrawsOnlyConflictingChanges() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("todos.md")
            let original = """
            ## 进行中
            - [ ] **[A]** 执行中但原状态尚未可见 — 来源：codex (abcd0001)
            - [ ] **[B]** 允许正常保留的调整 — 来源：codex (abcd0002)
            """
            try original.write(to: file, atomically: true, encoding: .utf8)
            let rows = TodoMarkdownParser.parse(original).items
            let packets = rows.map { TodoEvidencePacket(item: $0, fingerprint: "fp\($0.id)", sessions: []) }
            let decisions = [
                TodoCompletionVerdict(todoKey: rows[0].todoKey, action: .complete, confidence: "high", reason: "核验"),
                TodoCompletionVerdict(todoKey: rows[1].todoKey, action: .progress,
                                      confidence: "high", reason: "核验", progressNote: "已实现，待验证")
            ]
            var counter = 0
            let applied = try TodoCompletionPoller.writeVerifiedPoll(path: file.path, candidates: packets,
                                                                       result: checked(packets, decisions)) {
                counter += 1
                return counter == 3 ? [rows[0].todoKey] : []
            }
            let persisted = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(TodoMarkdownParser.parse(persisted).items[0].done)
            XCTAssertTrue(persisted.contains("〔进展：已实现，待验证〕"))
            XCTAssertTrue(applied.completedKeys.isEmpty)
            XCTAssertEqual(applied.progressCount, 1)
            XCTAssertEqual(applied.fingerprints, [rows[1].todoKey: packets[1].fingerprint])
        }
    }

    func testScannerWriterWaitsForSwiftLockAndRejectsStaleSnapshot() throws {
        try withDirectory { dir in
            let file = dir.appendingPathComponent("todos.md")
            let source = dir.appendingPathComponent("prepared.md")
            try "original\n".write(to: file, atomically: true, encoding: .utf8)
            try "daily snapshot\n".write(to: source, atomically: true, encoding: .utf8)
            let expected = SHA256.hash(data: Data("original\n".utf8)).map { String(format: "%02x", $0) }.joined()
            let writer = Process()
            writer.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            writer.arguments = [scanner.path, "--locked-write", file.path, "--from-file", source.path, "--expect-sha256", expected]
            writer.standardError = FileHandle.nullDevice
            try TodoMarkdownFile.withExclusiveLock(path: file.path) { locked in
                try writer.run()
                Thread.sleep(forTimeInterval: 0.15)
                XCTAssertTrue(writer.isRunning)
                XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original\n")
                try TodoMarkdownFile.writeAndConfirm("Swift update\n", replacing: "original\n", at: locked)
            }
            writer.waitUntilExit()
            XCTAssertEqual(writer.terminationStatus, 3)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Swift update\n")
        }
    }

    func testMissingOrMalformedVerdictsNeverConfirmFingerprints() throws {
        let items = TodoMarkdownParser.parse("""
            - [ ] **[A]** task A — 来源：codex (abc00001)
            - [ ] **[B]** task B — 来源：codex (abc00002)
            - [ ] **[C]** task C — 来源：codex (abc00003)
            """).items
        let packets = items.map { TodoEvidencePacket(item: $0, fingerprint: "check", sessions: []) }
        let json = #"{"results":[{"todoKey":"\#(items[0].todoKey)","action":"keep","confidence":"high","reason":"待继续"},{"todoKey":"\#(items[1].todoKey)","completed":1,"confidence":"high","reason":"wrong type"}]}"#
        let result = TodoCompletionPoller.verifyCandidates(candidates: packets, cliOrder: ["codex"],
            executableResolver: { _, _ in "/test/codex" }, commandRunner: { _, _, _, _, _, _ in
                TodoCLIExecutionOutput(exitCode: 0, output: json)
            })
        XCTAssertEqual(result.checkedFingerprints, [items[0].todoKey: "check"])
        XCTAssertTrue(result.completedVerdicts.isEmpty)
        XCTAssertFalse(result.errorDetail.isEmpty)
        XCTAssertNil(TodoCompletionPoller.parseVerificationResponse("\(json) trailing text", allowedKeys: [items[0].todoKey]))
    }
}
