import Foundation
import AppKit
import Security
import LocalAuthentication
import SwiftUI
import Testing
import SQLite3
@testable import Runway

@Test("Install registration keeps the current app and retires duplicate build and backup paths")
func appRegistrationObsoletePaths() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let current = directory.appendingPathComponent("Runway.app", isDirectory: true)
    try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
    let alias = directory.appendingPathComponent("CodexUsageMonitor.app")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: current)
    let old = directory.appendingPathComponent("Build Products/Previous-Runway.app")
    let debug = directory.appendingPathComponent("Debug/Runway.app")
    let duplicate = directory.appendingPathComponent("Build Products/../Build Products/Previous-Runway.app")
    #expect(AppRegistration.obsoletePaths(currentApp: current,
        registeredApps: [current, alias, old, debug, duplicate]) == [old.path, debug.path].sorted())
    #expect(AppRegistration.obsoletePaths(currentApp: current, registeredApps: [current, alias]).isEmpty)
}

@Test("Streaming JSONL handles split UTF-8, large rows, CRLF, malformed rows and a final row", arguments: [1, 7, 65_536])
func streamingJSONLBoundaries(chunkSize: Int) throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let largeValue = String(repeating: "🚆", count: chunkSize == 1 ? 40 : 20_000)
    let rows: [[String: Any]] = [["id": 1, "text": "héllo 🚆"], ["id": 2, "text": largeValue], ["id": 3]]
    var bytes = Data([10])
    for row in rows.dropLast() {
        bytes.append(try JSONSerialization.data(withJSONObject: row))
        bytes.append(contentsOf: [13, 10])
    }
    bytes.append(Data("malformed\n{\"truncated\":\n".utf8))
    bytes.append(try JSONSerialization.data(withJSONObject: rows.last!))
    try bytes.write(to: url)
    var ids: [Int] = []
    try JSONLFileReader.forEachRow(at: url, chunkSize: chunkSize) { row in
        ids.append(row["id"] as! Int)
        if row["id"] as? Int == 2 { #expect(row["text"] as? String == largeValue) }
    }
    #expect(ids == [1, 2, 3])
}

@Test("Streaming JSONL propagates unreadable file errors")
func streamingJSONLReadFailure() {
    #expect(throws: (any Error).self) {
        try JSONLFileReader.forEachRow(at: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).jsonl")) { _ in }
    }
}

@Test("Saved chat names update independently, tolerate broken rows, and never load unrelated titles")
func savedChatNames() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let index = directory.appendingPathComponent("session_index.jsonl")
    let rows = """
    {"id":"chat-a","thread_name":"Old name"}
    broken row
    {"id":"other-chat","thread_name":"Private unrelated title"}
    {"id":"chat-a","thread_name":"  Build   the UI  "}
    """
    try Data(rows.utf8).write(to: index)
    #expect(CodexSessionNames.load(for: ["chat-a"], from: index) == ["chat-a": "Build the UI"])
    var snapshot = CodexUsageSnapshot.empty
    snapshot.sessionActivity = [CodexSessionActivity(id: "chat-a", project: "project")]
    snapshot.recentSessions = [CodexSessionSummary(id: "chat-a#123", startedAt: .now, updatedAt: .now,
        usage: .zero, turns: 1, model: "gpt-6.1-sol", estimatedCostUSD: nil)]
    let named = CodexSessionNames.applying(to: snapshot, from: index)
    #expect(named.sessionActivity.first?.displayTitle == "Build the UI")
    #expect(named.recentSessions.first?.displayTitle == "Build the UI")
    #expect(named.recentSessions.first?.sessionID == "chat-a")
    let missing = CodexSessionNames.applying(to: named, from: directory.appendingPathComponent("missing"))
    #expect(missing.sessionActivity.first?.displayTitle == "project")
    #expect(missing.recentSessions.first?.displayTitle == "Session chat-a")
    // Old snapshots omit title fields; optional metadata must stay backwards compatible.
    let legacy = try JSONEncoder().encode(snapshot)
    #expect(try JSONDecoder().decode(CodexUsageSnapshot.self, from: legacy) == snapshot)
    let oversized = String(repeating: "x", count: 80_000) + "\n" + rows
    try Data(oversized.utf8).write(to: index)
    #expect(CodexSessionNames.load(for: ["chat-a"], from: index)["chat-a"] == "Build the UI")
}

