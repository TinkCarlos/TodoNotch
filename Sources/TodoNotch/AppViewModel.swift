import Cocoa
import SwiftUI
import TodoNotchCore

struct RetryConfirmState: Equatable {
    var eventId: String
    var message: String
}

enum SettingsField: Hashable {
    case vaultPath, dndStart, dndEnd, todoAutoCompleteDays, webhookURL
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var tasks: [MonitoredTask] = []
    @Published var events: [RunEvent] = []
    @Published var weekEventsByTask: [String: [RunEvent]] = [:]
    @Published var todos: [TodoItem] = []
    @Published var todoUpdatedLabel: String = ""
    @Published var selectedTodoKeys: Set<String> = []
    @Published var dispatchesByKey: [String: TodoDispatchRecord] = [:]
    @Published var stoppingKeys: Set<String> = []
    @Published var attemptingRetryEventIds: Set<String> = []
    @Published var retryConfirm: RetryConfirmState?
    @Published var conversationTurnsByKey: [String: [ConversationTurn]] = [:]
    @Published var expandedTodoKey: String? = nil
    @Published var health: LmemoryHealth = LmemoryHealth(state: .unknown, detail: "")
    @Published var config: AppConfig = AppConfig() {
        didSet {
            if oldValue.focusMode != config.focusMode || oldValue.dndEnabled != config.dndEnabled
                || oldValue.dndStart != config.dndStart || oldValue.dndEnd != config.dndEnd {
                recomputeRobot()
            }
            if !config.webhookEnabled, openSettingsDropdownID == "webhookKind" {
                openSettingsDropdownID = nil
            }
            if config.todoAutoCompleteDays != lastSyncedAutoCompleteDays {
                lastSyncedAutoCompleteDays = config.todoAutoCompleteDays
                todoAutoCompleteDaysDraft = "\(config.todoAutoCompleteDays)"
                todoAutoCompleteErrorMsg = ""
            }
            if !oldValue.todoAutoCompleteEnabled && config.todoAutoCompleteEnabled,
               TodoStalePolicy.parseDays(todoAutoCompleteDaysDraft, lang: activeLanguage).days == nil {
                todoAutoCompleteDaysDraft = "\(config.todoAutoCompleteDays)"
                todoAutoCompleteErrorMsg = ""
            }
        }
    }
    @Published var activeLanguage: AppLanguage = .zhHans
    @Published private(set) var robotPresentation = RobotPresentation(mood: .idle, showMutedBadge: false, animateIdle: true)

    // Light toast state
    @Published var toastVisible = false
    @Published var toastTitle = ""
    @Published var toastSummary = ""
    @Published var toastCoalescedCount = 0
    @Published var toastHovered = false
    @Published var toastToken = 0
    @Published private(set) var desktopNavigationToast: (title: String, message: String, presentation: DesktopNavigationRules.Presentation)?
    @Published private(set) var navigatingDesktopTaskKey: String?

    // Inline feedback & UI motion states
    @Published var inlineNotice: String = ""
    @Published var webhookURLDraft: String = ""
    @Published var maskedWebhookPreview: String = ""
    @Published var settingsStatusMsg: String = ""
    @Published var settingsStatusIsError: Bool = false
    @Published var dndErrorMsg: String = ""
    @Published var todoAutoCompleteDaysDraft: String = "\(TodoStalePolicy.defaultDays)"
    @Published var todoAutoCompleteErrorMsg: String = ""
    @Published var openSettingsDropdownID: String?
    @Published var isRefreshing: Bool = false
    @Published var saveFeedbackActive: Bool = false
    @Published private(set) var settingsErrorField: SettingsField?

    // Onboarding state
    @Published var showOnboarding = false
    @Published var detectedEnv: LmemoryEnvironment?
    @Published var deployResults: [DeployAgentResult] = []
    @Published var isDeploying = false

    let store: SQLiteStore
    private let canPersistLocalRuns: Bool
    private let isolatedVault: URL?
    let secrets: SecretStoreProtocol
    let discovery: TaskDiscoveryService
    let pushDispatcher: PushDispatcher
    let installer: LmemoryInstallerService
    let dispatchRunner = TodoDispatchRunner()

    var onRequestShowMainPopup: (() -> Void)?
    var onRequestShowToast: (() -> Void)?
    var onRequestHideToast: (() -> Void)?
    var onScreenModeChanged: (() -> Void)?
    var onLanguageChanged: (() -> Void)?

    private var recentSuccessUntil: Date?
    private var robotCycle = RobotExpressionCycle()
    private var robotChangeTask: Task<Void, Never>?
    private var robotChangeDeadline: TimeInterval?
    private var toastDismissTask: Task<Void, Never>?
    private var desktopNavigationToastDismissTask: Task<Void, Never>?
    private var inlineNoticeDismissTask: Task<Void, Never>?
    private var saveFeedbackWork: DispatchWorkItem?
    private var lastTriggerMtime: Date?
    private var lastTodoMtime: Date?
    private var sleepStartedAt: Int64?
    private var sleepIntervals: [(Int64, Int64)] = []
    private var wakeGraceUntil: Int64 = 0
    private var tickCounter = 0
    private var pendingStartReceipts: [String: UUID] = [:]
    private var isPollingTodoCompletions = false
    private var todoPollFingerprints: [String: String] = [:]
    private var lastSyncedAutoCompleteDays: Int = TodoStalePolicy.defaultDays
    private var isExpiringStaleTodos = false
    private var pendingStaleExpireTrigger: String?
    private var todoFirstSeenByKey: [String: Int64] = [:]
    private static let todoPollIntervalTicks = 100
    private static let todoPollFingerprintsSettingKey = "todo_poll_fingerprints"
    private static let todoFirstSeenSettingKey = "todo_first_seen_at"

    var personalTodosOpen: [TodoItem] { todos.filter { $0.section == "personal" && !$0.done } }
    var projectTodosOpen: [TodoItem] { todos.filter { $0.section == "project" && !$0.done } }
    private var openTodoCount: Int {
        todos.lazy.filter { !$0.done && ($0.section == "personal" || $0.section == "project") }.count
    }
    @Published private(set) var unreadAlertEvents: [RunEvent] = []
    var hasUnreadSevereAlerts: Bool {
        unreadAlertEvents.contains { $0.status == .error || $0.status == .missed }
    }
    var totalBadgeCount: Int {
        unreadAlertEvents.count + personalTodosOpen.count + projectTodosOpen.count
    }

