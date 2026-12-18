import Foundation
import SQLite3

/// T3 is a client of the same agents Runway already counts. Its scan cache
/// overlaps the native logs. A strong provider reference identifies a session
/// without ever reading a conversation, thread title or project name.
struct T3Usage {
    enum Status: Equatable {
        case disabled, noAccess, missing, unavailable, connected

        var detail: String {
            switch self {
            case .disabled: "Tracking is off in Settings."
            case .noAccess: "Enable an agent in Settings to see its T3 activity."
            case .missing: "No local T3 Code database found on this Mac."
            case .unavailable: "The local T3 database is busy or uses an unsupported format. Try refreshing."
            case .connected: "No linked T3 sessions in the last seven days."
            }
        }
    }

    let status: Status
    private(set) var linked: [UsageProvider: Set<String>] = [:]
    private(set) var days: [UsageProvider: [DailyUsage]] = [:]
    private(set) var supplements: [UsageProvider: [DailyUsage]] = [:]
    private(set) var sessionCount = 0
    private(set) var directSessionCount = 0
    private(set) var incomplete = false
    private(set) var incompleteHistory = false
    private(set) var hasDirectHistory = false
    private(set) var supplementedThisWeek = false

    func activity(for provider: UsageProvider, native: [DailyUsage], t3Only: Bool) -> [DailyUsage] {
        t3Only ? days[provider] ?? [] : native + (supplements[provider] ?? [])
    }

    func contains(_ id: String, provider: UsageProvider) -> Bool {
        linked[provider]?.contains(Self.normalized(id, provider)) == true
    }

    fileprivate static func normalized(_ id: String, _ provider: UsageProvider) -> String {
        provider == .opencode ? id : id.lowercased()
    }

    /// Keep direct turn data transient. Legacy totals with no session IDs can
    /// overlap T3, so supplement the combined view only on fully attributable days.
    fileprivate mutating func attribute(_ provider: UsageProvider, sessions: Set<String>,
                                        turns: [String: [Date: TokenUsage]], unmeasured: [String: Date],
                                        snapshot: CodexUsageSnapshot?, calendar: Calendar, now: Date) {
        linked[provider] = sessions
        let today = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: -6, to: today),
              let historyStart = calendar.date(byAdding: .day, value: -29, to: today) else { return }
        var native: [String: [Date: CodexSessionSummary]] = [:]
        for row in snapshot?.recentSessions ?? [] where row.updatedAt <= now {
            let day = calendar.startOfDay(for: row.updatedAt)
            let key = Self.normalized(row.sessionID, provider)
            if let previous = native[key]?[day], previous.updatedAt >= row.updatedAt { continue }
            native[key, default: [:]][day] = row
        }
        var identified: [Date: Int] = [:]
        var included: [Date: DailyUsage] = [:]
        for (id, rows) in native {
            let matches = sessions.contains(id)
            if matches && rows.keys.contains(where: { $0 >= start }) { sessionCount += 1 }
            for (date, row) in rows where date >= historyStart {
                identified[date, default: 0] += row.usage.total
                guard matches else { continue }
                var day = included[date] ?? DailyUsage(date: date, usage: .zero, sessions: 0, turns: 0)
                day.usage.add(row.usage)
                day.sessions += 1
                day.turns = (day.turns ?? 0) + row.turns
                if let cost = row.estimatedCostUSD, cost.isFinite, (0...1e12).contains(cost) {
                    day.estimatedCostMicros = (day.estimatedCostMicros ?? 0) + Int((cost * 1e6).rounded())
                }
                included[date] = day
            }
        }
        var recorded: [Date: Int] = [:]
        for day in snapshot?.activityDays ?? [] where day.date >= historyStart {
            recorded[calendar.startOfDay(for: day.date), default: 0] += day.usage.total
        }
        var direct: [Date: DailyUsage] = [:]
        for (id, rows) in turns where native[id] == nil {
            if rows.keys.contains(where: { $0 >= start }) {
                sessionCount += 1
                directSessionCount += 1
            }
            if rows.keys.contains(where: { $0 < today }) { hasDirectHistory = true }
            for (date, usage) in rows {
                // A T3 turn can span multiple API requests. Leave the count
                // and the price unknown instead of inferring either value.
                var day = direct[date] ?? DailyUsage(date: date, usage: .zero, sessions: 0)
                day.usage.add(usage)
                day.sessions += 1
                direct[date] = day
            }
        }
        for (id, date) in unmeasured where native[id] == nil {
            if date >= start { incomplete = true }
            incompleteHistory = true
        }
        days[provider] = (Array(included.values) + direct.values).sorted { $0.date < $1.date }
        supplements[provider] = direct.values.filter {
            recorded[$0.date, default: 0] == identified[$0.date, default: 0]
        }
        if supplements[provider]?.contains(where: { $0.date >= start }) == true { supplementedThisWeek = true }
    }
}