@Test("Chat browsing combines dates, names and models; unpriced estimates sort last")
func sessionBrowserFiltering() {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let a = CodexSessionSummary(id: "a#1", startedAt: now, updatedAt: now,
        usage: TokenUsage(input: 20, cachedInput: 5, output: 10, reasoningOutput: 2, total: 30),
        turns: 2, model: "gpt-6.1-sol", estimatedCostUSD: nil, title: "Build the UI")
    var b = a
    b.id = "b#1"; b.title = "Naming study"; b.estimatedCostUSD = 0
    var old = a
    old.id = "old#1"; old.updatedAt = now.addingTimeInterval(-32 * 86_400)
    #expect(SessionBrowser.filtered([a, b, old], range: .thirtyDays, search: " UI ", sort: .recent, now: now).map(\.id) == [a.id])
    #expect(SessionBrowser.filtered([a, b], range: .today, search: "sol", sort: .cost, now: now).map(\.id) == [b.id, a.id])
    #expect(SessionBrowser.filtered([a, b], range: .today, search: "missing", sort: .recent, now: now).isEmpty)
    #expect(!SessionRange.today.includes(now.addingTimeInterval(1), now: now))
}

@Test("Glass workspace leaves a clear gutter and stretches only at its edge")
func glassWorkspaceKeepsTransparentCutout() {
    let rect = CGRect(x: 0, y: 0, width: 480, height: 500)
    let closed = WorkspaceGlassShape(pull: 0, anchor: 250).path(in: rect)
    let stretched = WorkspaceGlassShape(pull: 1, anchor: 250).path(in: rect)
    #expect(closed.contains(CGPoint(x: 240, y: 250)))
    #expect(!closed.contains(CGPoint(x: 50, y: 250)))
    #expect(stretched.contains(CGPoint(x: 50, y: 250)))
    #expect(!stretched.contains(CGPoint(x: 50, y: 60)))
    #expect(!closed.contains(CGPoint(x: 479, y: 499)))
}

@Test("Dock hover covers full rows and remains vertically centered at every window size")
func glassDockHoverGeometry() {
    for windowHeight: CGFloat in [460, 500, 720] {
        let top = (windowHeight - WorkspaceNavigationGeometry.height) / 2
        for (index, section) in AppSection.allCases.enumerated() {
            let y = top + 7 + CGFloat(index) * WorkspaceNavigationGeometry.rowHeight
            for x: CGFloat in [12.5, 20, 41, 62, 69.5] {
                for offset: CGFloat in [0.5, 24.5, 48.5] {
                    #expect(WorkspaceNavigationGeometry.section(at: CGPoint(x: x, y: y + offset), height: windowHeight) == section)
                }
            }
        }
        #expect(WorkspaceNavigationGeometry.section(at: CGPoint(x: 41, y: top + 1), height: windowHeight) == AppSection.allCases.first)
        #expect(WorkspaceNavigationGeometry.section(at: CGPoint(x: 41, y: windowHeight - top - 1), height: windowHeight) == AppSection.allCases.last)
        #expect(WorkspaceNavigationGeometry.section(at: CGPoint(x: 71, y: windowHeight / 2), height: windowHeight) == nil)
        #expect(WorkspaceNavigationGeometry.section(at: CGPoint(x: 41, y: top - 1), height: windowHeight) == nil)
        #expect(WorkspaceNavigationGeometry.isEdge(CGPoint(x: 80, y: windowHeight / 2), height: windowHeight))
        #expect(!WorkspaceNavigationGeometry.isEdge(CGPoint(x: 100, y: windowHeight / 2), height: windowHeight))
    }
}

