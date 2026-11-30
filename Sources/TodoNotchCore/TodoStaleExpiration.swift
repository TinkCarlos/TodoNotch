import Foundation

public enum TodoStalePolicy {
    public static let defaultDays = 2
    public static let minDays = 1
    public static let maxDays = 7
    public static let secondsPerDay: Int64 = 86_400

    private static let sourceDateRegex = try! NSRegularExpression(pattern: #"\b(\d{4})-(\d{2})-(\d{2})\b"#)

    public static func clampDays(_ days: Int) -> Int {
        min(maxDays, max(minDays, days))
    }

    public static func validateDays(_ days: Int, lang: AppLanguage = .zhHans) -> String? {
        (minDays...maxDays).contains(days) ? nil : L10n.todoAutoCompleteDaysError(lang)
    }

    public static func parseDays(_ raw: String, lang: AppLanguage = .zhHans) -> (days: Int?, error: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
              let value = Int(trimmed),
              (minDays...maxDays).contains(value) else {
            return (nil, L10n.todoAutoCompleteDaysError(lang))
        }
        return (value, nil)
    }

    /// Searches only the source suffix so dates mentioned in the todo body do not delay expiration.
    public static func latestSourceDate(in text: String, calendar: Calendar = .current) -> Date? {
        guard let suffixRange = TodoMarkdownParser.sourceSuffix(in: text) else { return nil }
        let sourceText = String(text[suffixRange.upperBound...])
        let nsRange = NSRange(sourceText.startIndex..<sourceText.endIndex, in: sourceText)
        var latest: Date?
        for match in sourceDateRegex.matches(in: sourceText, options: [], range: nsRange) {
            guard match.numberOfRanges == 4,
                  let yearRange = Range(match.range(at: 1), in: sourceText),
                  let monthRange = Range(match.range(at: 2), in: sourceText),
                  let dayRange = Range(match.range(at: 3), in: sourceText),
                  let year = Int(sourceText[yearRange]),
                  let month = Int(sourceText[monthRange]),
                  let day = Int(sourceText[dayRange]) else {
                continue
            }
            var comps = DateComponents()
            comps.calendar = calendar
            comps.year = year
            comps.month = month
            comps.day = day
            guard let date = calendar.date(from: comps) else { continue }
            let roundTrip = calendar.dateComponents([.year, .month, .day], from: date)
            guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else { continue }
            let startOfDay = calendar.startOfDay(for: date)
            if latest == nil || startOfDay > latest! {
                latest = startOfDay
            }
        }
        return latest
    }

    public static func resolveLastActivityTimestamp(
        item: TodoItem,
        dispatch: TodoDispatchRecord?,
        sessionMtime: Int64?,
        firstSeenAt: Int64?,
        now: Int64,
        calendar: Calendar = .current
    ) -> (timestamp: Int64, recordedFirstSeen: Bool) {
        let dispatchTs: Int64? = dispatch.flatMap { d in
            guard d.project == item.project else { return nil }
            let candidate = max(d.updatedAt, max(d.dispatchedAt, d.lastTranscriptMtime))
            return candidate > 0 ? candidate : nil
        }
        let validSessionMtime = sessionMtime.flatMap { $0 > 0 ? $0 : nil }
        let exactTs: Int64? = switch (dispatchTs, validSessionMtime) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }

        let latestDate = latestSourceDate(in: item.text, calendar: calendar)
        let sourceEndOfDayTs = latestDate.flatMap {
            calendar.date(byAdding: .day, value: 1, to: $0).map { Int64($0.timeIntervalSince1970) }
        }

        if let exactTs {
            let exactDay = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(exactTs)))
            if latestDate == nil || exactDay >= latestDate! {
                return (exactTs, false)
            }
        }
        if let sourceEndOfDayTs {
            return (sourceEndOfDayTs, false)
        }
        if let firstSeenAt, firstSeenAt > 0 {
            return (firstSeenAt, false)
        }
        return (now, true)
    }

    public static func isExpired(lastActivityTs: Int64, days: Int, now: Int64) -> Bool {
        guard (minDays...maxDays).contains(days) else { return false }
        return now - lastActivityTs >= Int64(days) * secondsPerDay
    }
}

public struct TodoStaleExpirationResult: Equatable, Sendable {
    public var completedKeys: Set<String>
    public var updatedFirstSeen: [String: Int64]
    public var firstSeenChanged: Bool

    public init(
        completedKeys: Set<String> = [],
        updatedFirstSeen: [String: Int64] = [:],
        firstSeenChanged: Bool = false
    ) {
        self.completedKeys = completedKeys
        self.updatedFirstSeen = updatedFirstSeen
        self.firstSeenChanged = firstSeenChanged
    }
}