struct T3UsageReader {
    var databaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".t3/userdata/statev2.sqlite")

    func read(snapshots: [UsageProvider: CodexUsageSnapshot], allowed: Set<UsageProvider>,
              calendar: Calendar = .current, now: Date = .now) -> T3Usage {
        guard !allowed.isEmpty else { return T3Usage(status: .noAccess) }
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return T3Usage(status: .missing) }
        // Foundation abbreviates /private/var to /var, which is a symlink on
        // macOS. Canonicalize the directory but never follow a linked database.
        guard let parent = realpath(databaseURL.deletingLastPathComponent().path, nil)
        else { return T3Usage(status: .unavailable) }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + databaseURL.lastPathComponent
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              sqlite3_db_readonly(db, "main") == 1 else { return T3Usage(status: .unavailable) }
        sqlite3_busy_timeout(db, 150)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 2_097_152)
        sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON", nil, nil, nil)

        // Stay on the live WAL. Restrict the query to the projection tables
        // and a short list of scalar fields, never the full payload or events.
        let query = """
            SELECT t.provider, json_extract(t.payload_json, '$.nativeThreadRef.nativeId'),
                   unixepoch(v.completed_at), json_extract(v.payload_json, '$.nativeTurnRef.nativeId'),
                   json_extract(v.payload_json, '$.turnTokenUsage.inputTokens'),
                   json_extract(v.payload_json, '$.turnTokenUsage.outputTokens'),
                   json_extract(v.payload_json, '$.turnTokenUsage.usageStatus'),
                   json_extract(v.payload_json, '$.turnTokenUsage.usageScope')
            FROM orchestration_v2_projection_provider_threads AS t
            LEFT JOIN orchestration_v2_projection_provider_turns AS v
              ON v.provider_thread_id = t.provider_thread_id AND v.thread_id = t.thread_id
              AND v.status = 'completed' AND v.completed_at >= ?1 AND json_valid(v.payload_json)
            WHERE t.provider IN (?2, ?3, ?4) AND json_valid(t.payload_json)
              AND json_extract(t.payload_json, '$.nativeThreadRef.strength') = 'strong'
              AND json_extract(t.payload_json, '$.nativeThreadRef.driver') = t.provider
            LIMIT 50001
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
              let start = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now))
        else { return T3Usage(status: .unavailable) }
        let drivers: [(String, UsageProvider)] = [("codex", .codex), ("claudeAgent", .claude), ("opencode", .opencode)]
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let formatter = ISO8601DateFormatter()
        // Filter precisely in Swift too, including at midnight and across DST.
        sqlite3_bind_text(statement, 1, formatter.string(from: start.addingTimeInterval(-1)), -1, transient)
        for (i, driver) in drivers.enumerated() where allowed.contains(driver.1) {
            sqlite3_bind_text(statement, Int32(i + 2), driver.0, -1, transient)
        }

        func string(_ column: Int32) -> String? {
            guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
                  (1...192).contains(sqlite3_column_bytes(statement, column)),
                  let value = sqlite3_column_text(statement, column) else { return nil }
            let bytes = UnsafeBufferPointer(start: value, count: Int(sqlite3_column_bytes(statement, column)))
            return String(bytes: bytes, encoding: .utf8)
        }
        func tokens(_ column: Int32) -> Int? {
            guard sqlite3_column_type(statement, column) == SQLITE_INTEGER else { return nil }
            let value = sqlite3_column_int64(statement, column)
            return (0...1_000_000_000_000).contains(value) ? Int(value) : nil
        }

        var linked: [UsageProvider: Set<String>] = [:]
        var seen: [UsageProvider: Set<String>] = [:]
        var unmeasured: [UsageProvider: [String: Date]] = [:]
        var turns: [UsageProvider: [String: [Date: TokenUsage]]] = [:]
        var count = 0
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            count += 1
            guard count <= 50_000 else { return T3Usage(status: .unavailable) }
            defer { result = sqlite3_step(statement) }
            guard let driver = string(0), let provider = drivers.first(where: { $0.0 == driver })?.1,
                  let raw = string(1), provider == .opencode ? raw.hasPrefix("ses_") : UUID(uuidString: raw) != nil
            else { continue }
            let id = T3Usage.normalized(raw, provider)
            linked[provider, default: []].insert(id)
            guard sqlite3_column_type(statement, 2) == SQLITE_INTEGER else { continue }
            let date = Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
            guard date >= start, date <= now else { continue }
            guard string(6) == "complete", string(7) == "main_agent",
                  let turn = string(3), let input = tokens(4), let output = tokens(5) else {
                unmeasured[provider, default: [:]][id] = max(date, unmeasured[provider]?[id] ?? .distantPast)
                continue
            }
            guard input + output > 0, seen[provider, default: []].insert(turn).inserted else { continue }
            // Cache reads and reasoning are already subsets of input and output.
            let usage = TokenUsage(input: input, cachedInput: 0, output: output,
                                   reasoningOutput: 0, total: input + output)
            turns[provider, default: [:]][id, default: [:]][calendar.startOfDay(for: date), default: .zero].add(usage)
        }
        guard result == SQLITE_DONE else { return T3Usage(status: .unavailable) }
        var report = T3Usage(status: .connected)
        for (provider, sessions) in linked {
            let snapshot = snapshots[provider]
            report.attribute(provider, sessions: sessions, turns: turns[provider] ?? [:],
                             unmeasured: unmeasured[provider] ?? [:],
                             snapshot: snapshot?.provider == provider ? snapshot : nil, calendar: calendar, now: now)
        }
        return report
    }
}
