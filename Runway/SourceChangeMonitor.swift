import AppKit
import CoreServices
import Darwin
import Foundation

final class SourceChangeMonitor {
    static func isSourceApplication(bundleIdentifier: String?) -> Bool {
        bundleIdentifier == "com.openai.codex" || bundleIdentifier == "com.openai.chat"
            || bundleIdentifier == "com.t3tools.t3code"
    }

    static var isSourceAppRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            !$0.isTerminated && isSourceApplication(bundleIdentifier: $0.bundleIdentifier)
        }
    }

    private var stream: FSEventStreamRef?
    private var debounceWorkItem: DispatchWorkItem?
    private var isRefreshing = false
    private var delay: TimeInterval = 1
    private var refreshPending = false
    private let watchedPaths: [String]
    private let matches: (String) -> Bool
    private let refresh: @MainActor () async -> Void

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         headroomDirectory: URL = HeadroomSavingsCollector().ledgerURL.deletingLastPathComponent(),
         refresh: @escaping @MainActor () async -> Void = { _ = await RefreshCoordinator.shared.refreshAfterSourceChange() }) {
        let codex = Self.canonicalDirectory(home.appendingPathComponent(".codex")).path
        let headroom = Self.canonicalDirectory(headroomDirectory).path
        let roots = [codex + "/sessions", codex + "/archived_sessions", headroom]
        self.watchedPaths = [codex, headroom]
        self.matches = { path in
            path == codex || path == codex + "/session_index.jsonl"
                || roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") })
        }
        self.refresh = refresh
    }

    /// Watches another agent's local history; runs independently of the Codex app being open.
    init(agent provider: UsageProvider,
         refresh: (@MainActor () async -> Void)? = nil) {
        let root = Self.canonicalDirectory(AgentSnapshotRefresh.sourceURL(provider)).path
        if provider == .claude {
            // The optional status-line bridge may create its directory after launch.
            let observations = Self.canonicalDirectory(ClaudeUsageReader().observationsDirectory).path
            self.watchedPaths = [URL(fileURLWithPath: root).deletingLastPathComponent().path]
            self.matches = { $0 == root || $0.hasPrefix(root + "/")
                || $0 == observations || $0.hasPrefix(observations + "/") }
        } else {
            self.watchedPaths = [root]
            self.matches = { $0 == root || $0.hasPrefix(root + "/") }
        }
        self.refresh = refresh ?? { _ = await Task.detached(priority: .utility) { AgentSnapshotRefresh.run(provider) }.value }
        // Agents append after every step and each pass re-hashes large logs.
        if refresh == nil { delay = 15 }
    }

    /// Ignore shared-memory locks touched by our own reads. T3 changes only
    /// refresh the local attribution, never the Codex account connection.
    init(t3Database: URL, refresh: @escaping @MainActor () async -> Void) {
        let root = Self.canonicalDirectory(t3Database.deletingLastPathComponent())
        let file = root.appendingPathComponent(t3Database.lastPathComponent).path
        self.watchedPaths = [root.path]
        self.matches = { $0 == file || $0 == file + "-wal" }
        self.refresh = refresh
    }

    func start() {
        guard stream == nil else { return }
        let paths = watchedPaths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !paths.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, count, paths, _, _ in
                guard let info else { return }
                Unmanaged<SourceChangeMonitor>
                    .fromOpaque(info)
                    .takeUnretainedValue()
                    .handleEvents(count: count, paths: paths)
            },
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents)
        ) else { return }

        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        self.stream = stream
    }

    func stop() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        refreshPending = false
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func scheduleRefresh() {
        if isRefreshing {
            refreshPending = true
            return
        }
        // Coalesce without postponing forever while Codex continuously writes.
        guard debounceWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.stream != nil else { return }
            self.debounceWorkItem = nil
            self.isRefreshing = true
            Task { @MainActor in
                await self.refresh()
                self.isRefreshing = false
                if self.refreshPending {
                    self.refreshPending = false
                    if self.stream != nil { self.scheduleRefresh() }
                }
            }
        }
        debounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func handleEvents(count: Int, paths: UnsafeMutableRawPointer) {
        let paths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        for index in 0..<count {
            let path = String(cString: paths[index])
            if matches(path) {
                scheduleRefresh()
                return
            }
        }
    }

    private static func canonicalDirectory(_ url: URL) -> URL {
        // FSEvents uses real paths, including /private prefixes even after a file is deleted.
        guard let path = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    deinit {
        stop()
    }
}
