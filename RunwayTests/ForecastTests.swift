import Foundation
import Testing
@testable import Runway

@Suite("Allowance and local usage forecasts")
struct ForecastTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(_ used: Double, _ minutesAgo: Double = 0,
                         duration: Int = 300, reset: Double = 3600) -> RateLimitWindow {
        RateLimitWindow(usedPercent: used, windowMinutes: duration,
                        resetsAt: now.addingTimeInterval(reset), observedAt: now.addingTimeInterval(-60 * minutesAgo))
    }

    @Test("A sustained rate projects from the observation, never the time the view opened")
    func projection() {
        let point = reading(90)
        let samples = [reading(85, 5), point, reading(80, 10)]
        let result = AllowanceForecast(window: point, samples: samples, now: now.addingTimeInterval(90))
        #expect(result.outlook == .beforeReset(at: now.addingTimeInterval(600)))
        #expect(result.pointsPerHour == 60)
        #expect(result.observations == 3)
        #expect(result.span == 600)
        #expect(result.deadlines.contains(now.addingTimeInterval(300)))
        #expect(result.deadlines.contains(now.addingTimeInterval(600)))
    }

    @Test("Through reset reports the projected remainder, including a tie with reset")
    func throughReset() {
        let result = AllowanceForecast(window: reading(30), samples: [reading(20, 10), reading(20, 5)], now: now)
        #expect(result.outlook == .throughReset(remaining: 10))
        let tie = AllowanceForecast(window: reading(40), samples: [reading(30, 10), reading(31, 5)], now: now)
        #expect(tie.outlook == .throughReset(remaining: 0))
    }

    @Test("No spikes from rounded readings, idle gaps or duplicate observations")
    func roundingAndGaps() {
        let samples = [reading(89, 12), reading(89, 3), reading(89, 1)]
        let result = AllowanceForecast(window: reading(90), samples: samples, now: now)
        #expect(result.pointsPerHour == 5)
        #expect(result.outlook == .throughReset(remaining: 5))
        let gap = AllowanceForecast(window: reading(90), samples: [reading(20, 27), reading(60, 18), reading(85, 3)], now: now)
        #expect(gap.outlook == .waiting)
        #expect(gap.observations == 2)
        let repeated = AllowanceForecast(window: reading(90), samples: Array(repeating: reading(88, 10), count: 4), now: now)
        #expect(repeated.outlook == .waiting)
        let flat = AllowanceForecast(window: reading(40), samples: [reading(40, 12), reading(40, 4)], now: now)
        #expect(flat.outlook == .steady)
        #expect(flat.pointsPerHour == nil)
    }

    @Test("Current, expired, stale and inconsistent readings stay distinct")
    func boundaries() {
        let readings = [reading(12, 10), reading(14, 5)]
        #expect(AllowanceForecast(window: reading(100), samples: [], now: now).outlook == .exhausted)
        #expect(AllowanceForecast(window: reading(99, 5), samples: readings, now: now).outlook == .stale)
        #expect(AllowanceForecast(window: reading(99, 1, reset: 0), samples: readings, now: now).outlook == .expired)
        let invalid = [reading(12, -1), reading(12, duration: 120), reading(12, reset: 25_000),
                       reading(.infinity), reading(.nan), reading(-1), reading(101)]
        for window in invalid {
            #expect(AllowanceForecast(window: window, samples: readings, now: now).outlook == .inconsistent)
        }
        for anomaly in [reading(11, 4), reading(20, 5), reading(30, 1), reading(10, -1), reading(.nan, 6)] {
            #expect(AllowanceForecast(window: reading(18), samples: readings + [anomaly], now: now).outlook == .inconsistent)
        }
        let predicted = AllowanceForecast(window: reading(99), samples: [reading(89, 10), reading(93, 5)],
                                          now: now.addingTimeInterval(61))
        #expect(predicted.outlook == .stale)
    }

    @Test("Unrelated resets and durations are excluded and Pro visibility is respected")
    func separation() {
        let weekly = reading(67, duration: 10_080)
        let recent = [reading(14, 10), reading(18, 5), reading(20, 10, duration: 10_080, reset: 3599)]
        var limits = CodexRateLimits(fiveHour: reading(24), weekly: weekly, history: [], consumptionSamples: recent)
        #expect(limits.forecasts(at: now).map(\.outlook) == [.throughReset(remaining: 16), .waiting])
        limits.planType = "pro"
        #expect(limits.forecasts(at: now).map(\.outlook) == [.waiting])
        limits.weekly = nil
        #expect(limits.forecasts(at: now).isEmpty)
    }

    @Test("Repeated reads of a bridge file retain only the actual observation per minute")
    func sampleStorage() {
        let original = reading(10, 10)
        let replacement = reading(11, 9.9)
        let samples = [original, replacement, reading(17, 5), reading(22), reading(9, 61), reading(33, -2)]
        let merged = SnapshotRefresh.recentSamples(samples + samples, now: now)
        #expect(merged == [replacement, reading(17, 5), reading(22)])
        let cached = SnapshotRefresh.recentSamples(merged, now: now.addingTimeInterval(330))
        #expect(cached == merged)
        #expect(AllowanceForecast(window: reading(22), samples: cached, now: now.addingTimeInterval(330)).outlook == .stale)
    }

    @Test("Full calendar weeks ignore today, padded history and an outlier across DST")
    func weeklyTokens() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Vancouver"))
        let end = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 12, hour: 14)))
        func day(_ offset: Int, _ tokens: Int, incomplete: Bool = false) -> DailyUsage {
            let date = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: end))!
            var usage = TokenUsage.zero
            usage.total = tokens
            return DailyUsage(date: date, usage: usage, sessions: 1, legacyCoverageIncomplete: incomplete)
        }
        let days = [day(0, 1_000_000), day(7, 100), day(8, 50), day(14, 100), day(21, 20_000), day(28, 200)]
        let four = try #require(WeeklyTokenForecast(days: days, now: end, calendar: calendar))
        #expect(four.weeks == [200, 20_000, 150, 100])
        #expect(four.expected == 175)
        let three = try #require(WeeklyTokenForecast(days: Array(days.dropLast()), now: end, calendar: calendar))
        #expect(three.expected == 150)
        #expect(WeeklyTokenForecast(days: Array(days.dropLast(2)) + [day(28, 0)], now: end, calendar: calendar) == nil)
        #expect(WeeklyTokenForecast(days: days + [day(5, 1, incomplete: true)], now: end, calendar: calendar) == nil)
        #expect(WeeklyTokenForecast(days: days + [day(5, Int.max)], now: end, calendar: calendar) == nil)
    }
}

