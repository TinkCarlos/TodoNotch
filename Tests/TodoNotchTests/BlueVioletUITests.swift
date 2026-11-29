import AppKit
import Combine
import SQLite3
import SwiftUI
import XCTest
@testable import TodoNotchCore
@testable import TodoNotch

final class BlueVioletUITests: XCTestCase, @unchecked Sendable {
    @MainActor
    func testOldDatesAndCompletedItemsDoNotProduceAnAlert() throws {
        let vm = try viewModel()
        vm.todos = TodoMarkdownParser.parse("""
        ## 亲自处理
        - [x] 已完成的待办 2020-01-01
        ## 进行中
        - [ ] 项目待办 — 来源：Codex 2020-01-01
        """).items
        vm.recomputeRobot()
        XCTAssertTrue(vm.personalTodosOpen.isEmpty)
        XCTAssertEqual(vm.projectTodosOpen.count, 1)
        XCTAssertEqual(vm.robotPresentation.mood, .lightWorkload)

        vm.todos += (1...5).map {
            TodoItem(id: 10 + $0, section: "personal", project: "", text: "待办 \($0) 2020-01-01", done: false)
        }
        vm.recomputeRobot()
        XCTAssertEqual(vm.robotPresentation.mood, .heavyWorkload)

        vm.config.focusMode = true
        XCTAssertEqual(vm.robotPresentation.expression, .thinking)
        XCTAssertTrue(vm.robotPresentation.showMutedBadge)
        XCTAssertFalse(vm.robotPresentation.animateIdle)
    }