@Test("Pointer-only edge pull snaps without a click and trackpad gestures have independent thresholds")
@MainActor
func glassEdgeMouseTracking() throws {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
    let view = GlassEdgeCaptureView(frame: CGRect(x: 0, y: 0, width: 480, height: 500))
    window.contentView = view
    defer { view.stopMonitoring(); window.contentView = nil }
    var revealedAt: CGFloat?
    var pull: CGFloat = 0
    var haptics = 0
    view.onPull = { progress, _ in pull = progress }
    view.onReveal = { revealedAt = $0 }
    view.onSnapFeedback = { haptics += 1 }
    func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 500 - y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
    }
    #expect(view.handle(try event(.mouseMoved, x: 80, y: 250)) != nil)
    #expect(revealedAt == nil)
    _ = view.handle(try event(.mouseMoved, x: 64, y: 250))
    #expect(pull == 0.5)
    _ = view.handle(try event(.mouseMoved, x: 110, y: 250))
    #expect(pull == 0)
    _ = view.handle(try event(.mouseMoved, x: 80, y: 250))
    _ = view.handle(try event(.mouseMoved, x: 48, y: 250))
    #expect(revealedAt == 250)
    #expect(haptics == 1)
    _ = view.handle(try event(.mouseMoved, x: 40, y: 250))
    #expect(haptics == 1)
    view.railOpen = true
    view.railOpen = false
    revealedAt = nil
    #expect(view.handle(try event(.leftMouseDown, x: 80, y: 250)) != nil)
    #expect(view.handle(try event(.leftMouseDragged, x: 20, y: 250)) != nil)
    #expect(revealedAt == nil)
    #expect(view.hitTest(CGPoint(x: 80, y: 250)) == nil)
    let edge = CGPoint(x: 80, y: 250)
    #expect(!view.handleScroll(at: edge, outwardDelta: 10, verticalDelta: 30, precise: true, phase: .began, momentum: false))
    #expect(!view.handleScroll(at: edge, outwardDelta: 50, verticalDelta: 0, precise: false, phase: .began, momentum: false))
    #expect(!view.handleScroll(at: CGPoint(x: 200, y: 250), outwardDelta: 50, verticalDelta: 0, precise: true, phase: .began, momentum: false))
    #expect(view.handleScroll(at: edge, outwardDelta: 24, verticalDelta: 0, precise: true, phase: .began, momentum: false))
    #expect(pull == 0.5)
    #expect(view.handleScroll(at: edge, outwardDelta: 0, verticalDelta: 0, precise: true, phase: .ended, momentum: false))
    #expect(pull == 0)
    #expect(revealedAt == nil)
    #expect(view.handleScroll(at: edge, outwardDelta: 48, verticalDelta: 0, precise: true, phase: .began, momentum: false))
    #expect(revealedAt == 250)
    #expect(haptics == 2)
    #expect(!view.handleScroll(at: edge, outwardDelta: 100, verticalDelta: 0, precise: true, phase: .changed, momentum: true))
    #expect(haptics == 2)
    let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
    var dismissed = false
    view.onDismiss = { dismissed = true }
    #expect(view.handle(escape) == nil)
    #expect(dismissed)
    #expect(view.handle(escape) != nil)
    #expect(view.accessibilityPerformPress())
    #expect(haptics == 3)
}

@Test("Automatic phone-topic reads cannot display a Keychain password prompt")
func phoneTopicReadsAreNoninteractive() {
    #expect((NtfyTopicStore.readQuery()[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true)
    #expect((NtfyTopicStore.readQuery(allowInteraction: true)[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == false)
}

@Test("Monthly Headroom uses recorded daily savings and distinguishes missing data from zero")
func monthlyHeadroomUsesRecordedDays() {
    var snapshot = CodexUsageSnapshot.empty
    let date = Date(timeIntervalSince1970: 1_705_000_000)
    snapshot.generatedAt = date
    #expect(snapshot.headroomTokensSaved(for: .month) == nil)
    snapshot.headroom = .zero
    snapshot.headroom?.lifetimeTokensSaved = 900
    snapshot.headroom?.todayTokensSaved = 20
    snapshot.headroom?.last7DaysTokensSaved = 70
    #expect(snapshot.headroomTokensSaved(for: .lifetime) == 900)
    #expect(snapshot.headroomTokensSaved(for: .today) == 20)
    snapshot.activityDays = [.init(date: date, usage: .zero, sessions: 0, headroomSaved: 30)]
    #expect(snapshot.headroomTokensSaved(for: .month) == 30)
    snapshot.activityDays[0].headroomSaved = 0
    #expect(snapshot.headroomTokensSaved(for: .month) == 0)
}

@Test("Empty snapshot starts at zero")
func emptySnapshotStartsAtZero() {
    #expect(CodexUsageSnapshot.empty.today.total == 0)
    #expect(CodexUsageSnapshot.empty.lifetime.total == 0)
}

@Test("Only the ChatGPT and Codex desktop apps enable automatic monitoring")
func desktopActivityGate() {
    #expect(SourceChangeMonitor.isSourceApplication(bundleIdentifier: "com.openai.codex"))
    #expect(SourceChangeMonitor.isSourceApplication(bundleIdentifier: "com.openai.chat"))
    #expect(!SourceChangeMonitor.isSourceApplication(bundleIdentifier: nil))
    #expect(!SourceChangeMonitor.isSourceApplication(bundleIdentifier: "com.codexusage.CodexUsageMonitor"))
}

@Test("Menu bar label formats both limit rows")
func menuBarLabelFormatsBothLimitRows() {
    let window = RateLimitWindow(
        usedPercent: 24.6,
        windowMinutes: 300,
        resetsAt: .now.addingTimeInterval(3_600),
        observedAt: .now
    )

    #expect(CodexMenuBarLabel.labelText(prefix: "5H", window: window, mode: .percentage) == "5H 75%")
    #expect(CodexMenuBarLabel.labelText(prefix: "W", window: window, mode: .percentage) == "W 75%")
    #expect(CodexMenuBarLabel.labelText(prefix: "W", window: nil, mode: .percentage) == "W —")
}