extension ForecastTests {
    @Test("Claude bridge readings retain both allowances, independent of session and file order")
    func claudeStatusLine() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let projects = dir.appendingPathComponent("projects")
        let bridge = dir.appendingPathComponent("runway-usage")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bridge, withIntermediateDirectories: true)
        let reader = ClaudeUsageReader(projectsDirectory: projects, observationsDirectory: bridge,
                                       cacheURL: dir.appendingPathComponent("test-cache.json"))
        for i in [0, 2, 1] {
            let session = UUID().uuidString.lowercased()
            let record: [String: Any] = [
                "schemaVersion": 1, "provider": "claude", "sessionID": session,
                "observedAt": now.timeIntervalSince1970 - Double(i * 300),
                "fiveHour": ["usedPercent": 92 - i * 5, "resetsAt": Int(now.timeIntervalSince1970 + 1800)],
                "weekly": ["usedPercent": 25, "resetsAt": Int(now.timeIntervalSince1970 + 7200)]
            ]
            try JSONSerialization.data(withJSONObject: record).write(to: bridge.appendingPathComponent(session + ".json"))
        }
        let current = reader.snapshotResult(now: now)
        let limits = try #require(current.snapshot.rateLimits)
        #expect(current.snapshot.provider == .claude)
        #expect(limits.consumptionSamples?.count == 6)
        #expect(limits.forecasts(at: now).map(\.outlook) == [.beforeReset(at: now.addingTimeInterval(480)), .steady])
        let cached = reader.snapshotResult(now: now.addingTimeInterval(330))
        #expect(cached.snapshot.rateLimits?.forecasts(at: now.addingTimeInterval(330)).map(\.outlook) == [.stale, .stale])
    }
}

extension ForecastTests {
    @Test("A fresh flat reading still gives a sustainable budget in the correct units")
    func budget() throws {
        let short = AllowanceForecast(window: reading(50, reset: 7200), samples: [], now: now)
        let hourly = try #require(short.budget)
        #expect(hourly.points == 25)
        #expect(!hourly.daily)
        let weekly = reading(50, duration: 10_080, reset: 432_000)
        let stable = [reading(50, 5, duration: 10_080, reset: 432_000), reading(50, 10, duration: 10_080, reset: 432_000)]
        let projection = AllowanceForecast(window: weekly, samples: stable, now: now)
        let daily = try #require(projection.budget)
        #expect(projection.outlook == .steady)
        #expect(daily.daily)
        #expect(daily.points == 10)
        #expect(AllowanceForecast(window: weekly, samples: stable, now: now.addingTimeInterval(301)).budget == nil)
        #expect(AllowanceForecast(window: reading(100), samples: [], now: now).budget == nil)
    }
}

