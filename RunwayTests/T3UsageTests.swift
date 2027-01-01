import Foundation
import SQLite3
import Testing
@testable import Runway

@Suite("T3 Code attribution")
struct T3UsageTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let codexID = "aaaaaaaa-2222-3333-4444-555555555555"
    let claudeID = "bbbbbbbb-2222-3333-4444-555555555555"
    let other = "cccccccc-2222-3333-4444-555555555555"
    var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    private func row(_ id: String, _ tokens: Int, ago: TimeInterval = 0) -> CodexSessionSummary {
        let time = now.addingTimeInterval(-ago)
        var usage = TokenUsage.zero
        usage.total = tokens
        return CodexSessionSummary(id: "\(id)#day", startedAt: time, updatedAt: time, usage: usage,
                                   turns: 2, model: "Test", estimatedCostUSD: 1.25)
    }

    private func snapshot(_ rows: [CodexSessionSummary], provider: UsageProvider = .codex) -> CodexUsageSnapshot {
        var result = CodexUsageSnapshot.empty(for: provider)
        result.recentSessions = rows
        result.activityDays = rows.map {
            DailyUsage(date: calendar.startOfDay(for: $0.updatedAt), usage: $0.usage, sessions: 1, turns: $0.turns)
        }
        return result
    }

    private func database(olderTurns: Bool = false, _ body: (T3UsageReader) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.resolvingSymlinksInPath().appendingPathComponent("statev2.sqlite")
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let threads = "orchestration_v2_projection_provider_threads"
        let turns = "orchestration_v2_projection_provider_turns"
        let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let malformed = "not valid json"
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE \(threads) (provider_thread_id TEXT, thread_id TEXT, provider TEXT, payload_json TEXT);
            CREATE TABLE \(turns) (provider_thread_id TEXT, thread_id TEXT, completed_at TEXT, status TEXT, payload_json TEXT);
            INSERT INTO \(threads) VALUES
                ('1','a','codex','{"nativeThreadRef":{"strength":"strong","nativeId":"\(codexID)","driver":"codex"}}'),
                ('2','b','claudeAgent','{"nativeThreadRef":{"strength":"strong","nativeId":"\(claudeID)","driver":"claudeAgent"}}'),
                ('3','c','codex','{"nativeThreadRef":{"strength":"weak","nativeId":"\(other)","driver":"codex"}}'),
                ('4','d','codex','{"nativeThreadRef":{"strength":"strong","nativeId":"\(other)","driver":"claudeAgent"}}'),
                ('5','e','codex','\(malformed)'),
                ('6','f','opencode','{"nativeThreadRef":{"strength":"strong","nativeId":"ses_123","driver":"opencode"}}');
            INSERT INTO \(turns) VALUES
                ('1','a','\(stamp)','completed','{"nativeTurnRef":{"nativeId":"x"},"turnTokenUsage":{"inputTokens":400,"outputTokens":40,"cachedInputTokens":250,"reasoningOutputTokens":10,"usageStatus":"complete","usageScope":"main_agent"}}'),
                ('1','a','\(stamp)','completed','{"nativeTurnRef":{"nativeId":"x"},"turnTokenUsage":{"inputTokens":400,"outputTokens":40,"usageStatus":"complete","usageScope":"main_agent"}}'),
                ('1','a','\(stamp)','completed','{"nativeTurnRef":{"nativeId":"y"},"turnTokenUsage":{"inputTokens":100,"outputTokens":10,"usageStatus":"complete","usageScope":"main_agent"}}'),
                ('1','a','\(stamp)','completed','{"nativeTurnRef":{"nativeId":"z"},"turnTokenUsage":{"inputTokens":800,"outputTokens":90,"usageStatus":"partial","usageScope":"main_agent"}}'),
                ('1','a','\(stamp)','completed','{"nativeTurnRef":{"nativeId":"u"},"turnTokenUsage":{"inputTokens":900,"outputTokens":20,"usageStatus":"complete","usageScope":"sub_agent"}}'),
                ('1','a','\(stamp)','completed','{"nativeTurnRef":{"nativeId":"v"},"turnTokenUsage":{"inputTokens":-3,"outputTokens":20,"usageStatus":"complete","usageScope":"main_agent"}}'),
                ('1','a','\(stamp)','completed','{"nativeTurnRef":{"nativeId":"w"},"turnTokenUsage":{"inputTokens":"900","outputTokens":10,"usageStatus":"complete","usageScope":"main_agent"}}'),
                ('1','a','\(stamp)','completed','\(malformed)'),
                ('1','a','\(stamp)','failed','{"nativeTurnRef":{"nativeId":"o"},"turnTokenUsage":{"inputTokens":20,"outputTokens":55,"usageStatus":"complete","usageScope":"main_agent"}}'),
                ('1','a','2055-01-01T00:00:00.000Z','completed','{"nativeTurnRef":{"nativeId":"p"},"turnTokenUsage":{"inputTokens":10,"outputTokens":10,"usageStatus":"complete","usageScope":"main_agent"}}'),
                ('1','a','2020-01-01T00:00:00.000Z','completed','{"nativeTurnRef":{"nativeId":"q"},"turnTokenUsage":{"inputTokens":10,"outputTokens":10,"usageStatus":"complete","usageScope":"main_agent"}}');
            """
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        if olderTurns {
            for weeks in 1...4 {
                let completed = ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(weeks * 7 * 86400)))
                let insert = """
                    INSERT INTO \(turns) VALUES
                    ('2','b','\(completed)','completed','{"nativeTurnRef":{"nativeId":"week-\(weeks)"},"turnTokenUsage":{"inputTokens":\(weeks * 100),"outputTokens":50,"usageStatus":"complete","usageScope":"main_agent"}}')
                    """
                try #require(sqlite3_exec(db, insert, nil, nil, nil) == SQLITE_OK)
            }
        }
        func dataVersion() -> Int32 {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { return -1 }
            return sqlite3_column_int(statement, 0)
        }
        let original = dataVersion()
        #expect(original > 0)
        try body(T3UsageReader(databaseURL: url))
        #expect(dataVersion() == original)
    }

    @Test("Strong references select daily native usage without adding overlapping T3 turns")
    func native() throws {
        try database { reader in
            let sources: [UsageProvider: CodexUsageSnapshot] = [
                .codex: snapshot([row(codexID.uppercased(), 70), row(codexID, 35, ago: 86400), row(other, 10)]),
                .claude: snapshot([row(claudeID, 50), row(codexID, 20)], provider: .claude),
                .opencode: snapshot([row("ses_123", 15)], provider: .opencode)
            ]
            let report = reader.read(snapshots: sources, allowed: Set(UsageProvider.allCases), calendar: calendar, now: now)
            #expect(report.status == .connected)
            #expect(report.sessionCount == 3)
            #expect(report.directSessionCount == 0)
            #expect(!report.incomplete)
            #expect(report.contains(codexID, provider: .codex))
            #expect(!report.contains(other, provider: .codex))
            #expect(!report.contains(codexID, provider: .claude))
            let all = OverviewUsage(snapshots: sources, measure: .tokens, t3: report, calendar: calendar, now: now)
            let t3 = OverviewUsage(snapshots: sources, measure: .tokens, t3: report, t3Only: true, calendar: calendar, now: now)
            #expect(all.periodValue == 200)
            #expect(t3.periodValue == 170)
            #expect(t3.todayValue == 135)
            #expect(t3.periodUsage.requests == 8)
            #expect(t3.periodUsage.sessions == 4)
            let cost = OverviewUsage(snapshots: sources, measure: .apiEquivalentCost, t3: report, t3Only: true, calendar: calendar, now: now)
            #expect(cost.periodValue == 5)
        }
    }

    @Test("Only complete main-agent turns fill missing sessions without inventing prices or requests")
    func direct() throws {
        try database { reader in
            let report = reader.read(snapshots: [:], allowed: [.codex], calendar: calendar, now: now)
            #expect(report.status == .connected)
            #expect(report.directSessionCount == 1)
            #expect(report.incomplete)
            #expect(!report.contains(claudeID, provider: .claude))
            let day = try #require(report.days[.codex]?.first)
            #expect(day.usage.total == 550)
            #expect(day.usage.input == 500)
            #expect(day.usage.output == 50)
            #expect(day.sessions == 1)
            #expect(day.turns == nil)
            #expect(day.estimatedCostMicros == nil)
            for measure in [UsageMeasure.tokens, .requests, .apiEquivalentCost, .sessions] {
                let all = OverviewUsage(snapshots: [:], measure: measure, t3: report, calendar: calendar, now: now)
                let filtered = OverviewUsage(snapshots: [:], measure: measure, t3: report, t3Only: true, calendar: calendar, now: now)
                #expect(all.periodValue == filtered.periodValue)
                #expect(all.periodValue == day.reportedValue(for: measure))
            }
        }
    }

    @Test("Anonymous historical totals never receive an overlapping T3 supplement")
    func legacyAndDuplicates() throws {
        try database { reader in
            var old = snapshot([row(other, 900)])
            old.recentSessions = []
            let report = reader.read(snapshots: [.codex: old], allowed: [.codex], calendar: calendar, now: now)
            #expect(report.supplements[.codex]?.isEmpty == true)
            let all = OverviewUsage(snapshots: [.codex: old], measure: .tokens, t3: report, calendar: calendar, now: now)
            #expect(all.periodValue == 900)
            let repeated = snapshot([row(codexID, 20, ago: 60), row(codexID, 25)])
            let matched = reader.read(snapshots: [.codex: repeated], allowed: [.codex], calendar: calendar, now: now)
            #expect(matched.days[.codex]?.first?.usage.total == 25)
            #expect(matched.sessionCount == 1)
        }
    }

    @Test("Disabled, missing, unreadable and unsupported sources leave existing agents alone")
    func missing() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let reader = T3UsageReader(databaseURL: path)
        #expect(reader.read(snapshots: [:], allowed: []).status == .noAccess)
        #expect(reader.read(snapshots: [:], allowed: [.codex]).status == .missing)
        #expect(!FileManager.default.fileExists(atPath: path.path))
        try Data("unsupported".utf8).write(to: path)
        #expect(reader.read(snapshots: [:], allowed: [.codex]).status == .unavailable)
        #expect(try Data(contentsOf: path) == Data("unsupported".utf8))
    }
}


extension T3UsageTests {
    @Test("Historical T3 turns inform the forecast without leaking into the current seven days")
    func backfill() throws {
        try database(olderTurns: true) { reader in
            let report = reader.read(snapshots: [:], allowed: [.claude], calendar: calendar, now: now)
            #expect(report.status == .connected)
            #expect(report.sessionCount == 0)
            #expect(report.hasDirectHistory)
            #expect(!report.supplementedThisWeek)
            #expect(!report.incomplete)
            let today = OverviewUsage(snapshots: [:], measure: .tokens, t3: report, t3Only: true, calendar: calendar, now: now)
            #expect(today.periodValue == nil)
            for t3Only in [false, true] {
                let days = report.activity(for: .claude, native: [], t3Only: t3Only)
                let projection = try #require(WeeklyTokenForecast(days: days, now: now, calendar: calendar))
                #expect(projection.weeks == [450, 350, 250, 150])
                #expect(projection.expected == 300)
            }
        }
    }

    @Test("Padded zeros and duplicate T3 references cannot turn unknown prices into free usage")
    func padded() throws {
        try database { reader in
            var native = CodexUsageSnapshot.empty
            native.activityDays = [DailyUsage(date: calendar.startOfDay(for: now), usage: .zero, sessions: 0, turns: 0)]
            let report = reader.read(snapshots: [.codex: native], allowed: [.codex], calendar: calendar, now: now)
            for measure in [UsageMeasure.apiEquivalentCost, .requests] {
                let usage = OverviewUsage(snapshots: [.codex: native], measure: measure, t3: report, calendar: calendar, now: now)
                #expect(usage.periodValue == nil)
                #expect(usage.todayValue == nil)
            }
        }
    }

    @Test("The reader rejects a linked database even when its target is valid")
    func linkedFile() throws {
        try database { reader in
            let link = reader.databaseURL.deletingLastPathComponent().appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: reader.databaseURL)
            let blocked = T3UsageReader(databaseURL: link).read(snapshots: [:], allowed: [.codex])
            #expect(blocked.status == .unavailable)
        }
    }

    @Test("T3 tracking defaults on for existing settings and respects an explicit opt-out")
    func settings() throws {
        let legacy = LegacySettingsSource(object: { _ in nil }, widgetSettings: nil)
        let original = CodexUsageSettingsStore.load(data: Data("{}".utf8), legacy: legacy)
        #expect(original.settings.tracksT3)
        var settings = original.settings
        settings.tracksT3 = false
        let saved = CodexUsageSettingsStore.load(data: try JSONEncoder().encode(settings), legacy: legacy)
        #expect(!saved.settings.tracksT3)
        #expect(saved.settings.tracksClaude)
        #expect(saved.repairedFields.isEmpty)
    }

    @MainActor
    @Test("T3 WAL writes trigger local refreshes and shared-memory locks do not")
    func walMonitor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var calls = 0
        let monitor = SourceChangeMonitor(t3Database: root.appendingPathComponent("statev2.sqlite"), debounceInterval: 1) { calls += 1 }
        monitor.start()
        defer { monitor.stop() }
        try Data([1]).write(to: root.appendingPathComponent("statev2.sqlite-shm"))
        try await Task.sleep(for: .seconds(2))
        #expect(calls == 0)
        try Data([2]).write(to: root.appendingPathComponent("statev2.sqlite-wal"))
        for _ in 0..<80 where calls == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(calls > 0)
    }
}