@Test("Phone reset request is sent only after a confirmed five-hour reset")
func phoneResetRequestRequiresConfirmedReset() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-08-30T12:00:00Z"))
    let window = RateLimitWindow(
        usedPercent: 1,
        windowMinutes: 300,
        resetsAt: now.addingTimeInterval(5 * 3_600),
        observedAt: now
    )

    let request = try #require(PhoneResetNotificationManager.confirmedResetRequest(
        topic: "codex-private-topic",
        window: window,
        previousReset: now.addingTimeInterval(-1).timeIntervalSince1970,
        now: now
    ))

    #expect(request.url?.absoluteString == "https://ntfy.sh/codex-private-topic")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "At") == nil)
}

@Test("Reset notification state ignores timestamp jitter and older windows")
func resetNotificationStateRejectsDuplicateWindows() throws {
    let reset = try #require(ISO8601DateFormatter().date(from: "2026-08-30T13:00:00Z"))
    let stored = reset.timeIntervalSince1970

    #expect(LimitNotificationManager.isNewReset(reset, after: 0))
    #expect(!LimitNotificationManager.isNewReset(reset.addingTimeInterval(1), after: stored))
    #expect(!LimitNotificationManager.isNewReset(reset.addingTimeInterval(-3_600), after: stored))
    #expect(LimitNotificationManager.isNewReset(reset.addingTimeInterval(5 * 3_600), after: stored))
}

@Test("Legacy reset alert state migrates without sending again")
func legacyResetNotificationStateIsRecognized() throws {
    let suiteName = "CodexUsageMonitorTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(true, forKey: "CodexUsageMonitor.notified.300.1788226971.80")

    #expect(LimitNotificationManager.previousNotifiedReset(
        defaults: defaults,
        windowMinutes: 300,
        threshold: 80
    ) == 1_788_226_971)
    #expect(LimitNotificationManager.previousNotifiedReset(
        defaults: defaults,
        windowMinutes: 300,
        threshold: 95
    ) == 0)
}

@Test("Reset notifications require an observed window transition")
func resetNotificationsRequireObservedTransition() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-08-30T12:00:00Z"))
    let fiveHour = RateLimitWindow(
        usedPercent: 1,
        windowMinutes: 300,
        resetsAt: now.addingTimeInterval(5 * 3_600),
        observedAt: now
    )
    let weekly = RateLimitWindow(
        usedPercent: 77,
        windowMinutes: 10_080,
        resetsAt: now.addingTimeInterval(6 * 86_400),
        observedAt: now
    )

    #expect(LimitNotificationManager.isConfirmedReset(
        previousReset: now.addingTimeInterval(-1).timeIntervalSince1970,
        window: fiveHour,
        now: now
    ))
    #expect(!LimitNotificationManager.isConfirmedReset(
        previousReset: weekly.resetsAt.timeIntervalSince1970,
        window: weekly,
        now: now
    ))
    #expect(PhoneResetNotificationManager.confirmedResetRequest(
        topic: "codex-private-topic",
        window: fiveHour,
        previousReset: fiveHour.resetsAt.timeIntervalSince1970,
        now: now
    ) == nil)
}

