import Foundation
import Testing
@testable import Runway

@Suite("OpenAI organization usage")
struct OpenAIUsageTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var today: Date { OpenAIUsageClient.utc.startOfDay(for: now) }

    private var previous: OpenAIUsageSnapshot {
        OpenAIUsageSnapshot(historyStart: today.addingTimeInterval(-86_400),
            observedAt: now.addingTimeInterval(-900), days: [])
    }

    @Test("All endpoints and pages are counted without adding cached or modality subsets twice")
    func totalsAndPagination() async throws {
        let server = UsageServer()
        let client = OpenAIUsageClient(transport: { try await server.respond($0) })
        let report = try await client.fetch(key: "fixture", previous: previous, now: now)
        #expect(report.days.count == 2)
        #expect(report.totals().input == 230)
        #expect(report.totals().cachedInput == 120)
        #expect(report.totals().output == 40)
        #expect(report.totals().total == 270)
        #expect(report.totals().requests == 6)
        #expect(report.isValid)
        #expect(await server.calls == 6)
        #expect(await server.endpoints == Set(["completions", "embeddings", "moderations"]))
        #expect(await server.queriesValid)
    }

    @Test("Refreshing recent days replaces old observations and retains earlier history")
    func replacesRecentDays() async throws {
        let server = UsageServer()
        var cached = previous
        cached.historyStart = today.addingTimeInterval(-8 * 86_400)
        cached.days = [OpenAIUsageDay(date: cached.historyStart, input: 10),
                       OpenAIUsageDay(date: today, input: 999)]
        let report = try await OpenAIUsageClient(transport: { try await server.respond($0) })
            .fetch(key: "fixture", previous: cached, now: now)
        #expect(report.days.count == 9)
        #expect(report.totals().total == 10 + 8 * 135)
        #expect(report.days.first?.input == 10)
        #expect(report.days.last?.total == 135)
        #expect(report.totals(since: today).total == 135)
    }

    @Test("First connection requests history from the API's beginning across all projects")
    func initialHistory() async throws {
        let server = UsageServer()
        let report = try await OpenAIUsageClient(transport: { try await server.respond($0) })
            .fetch(key: "fixture", now: now)
        #expect(report.historyStart == OpenAIUsageClient.historyStart)
        #expect(report.days.first?.date == OpenAIUsageClient.historyStart)
        let count = Int(today.timeIntervalSince(OpenAIUsageClient.historyStart) / 86_400) + 1
        #expect(report.days.count == count)
        #expect(report.totals().total == count * 135)
        #expect(await server.queriesValid)
    }

    @Test("Extended downtime backfills every missed day and replaces the old partial day")
    func backfillsAfterDowntime() async throws {
        let server = UsageServer()
        let first = today.addingTimeInterval(-30 * 86_400)
        let last = today.addingTimeInterval(-20 * 86_400)
        let rows = (0...10).map { index in
            OpenAIUsageDay(date: first.addingTimeInterval(Double(index) * 86_400), input: index == 10 ? 999 : 10)
        }
        let cached = OpenAIUsageSnapshot(historyStart: first, observedAt: last.addingTimeInterval(1000), days: rows)
        #expect(cached.isValid)
        let report = try await OpenAIUsageClient(transport: { try await server.respond($0) })
            .fetch(key: "fixture", previous: cached, now: now)
        #expect(report.isValid)
        #expect(report.days.count == 31)
        #expect(report.totals().total == 10 * 10 + 21 * 135)
        #expect(report.days.first(where: { $0.date == last })?.total == 135)
    }

    @Test("Failed or incomplete responses never produce a partial successful report",
          arguments: [UsageServer.Failure.unauthorized, .rateLimited, .missingDay, .duplicateDay,
                      .repeatedCursor, .negativeCount, .missingOutput])
    func rejectsPartialReports(failure: UsageServer.Failure) async {
        let server = UsageServer(failure: failure)
        let original = previous
        do {
            _ = try await OpenAIUsageClient(transport: { try await server.respond($0) })
                .fetch(key: "fixture", previous: original, now: now)
            Issue.record("Expected the incomplete report to fail")
        } catch {
            #expect(error is OpenAIUsageError)
        }
        #expect(original == previous)
    }

    @Test("An exact midnight end excludes the new UTC day")
    func midnight() async throws {
        let server = UsageServer()
        let report = try await OpenAIUsageClient(transport: { try await server.respond($0) })
            .fetch(key: "fixture", previous: previous, now: today)
        #expect(report.days.count == 1)
        #expect(report.days.last?.date == today.addingTimeInterval(-86_400))
    }

    @MainActor
    @Test("Lifecycle refreshes and failures share a 15-minute budget; manual refresh bypasses it")
    func refreshBudget() {
        #expect(OpenAIUsageModel.shouldRefresh(lastAttempt: nil, now: now, force: false))
        #expect(!OpenAIUsageModel.shouldRefresh(lastAttempt: now.addingTimeInterval(-899), now: now, force: false))
        #expect(OpenAIUsageModel.shouldRefresh(lastAttempt: now.addingTimeInterval(-900), now: now, force: false))
        #expect(OpenAIUsageModel.shouldRefresh(lastAttempt: now, now: now, force: true))
        #expect(OpenAIUsageModel.shouldRefresh(lastAttempt: now.addingTimeInterval(1), now: now, force: false))
    }

    @Test("Corrupt caches and overflowing counts cannot become displayed totals")
    func invalidCache() {
        var report = OpenAIUsageSnapshot(historyStart: today, observedAt: now,
            days: [OpenAIUsageDay(date: today, input: 1)])
        #expect(report.isValid)
        report.days = [OpenAIUsageDay(date: today, input: -1)]
        #expect(!report.isValid)
        report.days = [OpenAIUsageDay(date: today, input: 10, cachedInput: 11)]
        #expect(!report.isValid)
        report.days = [OpenAIUsageDay(date: today, input: Int.max, output: 1)]
        #expect(!report.isValid)
        report.days = [OpenAIUsageDay(date: today), OpenAIUsageDay(date: today)]
        #expect(!report.isValid)
    }
}

