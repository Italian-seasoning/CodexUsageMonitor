import Darwin
import Foundation
import OSLog
import WidgetKit

extension Notification.Name {
    static let codexUsageSnapshotDidChange = Notification.Name("codexUsageSnapshotDidChange")
    static let claudeTrackingDidChange = Notification.Name("claudeTrackingDidChange")
}

enum CodexWidgetReloader {
    private static let logger = Logger(subsystem: "com.codexusage.CodexUsageMonitor", category: "WidgetRefresh")

    @discardableResult
    static func reloadAll(
        dataReady: () -> Bool = { WidgetDataBridge.hasReadableData(in: WidgetDataBridge.currentDirectoryURL) },
        request: () -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: CodexWidgetKind.primary) }
    ) -> Bool {
        // WidgetKit accepts requests asynchronously and provides no delivery receipt.
        let ready = dataReady()
        if !ready { logger.error("No readable widget data available for reload") }
        request()
        return ready
    }
}

enum SnapshotRefresh {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.codexusage.CodexUsageMonitor",
        category: "BackgroundRefresh"
    )

    static func run(trigger: RefreshTrigger, force: Bool = false) -> RefreshResult {
        autoreleasepool { performRefresh(trigger: trigger, force: force) }
    }

    private static func performRefresh(trigger: RefreshTrigger, force: Bool) -> RefreshResult {
        let startedAt = Date()
        if !OnboardingStateStore.hasCurrentCodexDataAccess() {
            let message = "Codex data access has not been approved."
            saveRecord(
                startedAt: startedAt,
                outcome: .permissionRequired,
                message: message,
                fingerprint: nil,
                widgetReloadRequestedAt: nil
            )
            return RefreshResult(outcome: .permissionRequired, snapshot: nil, message: message)
        }

        let waitsForLock = force || trigger == .manual
        guard let lock = RefreshLock.acquire(timeout: waitsForLock ? 60 : 0) else {
            let message = waitsForLock
                ? "Another refresh is still running. Please try again shortly."
                : "Another refresh process is already running."
            if waitsForLock {
                saveRecord(startedAt: startedAt, outcome: .failed, message: message,
                    fingerprint: nil, widgetReloadRequestedAt: nil)
            }
            return RefreshResult(
                outcome: waitsForLock ? .failed : .unchanged,
                snapshot: CodexUsageSnapshotStore.load(),
                message: message
            )
        }
        defer { lock.release() }

        let previous = CodexUsageSnapshotStore.load()
        let previousRecord = BackgroundRefreshAgent.loadRecord()
        let reader = CodexUsageReader()
        let headroomCollector = HeadroomSavingsCollector(cacheURL: CodexUsageSnapshotStore.snapshotURL
            .deletingLastPathComponent().appendingPathComponent("headroom-cache.plist"))
        var fingerprint = reader.sourceFingerprint() + "|legacy-history-v1|" + ModelPricingCatalog.version + headroomCollector.sourceFingerprint()
        let reuseCached = canReuseSnapshot(
            previousFingerprint: previousRecord?.sourceFingerprint,
            currentFingerprint: fingerprint,
            hasSnapshot: previous != nil,
            force: force
        ) && previous?.generatedAt.map { $0 <= startedAt && Calendar.current.isDate($0, inSameDayAs: startedAt) } == true
        let accountAttemptedAt = Date()
        let shouldReadAccount = shouldReadAccount(lastAttempt: previousRecord?.lastAccountAttempt, trigger: trigger, now: accountAttemptedAt)
        let lastAccountAttempt = shouldReadAccount ? accountAttemptedAt : previousRecord?.lastAccountAttempt
        let account = shouldReadAccount ? CodexAccountReader.read() : nil
        let headroom = headroomCollector.collect() ?? previous?.cachedHeadroomActivity
        var candidate: CodexUsageSnapshot
        var retainedPreviousLocal = false
        var sourceReadPending = false

        if reuseCached, var cached = previous {
            let now = Date()
            cached.generatedAt = now
            if var limits = cached.rateLimits {
                if limits.fiveHour?.isCurrent(at: now) != true { limits.fiveHour = nil }
                if limits.weekly?.isCurrent(at: now) != true { limits.weekly = nil }
                cached.rateLimits = limits
            }
            candidate = cached
            candidate.headroom = headroom?.savings
        } else {
            let read = reader.snapshotResult(headroomActivity: headroom)
            sourceReadPending = read.sourceReadPending
            // A changing or unreadable file must be retried even if its metadata stays unchanged.
            if sourceReadPending { fingerprint += "|pending-source-read" }
            let snapshot = read.snapshot
                .mergingLegacyHistory(CodexUsageSnapshotStore.loadLegacyHistory())
            if snapshot.hasUsage {
                candidate = snapshot
            } else if let previous, previous.lifetime.hasUsage || previous.headroom?.isAvailable == true {
                guard accountAvailableWhenLocalMissing(
                    fetched: account?.lifetimeTokens,
                    cached: previous.accountLifetimeTokens,
                    attempted: shouldReadAccount
                ) else {
                    let message = "No readable Codex usage was found. Keeping the last successful snapshot."
                    saveRecord(startedAt: startedAt, outcome: .failed, message: message,
                        fingerprint: sourceReadPending ? fingerprint : nil,
                        widgetReloadRequestedAt: nil, lastAccountAttempt: lastAccountAttempt)
                    return RefreshResult(outcome: .failed, snapshot: previous, message: message)
                }
                candidate = previous
                retainedPreviousLocal = true
            } else {
                candidate = previous ?? snapshot
            }
        }

        candidate.rateLimits = mergedLimits(local: candidate.rateLimits, previous: previous?.rateLimits,
            account: account?.rateLimits, now: Date())
        if let account {
            candidate.accountLifetimeTokens = account.lifetimeTokens ?? previous?.accountLifetimeTokens
            candidate.accountUsageDays = account.lifetimeTokens != nil ? account.usageDays : previous?.accountUsageDays
            candidate.accountUsageObservedAt = account.lifetimeTokens != nil ? Date() : previous?.accountUsageObservedAt
        } else {
            candidate.accountLifetimeTokens = previous?.accountLifetimeTokens
            candidate.accountUsageDays = previous?.accountUsageDays
            candidate.accountUsageObservedAt = previous?.accountUsageObservedAt
        }
        guard candidate.hasUsage else {
            let message = "No Codex usage was found and no previous snapshot is available."
            saveRecord(startedAt: startedAt, outcome: .failed, message: message,
                fingerprint: fingerprint, widgetReloadRequestedAt: nil, lastAccountAttempt: lastAccountAttempt)
            return RefreshResult(outcome: .failed, snapshot: previous, message: message)
        }
        candidate.sourceReadPending = sourceReadPending ? true : nil
        if account?.lifetimeTokens != nil && !candidate.lifetime.hasUsage {
            candidate.generatedAt = Date()
        }

        // Refresh names even when token logs are unchanged: chat renames live in a separate index.
        let namesURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/session_index.jsonl")
        candidate = CodexSessionNames.applying(to: candidate, from: namesURL)
        candidate.appearanceTheme = CodexUsageSettingsStore.load().settings.appTheme.rawValue
        let changed = hasSemanticChanges(candidate, from: previous)
        let outcome: RefreshOutcome = changed ? .updated : .unchanged
        if changed { candidate.generatedAt = Date() }
        else if let previous { candidate = previous }
        guard !changed || CodexUsageSnapshotStore.save(candidate) else {
            let message = "Could not save the refreshed snapshot."
            saveRecord(
                startedAt: startedAt,
                outcome: .failed,
                message: message,
                fingerprint: fingerprint,
                widgetReloadRequestedAt: nil,
                lastAccountAttempt: lastAccountAttempt
            )
            logger.error("\(message, privacy: .public)")
            return RefreshResult(outcome: .failed, snapshot: previous, message: message)
        }

        let shouldReloadWidget = shouldReloadWidget(
            outcome: outcome,
            trigger: trigger,
            syncPending: previousRecord?.widgetSyncPending == true,
            reloadPending: previousRecord?.widgetReloadPending == true,
            lastRequested: previousRecord?.widgetReloadRequestedAt
        )
        let widgetDataReady = !shouldReloadWidget || CodexWidgetReloader.reloadAll()
        let widgetReloadRequested = shouldReloadWidget && widgetDataReady
        let widgetReloadRequestedAt = widgetReloadRequested ? Date() : nil
        if changed || trigger == .manual || trigger == .launch {
            LimitNotificationManager.evaluate(candidate)
        }
        saveRecord(
            startedAt: startedAt,
            outcome: outcome,
            message: nil,
            fingerprint: retainedPreviousLocal && !sourceReadPending ? previousRecord?.sourceFingerprint : fingerprint,
            widgetReloadRequestedAt: widgetReloadRequestedAt,
            widgetSyncPending: !widgetDataReady,
            widgetReloadPending: (outcome == .updated || previousRecord?.widgetReloadPending == true) && !widgetReloadRequested,
            lastAccountAttempt: lastAccountAttempt,
            lastAccountSuccess: account?.lifetimeTokens != nil ? Date() : previousRecord?.lastAccountSuccess
        )
        let message = outcome == .updated
            ? "Snapshot refreshed with the latest Codex data."
            : "Sources are unchanged; the cached snapshot remains current."
        logger.debug("Snapshot refresh \(outcome.rawValue, privacy: .public) in \(Date().timeIntervalSince(startedAt), privacy: .public) seconds")
        return RefreshResult(outcome: outcome, snapshot: candidate, message: message)
    }

    static func canReuseSnapshot(
        previousFingerprint: String?,
        currentFingerprint: String,
        hasSnapshot: Bool,
        force: Bool
    ) -> Bool {
        !force && hasSnapshot && previousFingerprint == currentFingerprint
    }

    static func hasSemanticChanges(_ candidate: CodexUsageSnapshot, from previous: CodexUsageSnapshot?) -> Bool {
        guard let previous else { return true }
        var comparable = candidate
        // Observation clocks alone do not change displayed usage; keep real history and rate samples.
        comparable.generatedAt = previous.generatedAt
        comparable.accountUsageObservedAt = previous.accountUsageObservedAt
        comparable.rateLimits?.accountObservedAt = previous.rateLimits?.accountObservedAt
        if let observedAt = previous.rateLimits?.fiveHour?.observedAt {
            comparable.rateLimits?.fiveHour?.observedAt = observedAt
        }
        if let observedAt = previous.rateLimits?.weekly?.observedAt {
            comparable.rateLimits?.weekly?.observedAt = observedAt
        }
        return comparable != previous
    }

    static func shouldReadAccount(lastAttempt: Date?, trigger: RefreshTrigger, now: Date) -> Bool {
        if trigger == .manual { return true }
        // Local writes must never launch an account helper. Read on lifecycle
        // actions with a budget shared by successes and failures instead.
        guard [.launch, .foreground, .wake].contains(trigger) else { return false }
        return lastAttempt.map { $0 > now || now.timeIntervalSince($0) >= 15 * 60 } != false
    }

    static func accountAvailableWhenLocalMissing(fetched: Int?, cached: Int?, attempted: Bool) -> Bool {
        fetched != nil || (!attempted && cached != nil)
    }

    static func mergedLimits(local: CodexRateLimits?, previous: CodexRateLimits?, account: CodexRateLimits?, now: Date) -> CodexRateLimits? {
        guard local != nil || previous != nil || account != nil else { return nil }
        var result = local ?? previous ?? CodexRateLimits(fiveHour: nil, weekly: nil, history: [])
        if let account {
            // Missing windows in a successful account response are authoritative.
            result.fiveHour = account.fiveHour
            result.weekly = account.weekly
            result.accountObservedAt = now
            result.planType = account.planType
        } else if let checked = previous?.accountObservedAt {
            result.accountObservedAt = checked
            result.planType = previous?.planType
            if result.fiveHour.map({ $0.observedAt > checked }) != true { result.fiveHour = previous?.fiveHour }
            if result.weekly.map({ $0.observedAt > checked }) != true { result.weekly = previous?.weekly }
        }
        if result.fiveHour?.windowMinutes != 300 || result.fiveHour?.isCurrent(at: now) != true { result.fiveHour = nil }
        if result.weekly?.windowMinutes != 10_080 || result.weekly?.isCurrent(at: now) != true { result.weekly = nil }
        let samples = (previous?.consumptionSamples ?? []) + (local?.consumptionSamples ?? [])
            + [result.fiveHour, result.weekly].compactMap { $0 }
        result.consumptionSamples = recentSamples(samples, now: now)
        let calendar = Calendar.current
        let cutoff = calendar.date(byAdding: .day, value: -7, to: now) ?? now.addingTimeInterval(-604_800)
        var history: [Date: RateLimitHistoryPoint] = [:]
        let historySources = previous?.accountObservedAt == nil
            ? (previous?.history ?? []) + (local?.history ?? [])
            : (local?.history ?? []) + (previous?.history ?? [])
        for point in historySources
            where point.date >= cutoff && point.date <= now {
            let hour = calendar.dateInterval(of: .hour, for: point.date)?.start ?? point.date
            var merged = history[hour] ?? RateLimitHistoryPoint(date: hour,
                fiveHourUsedPercent: nil, weeklyUsedPercent: nil)
            if previous?.accountObservedAt != nil {
                merged.fiveHourUsedPercent = point.fiveHourUsedPercent
                merged.weeklyUsedPercent = point.weeklyUsedPercent
            } else {
                merged.fiveHourUsedPercent = point.fiveHourUsedPercent ?? merged.fiveHourUsedPercent
                merged.weeklyUsedPercent = point.weeklyUsedPercent ?? merged.weeklyUsedPercent
            }
            history[hour] = merged
        }
        for window in [result.fiveHour, result.weekly].compactMap({ $0 })
            where window.observedAt >= cutoff && window.observedAt <= now {
            let hour = calendar.dateInterval(of: .hour, for: window.observedAt)?.start ?? window.observedAt
            var point = history[hour] ?? RateLimitHistoryPoint(date: hour,
                fiveHourUsedPercent: nil, weeklyUsedPercent: nil)
            if window.windowMinutes == 300 { point.fiveHourUsedPercent = window.usedPercent }
            if window.windowMinutes == 10_080 { point.weeklyUsedPercent = window.usedPercent }
            history[hour] = point
        }
        if account != nil {
            let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            history[hour] = RateLimitHistoryPoint(date: hour,
                fiveHourUsedPercent: result.fiveHour?.usedPercent, weeklyUsedPercent: result.weekly?.usedPercent)
        }
        result.history = history.values.sorted { $0.date < $1.date }
        return result
    }

    /// Keep the latest actual reading per minute for each allowance. Re-reading
    /// an unchanged bridge file must never move its observation clock forward.
    static func recentSamples(_ samples: [RateLimitWindow], now: Date) -> [RateLimitWindow] {
        var buckets: [String: RateLimitWindow] = [:]
        for sample in samples where sample.observedAt >= now.addingTimeInterval(-3_600) && sample.observedAt <= now {
            let key = "\(sample.windowMinutes):\(Int(sample.observedAt.timeIntervalSince1970 / 60))"
            if buckets[key].map({ $0.observedAt <= sample.observedAt }) ?? true { buckets[key] = sample }
        }
        return buckets.values.sorted {
            $0.observedAt == $1.observedAt ? $0.windowMinutes < $1.windowMinutes : $0.observedAt < $1.observedAt
        }
    }

    static func shouldReloadWidget(
        outcome: RefreshOutcome,
        trigger: RefreshTrigger,
        syncPending: Bool,
        reloadPending: Bool = false,
        lastRequested: Date? = nil,
        now: Date = .now
    ) -> Bool {
        trigger == .manual || syncPending || reloadPending || outcome == .updated
    }

    static func saveRecord(
        startedAt: Date,
        outcome: RefreshOutcome,
        message: String?,
        fingerprint: String?,
        widgetReloadRequestedAt: Date?,
        widgetSyncPending: Bool? = nil,
        widgetReloadPending: Bool? = nil,
        lastAccountAttempt: Date? = nil,
        lastAccountSuccess: Date? = nil,
        previousRecord: BackgroundRefreshRecord? = nil,
        persist: (BackgroundRefreshRecord) -> Void = BackgroundRefreshAgent.saveRecord
    ) {
        let previous = previousRecord ?? BackgroundRefreshAgent.loadRecord()
        persist(
            BackgroundRefreshRecord(
                lastAttempt: startedAt,
                lastSuccess: outcome == .failed || outcome == .permissionRequired
                    ? previous?.lastSuccess
                    : Date(),
                outcome: outcome,
                durationSeconds: Date().timeIntervalSince(startedAt),
                error: message,
                sourceFingerprint: fingerprint ?? previous?.sourceFingerprint,
                widgetReloadRequestedAt: widgetReloadRequestedAt ?? previous?.widgetReloadRequestedAt,
                widgetSyncPending: widgetSyncPending ?? previous?.widgetSyncPending,
                widgetReloadPending: widgetReloadPending ?? previous?.widgetReloadPending,
                lastAccountAttempt: lastAccountAttempt ?? previous?.lastAccountAttempt,
                lastAccountSuccess: lastAccountSuccess ?? previous?.lastAccountSuccess
            )
        )
    }
}

