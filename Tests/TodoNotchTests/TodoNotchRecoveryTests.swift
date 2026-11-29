import Combine
import Darwin
import SQLite3
import XCTest
@testable import TodoNotch
@testable import TodoNotchCore

final class TodoNotchRecoveryTests: XCTestCase, @unchecked Sendable {
    @MainActor
    func testRunningReceiptRecoversAfterExpiredHeartbeat() async throws {
        let home = try temporaryHome()
        let database = home.appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: database)
        let bridge = TodoDispatchRunner.defaultBridgeDir(homeDir: home)
        let results = bridge.appendingPathComponent("results")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        let owner = UUID().uuidString
        let id = UUID().uuidString
        let now = Int64(Date().timeIntervalSince1970)
        let run = TodoDispatchRecord(todoKey: "test-recovery", dispatchId: id, project: "fixture", todoText: "",
                                     agent: "antigravity", sessionId: "", cwd: "", status: .running,
                                     dispatchedAt: now - 80, updatedAt: now - 80)
        store.upsertTodoDispatch(run)
        let receipt = ["dispatch_id": id, "status": "running", "bridge_instance": owner, "conversation_id": UUID().uuidString]
        try JSONSerialization.data(withJSONObject: receipt).write(to: results.appendingPathComponent("\(id).json"))
        func writeHeartbeat(at timestamp: Int64, instance: String) throws {
            let heartbeat: [String: Any] = [
                "ready": true, "pid": getpid(), "updated_at": timestamp, "bridge_instance": instance, "stop_protocol": 2
            ]
            try JSONSerialization.data(withJSONObject: heartbeat)
                .write(to: bridge.appendingPathComponent("agy-bridge-status.json"), options: .atomic)
        }
        try writeHeartbeat(at: now - 45, instance: owner)

        let vm = AppViewModel(store: try SQLiteStore(path: database), secrets: InMemorySecretStore(),
                              discovery: TaskDiscoveryService(homeDir: home))
        let unconfirmed = expectation(description: "Expired heartbeat makes this run unconfirmed")
        let pendingObserver = vm.$dispatchesByKey.compactMap { $0[run.todoKey] }
            .filter(RetryRules.isUnconfirmed).prefix(1).sink { _ in unconfirmed.fulfill() }
        vm.reloadFromLocalState()
        await fulfillment(of: [unconfirmed], timeout: 2)
        pendingObserver.cancel()
        XCTAssertEqual(vm.store.event(eventId: "dispatch:\(id)")?.failureCode, LocalFailureCode.pendingConfirmation.rawValue)
        XCTAssertEqual(vm.robotPresentation.mood, .idle)

        try writeHeartbeat(at: Int64(Date().timeIntervalSince1970), instance: UUID().uuidString)
        let wrongOwner = expectation(description: "A different bridge owner does not restore the run")
        wrongOwner.isInverted = true
        let wrongOwnerObserver = vm.$robotPresentation.filter { $0.mood == .running }
            .prefix(1).sink { _ in wrongOwner.fulfill() }
        vm.reconcileDispatchesAsync()
        await fulfillment(of: [wrongOwner], timeout: 0.15)
        wrongOwnerObserver.cancel()
        XCTAssertEqual(vm.store.getTodoDispatch(todoKey: run.todoKey)?.status, .needsAttention)