    convenience init() {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TodoNotch")
        let dbPath = appSupport.appendingPathComponent("state.sqlite3").path
        let persistedStore: SQLiteStore?
        do {
            persistedStore = try SQLiteStore(path: dbPath)
        } catch {
            // A lock or I/O error is not corruption. Leave the original database in place.
            if SQLiteStore.isCorrupt(error) {
                let backup = dbPath + ".corrupt-\(Int(Date().timeIntervalSince1970))"
                if (try? FileManager.default.moveItem(atPath: dbPath, toPath: backup)) != nil {
                    persistedStore = try? SQLiteStore(path: dbPath)
                } else {
                    persistedStore = nil
                }
            } else {
                persistedStore = nil
            }
        }
        self.init(
            store: persistedStore ?? (try! SQLiteStore(path: ":memory:")),
            canPersistLocalRuns: persistedStore != nil,
            secrets: KeychainSecretStore(),
            discovery: TaskDiscoveryService()
        )
        if self.config.vaultPath.isEmpty {
            let resolved = discovery.resolveVaultPath(configuredVault: "")
            if !resolved.isEmpty {
                self.config.vaultPath = resolved
                store.saveConfig(self.config)
            }
        }
        refreshSecretPreviews()
        loadTodoPollFingerprints()
        reloadFromLocalState()
        setupSleepObservers()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.recomputeRobot() }
        }
        if canPersistLocalRuns {
            startBackgroundTimers()
            detectedEnv = installer.detectEnvironment(configuredVault: config.vaultPath)
            if !config.onboardingDone { runFirstInstallBootstrap() }
            if config.languageMode == .auto { detectIPCountryIfNeeded() }
        } else {
            showInlineNotice(L10n.dispatchHistorySaveFailed(activeLanguage))
        }
    }

    init(store: SQLiteStore, canPersistLocalRuns: Bool = true, secrets: SecretStoreProtocol,
         discovery: TaskDiscoveryService, isolatedVault: URL? = nil) {
        self.store = store
        self.canPersistLocalRuns = canPersistLocalRuns
        self.isolatedVault = isolatedVault
        self.secrets = secrets
        self.discovery = discovery
        self.pushDispatcher = PushDispatcher(store: store, secrets: secrets)
        self.installer = LmemoryInstallerService(homeDir: discovery.homeDir, store: store)
        self.config = store.loadConfig()
        self.lastSyncedAutoCompleteDays = config.todoAutoCompleteDays
        self.todoAutoCompleteDaysDraft = "\(config.todoAutoCompleteDays)"
        self.activeLanguage = IPLanguageResolver.resolveEffective(mode: config.languageMode, detectedCountry: config.detectedIPCountry)
        self.health = LmemoryHealth(state: .unknown, detail: L10n.detectingHealth(activeLanguage))
        loadTodoFirstSeen()
    }

    /// The signed app can exercise its actual UI without the daily store, Keychain, or background services.
    static func isolatedUIValidation(home: URL) throws -> AppViewModel {
        let notes = home.appendingPathComponent("05 时间日志", isDirectory: true)
        try FileManager.default.createDirectory(
            at: notes, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let personal = (1...3).map { "- [ ] 验收个人待办 \($0)" }
        let project = (1...10).map { "- [ ] 验收项目待办 \($0)" }
        let markdown = (["## 亲自处理"] + personal + ["## 进行中"] + project).joined(separator: "\n")
        try markdown.write(to: notes.appendingPathComponent("每日待办.md"), atomically: true, encoding: .utf8)
        let store = try SQLiteStore(path: ":memory:")
        guard store.saveConfig(AppConfig(vaultPath: home.path, onboardingDone: true, languageMode: .zhHans)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let model = AppViewModel(store: store, canPersistLocalRuns: false, secrets: InMemorySecretStore(),
                                 discovery: TaskDiscoveryService(homeDir: home), isolatedVault: home)
        model.reloadFromLocalState()
        return model
    }

    // MARK: - Language & IP Auto-Detection (REQ-007)

    func detectIPCountryIfNeeded() {
        guard canPersistLocalRuns else { return }
        Task { [weak self] in
            guard let country = await IPLanguageResolver.fetchIPCountryCode(timeout: 3.0) else {
                return
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.config.detectedIPCountry = country
                self.store.setSetting("detected_ip_country", value: country)
                // Manual lock strictly takes precedence over IP updates
                guard self.config.languageMode == .auto else { return }
                let resolved = IPLanguageResolver.resolveEffective(
                    mode: .auto,
                    detectedCountry: country
                )
                if resolved != self.activeLanguage {
                    self.activeLanguage = resolved
                    self.refreshSecretPreviews()
                    self.loadTodosMarkdown()
                    self.onLanguageChanged?()
                }
            }
        }
    }

    func setLanguageMode(_ mode: LanguageMode) {
        config.languageMode = mode
        store.setSetting("language_mode", value: mode.rawValue)
        let resolved = IPLanguageResolver.resolveEffective(
            mode: mode,
            detectedCountry: config.detectedIPCountry
        )
        activeLanguage = resolved
        dndErrorMsg = ""
        todoAutoCompleteErrorMsg = ""
        settingsStatusMsg = ""
        settingsStatusIsError = false
        settingsErrorField = nil
        refreshSecretPreviews()
        loadTodosMarkdown()
        onLanguageChanged?()
        if mode == .auto {
            detectIPCountryIfNeeded()
        }
    }

    func toggleQuickLanguage() {
        let next: LanguageMode = (activeLanguage == .zhHans) ? .en : .zhHans
        setLanguageMode(next)
    }

    /// Runs automatically once on a fresh install:
    /// 1) Backs up & idempotently deploys Lmemory to all detected Agents (preserving existing Vault)
    /// 2) Auto-discovers all Agent scheduled automations
    /// 3) Runs initial 7-day cross-agent conversation scan to bootstrap 每日待办.md if missing
    private func runFirstInstallBootstrap() {
        guard let env = detectedEnv else { return }
        isDeploying = true
        let vault = config.vaultPath.isEmpty
            ? (env.existingVault ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/LmemoryVault").path)
            : config.vaultPath
        let inst = installer
        let lang = activeLanguage
        let st = store
        let scannerPath = TodoCompletionPoller.scannerPath
        let todoOutPath = URL(fileURLWithPath: vault).appendingPathComponent("05 时间日志/每日待办.md").path
        let lastScanOut = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TodoNotch/initial-scan.json").path

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let results = inst.deploy(env: env, vaultPath: vault, lang: lang)

            var scanSummary = "scan_todos.py not found"
            if FileManager.default.fileExists(atPath: scannerPath) {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                proc.arguments = [
                    scannerPath,
                    "--sync-lmemory",
                    "--hours", "168",
                    "--out", lastScanOut,
                    "--bootstrap-todo-md", todoOutPath
                ]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    scanSummary = proc.terminationStatus == 0
                        ? "Initial 7-day Agent scan completed (rc=0)"
                        : "Initial scan rc=\(proc.terminationStatus): \(out.prefix(120))"
                } catch {
                    scanSummary = "Initial scan error: \(error.localizedDescription)"
                }
            }
            st.appendAudit(action: "initial_todo_scan", target: todoOutPath, result: "ok", detail: scanSummary)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.deployResults = results
                self.isDeploying = false
                if self.config.vaultPath.isEmpty {
                    self.config.vaultPath = vault
                    self.store.setSetting("vault_path", value: vault)
                }
                self.config.onboardingDone = true
                self.store.setSetting("onboarding_done", value: "1")
                self.detectedEnv = self.installer.detectEnvironment(configuredVault: self.config.vaultPath)
                self.loadTodosMarkdown()
                self.runFullDiscovery(isInitialSeed: false)
            }
        }
    }

    private func setupSleepObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.sleepStartedAt = Int64(Date().timeIntervalSince1970)
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = Int64(Date().timeIntervalSince1970)
                if let start = self.sleepStartedAt, now > start {
                    self.sleepIntervals.append((start, now))
                    if self.sleepIntervals.count > 20 { self.sleepIntervals.removeFirst() }
                }
                self.sleepStartedAt = nil
                self.wakeGraceUntil = now + 300
            }
        }
    }

    private func startBackgroundTimers() {
        runFullDiscovery(isInitialSeed: true)
        Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.tickCounter += 1
                self.checkTodoFileAndLegacyTrigger()
                self.drainInboxAsync()
                if self.tickCounter % 3 == 0 {
                    self.reconcileDispatchesAsync()
                }
                if self.tickCounter % 10 == 0 {
                    self.runFullDiscovery(isInitialSeed: false)
                }
                if self.tickCounter == 1 || self.tickCounter % 20 == 0 {
                    self.expireStaleTodosAsync(trigger: "timer")
                }
                if self.tickCounter % 20 == 0 {
                    self.checkMissedRuns()
                }
                if self.tickCounter == 5 || self.tickCounter % Self.todoPollIntervalTicks == 0 {
                    self.pollTodoCompletionsAsync(trigger: "timer")
                }
                self.recomputeRobot()
            }
        }
    }

    func reloadFromLocalState() {
        self.tasks = store.listTasks()
        self.events = store.listEvents(limit: 80)
        rebuildWeekEventsCache()
        loadTodosMarkdown()
        let savedDispatches = store.listTodoDispatches()
        self.dispatchesByKey = Dictionary(uniqueKeysWithValues: savedDispatches.map { ($0.todoKey, $0) })
        self.health = discovery.readLmemoryHealth(configuredVault: effectiveVaultPath)
        recomputeRobot()
        reconcileDispatchesAsync()
    }

    func refreshAllNow() {
        guard canPersistLocalRuns else {
            showInlineNotice(L10n.dispatchHistorySaveFailed(activeLanguage))
            return
        }
        isRefreshing = true
        runFullDiscovery(isInitialSeed: false)
        loadTodosMarkdown()
        let saved = store.listTodoDispatches()
        dispatchesByKey = Dictionary(uniqueKeysWithValues: saved.map { ($0.todoKey, $0) })
        refreshDispatchHistory()
        reconcileDispatchesAsync()
        expireStaleTodosAsync(trigger: "manual")
        pollTodoCompletionsAsync(trigger: "manual")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
            self?.isRefreshing = false
        }
    }

    private func rebuildWeekEventsCache() {
        let all = store.listAllRecentWeekEvents()
        self.weekEventsByTask = Dictionary(grouping: all, by: \.taskKey)
    }

    /// Returns 7 slots (oldest -> today) representing daily worst status for the 7-day rhythm strip.
    func sevenDayRhythm(for taskKey: String, now: Date = Date(), calendar: Calendar = .current) -> [RunStatus?] {
        let evs = weekEventsByTask[taskKey] ?? []
        let todayStart = calendar.startOfDay(for: now)
        var slots: [RunStatus?] = Array(repeating: nil, count: 7)
        for ev in evs {
            let d = Date(timeIntervalSince1970: TimeInterval(ev.occurredAt))
            let evDay = calendar.startOfDay(for: d)
            let diff = calendar.dateComponents([.day], from: evDay, to: todayStart).day ?? 99
            guard diff >= 0 && diff < 7 else { continue }
            let idx = 6 - diff
            slots[idx] = higherSeverity(slots[idx], ev.status)
        }
        return slots
    }

    private func higherSeverity(_ a: RunStatus?, _ b: RunStatus) -> RunStatus {
        func rank(_ s: RunStatus?) -> Int {
            switch s {
            case .error, .missed: return 5
            case .attention: return 4
            case .running: return 3
            case .success: return 2
            case .stopped, .unknown: return 1
            case nil: return 0
            }
        }
        return rank(b) >= rank(a) ? b : (a ?? b)
    }

    // MARK: - Discovery & Event Ingestion

    private func runFullDiscovery(isInitialSeed: Bool) {
        let disc = self.discovery
        let vault = self.config.vaultPath
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snap = disc.scanAll(deferInboxDeletion: true)
            let health = disc.readLmemoryHealth(configuredVault: vault)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.health = health
                var bySource: [TaskSource: Set<String>] = [
                    .antigravity: [], .codex: [], .claude: [], .workbuddy: [], .zcode: [], .launchd: []
                ]
                for t in snap.tasks {
                    self.store.upsertTask(t, preserveNotifyLevel: true)
                    bySource[t.source, default: []].insert(t.taskKey)
                }
                for (src, keys) in bySource {
                    self.store.markRemovedExcept(source: src, activeKeys: keys)
                }
                self.tasks = self.store.listTasks()

                for ev in snap.newEvents {
                    _ = self.ingestEvent(ev, suppressPopup: isInitialSeed)
                }
                self.ingestPendingInbox(snap.pendingInbox, suppressPopup: isInitialSeed)
                self.events = self.store.listEvents(limit: 80)
                self.rebuildWeekEventsCache()
                self.recomputeRobot()
            }
        }
    }

    private func drainInboxAsync() {
        let disc = self.discovery
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let incoming = disc.readPendingInbox()
            guard !incoming.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.ingestPendingInbox(incoming, suppressPopup: false)
                self.loadTodosMarkdown()
                self.events = self.store.listEvents(limit: 80)
                self.rebuildWeekEventsCache()
                self.recomputeRobot()
            }
        }
    }

    private func ingestPendingInbox(_ items: [PendingInboxEvent], suppressPopup: Bool) {
        guard canPersistLocalRuns else { return }
        for item in items {
            let result = ingestEvent(item.event, suppressPopup: suppressPopup)
            if result == .inserted || result == .duplicate {
                discovery.acknowledgeInboxFile(item.fileURL)
            }
        }
    }

    @discardableResult
    private func ingestEvent(_ ev: RunEvent, suppressPopup: Bool) -> EventInsertResult {
        let result = store.persistEvent(ev)
        guard result == .inserted else { return result }
        guard !suppressPopup else { return result }

        presentNotification(ev)
        return result
    }

    private func checkMissedRuns() {
        let now = Int64(Date().timeIntervalSince1970)
        let intervals = self.sleepIntervals
        let missed = MissedRunCalculator.findMissedTasks(
            tasks: tasks,
            now: now,
            wakeGraceUntil: wakeGraceUntil,
            overlappedSleepSeconds: { start, end in
                var total: Int64 = 0
                for (s0, s1) in intervals {
                    let lo = max(start, s0)
                    let hi = min(end, s1)
                    if hi > lo { total += (hi - lo) }
                }
                return total
            }
        )
        for task in missed {
            let due = task.nextDueAt ?? now
            let ev = RunEvent(
                eventId: "\(task.taskKey):missed:\(due)",
                taskKey: task.taskKey,
                taskName: task.displayName,
                source: task.source,
                status: .missed,
                summary: L10n.missedSummary(activeLanguage),
                logPath: task.configPath,
                occurredAt: now,
                createdAt: now
            )
            ingestEvent(ev, suppressPopup: false)
        }
        if !missed.isEmpty {
            events = store.listEvents(limit: 80)
            rebuildWeekEventsCache()
            recomputeRobot()
        }
    }

    // MARK: - Legacy .trigger & 每日待办.md Sync

    private var effectiveVaultPath: String { isolatedVault?.path ?? config.vaultPath }

    var todoMarkdownPath: String {
        let base = discovery.resolveVaultPath(configuredVault: effectiveVaultPath)
        guard !base.isEmpty else { return "" }
        return URL(fileURLWithPath: base).appendingPathComponent("05 时间日志/每日待办.md").path
    }

    private func checkTodoFileAndLegacyTrigger() {
        let fm = FileManager.default
        let todoPath = todoMarkdownPath
        if !todoPath.isEmpty,
           let mt = (try? fm.attributesOfItem(atPath: todoPath)[.modificationDate]) as? Date,
           mt != lastTodoMtime {
            loadTodosMarkdown()
            expireStaleTodosAsync(trigger: "file_change")
        }
        let legacyTrigger = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("projects/TodoNotch/.trigger").path
        if let tmt = (try? fm.attributesOfItem(atPath: legacyTrigger)[.modificationDate]) as? Date {
            if let prev = lastTriggerMtime, tmt != prev {
                lastTriggerMtime = tmt
                loadTodosMarkdown()
                if !isDNDActiveNow() {
                    onRequestShowMainPopup?()
                }
            } else if lastTriggerMtime == nil {
                lastTriggerMtime = tmt
            }
        }
    }

    func loadTodosMarkdown() {
        let previousCount = openTodoCount
        defer { if openTodoCount != previousCount { recomputeRobot() } }
        let path = todoMarkdownPath
        guard !path.isEmpty, let txt = try? String(contentsOfFile: path, encoding: .utf8) else {
            todos = []
            todoUpdatedLabel = path.isEmpty ? L10n.noVaultConfigured(activeLanguage) : L10n.noTodoFile(activeLanguage)
            return
        }
        lastTodoMtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
        let parsed = TodoMarkdownParser.parse(txt)
        todos = parsed.items
        todoUpdatedLabel = parsed.updatedLabel.isEmpty
            ? L10n.syncedLabel(activeLanguage)
            : L10n.updatedAt(parsed.updatedLabel, activeLanguage)
    }

    func toggleTodo(_ item: TodoItem) {
        markTodosDone([item])
    }

    // MARK: - One-Click Todo Dispatch & Conversation Tracking

    func toggleTodoSelection(_ item: TodoItem) {
        if dispatchesByKey[item.todoKey]?.status == .running {
            return
        }
        if selectedTodoKeys.contains(item.todoKey) {
            selectedTodoKeys.remove(item.todoKey)
        } else {
            selectedTodoKeys.insert(item.todoKey)
        }
    }

    func clearTodoSelection() {
        selectedTodoKeys.removeAll()
    }

    func markSelectedTodosDone() {
        markTodosDone((personalTodosOpen + projectTodosOpen).filter { selectedTodoKeys.contains($0.todoKey) })
    }

    private func markTodosDone(_ items: [TodoItem]) {
        guard !items.isEmpty else { return }
        defer {
            loadTodosMarkdown()
            recomputeRobot()
        }
        do {
            let completed = try TodoMarkdownFile.update(path: todoMarkdownPath, runningKeys: runningTodoKeysForWrite) { original, blocked in
                let rowsByKey = Dictionary(grouping: TodoMarkdownParser.parse(original).items, by: \.todoKey)
                let targets = items.compactMap { item -> TodoItem? in
                    guard !blocked.contains(item.todoKey), let matches = rowsByKey[item.todoKey], matches.count == 1,
                          let live = matches.first, !live.done, live.section == item.section, live.project == item.project,
                          TodoMarkdownParser.todoMainText(live.text) == TodoMarkdownParser.todoMainText(item.text)
                    else { return nil }
                    return live
                }
                var updated = original
                var written = Set<String>()
                for row in targets where !written.contains(row.todoKey) {
                    if let next = TodoMarkdownParser.toggleLine(in: updated, lineIndex: row.id) {
                        updated = next
                        written.insert(row.todoKey)
                    }
                }
                return (updated, written)
            }
            if completed.isEmpty { showInlineNotice(L10n.todoWritebackFailed(activeLanguage)) }
            selectedTodoKeys.subtract(completed)
        } catch {
            showInlineNotice(L10n.todoWritebackFailed(activeLanguage))
        }
    }

    // MARK: - 5-Minute Todo Completion Polling

    private func loadTodoPollFingerprints() {
        guard let raw = store.getAllSettings()[Self.todoPollFingerprintsSettingKey],
              let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        todoPollFingerprints = map
    }

    private func persistTodoPollFingerprints(_ confirmed: [String: String]) -> Bool {
        guard !confirmed.isEmpty else { return true }
        let updated = todoPollFingerprints.merging(confirmed) { _, fresh in fresh }
        guard let data = try? JSONEncoder().encode(updated),
              let json = String(data: data, encoding: .utf8),
              store.setSetting(Self.todoPollFingerprintsSettingKey, value: json)
        else { return false }
        todoPollFingerprints = updated
        return true
    }

    private func runningTodoKeysForWrite() throws -> Set<String> {
        guard let persisted = store.listTodoDispatchesChecked() else { throw CocoaError(.fileReadUnknown) }
        let active = (Array(dispatchesByKey.values) + persisted).filter {
            $0.status == .running || $0.status == .stopping
        }
        return stoppingKeys.union(active.map(\.todoKey))
    }

    // MARK: - Stale Todo Auto-Complete

    func adjustTodoAutoCompleteDays(_ delta: Int) {
        let current = TodoStalePolicy.parseDays(todoAutoCompleteDaysDraft, lang: activeLanguage).days
            ?? TodoStalePolicy.clampDays(config.todoAutoCompleteDays)
        let next = TodoStalePolicy.clampDays(current + delta)
        lastSyncedAutoCompleteDays = next
        config.todoAutoCompleteDays = next
        todoAutoCompleteDaysDraft = "\(next)"
        todoAutoCompleteErrorMsg = ""
        if settingsErrorField == .todoAutoCompleteDays {
            settingsErrorField = nil
        }
    }

    private func loadTodoFirstSeen() {
        guard let raw = store.getAllSettings()[Self.todoFirstSeenSettingKey],
              let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: Int64].self, from: data) else {
            return
        }
        todoFirstSeenByKey = map
    }

    private func persistTodoFirstSeen(_ map: [String: Int64]) -> Bool {
        guard let data = try? JSONEncoder().encode(map),
              let json = String(data: data, encoding: .utf8),
              store.setSetting(Self.todoFirstSeenSettingKey, value: json) else {
            return false
        }
        todoFirstSeenByKey = map
        return true
    }

    func expireStaleTodosAsync(
        trigger: String,
        now: Int64? = nil,
        sessionMtimeResolver: TodoStaleExpiration.SessionMtimeResolver? = nil,
        onComplete: (@MainActor (TodoStaleExpirationResult?) -> Void)? = nil
    ) {
        guard canPersistLocalRuns, config.todoAutoCompleteEnabled, sleepStartedAt == nil else {
            onComplete?(nil)
            return
        }
        let path = todoMarkdownPath
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            onComplete?(nil)
            return
        }
        if isExpiringStaleTodos {
            pendingStaleExpireTrigger = trigger
            onComplete?(nil)
            return
        }
        guard let initialRunningKeys = try? runningTodoKeysForWrite() else {
            store.appendAudit(action: "todo_stale_auto_complete", target: path, result: "error",
                              detail: "[\(trigger)] cannot read dispatch state")
            onComplete?(nil)
            return
        }

        isExpiringStaleTodos = true
        let days = config.todoAutoCompleteDays
        let dispatchesSnapshot = dispatchesByKey
        let firstSeenSnapshot = todoFirstSeenByKey
        let vault = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent().path
        let home = discovery.homeDir
        let effectiveNow = now ?? Int64(Date().timeIntervalSince1970)
        let resolver = sessionMtimeResolver ?? TodoStaleExpiration.resolveLatestSessionMtime
        let dbStore = store

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = Result {
                try TodoStaleExpiration.expireStaleTodos(
                    path: path,
                    enabled: true,
                    days: days,
                    dispatchesByKey: dispatchesSnapshot,
                    firstSeenByKey: firstSeenSnapshot,
                    vaultPath: vault,
                    homeDir: home,
                    now: effectiveNow,
                    sessionMtimeResolver: resolver,
                    runningTodoKeys: {
                        guard let persisted = dbStore.listTodoDispatchesChecked() else {
                            throw CocoaError(.fileReadUnknown)
                        }
                        let liveActive = persisted.filter { $0.status == .running || $0.status == .stopping }.map(\.todoKey)
                        return initialRunningKeys.union(liveActive)
                    }
                )
            }
            Task { @MainActor [weak self] in
                guard let self else {
                    onComplete?(nil)
                    return
                }
                self.finishStaleTodoExpiration(
                    path: path,
                    trigger: trigger,
                    days: days,
                    result: outcome,
                    onComplete: onComplete
                )
            }
        }
    }

    private func finishStaleTodoExpiration(
        path: String,
        trigger: String,
        days: Int,
        result: Result<TodoStaleExpirationResult, Error>,
        onComplete: (@MainActor (TodoStaleExpirationResult?) -> Void)?
    ) {
        isExpiringStaleTodos = false
        let nextTrigger = pendingStaleExpireTrigger
        pendingStaleExpireTrigger = nil

        var completedResult: TodoStaleExpirationResult?
        switch result {
        case .success(let res):
            completedResult = res
            var auditStatus = "ok"
            if path == todoMarkdownPath {
                if res.firstSeenChanged && !persistTodoFirstSeen(res.updatedFirstSeen) {
                    auditStatus = "error"
                }
                if !res.completedKeys.isEmpty {
                    let labels = todos.filter { res.completedKeys.contains($0.todoKey) }.map { item in
                        item.project.isEmpty ? TodoMarkdownParser.todoMainText(item.text) : "[\(item.project)]"
                    }
                    selectedTodoKeys.subtract(res.completedKeys)
                    loadTodosMarkdown()
                    recomputeRobot()
                    if !isDNDActiveNow() {
                        triggerLightToast(
                            title: L10n.staleAutoCompletedTodosTitle(res.completedKeys.count, activeLanguage),
                            summary: L10n.autoCompletedTodosSummary(labels, activeLanguage)
                        )
                    }
                }
            }
            store.appendAudit(
                action: "todo_stale_auto_complete",
                target: path,
                result: auditStatus,
                detail: "[\(trigger)] days=\(days) completed=\(res.completedKeys.count)"
            )
        case .failure(let error):
            store.appendAudit(
                action: "todo_stale_auto_complete",
                target: path,
                result: "error",
                detail: "[\(trigger)] failed: \(type(of: error))"
            )
        }

        onComplete?(completedResult)
        if let nextTrigger {
            expireStaleTodosAsync(trigger: nextTrigger)
        }
    }

    func pollTodoCompletionsAsync(trigger: String) {
        guard canPersistLocalRuns, !isPollingTodoCompletions, sleepStartedAt == nil else { return }
        let path = todoMarkdownPath
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
        guard let runningKeys = try? runningTodoKeysForWrite() else {
            store.appendAudit(action: "todo_poll_check", target: "", result: "error", detail: "Cannot read dispatch state")
            return
        }

        isPollingTodoCompletions = true
        let vault = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent().path
        let prevFingerprints = todoPollFingerprints
        let home = discovery.homeDir
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let target = URL(fileURLWithPath: path)
                let markdown = try String(contentsOf: target, encoding: .utf8)
                let createdAt = (try? target.resourceValues(forKeys: [.creationDateKey]).creationDate)
                    .map { Int64($0.timeIntervalSince1970) } ?? ConversationTracker.fileMtime(path)
                let baseline = TodoCompletionPoller.parseTodoBaselineTimestamp(
                    markdown: markdown, fileMtime: createdAt, overlapSeconds: 0
                )
                let candidates = try TodoCompletionPoller.collectPollCandidates(
                    markdown: markdown, runningTodoKeys: runningKeys, baselineTs: max(0, baseline - 600),
                    discoverySince: baseline, previousFingerprints: prevFingerprints, vaultPath: vault, homeDir: home
                )
                let result = TodoCompletionPoller.verifyCandidates(candidates: candidates)
                Task { @MainActor [weak self] in
                    self?.finishTodoPoll(path: path, trigger: trigger, candidates: candidates, result: result)
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isPollingTodoCompletions = false
                    self.store.appendAudit(action: "todo_poll_check", target: "scan_todos.py", result: "error",
                                           detail: "[\(trigger)] evidence scan failed: \(type(of: error))")
                }
            }
        }
    }

    private func finishTodoPoll(path: String, trigger: String, candidates: [TodoEvidencePacket], result: TodoCompletionPollResult) {
        defer { isPollingTodoCompletions = false }
        guard path == todoMarkdownPath, sleepStartedAt == nil else { return }
        do {
            let applied = try TodoCompletionPoller.writeVerifiedPoll(path: path, candidates: candidates, result: result) {
                try runningTodoKeysForWrite()
            }
            let saved = persistTodoPollFingerprints(applied.fingerprints)
            let changed = applied.completedKeys.count + applied.progressCount + applied.newCount
            if changed > 0 {
                let labels = todos.filter { applied.completedKeys.contains($0.todoKey) }.map { "[\($0.project)]" }
                selectedTodoKeys.subtract(applied.completedKeys)
                loadTodosMarkdown()
                recomputeRobot()
                if !applied.completedKeys.isEmpty && !isDNDActiveNow() {
                    triggerLightToast(
                        title: L10n.autoCompletedTodosTitle(applied.completedKeys.count, activeLanguage),
                        summary: L10n.autoCompletedTodosSummary(labels, activeLanguage)
                    )
                }
            }
            let status = !saved ? "error" : (result.errorDetail.isEmpty ? "ok" : (result.verdicts.isEmpty ? "error" : "partial"))
            store.appendAudit(
                action: "todo_poll_check", target: result.attemptedCLIs.joined(separator: ","),
                result: status,
                detail: "[\(trigger)] candidates=\(candidates.count) confirmed=\(applied.fingerprints.count) completed=\(applied.completedKeys.count) progress=\(applied.progressCount) new=\(applied.newCount)"
            )
        } catch {
            store.appendAudit(action: "todo_poll_check", target: result.cliUsed, result: "error",
                              detail: "[\(trigger)] checklist write or status confirmation failed")
        }
    }

    func dispatchSelectedTodos() {
        let openItems = personalTodosOpen + projectTodosOpen
        let toDispatch = openItems.filter { selectedTodoKeys.contains($0.todoKey) }
        selectedTodoKeys.removeAll()
        for item in toDispatch { dispatchTodo(item) }
    }

    func dispatchTodo(_ item: TodoItem) {
        selectedTodoKeys.remove(item.todoKey)
        startLocalRun(.todo(item))
    }

    func toggleConversationDrawer(for item: TodoItem) {
        if expandedTodoKey == item.todoKey {
            expandedTodoKey = nil
            return
        }
        expandedTodoKey = item.todoKey
        loadConversationTurnsAsync(for: item, dispatch: dispatchesByKey[item.todoKey])
    }

    func openConversationFile(for item: TodoItem) {
        let vault = config.vaultPath
        let dispatch = dispatchesByKey[item.todoKey]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let target = TodoTargetResolver.resolve(item: item, vaultPath: vault)
            let candidates = [
                dispatch?.transcriptPath ?? "",
                target.transcriptPath,
                dispatch?.logPath ?? "",
                target.excerptPath
            ]
            let chosen = candidates.first { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? ""
            Task { @MainActor [weak self] in
                self?.openFileSafely(chosen)
            }
        }
    }

    func openCodexTodoThread(_ dispatch: TodoDispatchRecord) async {
        guard dispatch.agent == "codex",
              let url = DesktopNavigationRules.codexThreadURL(sessionId: dispatch.sessionId) else { return }
        let (_, outcome) = await DesktopTaskNavigation.openCodexLink(url)
        guard outcome != .cancelled else { return }
        guard outcome == .accepted else {
            showInlineNotice(L10n.codexTodoThreadOpenFailed(outcome, activeLanguage))
            return
        }
        let current = dispatchesByKey[dispatch.todoKey].flatMap { $0.sessionId == dispatch.sessionId ? $0 : nil }
        let active = dispatchesByKey.values.first {
            $0.agent == "codex" && $0.sessionId.caseInsensitiveCompare(dispatch.sessionId) == .orderedSame
                && ($0.status == .running || $0.status == .stopping)
        }
        if let record = active ?? current, let message = L10n.codexTodoThreadNotice(record, activeLanguage) {
            showDesktopNavigationToast(title: L10n.openCodexTodoThread(activeLanguage), message: message,
                                       presentation: .warningToast)
        }
    }

    private func loadConversationTurnsAsync(for item: TodoItem, dispatch: TodoDispatchRecord?) {
        let vault = config.vaultPath
        let todoKey = item.todoKey
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let target = TodoTargetResolver.resolve(item: item, vaultPath: vault)
            let agent = dispatch?.agent ?? target.agent
            let transcript = (dispatch?.transcriptPath.isEmpty == false) ? dispatch!.transcriptPath : target.transcriptPath
            let logPath = dispatch?.logPath ?? ""
            let turns = ConversationTracker.readConversationTurns(
                agent: agent,
                transcriptPath: transcript,
                excerptPath: target.excerptPath,
                logPath: logPath,
                maxTurns: 6,
                fallbackPrompt: dispatch?.todoText ?? TodoMarkdownParser.stripSourceSuffix(item.text)
            )
            Task { @MainActor [weak self] in
                self?.conversationTurnsByKey[todoKey] = turns
            }
        }
    }

    // MARK: - Manual Scheduled Task Execution & Tracking

    func canRunScheduledTask(_ task: MonitoredTask) -> Bool {
        RetryRules.supportedSources.contains(task.source) && task.sourceStatus != "removed" && !task.configPath.isEmpty
    }

    func dispatchScheduledTask(_ task: MonitoredTask) {
        guard canRunScheduledTask(task) else { return }
        startLocalRun(.scheduled(task))
    }

    private enum LocalRunTarget: Sendable {
        case todo(TodoItem)
        case scheduled(MonitoredTask)

        var scheduledTask: MonitoredTask? {
            if case .scheduled(let task) = self { return task }
            return nil
        }
    }

    private func startLocalRun(_ target: LocalRunTarget, parent: RunEvent? = nil, confirmedRiskMessage: String? = nil) {
        guard canPersistLocalRuns else {
            if let parent { attemptingRetryEventIds.remove(parent.eventId) }
            showInlineNotice(L10n.dispatchHistorySaveFailed(activeLanguage))
            return
        }
        let key: String
        let title: String
        let text: String
        let agent: String
        let identity: String
        switch target {
        case .todo(let item):
            (key, title, text, agent) = (
                item.todoKey, item.project, TodoMarkdownParser.stripSourceSuffix(item.text),
                item.sources.last?.agent ?? "antigravity"
            )
            identity = TodoMarkdownParser.retryIdentity(item)
        case .scheduled(let task):
            (key, title, text, agent) = (task.taskKey, task.displayName, task.displayName, task.source.rawValue)
            identity = ""
        }
        let now = Int64(Date().timeIntervalSince1970)
        let placeholder = TodoDispatchRecord(
            todoKey: key, dispatchId: UUID().uuidString.lowercased(), project: title, todoText: text,
            agent: agent, sessionId: "", cwd: "", status: .running, dispatchedAt: now, updatedAt: now,
            todoIdentity: identity
        )
        let store = self.store
        let discovery = self.discovery
        let runner = dispatchRunner
        let path = todoMarkdownPath
        let vault = config.vaultPath
        let logDir = discovery.homeDir.appendingPathComponent("Library/Application Support/TodoNotch/dispatch-logs")
        let lang = activeLanguage
        let eventKey = target.scheduledTask == nil ? "dispatch:\(key)" : key

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var checkedTarget: LocalRunTarget?
            let request = LocalAdmitRequest(
                placeholder: placeholder, taskKey: eventKey, parentEventId: parent?.eventId,
                confirmedRiskMessage: confirmedRiskMessage, lang: lang,
                hasUnconfirmedReceipt: { record in
                    record.agent == "antigravity" && TodoDispatchRunner.readBridgeResult(
                        bridgeDir: TodoDispatchRunner.defaultBridgeDir(homeDir: discovery.homeDir), dispatchId: record.dispatchId
                    )?.terminalFailure == .pendingConfirmation
                },
                matchesOriginalTarget: { current in
                    if parent != nil, case .todo(let item) = checkedTarget {
                        return TodoMarkdownParser.isOriginalTodo(item, dispatch: current)
                    }
                    return true
                }
            ) {
                switch target {
                case .todo(let selection):
                    guard let markdown = try? String(contentsOfFile: path, encoding: .utf8),
                          let item = TodoMarkdownParser.currentOpenTodo(in: markdown, todoKey: key, selection: parent == nil ? selection : nil)
                    else { return (false, false, false) }
                    let resolved = TodoTargetResolver.resolve(item: item, vaultPath: vault, homeDir: discovery.homeDir)
                    checkedTarget = .todo(item)
                    return (true, discovery.conversationIsInFlight(resolved), false)
                case .scheduled(let task):
                    guard let source = discovery.scheduledTaskForAdmission(task) else { return (false, false, false) }
                    checkedTarget = .scheduled(source.task)
                    let readable = TodoDispatchRunner.extractScheduledTaskSpec(
                        task: source.task, homeDir: discovery.homeDir
                    ) != nil
                    return (readable, source.busy, source.task.sourceStatus == "active")
                }
            }
            let onStarted: @Sendable (TodoDispatchRecord) -> Void = { [weak self] record in
                Task { @MainActor [weak self] in self?.receiveStarted(record) }
            }
            let outcome = LocalRunCoordinator.begin(store: store, request: request,
                                                    todoPath: target.scheduledTask == nil ? path : nil) {
                guard let checkedTarget else { return false }
                let onCompleted: @Sendable (TodoDispatchRecord) -> Void = { [weak self] record in
                    Task { @MainActor [weak self] in
                        self?.receiveCompletion(record, for: checkedTarget)
                    }
                }
                switch checkedTarget {
                case .todo(let item):
                    return runner.dispatch(
                        item: item, vaultPath: vault, logDir: logDir, dispatchId: placeholder.dispatchId,
                        requireDesktopSession: true, onStarted: onStarted, onCompleted: onCompleted
                    )
                case .scheduled(let task):
                    return runner.dispatchScheduledTask(
                        task: task, logDir: logDir, homeDir: discovery.homeDir, dispatchId: placeholder.dispatchId,
                        requireDesktopSession: true, onStarted: onStarted, onCompleted: onCompleted
                    )
                }
            }
            Task { @MainActor [weak self] in
                self?.noteAdmit(outcome, taskKey: key, parentEventId: parent?.eventId)
            }
        }
    }

    private func receiveStarted(_ record: TodoDispatchRecord, stopRequestId: String? = nil) {
        let stamp = UUID()
        pendingStartReceipts[record.todoKey] = stamp
        let token = stopRequestId ?? (record.stopRequestId.isEmpty ? nil : record.stopRequestId)
        saveStarted(record, stopRequestId: token, stamp: stamp, attempt: 0)
    }

    private func saveStarted(_ record: TodoDispatchRecord, stopRequestId: String?, stamp: UUID, attempt: Int) {
        let key = record.todoKey
        guard pendingStartReceipts[key] == stamp else { return }
        let stopRejected = !record.summary.isEmpty
        if store.updateRunningDispatch(record, stopRejected: stopRejected, stopRequestId: stopRequestId),
           let saved = store.getTodoDispatch(todoKey: key), saved.dispatchId == record.dispatchId {
            pendingStartReceipts.removeValue(forKey: key)
            dispatchesByKey[key] = saved
            if stopRejected {
                stoppingKeys.remove(key)
                showInlineNotice(L10n.stopFailedNotice(activeLanguage))
            }
            recomputeRobot()
            return
        }
        guard attempt < 3, let current = store.getTodoDispatch(todoKey: key),
              current.dispatchId == record.dispatchId, current.status == .running || current.status == .stopping else {
            pendingStartReceipts.removeValue(forKey: key)
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1 << attempt))
            self?.saveStarted(record, stopRequestId: stopRequestId, stamp: stamp, attempt: attempt + 1)
        }
    }

    private func receiveCompletion(_ record: TodoDispatchRecord, for target: LocalRunTarget) {
        var finished = record
        if finished.status == .stopped {
            finished.summary = L10n.taskStoppedSummary(activeLanguage)
        }
        guard commitTerminal(finished, task: target.scheduledTask) else { return }
        store.appendAudit(
            action: finished.status == .stopped ? "dispatch_stop" : "local_dispatch",
            target: finished.dispatchId, result: finished.status.rawValue, detail: finished.failureCode
        )
        switch target {
        case .todo(let item):
            if expandedTodoKey == item.todoKey {
                loadConversationTurnsAsync(for: item, dispatch: finished)
            }
        case .scheduled(let task):
            loadTaskConversationTurnsAsync(for: task, dispatch: finished)
        }
    }

    private func dispatchRunEvent(_ record: TodoDispatchRecord, task: MonitoredTask?) -> RunEvent? {
        let runStatus: RunStatus
        switch record.status {
        case .completed: runStatus = .success
        case .needsAttention: runStatus = .attention
        case .failed: runStatus = .error
        case .stopped: runStatus = .stopped
        case .running, .stopping: return nil
        }
        let isScheduled = task != nil || record.todoKey.hasPrefix("\(record.agent):")
        return RunEvent(
            eventId: "dispatch:\(record.dispatchId)",
            taskKey: isScheduled ? record.todoKey : "dispatch:\(record.todoKey)",
            taskName: task?.displayName ?? (isScheduled ? record.project : "[\(record.project)] \(L10n.speakerAgent(record.agent))"),
            source: task?.source ?? TaskSource(rawValue: record.agent) ?? .custom,
            status: runStatus,
            summary: LocalFailureCode(rawValue: record.failureCode).map { LocalFailureCatalog.sentence($0, lang: activeLanguage) }
                ?? L10n.dispatchDoneSummary(record.status, summary: record.summary, lang: activeLanguage),
            artifactPath: record.transcriptPath,
            logPath: record.logPath,
            isRead: runStatus == .stopped
                || record.failureCode == LocalFailureCode.pendingConfirmation.rawValue,
            occurredAt: record.updatedAt,
            createdAt: Int64(Date().timeIntervalSince1970),
            failureCode: record.failureCode.isEmpty ? nil : record.failureCode,
            failureDetail: record.failureDetail.isEmpty ? nil : record.failureDetail,
            retryOfEventId: record.parentEventId.isEmpty ? nil : record.parentEventId
        )
    }

    /// A failed write can retry the local receipt, never the runner.
    @discardableResult
    private func commitTerminal(_ record: TodoDispatchRecord, task: MonitoredTask? = nil, attempt: Int = 0) -> Bool {
        guard let event = dispatchRunEvent(record, task: task) else { return false }
        let isCurrent: Bool
        let notify: Bool
        switch store.finishDispatch(record, event: event) {
        case .applied(let first):
            isCurrent = true
            notify = first
            if let saved = store.getTodoDispatch(todoKey: record.todoKey), saved.dispatchId == record.dispatchId {
                dispatchesByKey[record.todoKey] = saved
                stoppingKeys.remove(record.todoKey)
            }
        case .historyOnly(let first):
            isCurrent = false
            notify = first
        case .unchanged:
            return false
        case .failed:
            showInlineNotice(L10n.dispatchHistorySaveFailed(activeLanguage))
            if attempt < 3 {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1 << attempt))
                    self?.commitTerminal(record, task: task, attempt: attempt + 1)
                }
            }
            return false
        }
        refreshDispatchHistory()
        if notify, let saved = store.event(eventId: event.eventId) {
            presentNotification(saved)
        }
        return isCurrent
    }

    private func refreshDispatchHistory() {
        events = store.listEvents(limit: 80)
        rebuildWeekEventsCache()
        recomputeRobot()
    }

    private func presentNotification(_ ev: RunEvent) {
        let taskLevel = tasks.first(where: { $0.taskKey == ev.taskKey })?.notifyLevel ?? .normal
        let action = NotificationPolicy.decide(eventStatus: ev.status, taskLevel: taskLevel, isDND: isDNDActiveNow())
        switch action {
        case .silentOnly:
            break
        case .lightToast:
            recentSuccessUntil = Date().addingTimeInterval(5.5)
            recomputeRobot()
            triggerLightToast(
                title: L10n.displayTaskName(ev.taskName, source: ev.source, lang: activeLanguage),
                summary: L10n.displayEventSummary(ev.summary, status: ev.status, lang: activeLanguage)
            )
        case .fullPopup(let pushExternal):
            onRequestShowMainPopup?()
            if pushExternal {
                let lang = activeLanguage
                Task.detached { [pushDispatcher] in
                    await pushDispatcher.dispatch(event: ev, lang: lang)
                }
            }
        }
    }

    private func noteAdmit(_ outcome: LocalAdmitResult, taskKey: String, parentEventId: String?) {
        if let parentEventId { attemptingRetryEventIds.remove(parentEventId) }
        let current = store.getTodoDispatch(todoKey: taskKey)
        switch outcome {
        case .admitted:
            break
        case .alreadyRunning(let dispatchId):
            if let current, current.dispatchId == dispatchId, current.status == .needsAttention {
                showInlineNotice(L10n.todoCardDispatchLabel(current, activeLanguage))
            } else {
                showInlineNotice(RetryNotices.alreadyRunning(activeLanguage))
            }
        case .runnerRejected:
            showInlineNotice(LocalFailureCatalog.sentence(.rejected, lang: activeLanguage))
        case .stale:
            showInlineNotice(RetryNotices.stale(activeLanguage))
        case .needsRiskConfirm(let message):
            if let parentEventId { retryConfirm = RetryConfirmState(eventId: parentEventId, message: message) }
            return
        case .blocked(.externalBusy):
            showInlineNotice(RetryNotices.alreadyRunning(activeLanguage))
        case .blocked(.pendingConfirmation):
            showInlineNotice(LocalFailureCatalog.sentence(.pendingConfirmation, lang: activeLanguage))
        case .blocked:
            showInlineNotice(L10n.retryTargetUnavailable(activeLanguage))
        case .rejected:
            showInlineNotice(L10n.dispatchHistorySaveFailed(activeLanguage))
        }
        dispatchesByKey[taskKey] = current
        refreshDispatchHistory()
    }

    func event(eventId: String) -> RunEvent? {
        events.first(where: { $0.eventId == eventId }) ?? store.event(eventId: eventId)
    }

    func failureReason(for event: RunEvent) -> String? {
        FailurePresentation.sentence(for: event, local: store.isLocalDispatchEvent(event), lang: activeLanguage)
    }

    func liveDispatch(for event: RunEvent) -> TodoDispatchRecord? {
        let key = event.taskKey.hasPrefix("dispatch:") ? String(event.taskKey.dropFirst("dispatch:".count)) : event.taskKey
        return dispatchesByKey[key]
    }

    func canRetry(_ event: RunEvent) -> Bool {
        event.status == .error && event.retryDispatchId == nil && !RetryRules.isUnconfirmed(event)
            && store.isLocalDispatchEvent(event) && retryTarget(for: event) != nil
    }

    func retryFailedEvent(_ event: RunEvent, confirmedRiskMessage: String? = nil) {
        guard retryConfirm == nil, !attemptingRetryEventIds.contains(event.eventId) else { return }
        guard let target = retryTarget(for: event) else {
            showInlineNotice(L10n.retryTargetUnavailable(activeLanguage))
            return
        }
        attemptingRetryEventIds.insert(event.eventId)
        startLocalRun(target, parent: event, confirmedRiskMessage: confirmedRiskMessage)
    }

    func confirmPendingRetry() {
        guard let pending = retryConfirm else { return }
        retryConfirm = nil
        guard let event = store.event(eventId: pending.eventId) else {
            showInlineNotice(RetryNotices.stale(activeLanguage))
            return
        }
        retryFailedEvent(event, confirmedRiskMessage: pending.message)
    }

    func cancelPendingRetry() { retryConfirm = nil }

    /// Both keyboard entry points dismiss only the topmost layer.
    func dismissOverlayLayer() -> Bool {
        if retryConfirm != nil {
            cancelPendingRetry()
        } else if openSettingsDropdownID != nil {
            openSettingsDropdownID = nil
        } else {
            return false
        }
        return true
    }

    private func retryTarget(for event: RunEvent) -> LocalRunTarget? {
        if event.taskKey.hasPrefix("dispatch:") {
            let key = String(event.taskKey.dropFirst("dispatch:".count))
            let matches = (personalTodosOpen + projectTodosOpen).filter { $0.todoKey == key }
            return matches.count == 1 ? .todo(matches[0]) : nil
        }
        return tasks.first(where: { $0.taskKey == event.taskKey && canRunScheduledTask($0) }).map(LocalRunTarget.scheduled)
    }

    func canStopDispatchDirectly(_ dispatch: TodoDispatchRecord?) -> Bool {
        guard let dispatch, dispatch.status == .running else { return false }
        if dispatchRunner.isActive(recordKey: dispatch.todoKey, dispatchId: dispatch.dispatchId) {
            return true
        }
        return dispatch.agent == "antigravity" && dispatch.pid == 0
            && TodoDispatchRunner.canStopAntigravityBridgeDispatch(
                dispatchId: dispatch.dispatchId, bridgeDir: TodoDispatchRunner.defaultBridgeDir(homeDir: discovery.homeDir)
            )
    }

    func stopDispatch(forKey key: String) {
        guard let rec = dispatchesByKey[key],
              rec.status == .running,
              !stoppingKeys.contains(key) else { return }
        guard canStopDispatchDirectly(rec) else {
            showInlineNotice(L10n.stopFailedNotice(activeLanguage))
            return
        }
        let stopId = rec.agent == "antigravity" ? UUID().uuidString.lowercased() : nil
        guard store.markDispatchStopping(todoKey: key, dispatchId: rec.dispatchId, stopRequestId: stopId) else {
            showInlineNotice(L10n.stopFailedNotice(activeLanguage))
            return
        }
        var stopping = rec
        stopping.status = .stopping
        stopping.stopRequestId = stopId ?? ""
        dispatchesByKey[key] = stopping
        stoppingKeys.insert(key)

        if dispatchRunner.cancel(recordKey: key, dispatchId: rec.dispatchId, stopRequestId: stopId) {
            return
        }
        if rec.agent == "antigravity",
           TodoDispatchRunner.requestAntigravityBridgeStop(
               dispatchId: rec.dispatchId, bridgeDir: TodoDispatchRunner.defaultBridgeDir(homeDir: discovery.homeDir),
               requestId: stopId
           ) != nil {
            return
        }
        stoppingKeys.remove(key)
        if store.revertDispatchStopping(todoKey: key, dispatchId: rec.dispatchId) {
            var running = rec
            running.status = .running
            dispatchesByKey[key] = running
        }
        showInlineNotice(L10n.stopFailedNotice(activeLanguage))
    }

    func loadTaskConversationTurnsAsync(for task: MonitoredTask, dispatch: TodoDispatchRecord? = nil) {
        let rec = dispatch ?? dispatchesByKey[task.taskKey]
        guard let rec else { return }
        let key = task.taskKey
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let turns = ConversationTracker.readConversationTurns(
                agent: rec.agent,
                transcriptPath: rec.transcriptPath,
                excerptPath: "",
                logPath: rec.logPath,
                maxTurns: 6,
                fallbackPrompt: rec.todoText
            )
            Task { @MainActor [weak self] in
                self?.conversationTurnsByKey[key] = turns
            }
        }
    }

    private nonisolated static func antigravityTranscriptPath(_ conversationId: String, home: URL) -> String? {
        guard UUID(uuidString: conversationId) != nil else { return nil }
        return home.appendingPathComponent(".gemini/antigravity/brain/\(conversationId)/.system_generated/logs/transcript.jsonl").path
    }

    private nonisolated static func bridgeRunOutcome(
        _ result: TodoDispatchRunner.BridgeResult, transcriptPath: String, lang: AppLanguage
    ) -> (status: TodoDispatchStatus, summary: String, failure: LocalFailureCode?)? {
        switch result.status {
        case "stopped":
            return (.stopped, L10n.taskStoppedSummary(lang), nil)
        case "failed", "unconfirmed":
            guard let failure = result.terminalFailure else { return nil }
            return (failure == .pendingConfirmation ? .needsAttention : .failed, "", failure)
        case "completed":
            let completion = TodoDispatchRunner.antigravityCompletion(result, transcriptPath: transcriptPath)
            if completion.summary == TodoDispatchRunner.missingAntigravityReplySummary {
                return (.needsAttention, "", .pendingConfirmation)
            }
            return (completion.status, completion.summary, completion.status == .needsAttention ? .awaitingUser : nil)
        default: return nil
        }
    }

    func reconcileDispatchesAsync() {
        let store = self.store
        let runner = dispatchRunner
        let lang = activeLanguage
        let home = discovery.homeDir
        let bridgeDir = TodoDispatchRunner.defaultBridgeDir(homeDir: home)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let candidates = store.listTodoDispatches().filter {
                $0.status == .running || $0.status == .stopping || $0.status == .needsAttention
                    || RetryRules.isUnconfirmed($0)
            }
            let tracked = Set(candidates.map(\.dispatchId))
            let now = Int64(Date().timeIntervalSince1970)
            var updates: [TodoDispatchRecord] = []
            var recoveredStarts: [TodoDispatchRecord] = []
            var resumedRuns: [(TodoDispatchRecord, String?)] = []
            var stopRejected: [(TodoDispatchRecord, String)] = []
            let historicalRepairs = store.listUnconfirmedAntigravityHistory().compactMap { event -> RunEvent? in
                guard let id = RetryRules.dispatchId(for: event), !tracked.contains(id),
                      let receipt = TodoDispatchRunner.readBridgeResult(bridgeDir: bridgeDir, dispatchId: id) else { return nil }
                let path = Self.antigravityTranscriptPath(receipt.conversationId, home: home) ?? event.artifactPath
                guard let outcome = Self.bridgeRunOutcome(receipt, transcriptPath: path, lang: lang),
                      outcome.failure != .pendingConfirmation else { return nil }
                let status: RunStatus = outcome.status == .stopped ? .stopped :
                    (outcome.status == .failed ? .error : outcome.status == .needsAttention ? .attention : .success)
                return RunEvent(
                    eventId: event.eventId, taskKey: event.taskKey, taskName: event.taskName, source: event.source,
                    status: status,
                    summary: outcome.failure.map { LocalFailureCatalog.sentence($0, lang: lang) } ?? outcome.summary,
                    artifactPath: path, logPath: event.logPath, occurredAt: receipt.updatedAt ?? now,
                    failureCode: outcome.failure?.rawValue
                )
            }
            for var record in candidates {
                guard !runner.isActive(recordKey: record.todoKey, dispatchId: record.dispatchId) else { continue }
                let pending = RetryRules.isUnconfirmed(record)
                if record.agent == "antigravity",
                   record.status != .needsAttention || pending,
                   let receipt = TodoDispatchRunner.readBridgeResult(bridgeDir: bridgeDir, dispatchId: record.dispatchId) {
                    if let path = Self.antigravityTranscriptPath(receipt.conversationId, home: home) {
                        record.sessionId = receipt.conversationId
                        record.transcriptPath = path
                    }
                    if let outcome = Self.bridgeRunOutcome(receipt, transcriptPath: record.transcriptPath, lang: lang) {
                        record.status = outcome.status
                        record.summary = outcome.summary
                        record.failureCode = ""
                        record.failureDetail = ""
                        record.executionStarted = record.executionStarted || receipt.executionStarted
                        if let failure = outcome.failure { record = record.recordingFailure(failure) }
                        if outcome.failure == .awaitingUser, let evidence = receipt.replyEvidence,
                           let offset = Int64(exactly: evidence.offset), offset <= Int64.max - Int64(evidence.length) {
                            record.waitingReplyOffset = offset + Int64(evidence.length)
                        }
                        record.updatedAt = max(record.dispatchedAt, receipt.updatedAt ?? now)
                        record.lastTranscriptMtime = ConversationTracker.fileMtime(record.transcriptPath)
                        record.pid = 0
                        updates.append(record)
                        continue
                    }
                    let currentOwner = TodoDispatchRunner.isAntigravityBridgeHealthy(
                        bridgeDir: bridgeDir, now: now, expectedInstance: receipt.bridgeInstance
                    )
                    if pending, currentOwner, receipt.status == "running" {
                        record.updatedAt = now
                        record.lastTranscriptMtime = ConversationTracker.fileMtime(record.transcriptPath)
                        record.executionStarted = true
                        resumedRuns.append((record, receipt.error.isEmpty ? nil : receipt.stopRequestId))
                        continue
                    }
                    if ["starting", "running"].contains(receipt.status),
                       currentOwner || (receipt.bridgeInstance.isEmpty
                           && TodoDispatchRunner.isLegacyAntigravityBridgeHealthy(bridgeDir: bridgeDir)
                           && now - record.dispatchedAt < 1800) {
                        let recoveredStart = receipt.status == "running" && !record.executionStarted
                            && (record.status == .running || record.status == .stopping)
                        if recoveredStart { record.executionStarted = true }
                        if record.status == .stopping, !record.stopRequestId.isEmpty,
                           receipt.stopRequestId == record.stopRequestId, !receipt.error.isEmpty {
                            stopRejected.append((record, receipt.stopRequestId))
                        } else if recoveredStart {
                            record.summary = ""
                            recoveredStarts.append(record)
                        }
                        continue
                    }
                }
                if !pending, record.status == .needsAttention, record.waitingReplyOffset == nil,
                   let offset = ConversationTracker.legacyWaitingReplyOffset(for: record),
                   store.saveWaitingReplyOffset(record, offset: offset) {
                    record.waitingReplyOffset = offset
                }
                if !pending, let answered = record.recoveringUserReply(now: now) {
                    updates.append(answered)
                } else if let uncertain = record.recoveringOrphan(now: now, processIsAlive: ConversationTracker.isProcessAlive) {
                    updates.append(uncertain)
                }
            }
            let completedUpdates = updates
            let confirmedStarts = recoveredStarts
            let confirmedRuns = resumedRuns
            let stoppedRejections = stopRejected
            guard !completedUpdates.isEmpty || !confirmedStarts.isEmpty || !confirmedRuns.isEmpty
                || !historicalRepairs.isEmpty || !stoppedRejections.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                var reloadHistory = false
                for event in historicalRepairs {
                    if store.repairUnconfirmedAntigravityHistory(event) { reloadHistory = true }
                }
                for record in confirmedStarts {
                    self.receiveStarted(record)
                }
                for (record, rejectedStopRequestId) in confirmedRuns {
                    guard let restored = store.restoreUnconfirmedAntigravityRun(record, rejectedStopRequestId: rejectedStopRequestId)
                    else { continue }
                    self.dispatchesByKey[record.todoKey] = restored.record
                    if restored.record.status == .stopping {
                        self.stoppingKeys.insert(record.todoKey)
                    } else {
                        self.stoppingKeys.remove(record.todoKey)
                    }
                    if restored.stopRejected { self.showInlineNotice(L10n.stopFailedNotice(lang)) }
                    reloadHistory = true
                }
                for (record, requestId) in stoppedRejections {
                    var rejected = record
                    rejected.summary = L10n.stopFailedNotice(lang)
                    self.receiveStarted(rejected, stopRequestId: requestId)
                }
                for record in completedUpdates {
                    let task = self.tasks.first(where: { $0.taskKey == record.todoKey })
                    guard self.commitTerminal(record, task: task) else { continue }
                    if let task { self.loadTaskConversationTurnsAsync(for: task, dispatch: record) }
                    if self.expandedTodoKey == record.todoKey,
                       let item = self.todos.first(where: { $0.todoKey == record.todoKey }) {
                        self.loadConversationTurnsAsync(for: item, dispatch: record)
                    }
                }
                if reloadHistory { self.refreshDispatchHistory() }
            }
        }
    }

    // MARK: - Light Toast Coalescing (5s + Hover Pause)

    func triggerLightToast(title: String, summary: String) {
        if toastVisible {
            toastCoalescedCount += 1
        } else {
            toastCoalescedCount = 0
        }
        toastTitle = title
        toastSummary = summary
        toastVisible = true
        toastToken &+= 1
        guard desktopNavigationToast == nil else { return }
        onRequestShowToast?()
        if !toastHovered { scheduleToastDismiss(delay: .seconds(5)) }
    }

    func setToastHovered(_ hovered: Bool) {
        guard desktopNavigationToast == nil else { return }
        toastHovered = hovered
        if hovered {
            toastDismissTask?.cancel()
        } else if toastVisible {
            scheduleToastDismiss(delay: .seconds(2))
        }
    }

    func dismissToastNow() {
        toastDismissTask?.cancel()
        toastVisible = false
        toastHovered = false
        toastCoalescedCount = 0
        if desktopNavigationToast == nil { onRequestHideToast?() }
    }

    private func scheduleToastDismiss(delay: Duration) {
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, !self.toastHovered else { return }
            self.dismissToastNow()
        }
    }

    func dismissDesktopNavigationToast() {
        guard desktopNavigationToast != nil else { return }
        desktopNavigationToastDismissTask?.cancel()
        desktopNavigationToast = nil
        onRequestHideToast?()
        if toastVisible {
            toastToken &+= 1
            onRequestShowToast?()
            scheduleToastDismiss(delay: .seconds(5))
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showDesktopNavigationToast(_ outcome: DesktopNavigationRules.Outcome, source: TaskSource) {
        guard let message = L10n.taskNavigationMessage(outcome, source: source, lang: activeLanguage) else { return }
        showDesktopNavigationToast(title: L10n.taskNavigationTitle(outcome, activeLanguage), message: message,
                                   presentation: outcome.presentation)
    }

    private func showDesktopNavigationToast(title: String, message: String, presentation: DesktopNavigationRules.Presentation) {
        desktopNavigationToastDismissTask?.cancel()
        toastDismissTask?.cancel()
        toastHovered = false
        desktopNavigationToast = (title, message, presentation)
        onRequestShowToast?()
        desktopNavigationToastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: presentation == .accessibilityToast ? .seconds(20) : .seconds(9))
            guard !Task.isCancelled else { return }
            self?.dismissDesktopNavigationToast()
        }
    }

    // MARK: - User Actions & Settings

    func isDNDActiveNow() -> Bool {
        DNDPolicy.isActive(
            dndEnabled: config.dndEnabled,
            focusMode: config.focusMode,
            start: config.dndStart,
            end: config.dndEnd
        )
    }

    func recomputeRobot() {
        let unreadAlerts = store.listUnreadAlertEvents()
        if unreadAlertEvents != unreadAlerts {
            unreadAlertEvents = unreadAlerts
        }
        var unreadErrors = 0
        var unreadMissed = 0
        var unreadAttention = 0
        for ev in unreadAlerts {
            switch ev.status {
            case .error: unreadErrors += 1
            case .missed: unreadMissed += 1
            case .attention: unreadAttention += 1
            default: break
            }
        }
        let running = tasks.filter { $0.lastRunStatus == .running }.count
            + dispatchesByKey.values.filter { $0.executionStarted && ($0.status == .running || $0.status == .stopping) }.count
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let state = RobotStateMachine.compute(
            unreadErrors: unreadErrors,
            unreadMissed: unreadMissed,
            unreadAttention: unreadAttention,
            openTodos: openTodoCount,
            runningTasks: running,
            recentSuccessUntil: recentSuccessUntil,
            isDND: isDNDActiveNow(),
            reduceMotion: reduceMotion
        )
        let uptime = ProcessInfo.processInfo.systemUptime
        let (presentation, nextChangeAt) = robotCycle.update(state, uptime: uptime)
        if robotPresentation != presentation { robotPresentation = presentation }
        guard nextChangeAt != robotChangeDeadline else { return }
        robotChangeTask?.cancel()
        robotChangeDeadline = nextChangeAt
        robotChangeTask = nextChangeAt.map { deadline in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, deadline - uptime)))
                guard !Task.isCancelled, let self else { return }
                self.robotChangeDeadline = nil
                self.recomputeRobot()
            }
        }
    }

    func toggleFocusMode() {
        config.focusMode.toggle()
        store.setSetting("focus_mode", value: config.focusMode ? "1" : "0")
        recomputeRobot()
    }

    func recentWeekEvents(for taskKey: String) -> [RunEvent] {
        weekEventsByTask[taskKey] ?? store.listRecentWeekEvents(taskKey: taskKey)
    }

    func cycleTaskLevel(_ task: MonitoredTask) {
        let next: NotifyLevel
        switch task.notifyLevel {
        case .normal: next = .priority
        case .priority: next = .muted
        case .muted: next = .normal
        }
        setTaskLevel(task, level: next)
    }

    func setTaskLevel(_ task: MonitoredTask, level: NotifyLevel) {
        store.updateTaskNotifyLevel(taskKey: task.taskKey, level: level)
        store.appendAudit(action: "task_level_change", target: task.taskKey, result: "ok", detail: "level -> \(level.rawValue)")
        tasks = store.listTasks()
    }

    func markEventRead(_ event: RunEvent) {
        store.markEventRead(eventId: event.eventId)
        events = store.listEvents(limit: 80)
        rebuildWeekEventsCache()
        recomputeRobot()
    }

    func markAllRead() {
        store.markAllEventsRead()
        events = store.listEvents(limit: 80)
        rebuildWeekEventsCache()
        recomputeRobot()
    }

    func retryPush(for event: RunEvent) {
        let lang = activeLanguage
        Task {
            await pushDispatcher.resend(eventId: event.eventId, lang: lang)
            self.events = self.store.listEvents(limit: 80)
            self.rebuildWeekEventsCache()
        }
    }

    private var desktopNavigation: Task<Void, Never>?

    func openScheduledTaskInDesktop(_ task: MonitoredTask, onOpened: @escaping @MainActor () -> Void) {
        guard navigatingDesktopTaskKey != task.taskKey else { return }
        let previous = desktopNavigation
        cancelDesktopNavigation()
        dismissDesktopNavigationToast()
        navigatingDesktopTaskKey = task.taskKey
        desktopNavigation = Task { [weak self] in
            guard let self else { return }
            // Let a cancelled worker finish stopping before the next request changes another app.
            await previous?.value
            let outcome = await DesktopTaskNavigation.open(task, store: self.store)
            guard !Task.isCancelled else { return }
            self.desktopNavigation = nil
            self.navigatingDesktopTaskKey = nil
            switch outcome.presentation {
            case .closePanel:
                onOpened()
            case .none:
                break
            case .warningToast, .errorToast, .accessibilityToast:
                self.showDesktopNavigationToast(outcome, source: task.source)
            }
        }
    }

    func cancelDesktopNavigation() {
        guard navigatingDesktopTaskKey != nil else { return }
        desktopNavigation?.cancel()
        navigatingDesktopTaskKey = nil
    }

    func openWorkBuddyApp() {
        let appPath = "/Applications/WorkBuddy.app"
        guard FileManager.default.fileExists(atPath: appPath) else {
            showInlineNotice(L10n.fileMissingNotice(activeLanguage))
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: appPath))
    }

    func openAntigravityDesktop(notice: Bool = true) {
        let appPath = "/Applications/Antigravity.app"
        guard FileManager.default.fileExists(atPath: appPath) else {
            showInlineNotice(L10n.fileMissingNotice(activeLanguage))
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: appPath))
        if notice {
            showInlineNotice(L10n.antigravityStopInDesktopNotice(activeLanguage))
        }
    }

    func openFileSafely(_ path: String) {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            showInlineNotice(L10n.fileMissingNotice(activeLanguage))
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func showInlineNotice(_ msg: String) {
        inlineNoticeDismissTask?.cancel()
        inlineNotice = msg
        inlineNoticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(3500))
            guard !Task.isCancelled else { return }
            self?.inlineNotice = ""
        }
    }

    @discardableResult
    func saveSettingsAndSecrets(requireWebhookURL: Bool = false) -> Bool {
        saveFeedbackWork?.cancel()
        saveFeedbackActive = false
        settingsErrorField = nil
        if config.dndEnabled, let err = DNDPolicy.validateRange(start: config.dndStart, end: config.dndEnd, lang: activeLanguage) {
            dndErrorMsg = err
            let endIsInvalid = DNDPolicy.parseMinutes(config.dndStart) != nil && DNDPolicy.parseMinutes(config.dndEnd) == nil
            return settingsSaveFailed(err, field: endIsInvalid ? .dndEnd : .dndStart)
        }
        dndErrorMsg = ""
        if config.todoAutoCompleteEnabled {
            let parsed = TodoStalePolicy.parseDays(todoAutoCompleteDaysDraft, lang: activeLanguage)
            guard let days = parsed.days else {
                let err = parsed.error ?? L10n.todoAutoCompleteDaysError(activeLanguage)
                todoAutoCompleteErrorMsg = err
                return settingsSaveFailed(err, field: .todoAutoCompleteDays)
            }
            todoAutoCompleteErrorMsg = ""
            lastSyncedAutoCompleteDays = days
            config.todoAutoCompleteDays = days
            todoAutoCompleteDaysDraft = "\(days)"
        } else {
            todoAutoCompleteErrorMsg = ""
            let clamped = TodoStalePolicy.clampDays(config.todoAutoCompleteDays)
            lastSyncedAutoCompleteDays = clamped
            config.todoAutoCompleteDays = clamped
            todoAutoCompleteDaysDraft = "\(clamped)"
        }
        guard canPersistLocalRuns else { return settingsSaveFailed(L10n.settingsSaveFailed(activeLanguage)) }

        let draft = webhookURLDraft
        if requireWebhookURL || !draft.isEmpty {
            let url = draft.isEmpty ? (store.loadWebhookURL(from: secrets) ?? "") : draft
            guard !url.isEmpty else {
                return settingsSaveFailed(L10n.webhookEnterURLFirst(activeLanguage), field: .webhookURL)
            }
            guard ValidationHelpers.isValidWebhookURL(url) else {
                return settingsSaveFailed(L10n.invalidWebhookNotice(activeLanguage), field: .webhookURL)
            }
        }
        let saved: Bool
        do {
            if draft.isEmpty {
                saved = store.saveConfig(config)
            } else {
                saved = try store.saveConfig(config, webhookURL: draft, secrets: secrets)
            }
        } catch let nsErr as NSError where nsErr.domain == "KeychainSecretStore" {
            return settingsSaveFailed(L10n.keychainWriteFailed(Int32(nsErr.code), activeLanguage), field: .webhookURL)
        } catch {
            return settingsSaveFailed(error.localizedDescription, field: .webhookURL)
        }
        guard saved else {
            return settingsSaveFailed(L10n.settingsSaveFailed(activeLanguage))
        }
        webhookURLDraft = ""
        refreshSecretPreviews()
        loadTodosMarkdown()
        health = discovery.readLmemoryHealth(configuredVault: effectiveVaultPath)
        recomputeRobot()
        onScreenModeChanged?()
        settingsStatusMsg = L10n.settingsSavedNotice(activeLanguage)
        settingsStatusIsError = false
        triggerSaveButtonMorph()
        if config.todoAutoCompleteEnabled {
            expireStaleTodosAsync(trigger: "settings_save")
        }
        return true
    }

    private func settingsSaveFailed(_ message: String, field: SettingsField? = nil) -> Bool {
        settingsStatusMsg = message
        settingsStatusIsError = true
        settingsErrorField = field
        return false
    }

    private func triggerSaveButtonMorph() {
        saveFeedbackWork?.cancel()
        saveFeedbackActive = true
        let w = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.saveFeedbackActive = false }
        }
        saveFeedbackWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: w)
    }

    @discardableResult
    func testWebhookNow(send: ((AppConfig, AppLanguage) async -> Result<String, Error>)? = nil) -> Bool {
        guard saveSettingsAndSecrets(requireWebhookURL: true) else { return false }
        settingsStatusMsg = L10n.testingWebhookNotice(activeLanguage)
        settingsStatusIsError = false
        let cfg = config
        let lang = activeLanguage
        Task {
            let res: Result<String, Error>
            if let send {
                res = await send(cfg, lang)
            } else {
                res = await pushDispatcher.sendTestWebhook(lang: lang)
            }
            switch res {
            case .success(let m):
                settingsStatusMsg = m
                settingsStatusIsError = false
            case .failure(let e):
                settingsStatusMsg = L10n.testFailedPrefix(e.localizedDescription, lang)
                settingsStatusIsError = true
            }
        }
        return true
    }

    private func refreshSecretPreviews() {
        if let raw = store.loadWebhookURL(from: secrets), !raw.isEmpty {
            maskedWebhookPreview = ValidationHelpers.maskSecretURL(raw, lang: activeLanguage)
        } else {
            maskedWebhookPreview = ""
        }
    }

    // MARK: - Onboarding & Lmemory Installer

    func prepareOnboarding() {
        detectedEnv = installer.detectEnvironment(configuredVault: effectiveVaultPath)
        if config.vaultPath.isEmpty, let v = detectedEnv?.existingVault {
            config.vaultPath = v
        }
        deployResults = []
        showOnboarding = true
    }

    func runOneClickDeploy(perform: (@Sendable (LmemoryEnvironment, String, AppLanguage) -> [DeployAgentResult])? = nil) {
        guard canPersistLocalRuns, let env = detectedEnv else { return }
        isDeploying = true
        let vault = config.vaultPath
        store.setSetting("vault_path", value: vault)
        let deploy = perform ?? installer.deploy
        let lang = activeLanguage
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = deploy(env, vault, lang)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.deployResults = res
                self.isDeploying = false
                self.config.onboardingDone = true
                self.store.setSetting("onboarding_done", value: "1")
                self.runFullDiscovery(isInitialSeed: false)
            }
        }
    }

    func finishOnboarding() {
        config.onboardingDone = true
        store.setSetting("onboarding_done", value: "1")
        showOnboarding = false
    }
}
