import Foundation

/// Local failure classes recorded from first-hand dispatch evidence.
public enum LocalFailureCode: String, Codable, Sendable, Equatable {
    case configInvalid = "config_invalid"
    case runtimeUnavailable = "runtime_unavailable"
    case rejected = "rejected"
    case executionError = "execution_error"
    case pendingConfirmation = "pending_confirmation"
    case awaitingUser = "awaiting_user"
    case unrecorded = "unrecorded"
    case sourceOmitted = "source_omitted"
}

public enum LocalFailureCatalog {
    public static func sentence(_ code: LocalFailureCode, lang: AppLanguage) -> String {
        let line: String
        switch (code, lang) {
        case (.configInvalid, .zhHans):
            line = "配置缺失或读不到。请补全当前配置后再试。"
        case (.configInvalid, .en):
            line = "The config is missing or unreadable. Fill in the current config, then try again."
        case (.runtimeUnavailable, .zhHans):
            line = "命令行或桌面桥没有启动。请先打开对应应用后再试。"
        case (.runtimeUnavailable, .en):
            line = "The CLI or desktop bridge is not running. Open that app, then try again."
        case (.rejected, .zhHans):
            line = "执行端没有接单。请确认应用在线后按当前配置再试。"
        case (.rejected, .en):
            line = "The runner did not accept the request. Bring the app online, then try again with the current config."
        case (.executionError, .zhHans):
            line = "执行过程中报错。请从日志查看细节，再按当前配置尝试。"
        case (.executionError, .en):
            line = "The run failed after it started. Check the log, then try again with the current config."
        case (.pendingConfirmation, .zhHans):
            line = "结果还没有确认。请稍后查看原会话，不要自动重发。"
        case (.pendingConfirmation, .en):
            line = "The result is not confirmed yet. Check the original session later. Do not send it again automatically."
        case (.awaitingUser, .zhHans):
            line = "还在等你确认。请先处理当前询问。"
        case (.awaitingUser, .en):
            line = "Waiting for you to confirm. Answer the current question first."
        case (.unrecorded, .zhHans):
            line = "未记录具体原因。请查看日志后再决定。"
        case (.unrecorded, .en):
            line = "No specific reason was recorded. Check the log before deciding."
        case (.sourceOmitted, .zhHans):
            line = "来源未提供具体原因。请到原工具查看详情。"
        case (.sourceOmitted, .en):
            line = "The source did not provide a specific reason. Check the original tool."
        }
        return String(line.prefix(240))
    }
}

public enum FailurePresentation {
    public static func sentence(for event: RunEvent, local: Bool, lang: AppLanguage) -> String? {
        guard event.status == .error || (local && event.status == .attention) else { return nil }
        if local && RetryRules.isUnconfirmed(event) {
            return LocalFailureCatalog.sentence(.pendingConfirmation, lang: lang)
        }
        let code = event.failureCode.flatMap(LocalFailureCode.init(rawValue:))
        return LocalFailureCatalog.sentence(code ?? (local ? .unrecorded : .sourceOmitted), lang: lang)
    }
}

extension TodoDispatchRecord {
    /// Only the execution adapter assigns a failure class. Raw responses stay in the originating log.
    public func recordingFailure(_ code: LocalFailureCode) -> Self {
        var record = self
        record.failureCode = code.rawValue
        record.failureDetail = LocalFailureCatalog.sentence(code, lang: .zhHans)
        record.executionStarted = record.executionStarted || code == .executionError || code == .awaitingUser
        if code == .pendingConfirmation { record.status = .needsAttention }
        record.waitingReplyOffset = code == .awaitingUser ? ConversationTracker.transcriptEnd(record.transcriptPath) : nil
        record.summary = record.failureDetail
        return record
    }