/// No network, credentials, local usage files or Keychain access in these tests.
actor UsageServer {
    enum Failure: Sendable, Equatable { case unauthorized, rateLimited, missingDay, duplicateDay, repeatedCursor, negativeCount, missingOutput }
    var failure: Failure?
    private(set) var calls = 0
    private(set) var endpoints = Set<String>()
    private(set) var queriesValid = true

    init(failure: Failure? = nil) { self.failure = failure }

    func respond(_ request: URLRequest) throws -> (Data, Int) {
        calls += 1
        let url = request.url!
        let endpoint = url.lastPathComponent
        endpoints.insert(endpoint)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        queriesValid = queriesValid && request.httpMethod == "GET"
            && url.scheme == "https" && url.host == "api.openai.com"
            && query["bucket_width"] == "1d" && query["limit"] == "31"
            && Set(query.keys).isSubset(of: ["start_time", "end_time", "bucket_width", "limit", "page"])
        if endpoint == "moderations", failure == .unauthorized { return (Data(), 403) }
        if failure == .rateLimited { return (Data(), 429) }
        let start = Int(query["start_time"]!)!
        let end = Int(query["end_time"]!)!
        let offset = Int(query["page"] ?? "0") ?? 0
        let count = (end - 1 - start) / 86_400 + 1
        // Use small pages for recent data and full-size pages for backfills.
        let limit = count < 10 ? 1 : 31
        let last = min(count, offset + limit)
        var rows: [[String: Any]] = []
        for index in offset..<last {
            let stamp = start + index * 86_400
            var row: [String: Any] = ["object": "organization.usage.\(endpoint).result",
                "input_tokens": endpoint == "completions" ? 100 : endpoint == "embeddings" ? 10 : 5,
                "num_model_requests": 1]
            if endpoint == "completions" {
                row["input_cached_tokens"] = 60
                row["output_tokens"] = 20
                row["input_audio_tokens"] = 10
                row["output_audio_tokens"] = 5
                row["reasoning_tokens"] = 5
                if failure == .negativeCount { row["input_tokens"] = -1 }
                if failure == .missingOutput { row.removeValue(forKey: "output_tokens") }
            }
            rows.append(["start_time": stamp, "end_time": min(stamp + 86_400, end), "results": [row]])
        }
        if failure == .missingDay, offset == 0 { rows = [] }
        if failure == .duplicateDay, let first = rows.first { rows.append(first) }
        var page: [String: Any] = ["data": rows, "has_more": last < count]
        if last < count { page["next_page"] = failure == .repeatedCursor ? "0" : String(last) }
        return (try JSONSerialization.data(withJSONObject: page), 200)
    }
}