public enum TodoStaleExpiration {
    public typealias SessionMtimeResolver = @Sendable (_ item: TodoItem, _ vaultPath: String, _ homeDir: URL) -> Int64?

    public static func resolveLatestSessionMtime(item: TodoItem, vaultPath: String, homeDir: URL) -> Int64? {
        var latest: Int64?
        for src in item.sources {
            let single = TodoItem(
                id: item.id,
                section: item.section,
                project: item.project,
                text: item.text,
                done: item.done,
                sources: [src],
                todoKey: item.todoKey
            )
            let resolved = TodoTargetResolver.resolve(item: single, vaultPath: vaultPath, homeDir: homeDir)
            let transcriptMtime = ConversationTracker.fileMtime(resolved.transcriptPath)
            let candidate = transcriptMtime > 0 ? transcriptMtime : ConversationTracker.fileMtime(resolved.excerptPath)
            if candidate > 0 {
                latest = max(latest ?? 0, candidate)
            }
        }
        return latest
    }

    public static func expireStaleTodos(
        path: String,
        enabled: Bool,
        days: Int,
        dispatchesByKey: [String: TodoDispatchRecord],
        firstSeenByKey: [String: Int64],
        vaultPath: String,
        homeDir: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Int64 = Int64(Date().timeIntervalSince1970),
        calendar: Calendar = .current,
        sessionMtimeResolver: SessionMtimeResolver = resolveLatestSessionMtime,
        runningTodoKeys: () throws -> Set<String>
    ) throws -> TodoStaleExpirationResult {
        guard enabled,
              (TodoStalePolicy.minDays...TodoStalePolicy.maxDays).contains(days),
              !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else {
            return TodoStaleExpirationResult(
                completedKeys: [],
                updatedFirstSeen: firstSeenByKey,
                firstSeenChanged: false
            )
        }

        let snapshot = try String(contentsOfFile: path, encoding: .utf8)
        let openItems = TodoMarkdownParser.parse(snapshot).items.filter {
            !$0.done && ($0.section == "personal" || $0.section == "project")
        }
        let runningNow = try runningTodoKeys()

        let openByKey = Dictionary(grouping: openItems, by: \.todoKey)
        let openKeys = Set(openByKey.keys)
        var nextFirstSeen = firstSeenByKey.filter { openKeys.contains($0.key) }
        var expiredCandidates: [String: TodoItem] = [:]

        for (key, matches) in openByKey {
            guard matches.count == 1,
                  let item = matches.first,
                  !runningNow.contains(key),
                  dispatchesByKey[key]?.status != .running,
                  dispatchesByKey[key]?.status != .stopping else {
                continue
            }
            let sessionMtime = sessionMtimeResolver(item, vaultPath, homeDir)
            let activity = TodoStalePolicy.resolveLastActivityTimestamp(
                item: item,
                dispatch: dispatchesByKey[key],
                sessionMtime: sessionMtime,
                firstSeenAt: nextFirstSeen[key],
                now: now,
                calendar: calendar
            )
            if activity.recordedFirstSeen {
                nextFirstSeen[key] = now
            }
            if TodoStalePolicy.isExpired(lastActivityTs: activity.timestamp, days: days, now: now) {
                expiredCandidates[key] = item
            }
        }

        var completedKeys: Set<String> = []
        if !expiredCandidates.isEmpty {
            completedKeys = try TodoMarkdownFile.update(path: path, runningKeys: runningTodoKeys) { original, blocked in
                var updated = original
                let liveByKey = Dictionary(grouping: TodoMarkdownParser.parse(original).items, by: \.todoKey)
                var appliedKeys: Set<String> = []
                for (key, candidate) in expiredCandidates {
                    guard !blocked.contains(key),
                          let matches = liveByKey[key], matches.count == 1,
                          let live = matches.first,
                          !live.done,
                          live.section == candidate.section,
                          live.project == candidate.project,
                          TodoMarkdownParser.todoMainText(live.text) == TodoMarkdownParser.todoMainText(candidate.text),
                          let toggled = TodoMarkdownParser.toggleLine(in: updated, lineIndex: live.id) else {
                        continue
                    }
                    updated = toggled
                    appliedKeys.insert(key)
                }
                return (updated, appliedKeys)
            }
            nextFirstSeen = nextFirstSeen.filter { !completedKeys.contains($0.key) }
        }

        return TodoStaleExpirationResult(
            completedKeys: completedKeys,
            updatedFirstSeen: nextFirstSeen,
            firstSeenChanged: nextFirstSeen != firstSeenByKey
        )
    }
}