final class RefreshLock {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    static func acquire(at url: URL = CodexUsageSnapshotStore.refreshLockURL, timeout: TimeInterval = 0) -> RefreshLock? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = Darwin.open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard [EWOULDBLOCK, EAGAIN, EINTR].contains(errno), remaining > 0 else {
                Darwin.close(descriptor)
                return nil
            }
            Thread.sleep(forTimeInterval: min(0.1, remaining))
        }
        return RefreshLock(descriptor: descriptor)
    }

    func release() {
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
    }
}

struct CodexAccountData {
    var lifetimeTokens: Int?
    var usageDays: [AccountUsageDay]?
    var rateLimits: CodexRateLimits?
}

enum CodexAccountReader {
    static func read() -> CodexAccountData? {
        let process = Process()
        let bundledCLI = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex").path
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
        process.executableURL = URL(fileURLWithPath: bundledCLI ?? "/usr/bin/env")
        // Account reads do not need plugins or their Git metadata refreshes.
        process.arguments = (bundledCLI == nil ? ["codex"] : []) + ["app-server", "--disable", "plugins"]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin")
        process.environment = environment
        return read(process: process)
    }

    static func read(process: Process) -> CodexAccountData? {
        let input = Pipe()
        let output = Pipe()
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { return nil }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let lock = NSLock()
        let signal = DispatchSemaphore(value: 0)
        var buffer = Data()
        var responses: [Int: [String: Any]] = [:]

        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            lock.lock()
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                if let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   let id = object["id"] as? Int {
                    responses[id] = object
                    signal.signal()
                }
            }
            lock.unlock()
        }
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { process.terminate() }
        }
        do { try process.run() } catch { return nil }

        func send(_ object: [String: Any]) -> Bool {
            do {
                let data = try JSONSerialization.data(withJSONObject: object)
                try input.fileHandleForWriting.write(contentsOf: data + Data([10]))
                return true
            } catch {
                return false
            }
        }
        let deadline = Date().addingTimeInterval(5)
        func response(_ id: Int) -> [String: Any]? {
            while Date() < deadline {
                lock.lock()
                let value = responses[id]
                lock.unlock()
                if let value { return value["result"] as? [String: Any] }
                _ = signal.wait(timeout: .now() + min(0.2, deadline.timeIntervalSinceNow))
            }
            return nil
        }

        guard send(["id": 0, "method": "initialize", "params": ["clientInfo": ["name": "Runway", "version": "2"]]]),
              response(0) != nil,
              send(["method": "initialized", "params": [:]]),
              send(["id": 1, "method": "account/usage/read"]),
              send(["id": 2, "method": "account/rateLimits/read"]) else { return nil }
        let usage = response(1)
        let limits = response(2).flatMap { decodeRateLimits($0, now: Date()) }
        let lifetime = ((usage?["summary"] as? [String: Any])?["lifetimeTokens"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
        let usageDays = usage.flatMap { decodeUsageDays($0) }

        guard lifetime != nil || limits != nil else { return nil }
        return CodexAccountData(lifetimeTokens: lifetime, usageDays: usageDays, rateLimits: limits)
    }

    static func decodeUsageDays(_ result: [String: Any], calendar: Calendar = .current) -> [AccountUsageDay]? {
        guard let rows = result["dailyUsageBuckets"] as? [[String: Any]],
              let lifetime = (result["summary"] as? [String: Any])?["lifetimeTokens"] as? Int,
              lifetime >= 0 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        var days: [AccountUsageDay] = []
        var seen = Set<Date>()
        var total = 0
        for row in rows {
            guard let label = row["startDate"] as? String, label.count == 10,
                  let date = formatter.date(from: label), seen.insert(date).inserted,
                  let tokens = row["tokens"] as? Int, tokens >= 0,
                  total <= Int.max - tokens else { return nil }
            total += tokens
            days.append(AccountUsageDay(date: date, tokens: tokens))
        }
        return total == lifetime ? days.sorted { $0.date < $1.date } : nil
    }

    static func decodeRateLimits(_ result: [String: Any], now: Date) -> CodexRateLimits? {
        let byID = result["rateLimitsByLimitId"] as? [String: Any]
        guard let limits = (byID?["codex"] as? [String: Any]) ?? (result["rateLimits"] as? [String: Any]) else { return nil }

        func window(_ key: String) -> RateLimitWindow? {
            guard let entry = limits[key] as? [String: Any],
                  let used = entry["usedPercent"] as? Double,
                  let minutes = entry["windowDurationMins"] as? Int,
                  let reset = entry["resetsAt"] as? TimeInterval,
                  used.isFinite, (0...100).contains(used), reset.isFinite,
                  reset > now.timeIntervalSince1970 else { return nil }
            return RateLimitWindow(usedPercent: used, windowMinutes: minutes,
                                   resetsAt: Date(timeIntervalSince1970: reset), observedAt: now)
        }
        let windows = [window("primary"), window("secondary")].compactMap { $0 }
        return CodexRateLimits(fiveHour: windows.first { $0.windowMinutes == 300 },
            weekly: windows.first { $0.windowMinutes == 10_080 }, history: [], accountObservedAt: now,
            planType: limits["planType"] as? String)
    }
}