        try writeHeartbeat(at: Int64(Date().timeIntervalSince1970), instance: owner)
        let running = expectation(description: "The same receipt restores the running face")
        let runningObserver = vm.$robotPresentation.filter { $0.mood == .running }
            .prefix(1).sink { _ in running.fulfill() }
        vm.reconcileDispatchesAsync()
        await fulfillment(of: [running], timeout: 2)
        runningObserver.cancel()
        XCTAssertEqual(vm.store.getTodoDispatch(todoKey: run.todoKey)?.dispatchId, id)
        XCTAssertEqual(vm.store.getTodoDispatch(todoKey: run.todoKey)?.status, .running)
        XCTAssertEqual(vm.store.event(eventId: "dispatch:\(id)")?.status, .running)
        XCTAssertEqual(vm.robotPresentation.expression, .focusScan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bridge.appendingPathComponent("requests").path))
    }

    func testRestorationPreservesStopTokenAndTerminalHistory() throws {
        let store = try SQLiteStore(path: ":memory:")
        let id = UUID().uuidString
        let token = UUID().uuidString
        let run = TodoDispatchRecord(todoKey: "stopped-fixture", dispatchId: id, project: "fixture", todoText: "",
                                     agent: "antigravity", sessionId: "session", cwd: "", status: .running,
                                     dispatchedAt: 100, updatedAt: 100, executionStarted: true)
        store.upsertTodoDispatch(run)
        let eventId = "dispatch:\(id)"
        func loseHeartbeat(after timestamp: Int64) throws -> TodoDispatchRecord {
            let active = try XCTUnwrap(store.getTodoDispatch(todoKey: run.todoKey))
            let pending = try XCTUnwrap(active.recoveringOrphan(now: timestamp) { _ in false })
            let event = RunEvent(eventId: eventId, taskKey: run.todoKey, taskName: "Fixture", source: .antigravity,
                                 status: .attention, summary: pending.summary, isRead: true,
                                 failureCode: LocalFailureCode.pendingConfirmation.rawValue)
            XCTAssertEqual(store.finishDispatch(pending, event: event), .applied(notify: false))
            return pending
        }
        XCTAssertTrue(store.markDispatchStopping(todoKey: run.todoKey, dispatchId: id, now: 101, stopRequestId: token))
        let pending = try loseHeartbeat(after: 180)
        XCTAssertEqual(store.getTodoDispatch(todoKey: run.todoKey)?.stopRequestId, token)
        let other = TodoDispatchRecord(todoKey: run.todoKey, dispatchId: UUID().uuidString, project: "", todoText: "",
                                       agent: run.agent, sessionId: "", cwd: "", status: .running,
                                       dispatchedAt: 180, updatedAt: 180, executionStarted: true)
        XCTAssertNil(store.restoreUnconfirmedAntigravityRun(other, rejectedStopRequestId: token))

        let mismatched = try XCTUnwrap(store.restoreUnconfirmedAntigravityRun(pending, rejectedStopRequestId: UUID().uuidString))
        XCTAssertEqual(mismatched.record.status, .stopping)
        XCTAssertEqual(mismatched.record.stopRequestId, token)
        XCTAssertFalse(mismatched.stopRejected)
        let secondPending = try loseHeartbeat(after: 260)
        let matched = try XCTUnwrap(store.restoreUnconfirmedAntigravityRun(secondPending, rejectedStopRequestId: token))
        XCTAssertEqual(matched.record.status, .running)
        XCTAssertTrue(matched.record.stopRequestId.isEmpty)
        XCTAssertTrue(matched.stopRejected)

        var stopped = matched.record
        stopped.status = .stopped
        let terminal = RunEvent(eventId: eventId, taskKey: run.todoKey, taskName: "Fixture", source: .antigravity,
                                status: .stopped, summary: "")
        XCTAssertEqual(store.finishDispatch(stopped, event: terminal), .applied(notify: false))
        XCTAssertNil(store.restoreUnconfirmedAntigravityRun(secondPending, rejectedStopRequestId: token))
        XCTAssertEqual(store.getTodoDispatch(todoKey: run.todoKey)?.status, .stopped)
        XCTAssertEqual(store.event(eventId: eventId)?.status, .stopped)
        XCTAssertEqual(store.listEvents().count, 1)
    }

    func testWebhookAddressSurvivesProcessExitBeforeCommit() async throws {
        for alreadyVersioned in [false, true] {
            try await assertInterruptedWebhookSave(alreadyVersioned: alreadyVersioned)
        }
    }

    private func assertInterruptedWebhookSave(alreadyVersioned: Bool) async throws {
        let home = try temporaryHome()
        let path = home.appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let secrets = FileCredentialFixture(home: home)
        let config = AppConfig(vaultPath: home.path, webhookEnabled: true, webhookKind: .generic, languageMode: .zhHans)
        if alreadyVersioned {
            try secrets.saveSecret("https://legacy.example.invalid/original", account: SecretAccount.webhookURL)
            XCTAssertTrue(try store.saveConfig(config, webhookURL: Self.oldURL, secrets: secrets))
        } else {
            XCTAssertTrue(store.saveConfig(config))
            try secrets.saveSecret(Self.oldURL, account: SecretAccount.webhookURL)
        }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = [
            "xctest", "-XCTest", "TodoNotchTests.TodoNotchRecoveryTests/testWebhookCrashChild",
            Bundle(for: Self.self).bundlePath
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["TODONOTCH_CRASH_FIXTURE_HOME"] = home.path
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        child.waitUntilExit()

        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGKILL)
        let values = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "credential" }
            .map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertTrue(values.contains(Self.newURL), "Child exited after persisting the new fixture value")
        let reopened = try SQLiteStore(path: path)
        XCTAssertEqual(reopened.loadConfig(), config, "Child exited before the configuration commit")
        XCTAssertEqual(reopened.loadWebhookURL(from: secrets), Self.oldURL)
        let transport = WebhookTransportFixture()
        let push = PushDispatcher(store: reopened, secrets: secrets, sendWebhook: { kind, url, _, _, _ in
            await transport.record(kind: kind, url: url)
        })
        let event = RunEvent(eventId: "recovery-fixture", taskKey: "recovery", taskName: "Fixture",
                             source: .custom, status: .error, summary: "fixture")
        XCTAssertEqual(reopened.persistEvent(event), .inserted)
        await push.dispatch(event: event)
        reopened.updateEventPush(eventId: event.eventId, status: "failed", error: "fixture")
        await push.resend(eventId: event.eventId)
        _ = try await push.sendTestWebhook().get()
        let urls = await transport.urls
        let kinds = await transport.kinds
        XCTAssertEqual(urls, [Self.oldURL, Self.oldURL, Self.oldURL])
        XCTAssertEqual(kinds, [.generic, .generic, .generic])
    }

    func testCommitsReplaceVersionedCredentialAndMissingSelectionDoesNotFallback() throws {
        let store = try SQLiteStore(path: ":memory:")
        let secrets = InMemorySecretStore()
        try secrets.saveSecret("https://legacy.example.invalid", account: SecretAccount.webhookURL)
        let config = AppConfig()
        XCTAssertTrue(try store.saveConfig(config, webhookURL: Self.oldURL, secrets: secrets))
        let first = try XCTUnwrap(store.getAllSettings()["webhook_credential_id"].flatMap(UUID.init(uuidString:)))
        XCTAssertTrue(try store.saveConfig(config, webhookURL: Self.newURL, secrets: secrets))
        let second = try XCTUnwrap(store.getAllSettings()["webhook_credential_id"].flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(first, second)
        XCTAssertNil(secrets.loadSecret(account: SecretAccount.webhookURL(for: first)))
        XCTAssertEqual(store.loadWebhookURL(from: secrets), Self.newURL)
        XCTAssertTrue(store.saveConfig(config))
        XCTAssertEqual(store.loadWebhookURL(from: secrets), Self.newURL)
        secrets.deleteSecret(account: SecretAccount.webhookURL(for: second))
        XCTAssertNil(store.loadWebhookURL(from: secrets))
        XCTAssertEqual(secrets.loadSecret(account: SecretAccount.webhookURL), "https://legacy.example.invalid")
    }

    @MainActor
    func testSignedUIValidationModelKeepsDailyDataAndWebhookOutsideTheSession() throws {
        let home = try temporaryHome()
        let otherHome = try temporaryHome()
        let vm = try AppViewModel.isolatedUIValidation(home: home)
        XCTAssertEqual(vm.store.path, ":memory:")
        XCTAssertEqual(vm.discovery.homeDir, home)
        XCTAssertEqual(vm.personalTodosOpen.count, 3)
        XCTAssertEqual(vm.projectTodosOpen.count, 10)
        XCTAssertFalse(vm.config.webhookEnabled)
        XCTAssertTrue(vm.maskedWebhookPreview.isEmpty)
        vm.config.webhookEnabled = true
        vm.webhookURLDraft = Self.newURL
        XCTAssertFalse(vm.testWebhookNow { _, _ in
            XCTFail("Isolated UI validation must not send")
            return .success("")
        })
        XCTAssertFalse(vm.store.loadConfig().webhookEnabled)
        let fixturePath = vm.todoMarkdownPath
        let otherNotes = otherHome.appendingPathComponent("05 时间日志")
        try FileManager.default.createDirectory(at: otherNotes, withIntermediateDirectories: true)
        let otherFile = otherNotes.appendingPathComponent("每日待办.md")
        let otherText = "## 亲自处理\n- [ ] Separate Vault item"
        try otherText.write(to: otherFile, atomically: true, encoding: .utf8)
        vm.config.vaultPath = otherHome.path
        vm.setLanguageMode(.en)
        XCTAssertEqual(vm.todoMarkdownPath, fixturePath)
        XCTAssertEqual(vm.personalTodosOpen.count, 3)
        vm.toggleTodo(try XCTUnwrap(vm.personalTodosOpen.first))
        XCTAssertEqual(vm.personalTodosOpen.count, 2)
        XCTAssertEqual(try String(contentsOf: otherFile, encoding: .utf8), otherText)
    }

    @MainActor
    func testUnsavedEnableAndFailedSaveCannotSendAPush() async throws {
        let home = try temporaryHome()
        let path = home.appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        let secrets = InMemorySecretStore()
        try secrets.saveSecret(Self.oldURL, account: SecretAccount.webhookURL)
        XCTAssertTrue(store.saveConfig(AppConfig(vaultPath: home.path, webhookEnabled: false, webhookKind: .generic)))
        let vm = AppViewModel(store: store, secrets: secrets, discovery: TaskDiscoveryService(homeDir: home))
        let transport = WebhookTransportFixture()
        let push = PushDispatcher(store: store, secrets: secrets, sendWebhook: { kind, url, _, _, _ in
            await transport.record(kind: kind, url: url)
        })
        let event = RunEvent(eventId: "disabled-webhook", taskKey: "recovery", taskName: "Fixture",
                             source: .custom, status: .error, summary: "fixture")
        XCTAssertEqual(store.persistEvent(event), .inserted)
        store.updateEventPush(eventId: event.eventId, status: "failed", error: "fixture")
        vm.config.webhookEnabled = true
        vm.config.webhookKind = .bark
        vm.setLanguageMode(.en)
        vm.toggleFocusMode()
        XCTAssertFalse(store.loadConfig().webhookEnabled)
        XCTAssertEqual(store.loadConfig().webhookKind, .generic)
        await push.dispatch(event: event)
        await push.resend(eventId: event.eventId)

        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, """
            CREATE TRIGGER reject_enable BEFORE INSERT ON app_settings
            WHEN NEW.key = 'webhook_enabled' AND NEW.value = '1'
            BEGIN SELECT RAISE(ABORT, 'fixture rejection'); END;
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertFalse(vm.saveSettingsAndSecrets())
        await push.dispatch(event: event)
        await push.resend(eventId: event.eventId)
        if case .success = await push.sendTestWebhook() { XCTFail("Disabled saved settings must not send") }
        let urls = await transport.urls
        XCTAssertTrue(urls.isEmpty)
        XCTAssertEqual(store.event(eventId: event.eventId)?.pushStatus, "failed")
    }

    @MainActor
    func testDeployCompletionKeepsVaultSavedWhileItWasRunning() async throws {
        let first = try temporaryHome()
        let second = try temporaryHome()
        let path = first.appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: path)
        XCTAssertTrue(store.saveConfig(AppConfig(vaultPath: first.path, languageMode: .zhHans)))
        let vm = AppViewModel(store: store, secrets: InMemorySecretStore(), discovery: TaskDiscoveryService(homeDir: first))
        vm.detectedEnv = LmemoryEnvironment(lmemoryBinary: nil, bootstrapScript: nil, existingVault: first.path, agents: [])

        let began = expectation(description: "Deploy started for the original Vault")
        let resumeDeployment = DispatchSemaphore(value: 0)
        vm.runOneClickDeploy { _, vault, _ in
            XCTAssertEqual(vault, first.path)
            began.fulfill()
            XCTAssertEqual(resumeDeployment.wait(timeout: .now() + 3), .success)
            return []
        }
        await fulfillment(of: [began], timeout: 2)
        vm.config.vaultPath = second.path
        XCTAssertTrue(vm.saveSettingsAndSecrets())

        let completed = expectation(description: "Deploy completed")
        let observer = vm.$isDeploying.filter { !$0 }.prefix(1).sink { _ in completed.fulfill() }
        resumeDeployment.signal()
        await fulfillment(of: [completed], timeout: 2)
        observer.cancel()
        let reopened = try SQLiteStore(path: path)
        XCTAssertEqual(reopened.loadConfig().vaultPath, second.path)
        XCTAssertTrue(reopened.loadConfig().onboardingDone)
    }

    @MainActor
    func testWebhookCrashChild() throws {
        guard let path = ProcessInfo.processInfo.environment["TODONOTCH_CRASH_FIXTURE_HOME"] else { return }
        let home = URL(fileURLWithPath: path, isDirectory: true)
        let vm = AppViewModel(store: try SQLiteStore(path: home.appendingPathComponent("state.sqlite3").path),
                              secrets: FileCredentialFixture(home: home, terminateAfterWrite: true),
                              discovery: TaskDiscoveryService(homeDir: home))
        vm.config.webhookKind = .bark
        vm.webhookURLDraft = Self.newURL
        _ = vm.saveSettingsAndSecrets()
        XCTFail("Expected the credential fixture to terminate the child process")
    }

    private static let oldURL = "https://old.example.invalid/committed"
    private static let newURL = "https://new.example.invalid/uncommitted"

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        return home
    }
}

private actor WebhookTransportFixture {
    private(set) var urls: [String] = []
    private(set) var kinds: [WebhookKind] = []

    func record(kind: WebhookKind, url: String) {
        kinds.append(kind)
        urls.append(url)
    }
}

private struct FileCredentialFixture: SecretStoreProtocol {
    let home: URL
    var terminateAfterWrite = false

    func saveSecret(_ value: String, account: String) throws {
        try value.write(to: file(for: account), atomically: true, encoding: .utf8)
        if terminateAfterWrite { kill(getpid(), SIGKILL) }
    }

    func loadSecret(account: String) -> String? {
        try? String(contentsOf: file(for: account), encoding: .utf8)
    }

    func deleteSecret(account: String) {
        try? FileManager.default.removeItem(at: file(for: account))
    }

    private func file(for account: String) -> URL {
        home.appendingPathComponent(account).appendingPathExtension("credential")
    }
}
