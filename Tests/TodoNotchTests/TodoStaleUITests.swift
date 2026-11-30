import AppKit
import Combine
import SwiftUI
import XCTest
@testable import TodoNotchCore
@testable import TodoNotch

final class TodoStaleUITests: XCTestCase, @unchecked Sendable {
    @MainActor
    func testDefaultConfigAndDraftSync() throws {
        let vm = try viewModel()
        XCTAssertTrue(vm.config.todoAutoCompleteEnabled)
        XCTAssertEqual(vm.config.todoAutoCompleteDays, 2)
        XCTAssertEqual(vm.todoAutoCompleteDaysDraft, "2")
        XCTAssertTrue(vm.todoAutoCompleteErrorMsg.isEmpty)
    }

    @MainActor
    func testInvalidDaysFailValidationWithoutPersistingSQLite() throws {
        let vault = try temporaryVault()
        let dbPath = vault.appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: dbPath)
        let initial = AppConfig(
            vaultPath: vault.path,
            languageMode: .zhHans,
            todoAutoCompleteEnabled: true,
            todoAutoCompleteDays: 4
        )
        XCTAssertTrue(store.saveConfig(initial))

        let vm = AppViewModel(
            store: store,
            secrets: InMemorySecretStore(),
            discovery: TaskDiscoveryService(homeDir: vault)
        )
        vm.config.vaultPath = vault.appendingPathComponent("changed").path

        for invalid in ["0", "8", "1.5", "", "abc"] {
            vm.todoAutoCompleteDaysDraft = invalid
            XCTAssertFalse(vm.saveSettingsAndSecrets(), "Expected failure for '\(invalid)'")
            XCTAssertEqual(vm.settingsErrorField, .todoAutoCompleteDays)
            XCTAssertFalse(vm.todoAutoCompleteErrorMsg.isEmpty)
            XCTAssertTrue(vm.settingsStatusIsError)
            XCTAssertEqual(store.loadConfig(), initial)
        }

