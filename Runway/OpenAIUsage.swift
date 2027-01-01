import Foundation
import Security
import SwiftUI

/// Organization usage is a separate measurement: adding local agent logs to
/// these totals would count API-backed sessions twice.
struct OpenAIUsageDay: Codable, Equatable, Identifiable, Sendable {
    var date: Date
    var input = 0
    var output = 0
    var cachedInput = 0
    var requests = 0
    var id: Date { date }
    var total: Int { input + output }

    mutating func add(_ other: Self) throws {
        func sum(_ a: Int, _ b: Int) throws -> Int {
            let (value, overflow) = a.addingReportingOverflow(b)
            guard !overflow, value >= 0 else { throw OpenAIUsageError.invalidResponse }
            return value
        }
        input = try sum(input, other.input)
        output = try sum(output, other.output)
        cachedInput = try sum(cachedInput, other.cachedInput)
        requests = try sum(requests, other.requests)
        _ = try sum(input, output)
    }
}

struct OpenAIUsageSnapshot: Codable, Equatable, Sendable {
    var historyStart: Date
    var observedAt: Date
    var days: [OpenAIUsageDay]

    var isValid: Bool {
        guard historyStart >= OpenAIUsageClient.historyStart, historyStart < observedAt,
              observedAt.timeIntervalSince1970.isFinite, days.count <= 10_000,
              observedAt.timeIntervalSince(historyStart) <= 10_000 * 86_400,
              OpenAIUsageClient.utc.startOfDay(for: historyStart) == historyStart,
              Set(days.map(\.date)).count == days.count else { return false }
        let lastDay = OpenAIUsageClient.utc.startOfDay(for: Date(
            timeIntervalSince1970: floor(observedAt.timeIntervalSince1970) - 1))
        guard days.count == Int(lastDay.timeIntervalSince(historyStart) / 86_400) + 1 else { return false }
        var total = OpenAIUsageDay(date: historyStart)
        for day in days {
            guard day.date >= historyStart, day.date <= observedAt,
                  OpenAIUsageClient.utc.startOfDay(for: day.date) == day.date,
                  [day.input, day.output, day.cachedInput, day.requests].allSatisfy({ $0 >= 0 }),
                  day.cachedInput <= day.input else { return false }
            do { try total.add(day) } catch { return false }
        }
        return true
    }

    func totals(since start: Date = .distantPast) -> OpenAIUsageDay {
        var result = OpenAIUsageDay(date: start)
        for day in days where day.date >= start { try? result.add(day) }
        return result
    }
}

enum OpenAIUsageError: Error, LocalizedError {
    case invalidResponse, unauthorized, rateLimited, server, keychain, invalidKey

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "OpenAI returned incomplete usage. The last complete report has been kept."
        case .unauthorized: "Use an organization Admin API key with permission to read usage. A project API key cannot read organization totals."
        case .rateLimited: "OpenAI’s usage service is rate limited. Refresh again later."
        case .server: "OpenAI’s usage service is unavailable. The last complete report has been kept."
        case .keychain: "Runway could not access its OpenAI key in macOS Keychain."
        case .invalidKey: "Enter an OpenAI Admin API key."
        }
    }
}

enum OpenAIUsageKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.codexusage.Runway.OpenAIUsage",
         kSecAttrAccount as String: "admin-api-key"]
    }

    static func load() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8) else { throw OpenAIUsageError.keychain }
        return key
    }

    static func save(_ key: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil) == errSecSuccess
            else { throw OpenAIUsageError.keychain }
        } else if status != errSecSuccess { throw OpenAIUsageError.keychain }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw OpenAIUsageError.keychain }
    }
}

private final class OpenAIUsageSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward the Admin key to a redirected endpoint.
        completionHandler(nil)
    }
}

private enum OpenAIUsageHTTP {
    // Reuse connections while paging through history. No cookie, response or
    // credential cache is needed for these authenticated aggregate requests.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration, delegate: OpenAIUsageSessionDelegate(), delegateQueue: nil)
    }()
}