@Test("Reader splits and prices a chat across active days", arguments: ["gpt-5.6-sol", "gpt-6.1-sol", "gpt-5.6-terra"])
func readerSplitsChatAcrossActiveDays(model: String) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let log = """
    {"type":"session_meta","payload":{"id":"session-1","session_id":"session-1","timestamp":"2026-07-31T10:00:00Z"}}
    {"type":"turn_context","payload":{"model":"\(model)"}}
    {"timestamp":"2026-07-31T10:01:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":80,"cached_input_tokens":20,"output_tokens":20,"reasoning_output_tokens":0,"total_tokens":100},"last_token_usage":{"input_tokens":80,"cached_input_tokens":20,"output_tokens":20,"reasoning_output_tokens":0,"total_tokens":100}}}}
    {"timestamp":"2026-07-31T10:05:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":200,"cached_input_tokens":50,"output_tokens":50,"reasoning_output_tokens":0,"total_tokens":250},"last_token_usage":{"input_tokens":120,"cached_input_tokens":30,"output_tokens":30,"reasoning_output_tokens":0,"total_tokens":150}}}}
    {"timestamp":"2026-08-01T09:15:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":240,"cached_input_tokens":60,"output_tokens":60,"reasoning_output_tokens":0,"total_tokens":300},"last_token_usage":{"input_tokens":40,"cached_input_tokens":10,"output_tokens":10,"reasoning_output_tokens":0,"total_tokens":50}}}}
    """
    try Data(log.utf8).write(to: directory.appendingPathComponent("session-1.jsonl"))

    let now = try #require(ISO8601DateFormatter().date(from: "2026-08-01T12:00:00Z"))
    let reader = CodexUsageReader(sessionsDirectory: directory, cacheURL: directory.appendingPathComponent("reader-cache.plist"))
    let snapshot = reader.snapshot(now: now)
    let newest = try #require(snapshot.recentSessions.first)
    let previous = try #require(snapshot.recentSessions.last)

    #expect(snapshot.recentSessions.count == 2)
    #expect(newest.id.hasPrefix("session-1#"))
    #expect(newest.model == model)
    #expect(newest.turns == 1)
    #expect(newest.usage.total == 50)
    #expect(previous.turns == 2)
    #expect(previous.usage.total == 250)
    #expect(previous.estimatedCostUSD != nil)
    let pricing = try #require(ModelPricingCatalog.pricing(for: model))
    let cost = pricing.estimatedCost(for: snapshot.lifetime)
    #expect(abs(snapshot.estimatedCostUSD - cost) < 0.000_001)
    let modelEstimate = try #require(snapshot.modelUsage?.first).estimatedCostUSD
    #expect(abs(modelEstimate - cost) < 0.000_001)
    #expect(snapshot.unpricedTokens == 0)
    #expect(reader.snapshot(now: now).estimatedCostUSD == snapshot.estimatedCostUSD)

}

@Test("GPT-5.6 Terra uses the current Standard API rates")
func terraPricing() throws {
    let pricing = try #require(ModelPricingCatalog.pricing(for: "gpt-5.6-terra"))
    let short = TokenUsage(input: 272_000, cachedInput: 100_000, output: 10_000, reasoningOutput: 0, total: 282_000)
    let long = TokenUsage(input: 272_001, cachedInput: 100_000, output: 10_000, reasoningOutput: 0, total: 282_001)
    #expect(abs(pricing.estimatedCost(for: short) - 0.484) < 0.000_001)
    #expect(abs(pricing.estimatedCost(for: long) - 0.908004) < 0.000_001)
}

@Test("GPT-6.1 Sol uses its own cache rates and the 272K context boundary")
func sol61Pricing() throws {
    let pricing = try #require(ModelPricingCatalog.pricing(for: "gpt-6.1-sol"))
    #expect(ModelPricingCatalog.pricing(for: "gpt-6.1-sol-2026-10-01") == pricing)
    #expect(pricing.inputPerMillion == 2)
    #expect(pricing.cachedInputPerMillion == 0.1)
    #expect(pricing.outputPerMillion == 10)
    let short = TokenUsage(input: 272_000, cachedInput: 100_000, output: 10_000, reasoningOutput: 0, total: 282_000)
    let long = TokenUsage(input: 272_001, cachedInput: 100_000, output: 10_000, reasoningOutput: 0, total: 282_001)
    #expect(abs(pricing.estimatedCost(for: short) - 0.454) < 0.000_001)
    #expect(abs(pricing.estimatedCost(for: long) - 0.858004) < 0.000_001)
}

@Test("Missing model rates remain distinct from zero and recorded estimates")
func missingModelRatesRemainUnavailable() {
    let unpriced = ModelUsage(model: "unknown-model", usage: .zero, turns: 0, estimatedCostUSD: 0)
    let pricedZero = ModelUsage(model: "gpt-6-sol", usage: .zero, turns: 0, estimatedCostUSD: 0)
    let recorded = ModelUsage(model: "retired-model", usage: .zero, turns: 0, estimatedCostUSD: 2.5)
    #expect(unpriced.availableCostEstimateUSD == nil)
    #expect(pricedZero.availableCostEstimateUSD == 0)
    #expect(recorded.availableCostEstimateUSD == 2.5)
}

