import Foundation
import CoreServices
import Testing
@testable import Runway

@Suite
struct RefreshCoordinatorTests {
    @Test("Astra prices cached inputs and applies the long rate only above 272K per request")
    func astraCost() throws {
        let price = try #require(ModelPricingCatalog.pricing(for: "gpt-6.3-astra-2026-12-01"))
        var usage = TokenUsage(input: 272_000, cachedInput: 270_000, output: 1000, reasoningOutput: 100, total: 273_000)
        #expect(abs(price.estimatedCost(for: usage) - 0.164) < 0.000001)
        usage.input += 1
        usage.total += 1
        #expect(abs(price.estimatedCost(for: usage) - 0.308016) < 0.000001)
    }

    @Test("Missing app data still requests a timeline from the widget cache")
    func missingWidgetData() {
        var requests = 0
        let ready = CodexWidgetReloader.reloadAll(dataReady: { false }, request: { requests += 1 })
        #expect(!ready)
        #expect(requests == 1)
    }

    @MainActor
    @Test("An index created after monitoring starts refreshes without a polling fallback")
    func newlyCreatedSessionIndexTriggersRefresh() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let codex = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        var refreshes = 0
        let monitor = SourceChangeMonitor(home: home, headroomDirectory: home.appendingPathComponent("headroom"), debounceInterval: 1) {
            refreshes += 1
        }
        monitor.start()
        defer { monitor.stop() }
        try await Task.sleep(for: .seconds(2))
        let before = refreshes
        try Data("{}\n".utf8).write(to: codex.appendingPathComponent("session_index.jsonl"), options: .atomic)
        for _ in 0..<80 where refreshes == before { try await Task.sleep(for: .milliseconds(50)) }
        #expect(refreshes > before)
        try await Task.sleep(for: .seconds(2))
        let beforeDeletion = refreshes
        try FileManager.default.removeItem(at: codex.appendingPathComponent("session_index.jsonl"))
        for _ in 0..<80 where refreshes == beforeDeletion { try await Task.sleep(for: .milliseconds(50)) }
        #expect(refreshes > beforeDeletion)
        try await Task.sleep(for: .seconds(2))
        let afterIndex = refreshes
        try Data("ignored".utf8).write(to: codex.appendingPathComponent("unrelated-cache.json"))
        try await Task.sleep(for: .seconds(2))
        #expect(refreshes == afterIndex)
    }

    @Test("A final source event arriving during another pass gets a follow-up without a timer")
    func lateSourceEventIsNotLost() async {
        let calls = CallRecorder()
        let coordinator = RefreshCoordinator(engine: { trigger, force in
            await calls.record(trigger: trigger, force: force)
            try? await Task.sleep(for: .milliseconds(50))
            return RefreshResult(outcome: .updated, snapshot: nil, message: "updated")
        })
        async let foreground = coordinator.refresh(trigger: .foreground)
        while await calls.count == 0 { await Task.yield() }
        _ = await coordinator.refreshAfterSourceChange()
        _ = await foreground
        #expect(await calls.count == 2)
        #expect(await calls.values.last?.trigger == .sourceChange)
    }

    @Test("Observation-only changes do not rewrite snapshots; limits, retries and consumption samples do")
    func semanticSnapshotChanges() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var previous = CodexUsageSnapshot.empty
        previous.generatedAt = now
        previous.accountUsageObservedAt = now
        let window = RateLimitWindow(usedPercent: 20, windowMinutes: 300,
            resetsAt: now.addingTimeInterval(3_600), observedAt: now)
        previous.rateLimits = CodexRateLimits(fiveHour: window, weekly: nil, history: [], accountObservedAt: now)
        var candidate = previous
        candidate.generatedAt = now.addingTimeInterval(10)
        candidate.accountUsageObservedAt = candidate.generatedAt
        candidate.rateLimits?.accountObservedAt = candidate.generatedAt
        candidate.rateLimits?.fiveHour?.observedAt = now.addingTimeInterval(10)
        #expect(!SnapshotRefresh.hasSemanticChanges(candidate, from: previous))
        candidate.rateLimits?.fiveHour?.usedPercent = 21
        #expect(SnapshotRefresh.hasSemanticChanges(candidate, from: previous))
        candidate = previous
        candidate.rateLimits?.fiveHour = nil
        #expect(SnapshotRefresh.hasSemanticChanges(candidate, from: previous))
        candidate = previous
        candidate.sourceReadPending = true
        #expect(SnapshotRefresh.hasSemanticChanges(candidate, from: previous))
        candidate = previous
        candidate.rateLimits?.consumptionSamples = [window]
        #expect(SnapshotRefresh.hasSemanticChanges(candidate, from: previous))
    }

    @Test("Closed desktop apps allow event-driven CLI usage without lifecycle polling")
    func closedDesktopAppsAreIdle() async {
        let calls = CallRecorder()
        let coordinator = RefreshCoordinator(isSourceAppRunning: { false }) { trigger, force in
            await calls.record(trigger: trigger, force: force)
            return RefreshResult(outcome: .updated, snapshot: nil, message: "updated")
        }
        for trigger: RefreshTrigger in [.foreground, .fallbackTimer, .backgroundAgent, .wake] {
            let result = await coordinator.refresh(trigger: trigger)
            #expect(result.outcome == .unchanged)
        }
        #expect(await calls.count == 0)
        _ = await coordinator.refresh(trigger: .sourceChange)
        _ = await coordinator.refresh(trigger: .launch)
        _ = await coordinator.refresh(trigger: .manual)
        #expect(await calls.values.map(\.trigger) == [.sourceChange, .launch, .manual])
    }

    @Test("Queued CLI source events are collected even after the desktop app closes")
    func queuedRefreshRechecksPresence() async {
        let calls = CallRecorder()
        let coordinator = RefreshCoordinator(isSourceAppRunning: { await calls.count == 0 }) { trigger, force in
            await calls.record(trigger: trigger, force: force)
            try? await Task.sleep(for: .milliseconds(50))
            return RefreshResult(outcome: .updated, snapshot: nil, message: "updated")
        }
        async let foreground = coordinator.refresh(trigger: .foreground)
        while await calls.count == 0 { await Task.yield() }
        let result = await coordinator.refreshAfterSourceChange()
        _ = await foreground
        #expect(result.outcome == .updated)
        #expect(await calls.count == 2)
        _ = await coordinator.refresh(trigger: .manual)
        #expect(await calls.count == 3)
    }

    @Test("ISO account dates stay Gregorian in the user's time zone", arguments: [Calendar.Identifier.buddhist, .japanese])
    func accountUsageDatesUseGregorianCalendar(identifier: Calendar.Identifier) throws {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Vancouver"))
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let today = try #require(gregorian.date(from: DateComponents(year: 2026, month: 10, day: 13)))
        let yesterday = try #require(gregorian.date(byAdding: .day, value: -1, to: today))
        let result: [String: Any] = [
            "summary": ["lifetimeTokens": 10_200],
            "dailyUsageBuckets": [
                ["startDate": "2026-10-13", "tokens": 4_800],
                ["startDate": "2026-10-12", "tokens": 5_400]
            ]
        ]
        let days = try #require(CodexAccountReader.decodeUsageDays(result, calendar: calendar))
        #expect(days.map(\.date) == [yesterday, today])
        var snapshot = CodexUsageSnapshot.empty
        snapshot.accountLifetimeTokens = 10_200
        snapshot.accountUsageDays = days
        let now = today.addingTimeInterval(3_600)
        #expect(snapshot.accountDays(for: .today, calendar: calendar, now: now)?.map(\.tokens) == [4_800])
        #expect(snapshot.accountDays(for: .sevenDays, calendar: calendar, now: now)?.map(\.tokens) == [5_400, 4_800])
        #expect(snapshot.accountDays(for: .month, calendar: calendar, now: now)?.map(\.tokens) == [5_400, 4_800])
        #expect(snapshot.accountDays(for: .lifetime, calendar: calendar, now: now)?.map(\.date) == [yesterday, today])
    }

    @Test("Account daily buckets must cover the account lifetime exactly")
    func accountUsageBuckets() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let result: [String: Any] = [
            "summary": ["lifetimeTokens": 10_200],
            "dailyUsageBuckets": [
                ["startDate": "2026-10-12", "tokens": 5_400],
                ["startDate": "2026-10-13", "tokens": 4_800]
            ]
        ]
        let days = try #require(CodexAccountReader.decodeUsageDays(result, calendar: calendar))
        #expect(days.map(\.tokens) == [5_400, 4_800])
        var incomplete = result
        incomplete["summary"] = ["lifetimeTokens": 10_201]
        #expect(CodexAccountReader.decodeUsageDays(incomplete, calendar: calendar) == nil)
    }

    @Test("Pro plans hide five-hour windows without discarding the account record")
    func proPresentation() throws {
        let now = Date()
        let hourly: [String: Any] = ["usedPercent": 20.0, "windowDurationMins": 300,
            "resetsAt": now.addingTimeInterval(3600).timeIntervalSince1970]
        for plan in ["pro", "prolite", "Pro"] {
            let account = try #require(CodexAccountReader.decodeRateLimits(["rateLimits": ["planType": plan, "primary": hourly]], now: now))
            #expect(account.fiveHour != nil)
            #expect(!account.showsFiveHour)
            let merged = SnapshotRefresh.mergedLimits(local: nil, previous: nil, account: account, now: now)
            let cached = SnapshotRefresh.mergedLimits(local: account, previous: merged, account: nil, now: now)
            #expect(cached?.planType == plan)
            #expect(cached?.showsFiveHour == false)
        }
        let plus = try #require(CodexAccountReader.decodeRateLimits(["rateLimits": ["planType": "plus", "primary": hourly]], now: now))
        #expect(plus.showsFiveHour)
        #expect(CodexRateLimits(fiveHour: nil, weekly: nil, history: []).showsFiveHour == false)
    }

    @Test("Account primary weekly window is never mislabeled five-hour")
    func accountWindowMapping() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let weekly: [String: Any] = ["usedPercent": 65.0, "windowDurationMins": 10_080,
            "resetsAt": now.addingTimeInterval(86_400).timeIntervalSince1970]
        let hourly: [String: Any] = ["usedPercent": 10.0, "windowDurationMins": 300,
            "resetsAt": now.addingTimeInterval(3_600).timeIntervalSince1970]
        let data: [String: Any] = ["rateLimits": ["primary": hourly],
            "rateLimitsByLimitId": ["codex": ["primary": weekly, "secondary": NSNull()]]]
        let account = try #require(CodexAccountReader.decodeRateLimits(data, now: now))
        #expect(account.fiveHour == nil)
        #expect(account.weekly?.remainingPercent == 35)
        let local = CodexRateLimits(fiveHour: RateLimitWindow(usedPercent: 10, windowMinutes: 300,
            resetsAt: now.addingTimeInterval(3_600), observedAt: now.addingTimeInterval(-10)), weekly: nil, history: [])
        let merged = try #require(SnapshotRefresh.mergedLimits(local: local, previous: nil, account: account, now: now))
        #expect(merged.fiveHour == nil)
        #expect(merged.weekly?.remainingPercent == 35)
        let cached = SnapshotRefresh.mergedLimits(local: local, previous: merged, account: nil, now: now.addingTimeInterval(15))
        #expect(cached?.fiveHour == nil)
        #expect(cached?.weekly?.remainingPercent == 35)
        let reversed = try #require(CodexAccountReader.decodeRateLimits(["rateLimits": ["primary": weekly, "secondary": hourly]], now: now))
        #expect(reversed.fiveHour?.remainingPercent == 90)
        #expect(reversed.weekly?.remainingPercent == 35)
    }

    @Test("Frequent source changes do not relaunch account polling every time")
    func accountPollingBudget() {
        let now = Date()
        #expect(!SnapshotRefresh.shouldReadAccount(lastAttempt: now.addingTimeInterval(-15), trigger: .sourceChange, now: now))
        #expect(!SnapshotRefresh.shouldReadAccount(lastAttempt: now.addingTimeInterval(-3600), trigger: .fallbackTimer, now: now))
        #expect(SnapshotRefresh.shouldReadAccount(lastAttempt: now, trigger: .manual, now: now))
        #expect(!SnapshotRefresh.shouldReadAccount(lastAttempt: now, trigger: .wake, now: now))
        #expect(!SnapshotRefresh.shouldReadAccount(lastAttempt: now, trigger: .launch, now: now))
        #expect(!SnapshotRefresh.shouldReadAccount(lastAttempt: nil, trigger: .sourceChange, now: now))
        #expect(!SnapshotRefresh.shouldReadAccount(lastAttempt: now.addingTimeInterval(-899), trigger: .foreground, now: now))
        #expect(SnapshotRefresh.shouldReadAccount(lastAttempt: now.addingTimeInterval(-900), trigger: .foreground, now: now))
        #expect(SnapshotRefresh.shouldReadAccount(lastAttempt: now.addingTimeInterval(3600), trigger: .wake, now: now))
    }

    @Test("Metadata and shared-memory touches do not trigger source reads")
    func sourceEventFiltering() {
        #expect(!SourceChangeMonitor.changesContents(UInt32(kFSEventStreamEventFlagItemInodeMetaMod)))
        #expect(!SourceChangeMonitor.changesContents(UInt32(kFSEventStreamEventFlagItemFinderInfoMod)))
        for flag in [kFSEventStreamEventFlagItemModified, kFSEventStreamEventFlagItemCreated,
                     kFSEventStreamEventFlagItemRemoved, kFSEventStreamEventFlagItemRenamed,
                     kFSEventStreamEventFlagMustScanSubDirs] {
            #expect(SourceChangeMonitor.changesContents(UInt32(flag)))
        }
    }

    @Test("Missing local logs keep cached account usage only between account reads")
    func missingLocalAccountFallback() {
        #expect(SnapshotRefresh.accountAvailableWhenLocalMissing(fetched: 10_200, cached: nil, attempted: true))
        #expect(SnapshotRefresh.accountAvailableWhenLocalMissing(fetched: nil, cached: 10_200, attempted: false))
        #expect(!SnapshotRefresh.accountAvailableWhenLocalMissing(fetched: nil, cached: 10_200, attempted: true))
        #expect(!SnapshotRefresh.accountAvailableWhenLocalMissing(fetched: nil, cached: nil, attempted: false))
    }

    @Test("Simultaneous refresh requests share one engine pass")
    func coalescesSimultaneousRequests() async {
        let calls = CallRecorder()
        let coordinator = RefreshCoordinator(engine: { trigger, force in
            await calls.record(trigger: trigger, force: force)
            try? await Task.sleep(for: .milliseconds(50))
            return RefreshResult(outcome: .updated, snapshot: nil, message: "updated")
        })

        await withTaskGroup(of: RefreshResult.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    await coordinator.refresh(trigger: .sourceChange)
                }
            }
            for await result in group {
                #expect(result.outcome == .updated)
            }
        }

        #expect(await calls.count == 1)
    }

    @Test("Manual refresh always reaches the engine as forced")
    func manualRefreshIsForced() async {
        let calls = CallRecorder()
        let coordinator = RefreshCoordinator(engine: { trigger, force in
            await calls.record(trigger: trigger, force: force)
            return RefreshResult(outcome: .updated, snapshot: nil, message: "updated")
        })

        _ = await coordinator.refresh(trigger: .manual)

        #expect(await calls.values == [RecordedCall(trigger: .manual, force: true)])
    }

    @Test("A forced request behind an unforced pass queues one follow-up")
    func queuesOneForcedFollowUp() async {
        let calls = CallRecorder()
        let coordinator = RefreshCoordinator(engine: { trigger, force in
            await calls.record(trigger: trigger, force: force)
            try? await Task.sleep(for: .milliseconds(40))
            return RefreshResult(outcome: .updated, snapshot: nil, message: "updated")
        })

        async let background = coordinator.refresh(trigger: .backgroundAgent)
        while await calls.count == 0 {
            await Task.yield()
        }
        async let firstManual = coordinator.refresh(trigger: .manual)
        async let secondManual = coordinator.refresh(trigger: .manual)
        _ = await [background, firstManual, secondManual]

        #expect(await calls.count == 2)
        #expect(await calls.values.last?.force == true)
    }

    @Test("Matching fingerprints make an unforced background pass unchanged")
    func matchingFingerprintIsUnchanged() async {
        let coordinator = RefreshCoordinator(engine: { trigger, force in
            let unchanged = SnapshotRefresh.canReuseSnapshot(
                previousFingerprint: "same",
                currentFingerprint: "same",
                hasSnapshot: true,
                force: force
            )
            return RefreshResult(
                outcome: trigger == .backgroundAgent && unchanged ? .unchanged : .updated,
                snapshot: nil,
                message: "complete"
            )
        })

        let result = await coordinator.refresh(trigger: .backgroundAgent)

        #expect(result.outcome == .unchanged)
    }

    @Test("Widgets reload for changed data and pending retries, never an unchanged launch")
    func widgetSyncRetry() {
        #expect(SnapshotRefresh.shouldReloadWidget(outcome: .unchanged, trigger: .backgroundAgent, syncPending: true))
        #expect(!SnapshotRefresh.shouldReloadWidget(outcome: .unchanged, trigger: .launch, syncPending: false))
        #expect(SnapshotRefresh.shouldReloadWidget(outcome: .unchanged, trigger: .manual, syncPending: false))
        #expect(!SnapshotRefresh.shouldReloadWidget(outcome: .unchanged, trigger: .backgroundAgent, syncPending: false))
        let now = Date()
        #expect(SnapshotRefresh.shouldReloadWidget(outcome: .updated, trigger: .sourceChange, syncPending: false, lastRequested: now, now: now))
        #expect(SnapshotRefresh.shouldReloadWidget(outcome: .updated, trigger: .sourceChange, syncPending: false, lastRequested: now.addingTimeInterval(-60), now: now))
        #expect(SnapshotRefresh.shouldReloadWidget(outcome: .updated, trigger: .backgroundAgent, syncPending: false, lastRequested: now.addingTimeInterval(3600), now: now))
        #expect(SnapshotRefresh.shouldReloadWidget(outcome: .unchanged, trigger: .backgroundAgent, syncPending: false,
            reloadPending: true, lastRequested: now, now: now))
        #expect(SnapshotRefresh.shouldReloadWidget(outcome: .unchanged, trigger: .backgroundAgent, syncPending: false,
            reloadPending: true, lastRequested: now, now: now.addingTimeInterval(60)))
    }
}

private struct RecordedCall: Equatable {
    var trigger: RefreshTrigger
    var force: Bool
}

private actor CallRecorder {
    private(set) var values: [RecordedCall] = []
    var count: Int { values.count }

    func record(trigger: RefreshTrigger, force: Bool) {
        values.append(RecordedCall(trigger: trigger, force: force))
    }
}