/// Claude Code and OpenCode keep their own local histories; each gets a snapshot separate from Codex.
enum AgentSnapshotRefresh {
    // `tracksClaude` predates OpenCode support and now covers both agents.
    static var isEnabled: Bool { CodexUsageSettingsStore.load().settings.tracksClaude }

    static func sourceURL(_ provider: UsageProvider) -> URL {
        provider == .opencode ? OpenCodeUsageReader().databaseURL.deletingLastPathComponent()
            : ClaudeUsageReader().projectsDirectory
    }

    /// Returns true when a new snapshot was saved.
    @discardableResult
    static func run(_ provider: UsageProvider, force: Bool = false) -> Bool {
        guard provider != .codex, isEnabled,
              FileManager.default.fileExists(atPath: sourceURL(provider).path),
              let lock = RefreshLock.acquire(at: CodexUsageSnapshotStore.refreshLockURL(for: provider),
                                             timeout: force ? 30 : 0) else { return false }
        defer { lock.release() }
        return autoreleasepool {
            let previous = CodexUsageSnapshotStore.load(provider: provider)
            let fingerprint = sourceFingerprint(provider)
            let fingerprintURL = CodexUsageSnapshotStore.refreshLockURL(for: provider)
                .deletingPathExtension().appendingPathExtension("fingerprint")
            let priorFingerprint = try? String(contentsOf: fingerprintURL, encoding: .utf8)
            if !force, let previous, previous.sourceReadPending != true,
               let generated = previous.generatedAt, Calendar.current.isDateInToday(generated),
               let fingerprint, fingerprint == priorFingerprint { return false }
            var candidate: CodexUsageSnapshot
            if provider == .opencode {
                guard let snapshot = OpenCodeUsageReader().snapshot() else { return false }
                candidate = snapshot
            } else {
                let read = ClaudeUsageReader().snapshotResult()
                candidate = read.snapshot
                candidate.sourceReadPending = read.sourceReadPending
                if var limits = candidate.rateLimits {
                    let prior = previous?.rateLimits?.consumptionSamples ?? []
                    limits.consumptionSamples = SnapshotRefresh.recentSamples(
                        prior + (limits.consumptionSamples ?? []), now: Date())
                    candidate.rateLimits = limits
                }
            }
            guard candidate.hasUsage else { return false }
            candidate.sourceProvider = provider
            let changed = SnapshotRefresh.hasSemanticChanges(candidate, from: previous)
            // Commit the fingerprint only after a stable read. Incomplete reads
            // must be retried even when filesystem metadata is unchanged.
            let stable = candidate.sourceReadPending != true && fingerprint != nil
                && fingerprint == sourceFingerprint(provider)
            if !changed {
                if stable { try? fingerprint?.write(to: fingerprintURL, atomically: true, encoding: .utf8) }
                return false
            }
            candidate.generatedAt = Date()
            guard CodexUsageSnapshotStore.save(candidate, provider: provider) else { return false }
            if stable { try? fingerprint?.write(to: fingerprintURL, atomically: true, encoding: .utf8) }
            reloadWidgetsIfShowing(provider)
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .codexUsageSnapshotDidChange, object: nil)
            }
            return true
        }
    }

    static func sourceFingerprint(_ provider: UsageProvider) -> String? {
        let zone = Calendar.current.timeZone.identifier
        if provider == .claude { return zone + "|" + ClaudeUsageReader().sourceFingerprint() }
        guard provider == .opencode else { return nil }
        let database = OpenCodeUsageReader().databaseURL
        // SQLite readers touch -shm themselves; only the database and WAL
        // describe new data. Check both to notice WAL checkpoint/truncation.
        let parts = [database, URL(fileURLWithPath: database.path + "-wal")].map { url -> String in
            var metadata = stat()
            guard stat(url.path, &metadata) == 0 else { return "missing" }
            return "\(metadata.st_ino):\(metadata.st_size):\(metadata.st_mtimespec.tv_sec):\(metadata.st_mtimespec.tv_nsec):\(metadata.st_ctimespec.tv_sec):\(metadata.st_ctimespec.tv_nsec)"
        }
        return zone + "|" + parts.joined(separator: "|")
    }

    private static let reloadLock = NSLock()
    nonisolated(unsafe) private static var lastWidgetReload: Date?

    /// Agents write after every reply; WidgetKit budgets reloads, so ask at most once a minute.
    static func reloadWidgetsIfShowing(_ provider: UsageProvider, now: Date = .now) {
        let configurations = DesktopWidgetConfigurationsStore.load()
        guard [configurations.small, configurations.medium, configurations.large].contains(where: { $0.provider == provider })
        else { return }
        reloadLock.lock()
        defer { reloadLock.unlock() }
        guard lastWidgetReload.map({ now.timeIntervalSince($0) >= 60 }) != false else { return }
        lastWidgetReload = now
        CodexWidgetReloader.reloadAll()
    }

    static func runAll(force: Bool = false) {
        for provider in [UsageProvider.claude, .opencode] {
            Task.detached(priority: .utility) { run(provider, force: force) }
        }
    }
}