        vm.setLanguageMode(.en)
        XCTAssertTrue(vm.todoAutoCompleteErrorMsg.isEmpty)
        XCTAssertNil(vm.settingsErrorField)
    }

    @MainActor
    func testStepperClampsOneToSevenAndToggleResetBehavior() throws {
        let vm = try viewModel()

        vm.adjustTodoAutoCompleteDays(-1)
        XCTAssertEqual(vm.config.todoAutoCompleteDays, 1)
        XCTAssertEqual(vm.todoAutoCompleteDaysDraft, "1")

        vm.adjustTodoAutoCompleteDays(-1)
        XCTAssertEqual(vm.config.todoAutoCompleteDays, 1)
        XCTAssertEqual(vm.todoAutoCompleteDaysDraft, "1")

        for _ in 0..<8 {
            vm.adjustTodoAutoCompleteDays(1)
        }
        XCTAssertEqual(vm.config.todoAutoCompleteDays, 7)
        XCTAssertEqual(vm.todoAutoCompleteDaysDraft, "7")

        vm.todoAutoCompleteDaysDraft = "bad"
        vm.adjustTodoAutoCompleteDays(-1)
        XCTAssertEqual(vm.config.todoAutoCompleteDays, 6)
        XCTAssertEqual(vm.todoAutoCompleteDaysDraft, "6")

        // Disabling with an invalid draft saves cleanly and clamps stored days.
        vm.todoAutoCompleteDaysDraft = "0"
        vm.config.todoAutoCompleteEnabled = false
        XCTAssertTrue(vm.saveSettingsAndSecrets())
        XCTAssertTrue(vm.todoAutoCompleteErrorMsg.isEmpty)
        XCTAssertFalse(vm.store.loadConfig().todoAutoCompleteEnabled)
        XCTAssertEqual(vm.store.loadConfig().todoAutoCompleteDays, 6)

        // Re-enabling while draft is invalid resets draft to config value and clears error.
        vm.todoAutoCompleteDaysDraft = "9"
        vm.todoAutoCompleteErrorMsg = "stale error"
        vm.config.todoAutoCompleteEnabled = true
        XCTAssertEqual(vm.todoAutoCompleteDaysDraft, "6")
        XCTAssertTrue(vm.todoAutoCompleteErrorMsg.isEmpty)
    }

    @MainActor
    func testSavingThresholdsPersistsAcrossStoreReopen() throws {
        let vault = try temporaryVault()
        let dbPath = vault.appendingPathComponent("state.sqlite3").path

        for days in [3, 7, 1] {
            let store = try SQLiteStore(path: dbPath)
            let vm = AppViewModel(
                store: store,
                secrets: InMemorySecretStore(),
                discovery: TaskDiscoveryService(homeDir: vault)
            )
            vm.config.vaultPath = vault.path
            vm.config.todoAutoCompleteEnabled = true
            vm.todoAutoCompleteDaysDraft = "\(days)"
            XCTAssertTrue(vm.saveSettingsAndSecrets())

            let reopenedStore = try SQLiteStore(path: dbPath)
            let reopenedVM = AppViewModel(
                store: reopenedStore,
                secrets: InMemorySecretStore(),
                discovery: TaskDiscoveryService(homeDir: vault)
            )
            XCTAssertTrue(reopenedVM.config.todoAutoCompleteEnabled)
            XCTAssertEqual(reopenedVM.config.todoAutoCompleteDays, days)
            XCTAssertEqual(reopenedVM.todoAutoCompleteDaysDraft, "\(days)")
        }
    }

    @MainActor
    func testSaveImmediatelyExpiresStaleTodosAndRaisingThresholdDoesNotUncheck() async throws {
        let vault = try temporaryVault()
        let dbPath = vault.appendingPathComponent("state.sqlite3").path
        let store = try SQLiteStore(path: dbPath)
        XCTAssertTrue(store.saveConfig(AppConfig(
            vaultPath: vault.path,
            languageMode: .zhHans,
            todoAutoCompleteEnabled: true,
            todoAutoCompleteDays: 5
        )))

        let vm = AppViewModel(
            store: store,
            secrets: InMemorySecretStore(),
            discovery: TaskDiscoveryService(homeDir: vault)
        )

        let notesDir = vault.appendingPathComponent("05 时间日志", isDirectory: true)
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        let todoFile = notesDir.appendingPathComponent("每日待办.md")

        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let now = Date()
        let staleDate = fmt.string(from: Calendar.current.date(byAdding: .day, value: -4, to: now)!)
        let freshDate = fmt.string(from: now)

        let markdown = """
        ## 亲自处理
        - [ ] 超时个人待办 — 来源：\(staleDate) codex (1111aaaa)
        ## 进行中 / 未收尾项目任务
        - [ ] **[Alpha]** 超时项目待办 — 来源：\(staleDate) codex (2222bbbb)
        - [ ] **[Beta]** 当日项目待办 — 来源：\(freshDate) codex (3333cccc)
        - [ ] **[Gamma]** 运行中项目待办 — 来源：\(staleDate) codex (4444dddd)
        - [ ] **[Delta]** 停止中项目待办 — 来源：\(staleDate) codex (5555eeee)
        """
        try markdown.write(to: todoFile, atomically: true, encoding: .utf8)
        vm.loadTodosMarkdown()

        let parsed = TodoMarkdownParser.parse(markdown).items
        let personalItem = try XCTUnwrap(parsed.first { $0.text.contains("超时个人待办") })
        let staleProjectItem = try XCTUnwrap(parsed.first { $0.project == "Alpha" })
        let freshProjectItem = try XCTUnwrap(parsed.first { $0.project == "Beta" })
        let runningItem = try XCTUnwrap(parsed.first { $0.project == "Gamma" })
        let stoppingItem = try XCTUnwrap(parsed.first { $0.project == "Delta" })

        let nowSec = Int64(now.timeIntervalSince1970)
        store.upsertTodoDispatch(TodoDispatchRecord(
            todoKey: runningItem.todoKey, dispatchId: "run-1", project: "Gamma", todoText: runningItem.text,
            agent: "codex", sessionId: "", cwd: "", status: .running, dispatchedAt: nowSec, updatedAt: nowSec
        ))
        store.upsertTodoDispatch(TodoDispatchRecord(
            todoKey: stoppingItem.todoKey, dispatchId: "stop-1", project: "Delta", todoText: stoppingItem.text,
            agent: "codex", sessionId: "", cwd: "", status: .stopping, dispatchedAt: nowSec, updatedAt: nowSec
        ))
        vm.dispatchesByKey = Dictionary(uniqueKeysWithValues: store.listTodoDispatches().map { ($0.todoKey, $0) })

        let expired = expectation(description: "Stale items checked off on save")
        let observer = vm.$todos.sink { items in
            let pDone = items.first { $0.todoKey == personalItem.todoKey }?.done ?? false
            let aDone = items.first { $0.todoKey == staleProjectItem.todoKey }?.done ?? false
            if pDone && aDone { expired.fulfill() }
        }

        vm.todoAutoCompleteDaysDraft = "2"
        XCTAssertTrue(vm.saveSettingsAndSecrets())
        await fulfillment(of: [expired], timeout: 3)
        observer.cancel()

        let updatedItems = TodoMarkdownParser.parse(try String(contentsOf: todoFile, encoding: .utf8)).items
        XCTAssertTrue(try XCTUnwrap(updatedItems.first { $0.todoKey == personalItem.todoKey }).done)
        XCTAssertTrue(try XCTUnwrap(updatedItems.first { $0.todoKey == staleProjectItem.todoKey }).done)
        XCTAssertFalse(try XCTUnwrap(updatedItems.first { $0.todoKey == freshProjectItem.todoKey }).done)
        XCTAssertFalse(try XCTUnwrap(updatedItems.first { $0.todoKey == runningItem.todoKey }).done)
        XCTAssertFalse(try XCTUnwrap(updatedItems.first { $0.todoKey == stoppingItem.todoKey }).done)

        // Raising threshold afterwards must not uncheck already-completed items.
        vm.todoAutoCompleteDaysDraft = "7"
        XCTAssertTrue(vm.saveSettingsAndSecrets())
        let followUp = expectation(description: "Follow-up stale check completes")
        vm.expireStaleTodosAsync(trigger: "test_followup", onComplete: { _ in
            followUp.fulfill()
        })
        await fulfillment(of: [followUp], timeout: 3)

        let afterRaiseItems = TodoMarkdownParser.parse(try String(contentsOf: todoFile, encoding: .utf8)).items
        XCTAssertTrue(try XCTUnwrap(afterRaiseItems.first { $0.todoKey == personalItem.todoKey }).done)
        XCTAssertTrue(try XCTUnwrap(afterRaiseItems.first { $0.todoKey == staleProjectItem.todoKey }).done)
    }

    @MainActor
    func testSettingsTabRendersOffscreenInChineseAndEnglish() throws {
        let vault = try temporaryVault()
        let vm = try AppViewModel.isolatedUIValidation(home: vault)

        for lang in [LanguageMode.zhHans, LanguageMode.en] {
            vm.setLanguageMode(lang)
            let view = MainOverlayView(vm: vm, initialTab: 2) {}
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let cgImage = try XCTUnwrap(renderer.cgImage, "Failed to render Settings tab for \(lang.rawValue)")
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            XCTAssertEqual(bitmap.pixelsWide, 476 * 2)
            XCTAssertEqual(bitmap.pixelsHigh, 568 * 2)

            let hasVisibleAccent = (0..<bitmap.pixelsWide).contains { x in
                stride(from: 0, to: bitmap.pixelsHigh, by: 4).contains { y in
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                    return c.blueComponent > 0.45 && c.redComponent < 0.7
                }
            }
            XCTAssertTrue(hasVisibleAccent, "Expected visible UI accents on Settings tab for \(lang.rawValue)")
        }
    }

    @MainActor
    private func viewModel() throws -> AppViewModel {
        let store = try SQLiteStore(path: ":memory:")
        let vault = try temporaryVault()
        XCTAssertTrue(store.saveConfig(AppConfig(vaultPath: vault.path, languageMode: .zhHans)))
        return AppViewModel(store: store, secrets: InMemorySecretStore(), discovery: TaskDiscoveryService(homeDir: vault))
    }

    private func temporaryVault() throws -> URL {
        let vault = FileManager.default.temporaryDirectory.appendingPathComponent("todo-stale-ui-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: vault) }
        return vault
    }
}