@Test("Reader ignores unrelated rows while preserving usage, limits and lifecycle")
func readerPreservesMixedRowMetadata() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let formatter = ISO8601DateFormatter()
    let now = try #require(formatter.date(from: "2026-08-01T12:00:00Z"))
    let start = try #require(formatter.date(from: "2026-08-01T10:00:00Z"))
    let completed = try #require(formatter.date(from: "2026-08-01T10:04:00Z"))
    let limitObserved = try #require(formatter.date(from: "2026-08-01T10:03:30Z"))
    let reset = now.addingTimeInterval(3_600)
    let canonical = """
    {"type":"session_meta","payload":{"id":"mixed-row-session","timestamp":"2026-08-01T10:00:00Z"}}
    {"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}
    {"type":"event_msg","timestamp":"2026-08-01T10:00:00Z","payload":{"type":"task_started","model_context_window":400000}}
    {"type":"event_msg","timestamp":"2026-08-01T10:01:00Z","payload":{"type":"item_completed","item":{"id":"tool-a","type":"CommandExecution","exit_code":1}}}
    {"type":"event_msg","timestamp":"2026-08-01T10:01:10Z","payload":{"type":"item_completed","item":{"id":"tool-a","type":"CommandExecution","exit_code":1}}}
    {"type":"event_msg","timestamp":"2026-08-01T10:01:20Z","payload":{"type":"item_completed","item":{"id":"tool-b","type":"McpToolCall","tool":"functions.sample","status":"completed"}}}
    {"type":"event_msg","timestamp":"2026-08-01T10:02:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":80,"cached_input_tokens":20,"output_tokens":20,"reasoning_output_tokens":0,"total_tokens":100},"last_token_usage":{"input_tokens":80,"cached_input_tokens":20,"output_tokens":20,"reasoning_output_tokens":0,"total_tokens":100},"model_context_window":400000}}}
    {"timestamp":"2026-08-01T10:03:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":120,"cached_input_tokens":30,"output_tokens":30,"reasoning_output_tokens":0,"total_tokens":150},"last_token_usage":{"input_tokens":40,"cached_input_tokens":10,"output_tokens":10,"reasoning_output_tokens":0,"total_tokens":50},"model_context_window":400000}}}
    {"type":"response_item","timestamp":"2026-08-01T10:03:30Z","payload":{"type":"legacy_limits","rate_limits":{"primary":{"used_percent":42,"window_minutes":300,"resets_at":\(reset.timeIntervalSince1970)},"secondary":{"used_percent":17,"window_minutes":10080,"resets_at":\(now.addingTimeInterval(604800).timeIntervalSince1970)}}}}
    {"type":"event_msg","timestamp":"2026-08-01T10:04:00Z","payload":{"type":"task_complete","duration_ms":240000,"time_to_first_token_ms":2500}}
    """
    let unrelated = """
    {"type":"response_item","timestamp":"2026-08-01T11:00:00Z","payload":{"type":"function_call_output","output":"ignored tool response"}}
    {"type":"event_msg","timestamp":"2026-08-01T11:00:01Z","payload":{"type":"agent_message","message":"ignored response"}}
    {"type":"event_msg","timestamp":"invalid","payload":{"type":"user_message","message":"ignored message"}}
    """
    let mixed = canonical.split(separator: "\n")
        .map { String($0) + "\n" + unrelated }.joined(separator: "\n")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    var snapshots: [CodexUsageSnapshot] = []
    for (name, log) in [("canonical", canonical), ("mixed", mixed)] {
        let sessions = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data(log.utf8).write(to: sessions.appendingPathComponent("session.jsonl"))
        let reader = CodexUsageReader(
            sessionsDirectory: sessions,
            calendar: calendar,
            cacheURL: sessions.appendingPathComponent("reader-cache.plist")
        )
        let snapshot = reader.snapshot(now: now)
        #expect(reader.snapshot(now: now) == snapshot)
        snapshots.append(snapshot)
    }

    let snapshot = try #require(snapshots.last)
    let baseline = try #require(snapshots.first)
    #expect(snapshot == baseline)
    #expect(snapshot.lifetime == TokenUsage(input: 120, cachedInput: 30, output: 30, reasoningOutput: 0, total: 150))
    #expect(snapshot.turnCount == 2)
    #expect(snapshot.lastUpdated == formatter.date(from: "2026-08-01T10:03:00Z"))
    #expect(snapshot.rateLimits?.fiveHour?.usedPercent == 42)
    #expect(snapshot.rateLimits?.fiveHour?.resetsAt == reset)
    #expect(snapshot.rateLimits?.fiveHour?.observedAt == limitObserved)
    #expect(snapshot.rateLimits?.weekly?.usedPercent == 17)
    let activity = try #require(snapshot.sessionActivity.first)
    #expect(activity.state == "completed")
    #expect(activity.turnStartedAt == start)
    #expect(activity.observedAt == completed)
    #expect(activity.turnDurationSeconds == 240)
    #expect(activity.firstTokenSeconds == 2.5)
    #expect(activity.toolCalls == 2)
    #expect(activity.toolFailures == 1)
    #expect(activity.lastTool == "functions.sample")
}

