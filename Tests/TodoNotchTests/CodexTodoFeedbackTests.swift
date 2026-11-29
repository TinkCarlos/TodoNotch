import XCTest
import TodoNotchCore

final class CodexTodoFeedbackTests: XCTestCase {
    func testCardDistinguishesEndedRunFromNoRunInBothLanguages() {
        var run = record()
        XCTAssertEqual(L10n.todoCardDispatchLabel(nil, .zhHans), "未执行")
        XCTAssertEqual(L10n.todoCardDispatchLabel(nil, .en), "Not run")
        XCTAssertEqual(L10n.todoCardDispatchLabel(run, .zhHans), "本轮已结束 · 待处理")
        XCTAssertEqual(L10n.todoCardDispatchLabel(run, .en), "Run ended · Needs input")
        XCTAssertEqual(L10n.rerunTodoHelp(.zhHans), "再次执行此待办")
        XCTAssertEqual(L10n.rerunTodoHelp(.en), "Run this to-do again")

        run.executionStarted = false
        XCTAssertEqual(L10n.todoCardDispatchLabel(run, .en), "Needs Input")
        run.executionStarted = true
        run.pid = 100
        XCTAssertEqual(L10n.todoCardDispatchLabel(run, .en), "Needs Input")
        run.pid = 0
        run.failureCode = LocalFailureCode.pendingConfirmation.rawValue
        XCTAssertEqual(L10n.todoCardDispatchLabel(run, .en), L10n.pendingRun(.en))
        run.failureCode = ""
        XCTAssertEqual(L10n.todoCardDispatchLabel(run, .en), "Run ended · Needs input")
        XCTAssertEqual(L10n.todoCardDispatchLabel(record(agent: "antigravity"), .en), "Needs Input")
    }

    func testNavigationAdviceWaitsForAnActiveRunAndRefreshesAfterItEnds() {
        var run = record()
        XCTAssertTrue(L10n.codexTodoThreadNotice(run, .zhHans)?.contains("「重试」刷新原会话") == true)
        XCTAssertTrue(L10n.codexTodoThreadNotice(run, .en)?.contains("Avoid Branch chat") == true)

        for status in [TodoDispatchStatus.running, .stopping] {
            run.status = status
            XCTAssertTrue(L10n.codexTodoThreadNotice(run, .zhHans)?.contains("等本轮结束后") == true)
            XCTAssertTrue(L10n.codexTodoThreadNotice(run, .en)?.contains("wait for the run to end") == true)
        }
        run.status = .needsAttention
        run.failureCode = LocalFailureCode.pendingConfirmation.rawValue
        XCTAssertNil(L10n.codexTodoThreadNotice(run, .en))
        run.failureCode = LocalFailureCode.awaitingUser.rawValue
        run.pid = 100
        XCTAssertNil(L10n.codexTodoThreadNotice(run, .en))
        XCTAssertNil(L10n.codexTodoThreadNotice(record(agent: "antigravity"), .en))
        XCTAssertTrue(L10n.codexTodoThreadOpenFailed(.appNotInstalled, .en).contains("not installed"))
        XCTAssertTrue(L10n.codexTodoThreadOpenFailed(.deepLinkRejected, .zhHans).contains("无法打开"))
    }

    func testThreadDeepLinkAcceptsOnlyAFullUUID() {
        let session = "01234567-89ab-7cde-8123-456789abcdef"
        XCTAssertEqual(DesktopNavigationRules.codexThreadURL(sessionId: session)?.absoluteString,
                       "codex://threads/\(session)")
        for invalid in ["", "new", "wake/\(session)", "01234567", "\(session)?prompt=run", "\(session)#other"] {
            XCTAssertNil(DesktopNavigationRules.codexThreadURL(sessionId: invalid), invalid)
        }
    }

    func testWaitingAndUnconfirmedRunsStillBlockAnotherDispatch() {
        var run = record()
        for status in [TodoDispatchStatus.needsAttention, .running, .stopping] {
            run.status = status
            XCTAssertTrue(RetryRules.occupiesRunSlot(run))
        }
        run.status = .failed
        run.failureCode = LocalFailureCode.pendingConfirmation.rawValue
        XCTAssertTrue(RetryRules.occupiesRunSlot(run))
        run.failureCode = LocalFailureCode.executionError.rawValue
        XCTAssertFalse(RetryRules.occupiesRunSlot(run))
    }

    private func record(agent: String = "codex") -> TodoDispatchRecord {
        TodoDispatchRecord(todoKey: "test", dispatchId: "run", project: "Test", todoText: "Test",
                           agent: agent, sessionId: "", cwd: "", status: .needsAttention,
                           dispatchedAt: 1, updatedAt: 2, failureCode: LocalFailureCode.awaitingUser.rawValue,
                           executionStarted: true)
    }
}