extension ForecastTests {
    @Test("A large Claude entry cannot freeze later usage or cause a rewritten prefix to be counted twice")
    func claudeAppendAfterLargeEntry() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let projects = dir.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let session = UUID().uuidString.lowercased()
        let file = projects.appendingPathComponent(session + ".jsonl")
        let reader = ClaudeUsageReader(projectsDirectory: projects, observationsDirectory: dir.appendingPathComponent("obs"),
                                       cacheURL: dir.appendingPathComponent("cache.json"))
        func entry(_ i: Int, tokens: Int) -> String {
            let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(5 - i) * 60))
            return #"{"type":"assistant","sessionId":"\#(session)","requestId":"r\#(i)","timestamp":"\#(stamp)","message":{"id":"m\#(i)","model":"claude-opus-5-5","usage":{"input_tokens":\#(tokens),"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0}}}"# + "\n"
        }
        let large = "{\"type\":\"user\",\"body\":\"" + String(repeating: "x", count: 1_048_577) + "\"}\n"
        try Data((entry(1, tokens: 60) + large).utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: file.path)
        let initial = reader.snapshotResult(now: now)
        #expect(initial.snapshot.lifetime.total == 60)
        #expect(initial.snapshot.sourceCoverage?.filesWithOversizedRows == 1)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(entry(2, tokens: 25).utf8))
        try handle.close()
        for _ in 0..<2 {
            let updated = reader.snapshotResult(now: now)
            #expect(updated.snapshot.lifetime.total == 85)
            #expect(updated.snapshot.recentSessions.reduce(0) { $0 + $1.usage.total } == 85)
            #expect(updated.sourceReadPending)
            #expect(updated.snapshot.sourceCoverage?.filesWithOversizedRows == 1)
            #expect(SnapshotHealth(snapshot: updated.snapshot, record: nil, isRefreshing: false).kind == .freshPartial)
        }
        // A same-inode rewrite grows too, but needs a full parse after the digest mismatch.
        let replacement = entry(3, tokens: 45) + String(repeating: " ", count: 550_000) + "\n" + String(repeating: " ", count: 550_000) + "\n"
        try Data(replacement.utf8).write(to: file)
        let reread = reader.snapshotResult(now: now)
        #expect(reread.snapshot.lifetime.total == 45)
        #expect(reread.snapshot.sourceCoverage?.isPartial == false)
    }

    @Test("A new device number after a restart, or a touched log, does not leave a Claude log stuck being re-read")
    func claudeCacheSurvivesDeviceAndTimestampChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let projects = dir.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let session = UUID().uuidString.lowercased()
        let file = projects.appendingPathComponent(session + ".jsonl")
        let cache = dir.appendingPathComponent("cache.json")
        let reader = ClaudeUsageReader(projectsDirectory: projects, observationsDirectory: dir.appendingPathComponent("obs"),
                                       cacheURL: cache)
        func entry(_ i: Int) -> String {
            let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
            return #"{"type":"assistant","sessionId":"\#(session)","requestId":"r\#(i)","timestamp":"\#(stamp)","message":{"id":"m\#(i)","model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0}}}"# + "\n"
        }
        func cachedFile() throws -> [String: Any] {
            let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: cache)) as? [String: Any])
            return try #require((root["files"] as? [String: [String: Any]])?.values.first)
        }
        // The bad row keeps the file permanently "pending", as oversized rows do.
        try Data((entry(1) + "not json\n").utf8).write(to: file)
        _ = reader.snapshotResult(now: now)

        var root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: cache)) as? [String: Any])
        var files = try #require(root["files"] as? [String: [String: Any]])
        for key in files.keys {
            var progress = try #require(files[key]?["readProgress"] as? [String: Any])
            var identity = try #require(progress["identity"] as? [String: Any])
            identity["device"] = 1
            progress["identity"] = identity
            files[key]?["readProgress"] = progress
        }
        root["files"] = files
        try JSONSerialization.data(withJSONObject: root).write(to: cache)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(entry(2).utf8))
        try handle.close()
        #expect(reader.snapshotResult(now: now).snapshot.lifetime.total == 20)

        let touched = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: touched], ofItemAtPath: file.path)
        _ = reader.snapshotResult(now: now)
        #expect(try cachedFile()["modifiedSeconds"] as? Int == 1_700_000_000)
    }
}