@Test("Session timestamps preserve legacy precision and accepted formats", arguments: [
    "2026-10-14T23:59:59Z", "2026-10-14T23:59:59.1Z", "2026-10-14T23:59:59.12Z",
    "2026-10-14T23:59:59.123Z", "2026-10-14T23:59:59.123456Z", "2026-10-14T23:59:59.123456789Z",
    "2026-10-14T23:59:59+08:00", "2026-10-14T23:59:59-07:30", "2026-10-14T23:59:59.123+08:00",
    "2026-10-14T23:59:59+0800", "2026-10-14T23:59:59.123Z trailing", "2026-02-30T00:00:00Z",
    "2026-10-14T24:59:59Z", "2026-10-14T25:00:00Z", "2026-10-14T23:61:00Z", "2026-10-14T23:59:60Z",
    "2026-10-14 23:59:59Z", "2026-10-14T23:59Z", "2026-99-99T99:99:99Z", "not-a-date", "",
    "1969-12-31T23:59:59.999Z", "2001-01-01T00:00:00.001Z"
])
func sessionTimestampsMatchLegacyParser(value: String) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let expected = ISO8601DateFormatter.codex.date(from: value)
        ?? ISO8601DateFormatter.codexNoFractions.date(from: value)
    let log = """
    {"type":"session_meta","payload":{"id":"timestamp-session","timestamp":"\(value)"}}
    {"timestamp":"\(value)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1,"total_tokens":1}}}}
    """
    try Data(log.utf8).write(to: directory.appendingPathComponent("session.jsonl"))
    let reader = CodexUsageReader(
        sessionsDirectory: directory,
        activityDayCount: 1,
        cacheURL: directory.appendingPathComponent("reader-cache.plist")
    )
    let snapshot = reader.snapshot(now: Date(timeIntervalSince1970: 1_792_108_800))
    #expect(snapshot.currentSessionStartedAt == expected)
    #expect(snapshot.lastUpdated == expected)
    #expect(snapshot.lifetime.total == (expected == nil ? 0 : 1))
}

@Suite("Claude tracking and charts")
struct ClaudeTrackingTests {
    @Test("Claude project folders decode to their real folder name")
    func projectNames() {
        let existing: Set<String> = ["/Users", "/Users/me", "/Users/me/.t3", "/Users/me/.t3/projects",
                                     "/Users/me/Developer", "/Users/me/Developer/apple-maps"]
        let exists = { existing.contains($0) }
        #expect(ClaudeUsageReader.projectName(encoded: "-Users-me-Developer-apple-maps", exists: exists) == "apple-maps")
        #expect(ClaudeUsageReader.projectName(encoded: "-Users-me--t3-projects-swift-quiz", exists: exists) == "swift-quiz")
        #expect(ClaudeUsageReader.projectName(encoded: "plain", exists: exists) == nil)
    }

    @Test("Claude model IDs read as product names")
    func modelNames() {
        #expect(ModelPricingCatalog.displayName(for: "claude-opus-5-5") == "Claude Opus 5.5")
        #expect(ModelPricingCatalog.displayName(for: "claude-sonnet-4-5-20250929") == "Claude Sonnet 4.5")
        #expect(ModelPricingCatalog.displayName(for: "gpt-5-codex") == "GPT 5 Codex")
    }

