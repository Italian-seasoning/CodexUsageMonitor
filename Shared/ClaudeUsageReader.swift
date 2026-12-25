import Darwin
import Foundation
import CryptoKit
import CoreFoundation
import SQLite3

struct ClaudeUsageReader {
    var projectsDirectory: URL
    var observationsDirectory: URL
    var calendar: Calendar
    var cacheURL: URL
    var maximumSamples: Int
    var maximumFiles: Int

    private static let defaultMaximumFiles = 20_000
    private static let maximumFileBytes: UInt64 = 1_073_741_824
    private static let maximumCacheBytes: UInt64 = 268_435_456
    private static let defaultMaximumSamples = 500_000
    private static let maximumRowBytes = 1_048_576
    private static let maximumCount = 1_000_000_000_000
    private static let latestContextAge: TimeInterval = 24 * 60 * 60

    init(
        projectsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects"),
        observationsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/runway-usage"),
        calendar: Calendar = .current,
        cacheURL: URL? = nil,
        maximumSamples: Int = defaultMaximumSamples,
        maximumFiles: Int = defaultMaximumFiles
    ) {
        self.projectsDirectory = projectsDirectory
        self.observationsDirectory = observationsDirectory
        self.calendar = calendar
        self.cacheURL = cacheURL ?? CodexUsageSnapshotStore.claudeReaderCacheURL
        self.maximumSamples = min(Self.defaultMaximumSamples, max(1, maximumSamples))
        self.maximumFiles = min(Self.defaultMaximumFiles, max(1, maximumFiles))
    }