    /// With no attributable terminal receipt, an orphaned launch stays unconfirmed.
    public func recoveringOrphan(now: Int64, processIsAlive: (Int32) -> Bool) -> Self? {
        guard status == .running || status == .stopping else { return nil }
        let active = pid > 0 ? processIsAlive(pid) : now - updatedAt <= 60
        guard !active else { return nil }
        var record = recordingFailure(.pendingConfirmation)
        record.pid = 0
        record.updatedAt = now
        return record
    }

    /// Waiting for input can be resolved by a later assistant reply in the same recorded session.
    public func recoveringUserReply(now: Int64) -> Self? {
        guard status == .needsAttention, !RetryRules.isUnconfirmed(self),
              failureCode.isEmpty || failureCode == LocalFailureCode.awaitingUser.rawValue,
              let marker = waitingReplyOffset,
              let reply = ConversationTracker.replyToNewUserMessage(path: transcriptPath, agent: agent, after: marker),
              ConversationTracker.evaluateCompletion(exitCode: nil, latestAssistantReply: reply, hasPendingUserTurn: false) == .completed
        else { return nil }
        var record = self
        record.status = .completed
        record.summary = String(reply.replacingOccurrences(of: "\n", with: " ").prefix(240))
        record.failureCode = ""
        record.failureDetail = ""
        record.updatedAt = now
        record.lastTranscriptMtime = ConversationTracker.fileMtime(transcriptPath)
        record.waitingReplyOffset = nil
        record.executionStarted = true
        return record
    }

    func recordingOutcome(executionStarted: Bool) -> Self {
        var record = self
        record.executionStarted = executionStarted
        switch status {
        case .failed:
            return record.recordingFailure(executionStarted ? .executionError : .runtimeUnavailable)
        case .needsAttention:
            return record.recordingFailure(.awaitingUser)
        case .running, .stopping, .stopped, .completed:
            return record
        }
    }
}

public enum RetryDenyReason: String, Equatable, Sendable {
    case notLocalFailure
    case pendingConfirmation
    case targetUnavailable
    case externalBusy
}

public enum RetryNotices {
    public static func alreadyRunning(_ lang: AppLanguage) -> String {
        lang == .zhHans ? "任务正在执行" : "Task is running"
    }

    public static func stale(_ lang: AppLanguage) -> String {
        lang == .zhHans ? "已有更新的执行，请查看最新执行" : "A newer run exists. View the latest run"
    }

    public static func confirmMessage(started: Bool, externalScheduler: Bool, lang: AppLanguage) -> String {
        switch (started, externalScheduler, lang) {
        case (true, true, .zhHans):
            return "这次执行可能已经产生外部副作用，外部调度器也可能同时运行。再次尝试会按当前配置执行，可能重复同一操作。"
        case (true, false, .zhHans):
            return "这次执行可能已经产生外部副作用。再次尝试会按当前配置执行，可能重复同一操作。"
        case (false, true, .zhHans):
            return "这个定时任务还有外部调度器，可能同时再跑。再次尝试按当前配置执行。"
        case (true, true, .en):
            return "This run may already have had external effects. Its scheduler may also run it. Retry uses the current config."
        case (true, false, .en):
            return "This run may already have had external effects. Retry runs again with the current config and may repeat that work."
        case (false, true, .en):
            return "This scheduled task has its own scheduler and may run at the same time. Retry uses the current config."
        case (false, false, _):
            return ""
        }
    }
}

public enum RetryRules {
    public static let supportedSources: Set<TaskSource> = [.codex, .antigravity, .claude]

    public static func dispatchId(for event: RunEvent) -> String? {
        guard event.eventId.hasPrefix("dispatch:") else { return nil }
        let id = String(event.eventId.dropFirst("dispatch:".count))
        return UUID(uuidString: id) == nil ? nil : id
    }

    static let legacyUnconfirmedSummaries = [
        TodoDispatchRunner.unconfirmedAntigravitySummary, TodoDispatchRunner.unconfirmedCodexSummary,
        TodoDispatchRunner.missingAntigravityReplySummary, "Codex exited without confirming the interruption",
        "Codex stopped responding but child-process cleanup could not be confirmed",
        "Codex turn did not complete", "Task process is no longer running",
        "Timed out waiting for conversation to become idle"
    ]