struct OpenAIUsageClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)
    var transport: Transport = { request in
        let (data, response) = try await OpenAIUsageHTTP.session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    // Start before the public API existed. Only history actually returned by
    // OpenAI is reportable; no local session is presented as an API measurement.
    static let historyStart = Date(timeIntervalSince1970: 1_577_836_800) // 2020-01-01 UTC
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    struct Page: Decodable {
        var data: [Bucket]
        var has_more: Bool
        var next_page: String?
    }
    struct Bucket: Decodable {
        var start_time: Int
        var end_time: Int
        var results: [Row]
    }
    struct Row: Decodable {
        var object: String
        var input_tokens: Int
        var output_tokens: Int?
        var input_cached_tokens: Int?
        var num_model_requests: Int
    }

    /// Refresh recent days by replacement; older days remain available without
    /// downloading the entire organization history on every activation.
    func fetch(key: String, previous: OpenAIUsageSnapshot? = nil, now: Date = .now) async throws -> OpenAIUsageSnapshot {
        let today = Self.utc.startOfDay(for: now)
        let recentStart = today.addingTimeInterval(-7 * 86_400)
        let start = previous.map {
            // Catch up every unobserved day, including the partially observed
            // final day of the old report, after an extended offline period.
            max($0.historyStart, min(recentStart, Self.utc.startOfDay(for: $0.observedAt)))
        } ?? Self.historyStart
        let end = Int(now.timeIntervalSince1970)
        guard start < now else { throw OpenAIUsageError.invalidResponse }
        var combined: [Date: OpenAIUsageDay] = [:]
        // These endpoints report tokens. Images, speech and transcription usage
        // endpoints report other units and must not be relabeled as tokens.
        for endpoint in ["completions", "embeddings", "moderations"] {
            var cursor: String?
            var cursors = Set<String>()
            var days: [Date: OpenAIUsageDay] = [:]
            var completed = false
            for _ in 0..<200 {
                try Task.checkCancellation()
                var url = URLComponents(string: "https://api.openai.com/v1/organization/usage/\(endpoint)")!
                url.queryItems = [URLQueryItem(name: "start_time", value: String(Int(start.timeIntervalSince1970))),
                    URLQueryItem(name: "end_time", value: String(end)),
                    URLQueryItem(name: "bucket_width", value: "1d"), URLQueryItem(name: "limit", value: "31")]
                if let cursor { url.queryItems?.append(URLQueryItem(name: "page", value: cursor)) }
                var request = URLRequest(url: url.url!)
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (data, status) = try await transport(request)
                switch status {
                case 200: break
                case 401, 403: throw OpenAIUsageError.unauthorized
                case 429: throw OpenAIUsageError.rateLimited
                default: throw OpenAIUsageError.server
                }
                guard data.count <= 4_194_304, let page = try? JSONDecoder().decode(Page.self, from: data),
                      page.data.count <= 31 else { throw OpenAIUsageError.invalidResponse }
                for bucket in page.data {
                    let date = Date(timeIntervalSince1970: TimeInterval(bucket.start_time))
                    guard date >= start, bucket.start_time < end, Self.utc.startOfDay(for: date) == date,
                          bucket.end_time >= min(bucket.start_time + 86_400, end),
                          bucket.end_time <= bucket.start_time + 86_400,
                          days[date] == nil, bucket.results.count <= 1000 else { throw OpenAIUsageError.invalidResponse }
                    var day = OpenAIUsageDay(date: date)
                    for row in bucket.results {
                        let output = row.output_tokens ?? 0
                        let cached = row.input_cached_tokens ?? 0
                        guard row.object == "organization.usage.\(endpoint).result",
                              endpoint != "completions" || row.output_tokens != nil,
                              [row.input_tokens, output, cached, row.num_model_requests].allSatisfy({ (0...1_000_000_000_000_000).contains($0) }),
                              cached <= row.input_tokens else { throw OpenAIUsageError.invalidResponse }
                        try day.add(OpenAIUsageDay(date: date, input: row.input_tokens,
                            output: output, cachedInput: cached, requests: row.num_model_requests))
                    }
                    days[date] = day
                }
                if !page.has_more { completed = true; break }
                guard let next = page.next_page, !next.isEmpty, next.count <= 4096,
                      cursors.insert(next).inserted else { throw OpenAIUsageError.invalidResponse }
                cursor = next
            }
            let lastDay = Self.utc.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(end - 1)))
            let expected = Int(lastDay.timeIntervalSince(start) / 86_400) + 1
            guard completed, days.count == expected else { throw OpenAIUsageError.invalidResponse }
            for (date, day) in days {
                var total = combined[date] ?? OpenAIUsageDay(date: date)
                try total.add(day)
                combined[date] = total
            }
        }
        for day in previous?.days ?? [] where day.date < start { combined[day.date] = day }
        let snapshot = OpenAIUsageSnapshot(historyStart: previous?.historyStart ?? start, observedAt: now,
            days: combined.values.sorted { $0.date < $1.date })
        // Validate the full sum before publishing it.
        var total = OpenAIUsageDay(date: start)
        for day in snapshot.days { try total.add(day) }
        guard snapshot.isValid else { throw OpenAIUsageError.invalidResponse }
        return snapshot
    }
}