    func snapshotResult(now: Date = .now) -> (snapshot: CodexUsageSnapshot, sourceReadPending: Bool) {
        let cacheExists = FileManager.default.fileExists(atPath: cacheURL.path)
        let loaded = Self.fileStatus(cacheURL).flatMap { $0.size <= Self.maximumCacheBytes ? try? Data(contentsOf: cacheURL) : nil }
            .flatMap { try? JSONDecoder().decode(ReaderCache.self, from: $0) }
        let validLoaded = loaded.flatMap {
            Self.isValid($0, now: now, maximumSamples: maximumSamples, maximumFiles: maximumFiles) ? $0 : nil
        }
        let invalidCache = cacheExists && validLoaded == nil
        var cache = validLoaded ?? ReaderCache()
        var pending = false
        let oldFiles = cache.files
        var nextFiles: [String: CachedFile] = [:]
        let indexed = Self.indexFiles(under: projectsDirectory, suffix: "jsonl", maximumFiles: maximumFiles)
        pending = indexed.pending
        var retainedSamples = 0
        var exceededSampleBudget = false
        var unavailableDuringRead = 0

        for url in indexed.files {
            let lexicalKey = Self.key(for: url.path)
            guard let canonical = Self.canonicalFileURL(url, under: projectsDirectory),
                  let stat = Self.fileStatus(canonical), stat.size <= Self.maximumFileBytes else {
                pending = true
                unavailableDuringRead += 1
                if let previous = oldFiles[lexicalKey] { nextFiles[lexicalKey] = previous }
                continue
            }
            let key = Self.key(for: canonical.path)
            let previous = oldFiles[key]
            if let previous,
               !(previous.sampleLimitReached && retainedSamples + previous.samples.count < maximumSamples),
               previous.readProgress.bytesRead == stat.size,
               previous.readProgress.identity == stat.identity,
               previous.modifiedSeconds == stat.modifiedSeconds,
               previous.modifiedNanoseconds == stat.modifiedNanoseconds,
               previous.changedSeconds == stat.changedSeconds,
               previous.changedNanoseconds == stat.changedNanoseconds {
                guard previous.samples.count <= maximumSamples - retainedSamples else {
                    pending = true
                    exceededSampleBudget = true
                    break
                }
                retainedSamples += previous.samples.count
                nextFiles[key] = previous
                pending = pending || previous.sourceReadPending
                continue
            }

            // Appending a later turn changes mtime and ctime. The JSONL
            // reader verifies the saved byte prefix, inode and newline before
            // visiting the suffix. A previous oversized entry must not freeze
            // subsequent usage in a long-running T3 or Claude session.
            var canAppend = previous?.readProgress.endedWithNewline == true
                && (previous?.readProgress.bytesRead ?? 0) <= stat.size
                && previous?.readProgress.identity == stat.identity
            do {
                var parsed: (progress: JSONLFileReader.ReadProgress, samples: [UsageRecord], pending: Bool,
                             exceededSampleBudget: Bool, rejectedRows: Int, filesWithOversizedRows: Int)
                do {
                    parsed = try Self.readFile(at: canonical, under: projectsDirectory, now: now,
                                               previous: canAppend ? previous : nil,
                                               maximumSamples: maximumSamples - retainedSamples)
                } catch let error as JSONLFileReader.ReadError where canAppend {
                    guard error == .prefixMismatch || error == .sourceReplaced || error == .invalidOffset else { throw error }
                    canAppend = false
                    parsed = try Self.readFile(at: canonical, under: projectsDirectory, now: now, previous: nil,
                                               maximumSamples: maximumSamples - retainedSamples)
                }
                guard parsed.samples.count <= maximumSamples - retainedSamples else {
                    pending = true
                    exceededSampleBudget = true
                    break
                }
                if let previous, parsed.pending, !parsed.exceededSampleBudget, !canAppend {
                    pending = true
                    guard previous.samples.count <= maximumSamples - retainedSamples else {
                        exceededSampleBudget = true
                        break
                    }
                    var retained = previous
                    retained.sourceReadPending = true
                    retained.rejectedRows = max(retained.rejectedRows, parsed.rejectedRows)
                    retained.filesWithOversizedRows = max(retained.filesWithOversizedRows, parsed.filesWithOversizedRows)
                    nextFiles[key] = retained
                    retainedSamples += previous.samples.count
                    continue
                }
                retainedSamples += parsed.samples.count
                nextFiles[key] = CachedFile(
                    readProgress: parsed.progress,
                    modifiedSeconds: stat.modifiedSeconds,
                    modifiedNanoseconds: stat.modifiedNanoseconds,
                    changedSeconds: stat.changedSeconds,
                    changedNanoseconds: stat.changedNanoseconds,
                    sourceReadPending: parsed.pending,
                    samples: Self.deduplicated(parsed.samples),
                    rejectedRows: parsed.rejectedRows,
                    filesWithOversizedRows: parsed.filesWithOversizedRows,
                    sampleLimitReached: parsed.exceededSampleBudget
                )
                pending = pending || parsed.pending
                if parsed.exceededSampleBudget {
                    exceededSampleBudget = true
                    break
                }
            } catch {
                pending = true
                unavailableDuringRead += 1
                if let previous { nextFiles[key] = previous }
            }
        }
        if indexed.scanLimitReached {
            let coverage = Self.sourceCoverage(indexed, files: nextFiles, unavailableDuringRead: unavailableDuringRead)
            return Self.partialResult(coverage)
        }
        if indexed.pending {
            for (key, previous) in oldFiles where nextFiles[key] == nil {
                guard previous.samples.count <= maximumSamples - retainedSamples else {
                    return Self.partialResult(Self.sourceCoverage(indexed, files: nextFiles,
                        unavailableDuringRead: unavailableDuringRead, sampleLimitReached: true))
                }
                retainedSamples += previous.samples.count
                nextFiles[key] = previous
            }
        }
        if exceededSampleBudget {
            let coverage = Self.sourceCoverage(indexed, files: nextFiles, unavailableDuringRead: unavailableDuringRead,
                                          sampleLimitReached: true)
            return Self.partialResult(coverage)
        }
        cache.files = nextFiles

        let oldObservations = cache.observations
        var nextObservations: [String: CachedObservation] = [:]
        let observationRootExists = FileManager.default.fileExists(atPath: observationsDirectory.path)
        let observationRootIsSafe = Self.canonicalDirectoryURL(observationsDirectory) != nil
        let observationEntries = observationRootExists
            ? try? FileManager.default.contentsOfDirectory(atPath: observationsDirectory.path)
            : []
        let cannotReadObservationRoot = observationRootExists && (!observationRootIsSafe || observationEntries == nil)
        var symlinkedObservationIDs = Set<String>()
        for entry in observationEntries ?? [] where entry.hasSuffix(".json") {
            let id = String(entry.dropLast(".json".count)).lowercased()
            let url = observationsDirectory.appendingPathComponent(entry)
            var status = stat()
            let result = url.withUnsafeFileSystemRepresentation { pointer in
                guard let pointer else { errno = EINVAL; return Int32(-1) }
                return Darwin.lstat(pointer, &status)
            }
            if result == 0, status.st_mode & S_IFMT == S_IFLNK,
               Self.canonicalUUID(id) == id {
                symlinkedObservationIDs.insert(id)
            }
        }
        if !symlinkedObservationIDs.isEmpty { pending = true }
        let indexedObservations = Self.indexFiles(under: observationsDirectory, suffix: "json", recursive: false)
        pending = pending || indexedObservations.pending
        let observationFiles: [URL] = cannotReadObservationRoot ? [] : indexedObservations.files
        for url in observationFiles {
            let sessionID = url.deletingPathExtension().lastPathComponent.lowercased()
            guard Self.canonicalUUID(sessionID) == sessionID else {
                pending = true
                continue
            }
            let key = sessionID
            guard let canonical = Self.canonicalFileURL(url, under: observationsDirectory),
                  let stat = Self.fileStatus(canonical), stat.size <= UInt64(Self.maximumRowBytes) else {
                pending = true
                if let previous = oldObservations[key] { nextObservations[key] = previous }
                continue
            }
            if let previous = oldObservations[key],
               previous.modifiedSeconds == stat.modifiedSeconds,
               previous.modifiedNanoseconds == stat.modifiedNanoseconds,
               previous.changedSeconds == stat.changedSeconds,
               previous.changedNanoseconds == stat.changedNanoseconds,
               previous.observation.sessionID == sessionID {
                nextObservations[key] = previous
                continue
            }
            do {
                var observation: Observation?
                var invalidObservation = false
                var rowCount = 0
                let progress = try JSONLFileReader.forEachRow(
                    at: canonical,
                    maximumRowBytes: Self.maximumRowBytes,
                    followSymlinks: false
                ) { row in
                    // Each file is one complete JSON object, never a transcript.
                    rowCount += 1
                    guard rowCount == 1,
                          let value = Self.observation(row, expectedSessionID: sessionID, now: now) else {
                        invalidObservation = true
                        return
                    }
                    observation = value
                }
                if progress.oversizedRows == true || invalidObservation || observation == nil {
                    pending = true
                    if let previous = oldObservations[key] { nextObservations[key] = previous }
                } else if let observation {
                    nextObservations[key] = CachedObservation(
                        observation: observation,
                        modifiedSeconds: stat.modifiedSeconds,
                        modifiedNanoseconds: stat.modifiedNanoseconds,
                        changedSeconds: stat.changedSeconds,
                        changedNanoseconds: stat.changedNanoseconds
                    )
                }
            } catch {
                pending = true
                if let previous = oldObservations[key] { nextObservations[key] = previous }
            }
        }
        if cannotReadObservationRoot {
            nextObservations = oldObservations
            pending = true
        } else {
            for id in symlinkedObservationIDs {
                if let previous = oldObservations[id] { nextObservations[id] = previous }
            }
        }
        let coverage = Self.sourceCoverage(indexed, files: cache.files, unavailableDuringRead: unavailableDuringRead,
                                      sampleLimitReached: Self.sampleLimitReached(in: cache.files))
        if invalidCache && pending { return Self.partialResult(coverage) }
        cache.observations = nextObservations
        cache.sourceCoverage = coverage

        let snapshot = Self.makeSnapshot(
            files: Array(cache.files.values),
            observations: Array(cache.observations.values.map(\.observation)),
            calendar: calendar,
            now: now,
            coverage: coverage,
            projects: Self.projectNames(indexed.files, under: projectsDirectory)
        )
        if let data = try? JSONEncoder().encode(cache), UInt64(data.count) <= Self.maximumCacheBytes {
            do {
                try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: cacheURL, options: .atomic)
            } catch {
                pending = true
            }
        } else {
            pending = true
        }
        return (snapshot, pending)
    }

    func sourceFingerprint(now: Date = .now) -> String {
        var parts = ["claude-usage-v1"]
        for root in [projectsDirectory, observationsDirectory] {
            guard let rootURL = Self.canonicalDirectoryURL(root) else {
                parts.append("missing-or-unreadable")
                continue
            }
            let suffix = root == projectsDirectory ? "jsonl" : "json"
            let indexed = Self.indexFiles(under: rootURL, suffix: suffix,
                                          recursive: root == projectsDirectory, maximumFiles: maximumFiles)
            if indexed.pending { parts.append("partial") }
            for url in indexed.files {
                guard let canonical = Self.canonicalFileURL(url, under: rootURL),
                      let stat = Self.fileStatus(canonical) else {
                    parts.append("invalid")
                    continue
                }
                parts.append([Self.key(for: canonical.path), String(stat.size),
                              String(stat.identity.inode), String(stat.modifiedSeconds),
                              String(stat.modifiedNanoseconds), String(stat.changedSeconds),
                              String(stat.changedNanoseconds)].joined(separator: ":"))
            }
        }
        return "claude-jsonl-v1|" + SHA256.hash(data: Data(parts.sorted().joined(separator: "|").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

private extension ClaudeUsageReader {
    struct ReaderCache: Codable {
        var version = 2
        var files: [String: CachedFile] = [:]
        var observations: [String: CachedObservation] = [:]
        var sourceCoverage: UsageSourceCoverage? = nil
    }

    struct CachedFile: Codable {
        var readProgress: JSONLFileReader.ReadProgress
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
        var changedSeconds: Int64
        var changedNanoseconds: Int64
        var sourceReadPending: Bool
        var samples: [UsageRecord]
        var rejectedRows: Int
        var filesWithOversizedRows: Int
        var sampleLimitReached: Bool
    }

    struct UsageRecord: Codable, Equatable {
        var sessionID: String
        var messageID: String
        var requestID: String
        var timestamp: Date
        var model: String
        var usage: TokenUsage
    }

    struct Observation: Codable {
        var sessionID: String
        var observedAt: Date
        var fiveHour: RateLimitWindow?
        var weekly: RateLimitWindow?
        var contextTokens: Int?
        var contextWindow: Int?
        var reportedCostUSD: Double?
    }

    struct CachedObservation: Codable {
        var observation: Observation
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
        var changedSeconds: Int64
        var changedNanoseconds: Int64
    }

    struct FileStatus {
        var identity: JSONLFileReader.SourceIdentity
        var size: UInt64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
        var changedSeconds: Int64
        var changedNanoseconds: Int64
    }

    struct FileIndex {
        var files: [URL]
        var pending: Bool
        var unavailableFiles: Int
        var scanLimitReached: Bool
    }

    static func valid(_ coverage: UsageSourceCoverage) -> Bool {
        [coverage.importedFiles, coverage.unavailableFiles, coverage.rejectedRows,
         coverage.filesWithOversizedRows].allSatisfy { (0...1_000_000_000_000).contains($0) }
    }

    static func sourceCoverage(_ index: FileIndex, files: [String: CachedFile],
                              unavailableDuringRead: Int = 0, sampleLimitReached override: Bool? = nil) -> UsageSourceCoverage {
        UsageSourceCoverage(
            importedFiles: files.values.filter { !$0.sampleLimitReached }.count,
            unavailableFiles: index.unavailableFiles + unavailableDuringRead,
            rejectedRows: rejectedRows(in: files),
            filesWithOversizedRows: oversizedFiles(in: files),
            scanLimitReached: index.scanLimitReached,
            sampleLimitReached: override ?? sampleLimitReached(in: files)
        )
    }

    static func partialResult(_ coverage: UsageSourceCoverage) -> (snapshot: CodexUsageSnapshot, sourceReadPending: Bool) {
        var snapshot = CodexUsageSnapshot.empty(for: .claude)
        snapshot.sourceCoverage = coverage
        return (snapshot, true)
    }

    static func rejectedRows(in files: [String: CachedFile]) -> Int {
        files.values.reduce(0) { min(1_000_000_000_000, $0 + $1.rejectedRows) }
    }

    static func oversizedFiles(in files: [String: CachedFile]) -> Int {
        files.values.reduce(0) { $0 + ($1.filesWithOversizedRows > 0 ? 1 : 0) }
    }

    static func sampleLimitReached(in files: [String: CachedFile]) -> Bool {
        files.values.contains(where: \.sampleLimitReached)
    }

    static func isValid(_ cache: ReaderCache, now: Date, maximumSamples: Int, maximumFiles: Int) -> Bool {
        guard cache.version == 2, cache.files.count <= maximumFiles,
              cache.observations.count <= maximumFiles else { return false }
        if let coverage = cache.sourceCoverage,
           !valid(coverage) { return false }
        var sampleCount = 0
        for (key, file) in cache.files {
            guard isDigest(key), file.readProgress.bytesRead <= maximumFileBytes,
                  file.readProgress.prefixDigest.count == 32,
                  (0..<1_000_000_000).contains(file.modifiedNanoseconds),
                  (0..<1_000_000_000).contains(file.changedNanoseconds),
                  (0...1_000_000_000_000).contains(file.rejectedRows),
                  (0...1).contains(file.filesWithOversizedRows),
                  (file.rejectedRows == 0 || file.sourceReadPending),
                  (file.filesWithOversizedRows == 0 || file.sourceReadPending),
                  (!file.sampleLimitReached || file.sourceReadPending),
                  file.samples.count <= maximumSamples - sampleCount else { return false }
            sampleCount += file.samples.count
            var sampleKeys = Set<String>()
            for sample in file.samples {
                let usage = sample.usage
                guard canonicalUUID(sample.sessionID) == sample.sessionID,
                      nonempty(sample.messageID) != nil, nonempty(sample.requestID) != nil,
                      nonempty(sample.model) != nil, sample.model.count <= 100,
                      !sample.model.contains("/"), !sample.model.contains("\\"),
                      sample.timestamp.timeIntervalSince1970.isFinite,
                      sample.timestamp.timeIntervalSince1970 >= 0,
                      sample.timestamp <= now.addingTimeInterval(60),
                      valid(usage), sampleKeys.insert(recordKey(sample)).inserted else { return false }
            }
        }
        for (id, entry) in cache.observations {
            let observation = entry.observation
            guard canonicalUUID(id) == id, observation.sessionID == id,
                  valid(observation, now: now),
                  (0..<1_000_000_000).contains(entry.modifiedNanoseconds),
                  (0..<1_000_000_000).contains(entry.changedNanoseconds) else { return false }
        }
        return true
    }

    static func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func valid(_ usage: TokenUsage) -> Bool {
        guard usage.reasoningOutput == 0, usage.input >= 0, usage.input <= maximumCount * 3,
              usage.cachedInput >= 0, usage.cachedInput <= usage.input,
              let cacheCreation = usage.cacheCreationInput,
              cacheCreation >= 0, cacheCreation <= usage.input - usage.cachedInput,
              usage.output >= 0, usage.output <= maximumCount,
              let total = safeAdd(usage.input, usage.output) else { return false }
        return usage.total == total && usage.total <= maximumCount * 4
    }

    static func valid(_ observation: Observation, now: Date) -> Bool {
        guard canonicalUUID(observation.sessionID) == observation.sessionID,
              observation.observedAt.timeIntervalSince1970.isFinite,
              observation.observedAt.timeIntervalSince1970 >= 0,
              observation.observedAt <= now.addingTimeInterval(60),
              observation.contextTokens.map({ $0 >= 0 && $0 <= maximumCount }) != false,
              observation.contextWindow.map({ $0 > 0 && $0 <= maximumCount }) != false,
              observation.reportedCostUSD.map({ $0.isFinite && (0...1_000_000_000_000).contains($0) }) != false else { return false }
        return valid(observation.fiveHour, minutes: 300, observedAt: observation.observedAt)
            && valid(observation.weekly, minutes: 10_080, observedAt: observation.observedAt)
    }

    static func valid(_ window: RateLimitWindow?, minutes: Int, observedAt: Date) -> Bool {
        guard let window else { return true }
        return window.windowMinutes == minutes
            && window.usedPercent.isFinite && (0...100).contains(window.usedPercent)
            && window.observedAt == observedAt
            && window.resetsAt > observedAt
            && window.resetsAt.timeIntervalSince(observedAt) <= Double(minutes * 60) + 60
    }

    static func indexFiles(under root: URL, suffix: String, recursive: Bool = true,
                           maximumFiles: Int = defaultMaximumFiles) -> FileIndex {
        guard FileManager.default.fileExists(atPath: root.path) else {
            return FileIndex(files: [], pending: false, unavailableFiles: 0, scanLimitReached: false)
        }
        guard let canonicalRoot = canonicalDirectoryURL(root) else {
            return FileIndex(files: [], pending: true, unavailableFiles: 1, scanLimitReached: false)
        }
        var pending = false
        var unavailableFiles = 0
        let options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: options,
            errorHandler: { _, _ in pending = true; unavailableFiles += 1; return false }
        )
        guard let enumerator else {
            return FileIndex(files: [], pending: true, unavailableFiles: 1, scanLimitReached: false)
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard let values else {
                pending = true
                unavailableFiles += 1
                continue
            }
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                pending = true
                if url.pathExtension.lowercased() == suffix {
                    unavailableFiles += 1
                } else if values.isDirectory == true {
                    unavailableFiles += 1
                }
                continue
            }
            if values.isRegularFile == true, url.pathExtension.lowercased() == suffix {
                files.append(url)
                if files.count > maximumFiles {
                    return FileIndex(files: Array(files.prefix(maximumFiles)), pending: true,
                                     unavailableFiles: unavailableFiles, scanLimitReached: true)
                }
            } else if recursive == false {
                enumerator.skipDescendants()
            }
        }
        return FileIndex(files: files.sorted { $0.path < $1.path }, pending: pending,
                         unavailableFiles: unavailableFiles, scanLimitReached: false)
    }

    static func canonicalDirectoryURL(_ url: URL) -> URL? {
        var pathStatus = stat()
        guard url.withUnsafeFileSystemRepresentation({ pointer in
            guard let pointer else { errno = EINVAL; return Int32(-1) }
            return Darwin.lstat(pointer, &pathStatus)
        }) == 0, pathStatus.st_mode & S_IFMT == S_IFDIR,
              let real = realpath(url.path, nil) else { return nil }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    static func canonicalFileURL(_ url: URL, under root: URL) -> URL? {
        guard let root = canonicalDirectoryURL(root),
              let real = realpath(url.path, nil) else { return nil }
        defer { free(real) }
        let path = String(cString: real)
        guard path.hasPrefix(root.path + "/"), path.hasSuffix(".\(url.pathExtension)") else { return nil }
        let result = URL(fileURLWithPath: path)
        var status = stat()
        guard result.withUnsafeFileSystemRepresentation({ pointer in
            guard let pointer else { errno = EINVAL; return Int32(-1) }
            return Darwin.lstat(pointer, &status)
        }) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        return result
    }

    static func fileStatus(_ url: URL) -> FileStatus? {
        var status = stat()
        guard url.withUnsafeFileSystemRepresentation({ pointer in
            guard let pointer else { errno = EINVAL; return Int32(-1) }
            return Darwin.fstatat(AT_FDCWD, pointer, &status, AT_SYMLINK_NOFOLLOW)
        }) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0 else { return nil }
        return FileStatus(
            identity: JSONLFileReader.SourceIdentity(
                device: UInt64(UInt32(bitPattern: status.st_dev)), inode: UInt64(status.st_ino)),
            size: UInt64(status.st_size),
            modifiedSeconds: Int64(status.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(status.st_mtimespec.tv_nsec),
            changedSeconds: Int64(status.st_ctimespec.tv_sec),
            changedNanoseconds: Int64(status.st_ctimespec.tv_nsec)
        )
    }

    static func usageRecord(_ row: [String: Any], now: Date) -> UsageRecord? {
        guard row["type"] as? String == "assistant",
              let sessionID = canonicalUUID(row["sessionId"]),
              let message = row["message"] as? [String: Any],
              let messageID = ((message["id"] as? String) ?? (row["uuid"] as? String)).flatMap(nonempty),
              let requestID = ((row["requestId"] as? String) ?? (row["uuid"] as? String)).flatMap(nonempty),
              let usage = message["usage"] as? [String: Any],
              let input = count(usage["input_tokens"]),
              let cacheRead = count(usage["cache_read_input_tokens"]),
              let cacheCreation = count(usage["cache_creation_input_tokens"]),
              let output = count(usage["output_tokens"]),
              let date = jsonDate(row["timestamp"]), date <= now.addingTimeInterval(60),
              let inputTotal = safeAdd(input, cacheRead),
              let fullInput = safeAdd(inputTotal, cacheCreation),
              let total = safeAdd(fullInput, output) else { return nil }
        let model = (message["model"] as? String).flatMap(nonempty) ?? "Unknown"
        return UsageRecord(
            sessionID: sessionID,
            messageID: messageID,
            requestID: requestID,
            timestamp: date,
            model: String(model.prefix(100)),
            usage: TokenUsage(input: fullInput, cachedInput: cacheRead, output: output,
                              reasoningOutput: 0, total: total, cacheCreationInput: cacheCreation)
        )
    }

    static func readFile(at url: URL, under root: URL, now: Date, previous: CachedFile?, maximumSamples: Int)
        throws -> (progress: JSONLFileReader.ReadProgress, samples: [UsageRecord], pending: Bool,
                   exceededSampleBudget: Bool, rejectedRows: Int, filesWithOversizedRows: Int) {
        var samples = Dictionary(uniqueKeysWithValues: (previous?.samples ?? []).map { (recordKey($0), $0) })
        var rejectedRows = previous?.rejectedRows ?? 0
        var invalidContent = rejectedRows > 0
        var exceededSampleBudget = false
        let progress = try JSONLFileReader.forEachRow(
            at: url,
            offset: previous?.readProgress.bytesRead ?? 0,
            expectedPrefixDigest: previous?.readProgress.prefixDigest,
            expectedIdentity: previous?.readProgress.identity,
            maximumRowBytes: maximumRowBytes,
            followSymlinks: false
        ) { row in
            guard canonicalUUID(row["sessionId"]) == sessionID(for: url, under: root),
                  let record = usageRecord(row, now: now) else {
                if row["type"] as? String == "assistant" {
                    rejectedRows = min(1_000_000_000_000, rejectedRows + 1)
                    invalidContent = true
                }
                return
            }
            let key = recordKey(record)
            if samples[key].map({ $0.timestamp <= record.timestamp }) ?? true {
                if samples[key] != nil || samples.count < maximumSamples { samples[key] = record }
                else { invalidContent = true; exceededSampleBudget = true }
            }
        }
        let oversizedRows = max(previous?.filesWithOversizedRows ?? 0, progress.oversizedRows == true ? 1 : 0)
        let rowErrors = progress.rejectedRows ?? 0
        rejectedRows = min(1_000_000_000_000, rejectedRows + rowErrors)
        return (progress, Array(samples.values),
                invalidContent || rowErrors > 0 || oversizedRows > 0 || !progress.endedWithNewline,
                exceededSampleBudget, rejectedRows, oversizedRows)
    }

    static func observation(_ row: [String: Any], expectedSessionID: String, now: Date) -> Observation? {
        let expectedKeys: Set<String> = ["schemaVersion", "provider", "sessionID", "observedAt", "fiveHour", "weekly", "costUSD", "contextTokens", "contextWindow"]
        guard Set(row.keys).isSubset(of: expectedKeys),
              count(row["schemaVersion"]) == 1, row["provider"] as? String == "claude",
              let id = canonicalUUID(row["sessionID"]), id == expectedSessionID,
              let observedSeconds = number(row["observedAt"]), observedSeconds.isFinite, observedSeconds >= 0,
              let observedAt = Optional(Date(timeIntervalSince1970: observedSeconds)),
              observedAt <= now.addingTimeInterval(60),
              now.timeIntervalSince(observedAt) <= latestContextAge else { return nil }
        let cost: Double?
        if let rawCost = row["costUSD"] {
            guard let value = number(rawCost), value.isFinite, (0...1_000_000_000_000).contains(value) else { return nil }
            cost = value
        } else {
            cost = nil
        }
        let contextTokens: Int?
        let contextWindow: Int?
        do {
            contextTokens = try optionalCount(row["contextTokens"])
            contextWindow = try optionalCount(row["contextWindow"])
        } catch { return nil }
        guard contextWindow.map({ $0 > 0 }) != false,
              validAllowanceShape(row["fiveHour"], minutes: 300, observedAt: observedAt),
              validAllowanceShape(row["weekly"], minutes: 10_080, observedAt: observedAt) else { return nil }
        let fiveHour = allowance(row["fiveHour"], minutes: 300, observedAt: observedAt, now: now)
        let weekly = allowance(row["weekly"], minutes: 10_080, observedAt: observedAt, now: now)
        return Observation(sessionID: id, observedAt: observedAt, fiveHour: fiveHour, weekly: weekly,
                           contextTokens: contextTokens, contextWindow: contextWindow,
                           reportedCostUSD: cost)
    }

    static func allowance(_ raw: Any?, minutes: Int, observedAt: Date, now: Date) -> RateLimitWindow? {
        guard let raw else { return nil }
        guard let item = raw as? [String: Any], Set(item.keys) == ["usedPercent", "resetsAt"],
              let used = number(item["usedPercent"]), used.isFinite, (0...100).contains(used),
              let resetSeconds = number(item["resetsAt"]), resetSeconds.isFinite, resetSeconds >= 0,
              let reset = Optional(Date(timeIntervalSince1970: resetSeconds)), reset > observedAt,
              reset > now else { return nil }
        return RateLimitWindow(usedPercent: used, windowMinutes: minutes, resetsAt: reset, observedAt: observedAt)
    }

    static func validAllowanceShape(_ raw: Any?, minutes: Int, observedAt: Date) -> Bool {
        guard let raw else { return true }
        guard let item = raw as? [String: Any], Set(item.keys) == ["usedPercent", "resetsAt"],
              let used = number(item["usedPercent"]), used.isFinite, (0...100).contains(used),
              let reset = number(item["resetsAt"]), reset.isFinite, reset >= 0,
              reset > observedAt.timeIntervalSince1970,
              reset <= observedAt.timeIntervalSince1970 + Double(minutes * 60) + 60 else { return false }
        return true
    }

    static func makeSnapshot(files: [CachedFile], observations: [Observation], calendar: Calendar, now: Date,
                             coverage: UsageSourceCoverage, projects: [String: String] = [:])
        -> CodexUsageSnapshot {
        makeSnapshot(samples: files.flatMap(\.samples), observations: observations, calendar: calendar, now: now,
                     coverage: coverage, projects: projects)
    }

    static func makeSnapshot(samples: [UsageRecord], observations: [Observation], calendar: Calendar, now: Date,
                             coverage: UsageSourceCoverage, projects: [String: String] = [:])
        -> CodexUsageSnapshot {
        let samples = deduplicated(samples).filter { $0.timestamp <= now }
        var sessions: [String: [UsageRecord]] = [:]
        for sample in samples { sessions[sample.sessionID, default: []].append(sample) }
        var lifetime = TokenUsage.zero
        var days: [Date: DailyUsage] = [:]
        var byDayModel: [Date: [String: ModelUsage]] = [:]
        var byModel: [String: ModelUsage] = [:]
        var turns = 0
        var unpriced = 0
        for sessionSamples in sessions.values {
            let grouped = Dictionary(grouping: sessionSamples, by: { calendar.startOfDay(for: $0.timestamp) })
            for (date, daySamples) in grouped {
                var usage = TokenUsage.zero
                for sample in daySamples { usage.add(sample.usage) }
                lifetime.add(usage)
                turns += daySamples.count
                unpriced += daySamples.filter { ModelPricingCatalog.pricing(for: $0.model) == nil }.reduce(0) { $0 + $1.usage.total }
                var day = days[date] ?? DailyUsage(date: date, usage: .zero, sessions: 0, turns: 0)
                day.usage.add(usage)
                day.sessions += 1
                day.turns = (day.turns ?? 0) + daySamples.count
                day.estimatedCostMicros = (day.estimatedCostMicros ?? 0)
                    + Int((daySamples.reduce(0) { $0 + Self.cost($1) } * 1_000_000).rounded())
                days[date] = day
                for (model, values) in Dictionary(grouping: daySamples, by: \.model) {
                    var item = byDayModel[date, default: [:]][model]
                        ?? ModelUsage(model: model, usage: .zero, turns: 0, estimatedCostUSD: 0,
                                      sourceProvider: .claude, reportedCostUSD: nil)
                    let cost = values.reduce(0) { $0 + Self.cost($1) }
                    for value in values { item.usage.add(value.usage) }
                    item.turns += values.count
                    item.estimatedCostUSD += cost
                    byDayModel[date, default: [:]][model] = item
                    var total = byModel[model]
                        ?? ModelUsage(model: model, usage: .zero, turns: 0, estimatedCostUSD: 0,
                                      sourceProvider: .claude, reportedCostUSD: nil)
                    for value in values { total.usage.add(value.usage) }
                    total.turns += values.count
                    total.estimatedCostUSD += cost
                    byModel[model] = total
                }
            }
        }
        let recentObs = observations.filter { now.timeIntervalSince($0.observedAt) <= latestContextAge }
        let latest = recentObs.max { $0.observedAt < $1.observedAt }
        let windows = [latest?.fiveHour, latest?.weekly].compactMap { $0 }
        let rateLimits: CodexRateLimits? = latest == nil ? nil : CodexRateLimits(
            fiveHour: latest?.fiveHour, weekly: latest?.weekly,
            history: windows.map { RateLimitHistoryPoint(date: $0.observedAt,
                fiveHourUsedPercent: $0.windowMinutes == 300 ? $0.usedPercent : nil,
                weeklyUsedPercent: $0.windowMinutes == 10_080 ? $0.usedPercent : nil) },
            consumptionSamples: recentObs.flatMap { [$0.fiveHour, $0.weekly].compactMap { $0 } },
            accountObservedAt: latest?.observedAt
        )
        let observedBySession = Dictionary(observations.map { ($0.sessionID, $0) }, uniquingKeysWith: {
                $0.observedAt >= $1.observedAt ? $0 : $1
            })
        let allSessionsHaveCost = !sessions.isEmpty && sessions.keys.allSatisfy { observedBySession[$0]?.reportedCostUSD != nil }
        let totalReportedCost: Double? = {
            guard allSessionsHaveCost else { return nil }
            var total = 0.0
            for id in sessions.keys {
                guard let cost = observedBySession[id]?.reportedCostUSD else { return nil }
                total += cost
                guard total.isFinite else { return nil }
            }
            return total
        }()
        let freshObservationBySession = Dictionary(observations
            .filter { now.timeIntervalSince($0.observedAt) <= latestContextAge }
            .map { ($0.sessionID, $0) }, uniquingKeysWith: {
                $0.observedAt >= $1.observedAt ? $0 : $1
            })
        let newestSession = sessions.max { lhs, rhs in
            (lhs.value.map(\.timestamp).max() ?? .distantPast) < (rhs.value.map(\.timestamp).max() ?? .distantPast)
        }
        let sessionActivity: [CodexSessionActivity] = sessions.map { id, values -> CodexSessionActivity in
            let sorted = values.sorted { $0.timestamp < $1.timestamp }
            let latest = sorted.last!
            let usage = sorted.reduce(into: TokenUsage.zero) { $0.add($1.usage) }
            let observation = freshObservationBySession[id]
            var running = 0
            let history = sorted.map { sample -> CodexTokenPoint in
                running += sample.usage.total
                return CodexTokenPoint(date: sample.timestamp, totalTokens: running)
            }
            return CodexSessionActivity(
                id: id, project: projects[id], model: latest.model, provider: "claude",
                state: now.timeIntervalSince(latest.timestamp) <= 120 ? "running" : "unknown",
                observedAt: observation?.observedAt ?? latest.timestamp, usage: usage, requests: sorted.count,
                contextTokens: observation?.contextTokens ?? latest.usage.input,
                contextWindow: observation?.contextWindow,
                usageHistory: Array(history.suffix(CodexTokenPoint.historyLimit)),
                startedAt: sorted.first?.timestamp,
                estimatedCostUSD: observation?.reportedCostUSD ?? sorted.reduce(0) { $0 + Self.cost($1) },
                lastRequestCostUSD: Self.cost(latest)
            )
        }.sorted { ($0.observedAt ?? .distantPast) > ($1.observedAt ?? .distantPast) }
        let activityDays = days.values.sorted { $0.date < $1.date }
        let modelUsage = byModel.values.sorted { $0.usage.total > $1.usage.total }
        let dailyModelUsage = byDayModel.map { date, models in
            DailyModelUsage(date: date, models: models.values.sorted { $0.usage.total > $1.usage.total })
        }.sorted { $0.date < $1.date }
        let lifetimeTop = modelUsage.first?.model
        return CodexUsageSnapshot(
            currentSession: newestSession?.value.reduce(into: TokenUsage.zero) { $0.add($1.usage) } ?? .zero,
            lifetime: lifetime,
            today: days[calendar.startOfDay(for: now)]?.usage ?? .zero,
            peakDay: activityDays.max { $0.usage.total < $1.usage.total },
            currentStreak: currentStreak(endingAt: calendar.startOfDay(for: now), days: days, calendar: calendar),
            longestStreak: longestStreak(days: days, calendar: calendar, now: now),
            lastUpdated: samples.map(\.timestamp).max(),
            activityDays: activityDays,
            generatedAt: now,
            sourceCoverage: coverage,
            sessionCount: sessions.count,
            turnCount: turns,
            currentSessionTurns: newestSession?.value.count,
            currentSessionStartedAt: newestSession?.value.map(\.timestamp).min(),
            currentContextTokens: newestSession.flatMap { freshObservationBySession[$0.key]?.contextTokens },
            contextWindow: newestSession.flatMap { freshObservationBySession[$0.key]?.contextWindow },
            headroom: nil,
            modelUsage: modelUsage,
            dailyModelUsage: dailyModelUsage,
            topModelToday: topModel(in: usageByModel(byDayModel, from: calendar.startOfDay(for: now), through: calendar.startOfDay(for: now))),
            topModelLast7Days: topModel(in: usageByModel(byDayModel,
                from: calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)) ?? .distantPast,
                through: calendar.startOfDay(for: now))),
            topModelThisMonth: topModel(in: usageByModel(byDayModel,
                from: calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? .distantPast,
                through: calendar.startOfDay(for: now))),
            topModelLifetime: lifetimeTop,
            currentModel: newestSession?.value.max(by: { $0.timestamp < $1.timestamp })?.model,
            unpricedTokens: unpriced,
            pricingVersion: ModelPricingCatalog.version,
            rateLimits: rateLimits,
            recentSessions: recentSessions(sessions, calendar: calendar, now: now),
            sessionActivity: sessionActivity,
            sourceProvider: .claude,
            reportedCostUSD: totalReportedCost
        )
    }

    static func deduplicated(_ samples: [UsageRecord]) -> [UsageRecord] {
        var records: [String: UsageRecord] = [:]
        for sample in samples {
            let key = recordKey(sample)
            if records[key].map({ $0.timestamp <= sample.timestamp }) ?? true {
                records[key] = sample
            }
        }
        return records.values.sorted { $0.timestamp == $1.timestamp ? $0.messageID < $1.messageID : $0.timestamp < $1.timestamp }
    }

    static func recordKey(_ sample: UsageRecord) -> String {
        "\(sample.requestID.utf8.count):\(sample.requestID)\(sample.messageID)"
    }

    static func recentSessions(_ sessions: [String: [UsageRecord]],
                               calendar: Calendar, now: Date) -> [CodexSessionSummary] {
        let firstDay = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now)) ?? now
        return sessions.flatMap { id, records -> [CodexSessionSummary] in
            Dictionary(grouping: records.filter { $0.timestamp >= firstDay }, by: { calendar.startOfDay(for: $0.timestamp) })
                .compactMap { day, values in
                    let ordered = values.sorted { $0.timestamp < $1.timestamp }
                    guard let first = ordered.first, let last = ordered.last else { return nil }
                    let usage = ordered.reduce(into: TokenUsage.zero) { $0.add($1.usage) }
                    let estimate = ordered.reduce(0) { $0 + Self.cost($1) }
                    return CodexSessionSummary(
                        id: "\(id)#\(Int(day.timeIntervalSinceReferenceDate))", startedAt: first.timestamp,
                        updatedAt: last.timestamp, usage: usage, turns: ordered.count,
                        model: ordered.last?.model ?? "Claude", estimatedCostUSD: estimate > 0 ? estimate : nil
                    )
                }
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    static func currentStreak(endingAt today: Date, days: [Date: DailyUsage], calendar: Calendar) -> Int {
        var count = 0
        var day = today
        while days[day]?.usage.hasUsage == true {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

    static func longestStreak(days: [Date: DailyUsage], calendar: Calendar, now: Date) -> Int {
        var longest = 0
        var current = 0
        var day = days.keys.min() ?? calendar.startOfDay(for: now)
        let last = calendar.startOfDay(for: now)
        while day <= last {
            if days[day]?.usage.hasUsage == true { current += 1; longest = max(longest, current) }
            else { current = 0 }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return longest
    }

    static func topModel(in totals: [String: Int]) -> String? {
        totals.max { lhs, rhs in lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value }?.key
    }

    static func usageByModel(_ modelsByDay: [Date: [String: ModelUsage]], from start: Date, through end: Date) -> [String: Int] {
        var totals: [String: Int] = [:]
        for (day, models) in modelsByDay where day >= start && day <= end {
            for (model, usage) in models { totals[model, default: 0] += usage.usage.total }
        }
        return totals
    }

    static func sessionID(for url: URL, under root: URL) -> String? {
        let components = URL(fileURLWithPath: url.deletingLastPathComponent().path).pathComponents
        guard let rootIndex = components.firstIndex(of: root.lastPathComponent), rootIndex < components.endIndex else { return nil }
        var candidates = Array(components.dropFirst(rootIndex + 1))
        candidates.append(url.deletingPathExtension().lastPathComponent)
        return candidates.reversed().compactMap { canonicalUUID($0) }.first
    }

    static func canonicalUUID(_ raw: Any?) -> String? {
        guard let value = raw as? String, let id = UUID(uuidString: value),
              value.count == 36, value.lowercased() == id.uuidString.lowercased() else { return nil }
        return id.uuidString.lowercased()
    }

    static func jsonDate(_ raw: Any?) -> Date? {
        if let value = number(raw), value.isFinite, value >= 0 { return Date(timeIntervalSince1970: value) }
        guard let value = raw as? String else { return nil }
        return fractionalDateFormatter.date(from: value) ?? regularDateFormatter.date(from: value)
    }

    // Built once: creating a formatter per transcript row dominated a full read.
    nonisolated(unsafe) private static let fractionalDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let regularDateFormatter = ISO8601DateFormatter()

    static func count(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue <= Double(maximumCount),
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
        return number.intValue
    }

    static func number(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        return value.doubleValue
    }

    static func optionalCount(_ raw: Any?) throws -> Int? {
        guard let raw else { return nil }
        guard let result = count(raw) else { throw ParseError.invalidValue }
        return result
    }

    static func nonempty(_ string: String) -> String? {
        string.isEmpty || string.count > 200 ? nil : string
    }

    static func safeAdd(_ lhs: Int, _ rhs: Int) -> Int? {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : sum
    }

    static func key(for path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    enum ParseError: Error {
        case invalidValue
    }
}

private extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}

extension ClaudeUsageReader {
    /// Claude stores each chat under its working directory with "/" encoded as "-".
    /// Rebuild the real folder name by checking which joins exist on disk.
    static func projectNames(_ files: [URL], under root: URL) -> [String: String] {
        var byFolder: [String: String?] = [:]
        var result: [String: String] = [:]
        for url in files {
            guard let id = sessionID(for: url, under: root) else { continue }
            let folder = url.deletingLastPathComponent().lastPathComponent
            if byFolder[folder] == nil { byFolder[folder] = projectName(encoded: folder) }
            if let name = byFolder[folder] ?? nil { result[id] = name }
        }
        return result
    }

    static func projectName(encoded: String, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String? {
        let parts = encoded.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1, parts[0].isEmpty else { return nil }
        var path = ""
        var pending = ""
        var hidden = false
        for part in parts.dropFirst() {
            // Hidden folders encode "/." as "--".
            if part.isEmpty, pending.isEmpty { hidden = true; continue }
            pending = pending.isEmpty ? (hidden ? "." : "") + part : pending + "-" + part
            hidden = false
            if exists(path + "/" + pending) { path += "/" + pending; pending = "" }
        }
        if !pending.isEmpty { path += "/" + pending }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }
}

extension ClaudeUsageReader {
    /// API-equivalent cost at published rates; zero for models without a listed price.
    fileprivate static func cost(_ record: UsageRecord) -> Double {
        ModelPricingCatalog.pricing(for: record.model)?.estimatedCost(for: record.usage) ?? 0
    }
}

// MARK: - OpenCode

/// OpenCode keeps sessions in a local SQLite database. Only token counts, model, title and
/// folder are read; message text never leaves the database.
struct OpenCodeUsageReader {
    var databaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/opencode/opencode.db")
    var calendar: Calendar = .current

    // shortcut: rereads every assistant row each refresh; add an incremental cursor if histories grow past ~100k rows.
    func snapshot(now: Date = .now) -> CodexUsageSnapshot? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 2_000)
        let sql = """
            SELECT m.id, m.session_id, m.time_created, m.data, s.title, s.directory
            FROM message m JOIN session s ON s.id = m.session_id
            WHERE json_extract(m.data, '$.role') = 'assistant'
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        var samples: [ClaudeUsageReader.UsageRecord] = []
        var names: [String: String] = [:]
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = text(0), let session = text(1), let json = text(3),
                  let row = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let record = Self.record(row, id: id, session: session,
                                           created: sqlite3_column_int64(statement, 2)) else { continue }
            samples.append(record)
            if names[session] == nil {
                let title = text(4)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                names[session] = title.isEmpty ? text(5).map { ($0 as NSString).lastPathComponent } : String(title.prefix(120))
            }
        }
        guard !samples.isEmpty else { return nil }
        var snapshot = ClaudeUsageReader.makeSnapshot(samples: samples, observations: [], calendar: calendar, now: now,
                                                      coverage: UsageSourceCoverage(importedFiles: 1), projects: names)
        snapshot.sourceProvider = .opencode
        snapshot.modelUsage = snapshot.modelUsage?.map { var model = $0; model.sourceProvider = .opencode; return model }
        snapshot.sessionActivity = snapshot.sessionActivity.map { var activity = $0; activity.provider = "opencode"; return activity }
        return snapshot
    }

    fileprivate static func record(_ row: [String: Any], id: String, session: String, created: Int64) -> ClaudeUsageReader.UsageRecord? {
        guard let tokens = row["tokens"] as? [String: Any] else { return nil }
        let cache = tokens["cache"] as? [String: Any] ?? [:]
        func count(_ value: Any?) -> Int { max(0, (value as? NSNumber)?.intValue ?? 0) }
        let input = count(tokens["input"]), output = count(tokens["output"]), reasoning = count(tokens["reasoning"])
        let read = count(cache["read"]), write = count(cache["write"])
        let total = input + read + write + output + reasoning
        guard total > 0 else { return nil }
        let millis = ((row["time"] as? [String: Any])?["created"] as? NSNumber)?.doubleValue ?? Double(created)
        let model = (row["modelID"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(100)) } ?? "Unknown"
        return ClaudeUsageReader.UsageRecord(
            sessionID: session, messageID: id, requestID: id,
            timestamp: Date(timeIntervalSince1970: millis / 1_000), model: model,
            usage: TokenUsage(input: input + read + write, cachedInput: read, output: output + reasoning,
                              reasoningOutput: reasoning, total: total, cacheCreationInput: write))
    }
}