    public static func isUnconfirmed(_ event: RunEvent) -> Bool {
        if event.failureCode == LocalFailureCode.pendingConfirmation.rawValue { return true }
        return event.failureCode == nil && legacyUnconfirmedSummaries.contains(event.summary)
    }

    public static func isUnconfirmed(_ record: TodoDispatchRecord) -> Bool {
        record.failureCode == LocalFailureCode.pendingConfirmation.rawValue
            || record.failureCode.isEmpty && legacyUnconfirmedSummaries.contains(record.summary)
    }

    public static func occupiesRunSlot(_ record: TodoDispatchRecord) -> Bool {
        record.status == .running || record.status == .stopping || record.status == .needsAttention
            || isUnconfirmed(record)
    }

    public static func requiresConfirmation(
        event: RunEvent, scheduledExternalRisk: Bool, lang: AppLanguage
    ) -> String? {
        let code = event.failureCode.flatMap(LocalFailureCode.init(rawValue:))
        let notStarted = code == .configInvalid || code == .runtimeUnavailable || code == .rejected
        guard !notStarted || scheduledExternalRisk else { return nil }
        return RetryNotices.confirmMessage(started: !notStarted, externalScheduler: scheduledExternalRisk, lang: lang)
    }
}

public struct LocalAdmitRequest {
    public let placeholder: TodoDispatchRecord
    public let taskKey: String
    public let parentEventId: String?
    public let confirmedRiskMessage: String?
    public let lang: AppLanguage
    public let hasUnconfirmedReceipt: (TodoDispatchRecord) -> Bool
    public let matchesOriginalTarget: (TodoDispatchRecord?) -> Bool
    public let validateTarget: () -> (available: Bool, externalBusy: Bool, scheduledExternalRisk: Bool)

    public init(
        placeholder: TodoDispatchRecord, taskKey: String, parentEventId: String? = nil,
        confirmedRiskMessage: String? = nil, lang: AppLanguage = .zhHans,
        hasUnconfirmedReceipt: @escaping (TodoDispatchRecord) -> Bool = { _ in false },
        matchesOriginalTarget: @escaping (TodoDispatchRecord?) -> Bool = { _ in true },
        validateTarget: @escaping () -> (Bool, Bool, Bool)
    ) {
        self.placeholder = placeholder
        self.taskKey = taskKey
        self.parentEventId = parentEventId
        self.confirmedRiskMessage = confirmedRiskMessage
        self.lang = lang
        self.hasUnconfirmedReceipt = hasUnconfirmedReceipt
        self.matchesOriginalTarget = matchesOriginalTarget
        self.validateTarget = validateTarget
    }
}

public enum LocalAdmitResult: Equatable, Sendable {
    case admitted(dispatchId: String)
    case alreadyRunning(dispatchId: String)
    case stale
    case needsRiskConfirm(message: String)
    case blocked(RetryDenyReason)
    case rejected
    case runnerRejected
}

public enum LocalRunCoordinator {
    /// Shared gate for manual runs, alerts, todos, and retries. The runner is called only after the claim commits.
    public static func begin(
        store: SQLiteStore,
        request: LocalAdmitRequest,
        todoPath: String? = nil,
        launch: () -> Bool
    ) -> LocalAdmitResult {
        let admitted: LocalAdmitResult
        if let todoPath {
            do {
                admitted = try TodoMarkdownFile.withExclusiveLock(path: todoPath) { _ in store.admitLocalRun(request) }
            } catch {
                return .stale
            }
        } else {
            admitted = store.admitLocalRun(request)
        }
        guard case .admitted(let id) = admitted else { return admitted }
        if launch() { return .admitted(dispatchId: id) }
        return store.rejectRunningPlaceholder(request) ? .runnerRejected : .rejected
    }
}