@MainActor
final class OpenAIUsageModel: ObservableObject {
    static let shared = OpenAIUsageModel()
    static let cacheURL = CodexUsageSnapshotStore.snapshotURL.deletingLastPathComponent().appendingPathComponent("openai-api-usage.json")
    @Published private(set) var snapshot: OpenAIUsageSnapshot?
    @Published private(set) var connected = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var message: String?
    private var lastAttempt: Date?
    private var generation = UUID()
    private var flight: Task<OpenAIUsageSnapshot, Error>?
    private var automaticRefreshTask: Task<Void, Never>?

    init() {
        do { connected = try OpenAIUsageKeychain.load() != nil }
        catch { message = OpenAIUsageError.keychain.localizedDescription }
        if connected, let data = try? Data(contentsOf: Self.cacheURL), data.count <= 4_194_304 {
            if let report = try? JSONDecoder().decode(OpenAIUsageSnapshot.self, from: data), report.isValid {
                snapshot = report
            }
        }
        if connected { startAutomaticRefresh() }
    }

    private func startAutomaticRefresh() {
        automaticRefreshTask?.cancel()
        automaticRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15 * 60)) } catch { return }
                guard let self, self.connected else { return }
                await self.refresh()
            }
        }
    }

    func stopAutomaticRefresh() {
        automaticRefreshTask?.cancel()
        automaticRefreshTask = nil
        flight?.cancel()
    }

    static func shouldRefresh(lastAttempt: Date?, now: Date, force: Bool) -> Bool {
        force || lastAttempt.map { $0 > now || now.timeIntervalSince($0) >= 15 * 60 } != false
    }

    func connect(_ value: String) async {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.hasPrefix("sk-"), key.count <= 512, !key.contains(where: \.isWhitespace) else {
            message = OpenAIUsageError.invalidKey.localizedDescription
            return
        }
        do {
            try OpenAIUsageKeychain.save(key)
            reset()
            connected = true
            startAutomaticRefresh()
            await refresh(force: true)
        } catch { message = OpenAIUsageError.keychain.localizedDescription }
    }

    func disconnect() {
        do {
            try OpenAIUsageKeychain.remove()
            reset()
            connected = false
        } catch { message = OpenAIUsageError.keychain.localizedDescription }
    }

    private func reset() {
        stopAutomaticRefresh()
        flight?.cancel()
        flight = nil
        generation = UUID()
        isRefreshing = false
        snapshot = nil
        message = nil
        lastAttempt = nil
        try? FileManager.default.removeItem(at: Self.cacheURL)
    }

    func refresh(force: Bool = false, fullHistory: Bool = false) async {
        guard connected, !isRefreshing,
              Self.shouldRefresh(lastAttempt: lastAttempt ?? snapshot?.observedAt, now: Date(), force: force) else { return }
        let current = generation
        isRefreshing = true
        lastAttempt = Date()
        defer { if current == generation { isRefreshing = false; flight = nil } }
        do {
            guard let key = try OpenAIUsageKeychain.load() else { throw OpenAIUsageError.keychain }
            let previous = fullHistory ? nil : snapshot
            let task = Task { try await OpenAIUsageClient().fetch(key: key, previous: previous) }
            flight = task
            let report = try await task.value
            guard current == generation else { return }
            let data = try JSONEncoder().encode(report)
            try FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: Self.cacheURL, options: .atomic)
            snapshot = report
            message = nil
        } catch {
            guard current == generation else { return }
            message = (error as? OpenAIUsageError)?.localizedDescription
                ?? "Could not refresh OpenAI usage. The last complete report has been kept."
        }
    }
}