    @Test("Chart ranges keep a slot for every day")
    func filledDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        let end = try #require(calendar.date(byAdding: .day, value: 6, to: start))
        let third = try #require(calendar.date(byAdding: .day, value: 2, to: start))
        let points = AnalysisChartData.filled([AnalysisChartPoint(date: third, value: 5)], over: start...end, calendar: calendar)
        #expect(points.count == 7)
        #expect(points.map(\.value) == [0, 0, 5, 0, 0, 0, 0])
    }

    @Test("Claude transcripts become a Claude snapshot with session history")
    func readsTranscript() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects/-tmp-demo")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let session = "11111111-2222-3333-4444-555555555555"
        let now = Date()
        let rows = (0..<3).map { index -> String in
            let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(Double(index - 3) * 30))
            return #"{"type":"assistant","sessionId":"\#(session)","requestId":"r\#(index)","timestamp":"\#(stamp)","message":{"id":"m\#(index)","model":"claude-opus-5-5","usage":{"input_tokens":10,"cache_read_input_tokens":5,"cache_creation_input_tokens":0,"output_tokens":20}}}"#
        }
        try (rows.joined(separator: "\n") + "\n").write(to: projects.appendingPathComponent("\(session).jsonl"), atomically: true, encoding: .utf8)
        let reader = ClaudeUsageReader(projectsDirectory: root.appendingPathComponent("projects"),
                                       observationsDirectory: root.appendingPathComponent("obs"),
                                       cacheURL: root.appendingPathComponent("cache.plist"))
        let snapshot = reader.snapshotResult(now: now).snapshot
        #expect(snapshot.provider == .claude)
        #expect(snapshot.lifetime.total == 105)
        let activity = try #require(snapshot.sessionActivity.first)
        #expect(activity.usageHistory?.map(\.totalTokens) == [35, 70, 105])
        #expect(activity.status(at: now) == "Working")
    }

    @Test("Claude cache writes are priced at the write rate")
    func claudePricing() throws {
        let pricing = try #require(ModelPricingCatalog.pricing(for: "claude-opus-5-5"))
        // 1M fresh input, 1M cache write, 1M cache read, 1M output.
        let usage = TokenUsage(input: 3_000_000, cachedInput: 1_000_000, output: 1_000_000,
                               reasoningOutput: 0, total: 4_000_000, cacheCreationInput: 1_000_000)
        #expect(abs(pricing.estimatedCost(for: usage) - (4 + 5 + 0.2 + 20)) < 0.0001)
        #expect(ModelPricingCatalog.pricing(for: "gpt-6.2-sol") != nil)
        #expect(ModelPricingCatalog.pricing(for: "claude-fable-5-2") != nil)
    }

    @Test("OpenCode assistant messages become an OpenCode snapshot")
    func readsOpenCode() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".db")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let now = Date()
        let millis = Int64(now.addingTimeInterval(-60).timeIntervalSince1970 * 1_000)
        let sql = """
            CREATE TABLE session (id TEXT, title TEXT, directory TEXT);
            CREATE TABLE message (id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
            INSERT INTO session VALUES ('ses_1', 'Fix login', '/tmp/demo');
            INSERT INTO message VALUES ('msg_1', 'ses_1', \(millis), '{"role":"user"}');
            INSERT INTO message VALUES ('msg_2', 'ses_1', \(millis), '{"role":"assistant","modelID":"claude-sonnet-5-5","time":{"created":\(millis)},"tokens":{"input":100,"output":40,"reasoning":10,"cache":{"read":50,"write":0}}}');
            INSERT INTO message VALUES ('msg_3', 'ses_1', \(millis), '{"role":"assistant","modelID":"gemma","tokens":{"input":0,"output":0,"reasoning":0,"cache":{"read":0,"write":0}}}');
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let snapshot = try #require(OpenCodeUsageReader(databaseURL: url).snapshot(now: now))
        #expect(snapshot.provider == .opencode)
        #expect(snapshot.lifetime.total == 200)
        #expect(snapshot.sessionActivity.first?.displayTitle == "Fix login")
        #expect(snapshot.estimatedCostUSD > 0)
    }


    @Test("Agents count as active only with usage in the last week")
    func recentUse() {
        let now = Date()
        var snapshot = CodexUsageSnapshot.empty(for: .opencode)
        #expect(!snapshot.isRecentlyUsed(now: now))
        snapshot.lastUpdated = now.addingTimeInterval(-8 * 86_400)
        #expect(!snapshot.isRecentlyUsed(now: now))
        snapshot.lastUpdated = now.addingTimeInterval(-3600)
        #expect(snapshot.isRecentlyUsed(now: now))
    }

    @Test("Widget settings saved before agent sources still decode as Codex")
    func widgetSourceDecoding() throws {
        var configuration = DesktopWidgetConfigurations.defaults().small
        let legacy = try JSONEncoder().encode(configuration)
        #expect(try JSONDecoder().decode(WidgetDisplayConfiguration.self, from: legacy).provider == .codex)
        configuration.provider = .claude
        let saved = try JSONDecoder().decode(WidgetDisplayConfiguration.self, from: JSONEncoder().encode(configuration))
        #expect(saved.provider == .claude)
    }

    @Test("Agent widgets name their source")
    func widgetEyebrow() {
        var snapshot = CodexUsageSnapshot.empty(for: .claude)
        snapshot.generatedAt = .now
        let content = WidgetFamilySemanticBuilder.content(snapshot: snapshot,
            configuration: DesktopWidgetConfigurations.defaults().medium)
        #expect(content.eyebrow.hasPrefix("Claude Code · "))
        var limitsFirst = DesktopWidgetConfigurations.defaults().medium
        limitsFirst.family = .dashboard
        limitsFirst.dashboardArrangement = .limitsFirst
        let dashboard = WidgetFamilySemanticBuilder.content(snapshot: snapshot, configuration: limitsFirst)
        #expect(!dashboard.heroLabel.contains("Weekly"))
        #expect(!dashboard.secondaryValues.contains { $0.label == "Weekly left" })
        let codex = WidgetFamilySemanticBuilder.content(snapshot: .empty,
            configuration: DesktopWidgetConfigurations.defaults().medium)
        #expect(!codex.eyebrow.contains("Codex ·"))
    }

}