    @MainActor
    func testOpeningPanelReadsNewTodoMoodImmediately() throws {
        let vm = try viewModel()
        let file = URL(fileURLWithPath: vm.todoMarkdownPath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let five = (1...5).map { "- [ ] Item \($0)" }.joined(separator: "\n")

        try five.write(to: file, atomically: true, encoding: .utf8)
        vm.loadTodosMarkdown()
        XCTAssertEqual(vm.robotPresentation.mood, .lightWorkload)

        try (five + "\n- [ ] Item 6").write(to: file, atomically: true, encoding: .utf8)
        vm.loadTodosMarkdown()
        XCTAssertEqual(vm.robotPresentation.mood, .heavyWorkload)
        XCTAssertEqual(vm.robotPresentation.expression, .thinking)
    }

    @MainActor
    func testRunningMoodRequiresAStartedLocalRun() throws {
        let vm = try viewModel()
        var run = TodoDispatchRecord(todoKey: "fixture", dispatchId: "test", project: "", todoText: "", agent: "antigravity",
                                     sessionId: "", cwd: "", status: .running, dispatchedAt: 1, updatedAt: 1)
        vm.dispatchesByKey[run.todoKey] = run
        vm.recomputeRobot()
        XCTAssertEqual(vm.robotPresentation.mood, .idle)

        run.executionStarted = true
        vm.dispatchesByKey[run.todoKey] = run
        vm.recomputeRobot()
        XCTAssertEqual(vm.robotPresentation.mood, .running)
        XCTAssertEqual(vm.robotPresentation.expression, .focusScan)
    }

    @MainActor
    func testReopenedBridgeRecoveryKeepsStartingIdleAndShowsRunning() async throws {
        let vm = try viewModel()
        let bridge = TodoDispatchRunner.defaultBridgeDir(homeDir: vm.discovery.homeDir)
        let results = bridge.appendingPathComponent("results")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let owner = UUID().uuidString
        let now = Int64(Date().timeIntervalSince1970)
        let health: [String: Any] = [
            "ready": true, "pid": ProcessInfo.processInfo.processIdentifier, "updated_at": now,
            "bridge_instance": owner, "stop_protocol": 2
        ]
        try JSONSerialization.data(withJSONObject: health).write(to: bridge.appendingPathComponent("agy-bridge-status.json"))
        let run = TodoDispatchRecord(todoKey: "fixture", dispatchId: id, project: "", todoText: "", agent: "antigravity",
                                     sessionId: "", cwd: "", status: .running, dispatchedAt: now, updatedAt: now)
        vm.store.upsertTodoDispatch(run)
        let receiptURL = results.appendingPathComponent("\(id).json")
        let conversation = UUID().uuidString
        func recordReceipt(_ status: String) throws {
            let receipt = ["dispatch_id": id, "status": status, "bridge_instance": owner, "conversation_id": conversation]
            try JSONSerialization.data(withJSONObject: receipt).write(to: receiptURL, options: .atomic)
        }

        try recordReceipt("starting")
        let stillStarting = expectation(description: "Starting receipt does not change the robot to running")
        stillStarting.isInverted = true
        let startingObserver = vm.$robotPresentation.filter { $0.mood == .running }.sink { _ in stillStarting.fulfill() }
        vm.reloadFromLocalState()
        await fulfillment(of: [stillStarting], timeout: 0.15)
        startingObserver.cancel()
        XCTAssertEqual(vm.store.getTodoDispatch(todoKey: run.todoKey)?.executionStarted, false)

        try recordReceipt("running")
        let confirmed = expectation(description: "Running receipt updates the reloaded robot")
        let runningObserver = vm.$robotPresentation.filter { $0.mood == .running }.sink { _ in confirmed.fulfill() }
        vm.reconcileDispatchesAsync()
        await fulfillment(of: [confirmed], timeout: 2)
        runningObserver.cancel()
        XCTAssertEqual(vm.store.getTodoDispatch(todoKey: run.todoKey)?.executionStarted, true)
        XCTAssertEqual(vm.robotPresentation.expression, .focusScan)
    }

    @MainActor
    func testRobotGIFAssetsAndPlaybackSchedule() throws {
        let moods: [RobotMood] = [
            .idle, .lightWorkload, .heavyWorkload, .running,
            .success, .attention, .error, .missed
        ]
        for mood in moods {
            let gif = try XCTUnwrap(RobotGIFStore.gif(for: mood), "Missing GIF for \(mood.rawValue)")
            XCTAssertGreaterThanOrEqual(gif.frames.count, 30, "Too few frames for \(mood.rawValue)")
            XCTAssertGreaterThanOrEqual(gif.totalDuration, 2.0, "Duration too short for \(mood.rawValue)")
            XCTAssertEqual(gif.frames[0].image.width, 112)
            XCTAssertEqual(gif.frames[0].image.height, 78)
            XCTAssertEqual(gif.frameIndex(at: 0), 0)
            XCTAssertEqual(gif.frameIndex(at: gif.totalDuration), 0)

            let anim = gif.makeKeyframeAnimation(currentTime: 100.0)
            XCTAssertEqual(anim.keyPath, "contents")
            XCTAssertEqual(anim.calculationMode, .discrete)
            XCTAssertEqual(anim.repeatCount, .infinity)
            XCTAssertEqual(anim.duration, gif.totalDuration, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(anim.timeOffset, 0)
            XCTAssertLessThan(anim.timeOffset, gif.totalDuration)
            XCTAssertEqual((anim.values as? [CGImage])?.count, gif.frames.count + 1)
            let keyTimes = try XCTUnwrap(anim.keyTimes)
            XCTAssertEqual(keyTimes.count, gif.frames.count + 1)
            XCTAssertEqual(keyTimes.first?.doubleValue ?? -1, 0.0, accuracy: 0.0001)
            XCTAssertEqual(keyTimes.last?.doubleValue ?? -1, 1.0, accuracy: 0.0001)
            for idx in 1..<keyTimes.count {
                XCTAssertGreaterThan(keyTimes[idx].doubleValue, keyTimes[idx - 1].doubleValue)
            }

            for animate in [true, false] {
                let view = RobotFaceView(
                    presentation: RobotPresentation(mood: mood, showMutedBadge: mood == .error, animateIdle: animate),
                    placement: .notch
                )
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                let hasAccent = (0..<bitmap.pixelsWide).contains { x in
                    (0..<bitmap.pixelsHigh).contains { y in
                        guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                        return c.redComponent > 0.2 || c.greenComponent > 0.2 || c.blueComponent > 0.2
                    }
                }
                XCTAssertTrue(hasAccent, "Rendered empty face for \(mood.rawValue) animate=\(animate)")
            }
        }
    }

    @MainActor
    func testExternalPillRendersAllDigitsWithin86Points() throws {
        let vm = try viewModel()
        for value in [0, 99, 100, 1234] {
            vm.todos = (0..<value).map {
                TodoItem(id: $0, section: "project", project: "", text: "", done: false, todoKey: "\($0)")
            }
            let renderer = ImageRenderer(content: NotchPillView(vm: vm, physicalNotchWidth: 0, earWidth: 30) {}
                .frame(width: 86, height: 24))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            XCTAssertEqual(bitmap.pixelsWide, 172)
            XCTAssertEqual(bitmap.pixelsHigh, 48)

            // Count separated glyphs in the right-hand 32 pt lane. Zero uses the existing green checkmark.
            let columns = (80..<154).map { x in
                (0..<bitmap.pixelsHigh).contains { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    if value == 0 { return color.redComponent < 0.45 && color.greenComponent > 0.42 }
                    return color.redComponent > 0.65 && color.greenComponent > 0.30 && color.blueComponent < 0.25
                }
            }
            XCTAssertFalse(columns.prefix(4).contains(true), "\(value) overlaps the face lane")
            XCTAssertFalse(columns.suffix(6).contains(true), "\(value) overlaps the right padding")
            let runCount = columns.indices.filter { columns[$0] && ($0 == 0 || !columns[$0 - 1]) }.count
            XCTAssertEqual(runCount, String(value).count, "Rendered count \(value)")
        }
    }

    @MainActor
    func testEscapeDismissesConfirmationBeforeDropdown() throws {
        let vm = try viewModel()
        vm.openSettingsDropdownID = "screenMode"
        vm.retryConfirm = RetryConfirmState(eventId: "fixture", message: "Confirmation")
        XCTAssertTrue(vm.dismissOverlayLayer())
        XCTAssertNil(vm.retryConfirm)
        XCTAssertEqual(vm.openSettingsDropdownID, "screenMode")
        XCTAssertTrue(vm.dismissOverlayLayer())
        XCTAssertNil(vm.openSettingsDropdownID)
        XCTAssertFalse(vm.dismissOverlayLayer())
    }

    @MainActor
    func testInvalidDNDPreventsSettingsSaveAndWebhookTest() async throws {
        let vm = try viewModel()
        vm.config.dndEnabled = true
        vm.config.dndEnd = "invalid"
        vm.config.webhookEnabled = true

        XCTAssertFalse(vm.saveSettingsAndSecrets())
        XCTAssertFalse(vm.testWebhookNow { _, _ in
            XCTFail("Invalid DND entered the test sender")
            return .success("unexpected")
        })
        XCTAssertEqual(vm.settingsErrorField, .dndEnd)
        XCTAssertFalse(vm.dndErrorMsg.isEmpty)
        XCTAssertTrue(vm.settingsStatusIsError)
        XCTAssertFalse(vm.store.loadConfig().webhookEnabled)
        await Task.yield()
    }

    @MainActor
    func testWebhookValidationAndKeychainFailureDoNotSend() async throws {
        let vm = try viewModel()
        vm.config.webhookEnabled = true
        for draft in ["invalid", "https://example.invalid/webhook"] {
            vm.webhookURLDraft = draft
            XCTAssertFalse(vm.testWebhookNow { _, _ in
                XCTFail("Failed save entered the test sender")
                return .success("unexpected")
            })
            XCTAssertEqual(vm.settingsErrorField, .webhookURL)
            XCTAssertTrue(vm.settingsStatusIsError)
            XCTAssertEqual(vm.webhookURLDraft, draft)
            XCTAssertFalse(vm.store.loadConfig().webhookEnabled)
        }
        await Task.yield()
    }

    @MainActor
    func testMissingWebhookURLFocusesTheFieldAndDoesNotSend() throws {
        let vm = try viewModel()
        vm.config.webhookEnabled = true
        XCTAssertFalse(vm.testWebhookNow { _, _ in
            XCTFail("Missing URL entered the test sender")
            return .success("unexpected")
        })
        XCTAssertEqual(vm.settingsErrorField, .webhookURL)
        XCTAssertTrue(vm.settingsStatusIsError)
        XCTAssertFalse(vm.store.loadConfig().webhookEnabled)
    }

    @MainActor
    func testSQLiteFailureRollsBackSettingsAndDoesNotSend() throws {
        let vault = try temporaryVault()
        let path = vault.appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let initial = AppConfig(vaultPath: vault.path, webhookEnabled: true, languageMode: .zhHans)
        XCTAssertTrue(store.saveConfig(initial))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let trigger = """
        CREATE TRIGGER reject_screen BEFORE INSERT ON app_settings WHEN NEW.key = 'screen_mode'
        BEGIN SELECT RAISE(ABORT, 'test settings write failure'); END;
        """
        XCTAssertEqual(sqlite3_exec(db, trigger, nil, nil, nil), SQLITE_OK)

        let secrets = InMemorySecretStore()
        let account = SecretAccount.webhookURL
        let originalURL = "https://example.invalid/original"
        try secrets.saveSecret(originalURL, account: account)
        let vm = AppViewModel(store: store, secrets: secrets,
                              discovery: TaskDiscoveryService(homeDir: vault))
        vm.config.vaultPath = vault.appendingPathComponent("other").path
        vm.config.onboardingDone = true
        vm.webhookURLDraft = "https://example.invalid/replacement"
        XCTAssertFalse(vm.testWebhookNow { _, _ in
            XCTFail("Failed SQLite transaction entered the test sender")
            return .success("unexpected")
        })
        XCTAssertTrue(vm.settingsStatusIsError)
        XCTAssertFalse(vm.saveFeedbackActive)
        XCTAssertEqual(store.loadConfig(), initial)
        XCTAssertEqual(secrets.loadSecret(account: account), originalURL)
    }

    @MainActor
    func testValidSettingsAllowOneWebhookTest() async throws {
        let secrets = InMemorySecretStore()
        let account = SecretAccount.webhookURL
        try secrets.saveSecret("https://example.invalid/original", account: account)
        let vm = try viewModel(secrets: secrets)
        let replacement = "https://example.invalid/replacement"
        vm.config.dndEnabled = true
        vm.config.dndStart = "22:00"
        vm.config.dndEnd = "08:30"
        vm.config.webhookEnabled = true
        vm.webhookURLDraft = replacement
        let sent = expectation(description: "Authorized test double called")
        sent.assertForOverFulfill = true

        XCTAssertTrue(vm.testWebhookNow { config, _ in
            XCTAssertTrue(config.webhookEnabled)
            XCTAssertEqual(config.dndEnd, "08:30")
            XCTAssertEqual(vm.store.loadWebhookURL(from: secrets), replacement)
            XCTAssertEqual(secrets.loadSecret(account: account), "https://example.invalid/original")
            sent.fulfill()
            return .success("test result")
        })
        await fulfillment(of: [sent], timeout: 1)
        XCTAssertTrue(vm.store.loadConfig().webhookEnabled)
        XCTAssertTrue(vm.webhookURLDraft.isEmpty)
        XCTAssertNil(vm.settingsErrorField)
    }

    @MainActor
    func testUnreadAttentionShowsInAlertsAndMarkingReadRestoresWorkloadAndRunningMood() throws {
        let vm = try viewModel()
        let todoFile = URL(fileURLWithPath: vm.todoMarkdownPath)
        try FileManager.default.createDirectory(at: todoFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sixTodos = (1...6).map { "- [ ] Todo \($0)" }.joined(separator: "\n")
        try sixTodos.write(to: todoFile, atomically: true, encoding: .utf8)

        // Insert two unread attention events plus 85 newer success events so the older attention sits past limit 80.
        XCTAssertEqual(vm.store.persistEvent(RunEvent(
            eventId: "attn-older", taskKey: "antigravity:daily", taskName: "Daily",
            source: .antigravity, status: .attention, summary: "Old summary", occurredAt: 100, createdAt: 100
        )), .inserted)
        XCTAssertEqual(vm.store.persistEvent(RunEvent(
            eventId: "attn-newer", taskKey: "antigravity:daily", taskName: "Daily",
            source: .antigravity, status: .attention, summary: "New summary", occurredAt: 200, createdAt: 200
        )), .inserted)
        for idx in 1...85 {
            let ts = Int64(300 + idx)
            _ = vm.store.persistEvent(RunEvent(
                eventId: "ok-\(idx)", taskKey: "antigravity:ok", taskName: "OK",
                source: .antigravity, status: .success, summary: "Done", occurredAt: ts, createdAt: ts
            ))
        }

        vm.reloadFromLocalState()
        XCTAssertEqual(vm.robotPresentation.mood, .attention)
        XCTAssertEqual(vm.unreadAlertEvents.map(\.eventId), ["attn-newer", "attn-older"])

        // Single-row mark read clears one item; remaining unread attention still holds amber mood.
        vm.markEventRead(vm.unreadAlertEvents[0])
        XCTAssertEqual(vm.unreadAlertEvents.map(\.eventId), ["attn-older"])
        XCTAssertEqual(vm.robotPresentation.mood, .attention)

        // Mark-all-read clears remaining attention and restores blue-violet heavyWorkload mood.
        vm.markAllRead()
        XCTAssertTrue(vm.unreadAlertEvents.isEmpty)
        XCTAssertEqual(vm.robotPresentation.mood, .heavyWorkload)
        XCTAssertEqual(vm.robotPresentation.mood.accentRGB, 0xA5B4FC)

        // When a scheduled task enters running, the capsule now transitions to sky-blue running mood.
        vm.tasks = [MonitoredTask(
            taskKey: "antigravity:evening", source: .antigravity, nativeId: "evening",
            displayName: "Evening", lastRunStatus: .running
        )]
        vm.recomputeRobot()
        XCTAssertEqual(vm.robotPresentation.mood, .running)
        XCTAssertEqual(vm.robotPresentation.mood.accentRGB, 0x38BDF8)
    }

    @MainActor
    private func viewModel(secrets: SecretStoreProtocol = RefusingSecretStore()) throws -> AppViewModel {
        let store = try SQLiteStore(path: ":memory:")
        let vault = try temporaryVault()
        XCTAssertTrue(store.saveConfig(AppConfig(vaultPath: vault.path, languageMode: .zhHans)))
        return AppViewModel(store: store, secrets: secrets, discovery: TaskDiscoveryService(homeDir: vault))
    }

    private func temporaryVault() throws -> URL {
        let vault = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: vault) }
        return vault
    }
}

private struct RefusingSecretStore: SecretStoreProtocol {
    func saveSecret(_ value: String, account: String) throws {
        throw NSError(domain: "KeychainSecretStore", code: -1)
    }
    func loadSecret(account: String) -> String? { nil }
    func deleteSecret(account: String) {}
}