struct OpenAIUsageConnectionView: View {
    @ObservedObject private var model = OpenAIUsageModel.shared
    @State private var key = ""

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            Text("Count reported OpenAI API tokens from any app or device without changing its API key, base URL, or code. Connect the organization once; Runway keeps the totals updated.")
                .font(.caption).foregroundStyle(.secondary)
            if model.connected {
                HStack {
                    Label("Admin key saved in Keychain", systemImage: "key.fill")
                    Spacer()
                    Button("Disconnect", role: .destructive) { model.disconnect() }
                }
            } else {
                HStack {
                    SecureField("OpenAI Admin API key", text: $key)
                    Button("Connect") {
                        let entered = key
                        key = ""
                        Task { await model.connect(entered) }
                    }
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Link("Create an Admin API key", destination: URL(string: "https://platform.openai.com/settings/organization/admin-keys")!)
            }
            if let message = model.message {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text("Syncs every 15 minutes while Runway is open, and on launch or activation when due. No model calls or Codex helper processes. OpenAI’s reports can arrive late.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct OpenAIUsageView: View {
    @ObservedObject private var model = OpenAIUsageModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                Text("Codex CLI, OpenCode, Claude Code and enabled T3 histories update automatically in Usage, even when Codex desktop is closed. For other apps, connect OpenAI below. A normal project API key cannot read organization-wide usage; Runway cannot detect arbitrary encrypted requests without account access.")
                    .font(.caption).foregroundStyle(.secondary)
                InspectorSection(title: "OpenAI API") { OpenAIUsageConnectionView() }
                if let report = model.snapshot {
                    let total = report.totals()
                    let today = report.totals(since: OpenAIUsageClient.utc.startOfDay(for: Date()))
                    let month = report.totals(since: OpenAIUsageClient.utc.startOfDay(for: Date()).addingTimeInterval(-29 * 86_400))
                    InspectorSection(title: "Reported tokens · all projects") {
                        LabeledContent("All reported history", value: total.total.formatted())
                        LabeledContent("Last 30 days", value: month.total.formatted())
                        LabeledContent("Today (UTC)", value: today.total.formatted())
                        Divider()
                        LabeledContent("Input tokens", value: total.input.formatted())
                        LabeledContent("Cached input (included above)", value: total.cachedInput.formatted())
                        LabeledContent("Output tokens", value: total.output.formatted())
                        LabeledContent("Model requests", value: total.requests.formatted())
                        Text("Updated \(report.observedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if model.isRefreshing {
                    ProgressView("Reading OpenAI’s usage history…")
                }
                HStack {
                    Button("Refresh API usage") { Task { await model.refresh(force: true) } }
                    Button("Recheck all history") { Task { await model.refresh(force: true, fullHistory: true) } }
                    if model.isRefreshing { ProgressView().controlSize(.small) }
                }
                .disabled(!model.connected || model.isRefreshing)
                Text("Includes tokens OpenAI reports for completions, embeddings and moderations, with no app, project, model or API-key filters. Cached and modality subtotals are already included. Other services report images, characters or seconds instead of tokens. Available history depends on OpenAI’s reporting coverage. Local coding usage stays in Usage and is never added to this total.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: 720).frame(maxWidth: .infinity)
            .padding(AppSpacing.md)
        }
        .task { await model.refresh() }
    }
}
