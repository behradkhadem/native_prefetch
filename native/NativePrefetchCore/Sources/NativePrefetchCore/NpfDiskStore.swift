import Darwin
import Foundation

/// Outcome of a `304 Not Modified` atomic update.
public enum NotModifiedUpdateResult: Equatable, Sendable {
    case updated(bodyBytes: Int)
    case missingOriginalEntry
}

/// Errors thrown by `NpfDiskStore`.
public enum DiskStoreError: Error, LocalizedError {
    case appGroupContainerUnavailable(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .appGroupContainerUnavailable(let groupId):
            return "App Group container unavailable for '\(groupId)'. Verify App Group entitlements."
        case .ioFailure(let msg):
            return "Disk I/O failure: \(msg)"
        }
    }
}

/// Lock-free atomic `.npf` dropbox and split config/cache storage manager (`docs/SPEC.md` §3–§4).
///
/// - Config Root (`<AppGroup>/Library/Application Support/native_prefetch/`):
///   `manifest.json`, `runtime_headers.json`, `backoff.json`, `auth.lock`
/// - Cache Root (`<AppGroup>/Library/Caches/native_prefetch/`):
///   `entries/<key>.npf`, `tags/<endpointId>/<key>`, `logs/<timestamp_ms>_<uuid>.json`
public final class NpfDiskStore: @unchecked Sendable {
    public static let maxLogFiles = 200
    public static let orphanTmpAgeSeconds: TimeInterval = 60.0

    public let configRoot: URL
    public let cacheRoot: URL
    public let entriesDir: URL
    public let tagsDir: URL
    public let logsDir: URL

    private let fileManager: FileManager
    private let stateLock = NSLock()

    public init(configRoot: URL, cacheRoot: URL, fileManager: FileManager = .default) {
        self.configRoot = configRoot
        self.cacheRoot = cacheRoot
        self.entriesDir = cacheRoot.appendingPathComponent("entries", isDirectory: true)
        self.tagsDir = cacheRoot.appendingPathComponent("tags", isDirectory: true)
        self.logsDir = cacheRoot.appendingPathComponent("logs", isDirectory: true)
        self.fileManager = fileManager
    }

    public convenience init(appGroupId: String, fileManager: FileManager = .default) throws {
        guard let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) else {
            throw DiskStoreError.appGroupContainerUnavailable(appGroupId)
        }
        let lib = container.appendingPathComponent("Library", isDirectory: true)
        let configRoot = lib
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("native_prefetch", isDirectory: true)
        let cacheRoot = lib
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("native_prefetch", isDirectory: true)
        self.init(configRoot: configRoot, cacheRoot: cacheRoot, fileManager: fileManager)
    }

    public var manifestFileUrl: URL { configRoot.appendingPathComponent("manifest.json") }
    public var runtimeHeadersFileUrl: URL { configRoot.appendingPathComponent("runtime_headers.json") }
    public var backoffFileUrl: URL { configRoot.appendingPathComponent("backoff.json") }
    public var authLockFileUrl: URL { configRoot.appendingPathComponent("auth.lock") }

    public func entryUrl(for cacheKey: String) -> URL {
        entriesDir.appendingPathComponent("\(cacheKey).npf")
    }

    public func tagDirUrl(for endpointId: String) -> URL {
        tagsDir.appendingPathComponent(sanitizePathComponent(endpointId), isDirectory: true)
    }

    public func tagFileUrl(endpointId: String, cacheKey: String) -> URL {
        tagDirUrl(for: endpointId).appendingPathComponent(cacheKey)
    }

    /// Creates all split config and cache directories with iOS background-accessible
    /// file protection (`completeUntilFirstUserAuthentication`) and backup exclusion.
    public func ensureDirectories() throws {
        for dir in [configRoot, cacheRoot, entriesDir, tagsDir, logsDir] {
            if !fileManager.fileExists(atPath: dir.path) {
                try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            applyStorageAttributes(to: dir)
        }
    }

    // MARK: - Config Persistence (manifest.json, runtime_headers.json, backoff.json)

    /// Atomically persists `manifest.json` only if `manifestSha256` changed.
    /// Returns `true` if the manifest was updated, `false` on fast-path skip.
    @discardableResult
    public func writeManifestIfChanged(manifestJson: String, manifestSha256: String) throws -> Bool {
        try ensureDirectories()
        if let existing = readManifest(), !manifestSha256.isEmpty, existing.manifestSha256 == manifestSha256 {
            return false
        }
        try writeAtomicFile(data: Data(manifestJson.utf8), to: manifestFileUrl)
        return true
    }

    public func readManifest() -> PrefetchManifest? {
        guard let data = try? Data(contentsOf: manifestFileUrl),
              let str = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return try? PrefetchManifest.fromJsonString(str)
    }

    /// Updates `userScope` inside `manifest.json` atomically.
    public func updateUserScope(_ userScope: String?) throws {
        try ensureDirectories()
        let scopeValue = (userScope == nil || userScope!.isEmpty) ? "anonymous" : userScope!
        var rootDict: [String: JsonValue]
        if let data = try? Data(contentsOf: manifestFileUrl),
           let str = String(data: data, encoding: .utf8),
           let parsed = try? JsonParser.parseObject(str)
        {
            rootDict = parsed
        } else {
            rootDict = [
                "schemaVersion": .int(1),
                "manifestSha256": .string(""),
                "config": .object([:]),
                "endpoints": .array([])
            ]
        }
        rootDict["userScope"] = .string(scopeValue)
        let serialized = try JcsSerializer.canonicalize(.object(rootDict))
        try writeAtomicFile(data: Data(serialized.utf8), to: manifestFileUrl)
    }

    public func writeRuntimeHeaders(_ headers: [String: String]) throws {
        try ensureDirectories()
        var obj: [String: JsonValue] = Dictionary(minimumCapacity: headers.count)
        for (k, v) in headers {
            obj[k] = .string(v)
        }
        let serialized = try JcsSerializer.canonicalize(.object(obj))
        try writeAtomicFile(data: Data(serialized.utf8), to: runtimeHeadersFileUrl)
    }

    public func readRuntimeHeaders() -> [String: String] {
        guard let data = try? Data(contentsOf: runtimeHeadersFileUrl),
              let str = String(data: data, encoding: .utf8),
              let obj = try? JsonParser.parseObject(str)
        else {
            return [:]
        }
        var out: [String: String] = Dictionary(minimumCapacity: obj.count)
        for (k, v) in obj {
            if let s = v.stringValue {
                out[k] = s
            }
        }
        return out
    }

    public func readBackoffMap() -> [String: BackoffEntry] {
        guard let data = try? Data(contentsOf: backoffFileUrl),
              let str = String(data: data, encoding: .utf8),
              let root = try? JsonParser.parse(str),
              let hosts = root.object(for: "hosts")
        else {
            return [:]
        }
        var out: [String: BackoffEntry] = [:]
        for (host, val) in hosts {
            if let untilMs = val.int64(for: "backoffUntilMs") {
                let status = val.int(for: "reasonStatus") ?? 429
                out[host.lowercased()] = BackoffEntry(backoffUntilMs: untilMs, reasonStatus: status)
            }
        }
        return out
    }

    public func recordHostBackoff(host: String, backoffUntilMs: Int64, reasonStatus: Int) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        try ensureDirectories()
        var hosts = readBackoffMap()
        hosts[host.lowercased()] = BackoffEntry(backoffUntilMs: backoffUntilMs, reasonStatus: reasonStatus)

        var hostsJson: [String: JsonValue] = Dictionary(minimumCapacity: hosts.count)
        for (h, entry) in hosts {
            hostsJson[h] = .object([
                "backoffUntilMs": .int(entry.backoffUntilMs),
                "reasonStatus": .int(Int64(entry.reasonStatus))
            ])
        }
        let root: JsonValue = .object([
            "schemaVersion": .int(1),
            "hosts": .object(hostsJson)
        ])
        let serialized = try JcsSerializer.canonicalize(root)
        try writeAtomicFile(data: Data(serialized.utf8), to: backoffFileUrl)
    }

    public func activeBackoff(forHost host: String, nowMs: Int64 = NpfDiskStore.currentEpochMs()) -> BackoffEntry? {
        guard let entry = readBackoffMap()[host.lowercased()] else { return nil }
        return nowMs < entry.backoffUntilMs ? entry : nil
    }

    // MARK: - Atomic NPF1 Entry Writes, Reads, 304 Merge & O(k) Invalidation

    /// Writes tag marker first, then temp `.npf` file with `fsync` + POSIX `rename()`,
    /// and executes bounded FIFO write-time eviction.
    public func writeEntry(
        cacheKey: String,
        metadata: NpfMetadata,
        body: Data,
        dek: Data?,
        maxCacheSizeMb: Int = 50,
        nowMs: Int64 = NpfDiskStore.currentEpochMs()
    ) throws {
        try ensureDirectories()
        let encoded = try NpfCodec.encode(metadata: metadata, body: body, dek: dek)
        try persistEncodedEntry(
            cacheKey: cacheKey,
            endpointId: metadata.endpointId,
            encodedNpf: encoded,
            maxCacheSizeMb: maxCacheSizeMb,
            nowMs: nowMs
        )
    }

    /// Guarded foreground write-through helper using raw metadata JSON.
    public func writeEntryRawMetadata(
        cacheKey: String,
        endpointId: String,
        metadataJson: String,
        body: Data,
        dek: Data?,
        maxCacheSizeMb: Int = 50,
        nowMs: Int64 = NpfDiskStore.currentEpochMs()
    ) throws {
        try ensureDirectories()
        let encoded = try NpfCodec.encodeRawMetadata(
            metadataJsonBytes: Data(metadataJson.utf8),
            body: body,
            dek: dek
        )
        try persistEncodedEntry(
            cacheKey: cacheKey,
            endpointId: endpointId,
            encodedNpf: encoded,
            maxCacheSizeMb: maxCacheSizeMb,
            nowMs: nowMs
        )
    }

    public func readMetadata(for cacheKey: String) -> NpfMetadata? {
        let url = entryUrl(for: cacheKey)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? NpfCodec.decodeMetadataOnly(data).metadata
    }

    public func readEntry(for cacheKey: String, dek: Data?) throws -> DecodedNpfEntry? {
        let url = entryUrl(for: cacheKey)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try NpfCodec.decode(data, dek: dek)
    }

    /// Implements RFC 9110 §15.4.5 `304 Not Modified` metadata header merge and
    /// fresh-nonce re-encryption (`docs/SPEC.md` §4.4).
    public func applyNotModified(
        cacheKey: String,
        responseHeaders: [String: [String]],
        ttlSeconds: Int64,
        source: String,
        dek: Data?,
        nowMs: Int64 = NpfDiskStore.currentEpochMs()
    ) throws -> NotModifiedUpdateResult {
        let url = entryUrl(for: cacheKey)
        guard let existingData = try? Data(contentsOf: url) else {
            return .missingOriginalEntry
        }
        let decoded = try NpfCodec.decode(existingData, dek: dek)

        var mergedHeaders = decoded.metadata.headers
        let mergeable: Set<String> = ["etag", "cache-control", "expires", "date", "last-modified"]
        for (rawKey, values) in responseHeaders {
            let lower = rawKey.lowercased()
            if mergeable.contains(lower), !values.isEmpty {
                mergedHeaders[lower] = values
            }
        }

        let newEtag = mergedHeaders["etag"]?.first ?? decoded.metadata.etag
        let newLastModified = mergedHeaders["last-modified"]?.first ?? decoded.metadata.lastModified
        let newMetadata = NpfMetadata(
            v: 1,
            endpointId: decoded.metadata.endpointId,
            userScope: decoded.metadata.userScope,
            method: decoded.metadata.method,
            normalizedUrl: decoded.metadata.normalizedUrl,
            statusCode: decoded.metadata.statusCode,
            headers: mergedHeaders,
            etag: newEtag,
            lastModified: newLastModified,
            fetchedAtMs: nowMs,
            expiresAtMs: nowMs + ttlSeconds * 1000,
            source: source
        )

        // Fresh 12-byte nonce & new header AAD on every 304 re-encryption.
        let reencoded = try NpfCodec.encode(
            metadata: newMetadata,
            body: decoded.body,
            dek: decoded.isEncrypted ? dek : nil
        )
        try writeTagMarker(endpointId: newMetadata.endpointId, cacheKey: cacheKey)
        try writeAtomicFile(data: reencoded, to: url)
        return .updated(bodyBytes: decoded.body.count)
    }

    /// O(k) tag-based invalidation: lists only `tags/<endpointId>/` without opening `.npf` files.
    @discardableResult
    public func invalidateEndpoint(_ endpointId: String) -> Int {
        let dir = tagDirUrl(for: endpointId)
        guard let keys = try? fileManager.contentsOfDirectory(atPath: dir.path) else {
            return 0
        }
        var removed = 0
        for key in keys {
            let entry = entryUrl(for: key)
            let tag = dir.appendingPathComponent(key)
            if fileManager.fileExists(atPath: entry.path) {
                try? fileManager.removeItem(at: entry)
                removed += 1
            }
            try? fileManager.removeItem(at: tag)
        }
        try? fileManager.removeItem(at: dir)
        return removed
    }

    /// Deletes all cached entries, tags, logs, and `backoff.json`.
    public func clearCacheAndBackoff() {
        for dir in [entriesDir, tagsDir, logsDir] {
            if let items = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for item in items {
                    try? fileManager.removeItem(at: item)
                }
            }
        }
        try? fileManager.removeItem(at: backoffFileUrl)
    }

    // MARK: - Bounded FIFO Write-Time Eviction

    /// Write-time cleanup (`docs/SPEC.md` §4.4):
    /// 1. Delete orphaned `*.tmp.*` files older than 60s.
    /// 2. Delete expired entries (`expiresAtMs < nowMs`) + corresponding tags.
    /// 3. If total `entries/` bytes > `maxCacheSizeMb`, evict oldest by ascending `mtime`
    ///    until total size `<= 85%` of budget.
    public func runWriteTimeEviction(maxCacheSizeMb: Int, nowMs: Int64 = NpfDiskStore.currentEpochMs()) {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: entriesDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let nowDate = Date(timeIntervalSince1970: Double(nowMs) / 1000.0)
        var liveEntries: [(url: URL, cacheKey: String, endpointId: String?, size: Int64, mtime: Date)] = []
        var totalBytes: Int64 = 0

        for url in urls {
            let name = url.lastPathComponent
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let mtime = vals?.contentModificationDate ?? Date.distantPast
            let size = Int64(vals?.fileSize ?? 0)

            if name.contains(".tmp.") {
                if nowDate.timeIntervalSince(mtime) > Self.orphanTmpAgeSeconds {
                    try? fileManager.removeItem(at: url)
                }
                continue
            }

            guard name.hasSuffix(".npf") else { continue }
            let cacheKey = String(name.dropLast(4))

            if let data = try? Data(contentsOf: url),
               let parsed = try? NpfCodec.decodeMetadataOnly(data)
            {
                if parsed.metadata.expiresAtMs < nowMs {
                    try? fileManager.removeItem(at: url)
                    try? fileManager.removeItem(at: tagFileUrl(endpointId: parsed.metadata.endpointId, cacheKey: cacheKey))
                    continue
                }
                liveEntries.append((url, cacheKey, parsed.metadata.endpointId, size, mtime))
                totalBytes += size
            } else {
                liveEntries.append((url, cacheKey, nil, size, mtime))
                totalBytes += size
            }
        }

        let maxBytes = Int64(max(1, maxCacheSizeMb)) * 1024 * 1024
        guard totalBytes > maxBytes else { return }

        let targetBytes = Int64(Double(maxBytes) * 0.85)
        liveEntries.sort { $0.mtime < $1.mtime }

        for item in liveEntries {
            if totalBytes <= targetBytes { break }
            try? fileManager.removeItem(at: item.url)
            if let endpointId = item.endpointId {
                try? fileManager.removeItem(at: tagFileUrl(endpointId: endpointId, cacheKey: item.cacheKey))
            }
            totalBytes -= item.size
        }
    }

    // MARK: - PII-Redacted Diagnostic Logs & Stats

    public func writeLog(_ record: PrefetchLogRecord) {
        do {
            try ensureDirectories()
            let fileName = String(format: "%016lld_%@.json", record.timestampMs, UUID().uuidString.lowercased())
            let target = logsDir.appendingPathComponent(fileName)
            let json = try record.toJsonString()
            try writeAtomicFile(data: Data(json.utf8), to: target)
            pruneLogsIfNeeded()
        } catch {
            // Diagnostics are strictly best-effort and must never fail a prefetch.
        }
    }

    public func readRecentLogs(limit: Int = 50) -> [PrefetchLogRecord] {
        let capped = max(0, min(limit, Self.maxLogFiles))
        guard capped > 0,
              let urls = try? fileManager.contentsOfDirectory(at: logsDir, includingPropertiesForKeys: nil)
        else {
            return []
        }

        let sorted = urls
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        var records: [PrefetchLogRecord] = []
        records.reserveCapacity(min(capped, sorted.count))
        for url in sorted.prefix(capped) {
            if let data = try? Data(contentsOf: url),
               let str = String(data: data, encoding: .utf8),
               let rec = try? PrefetchLogRecord.fromJsonString(str)
            {
                records.append(rec)
            }
        }
        return records
    }

    public func getStats(nowMs: Int64 = NpfDiskStore.currentEpochMs()) -> PrefetchStats {
        var entryCount: Int64 = 0
        var totalBytes: Int64 = 0

        if let urls = try? fileManager.contentsOfDirectory(
            at: entriesDir,
            includingPropertiesForKeys: [.fileSizeKey]
        ) {
            for url in urls where url.pathExtension == "npf" {
                entryCount += 1
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                totalBytes += Int64(size)
            }
        }

        let activeBackoffs = readBackoffMap().values.filter { nowMs < $0.backoffUntilMs }.count
        let lastTimestamp = readRecentLogs(limit: 1).first?.timestampMs

        return PrefetchStats(
            entryCount: entryCount,
            totalCacheBytes: totalBytes,
            backoffHostCount: Int64(activeBackoffs),
            lastPrefetchTimestampMs: lastTimestamp
        )
    }

    public static func currentEpochMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    // MARK: - Internal Atomic Helpers

    private func persistEncodedEntry(
        cacheKey: String,
        endpointId: String,
        encodedNpf: Data,
        maxCacheSizeMb: Int,
        nowMs: Int64
    ) throws {
        // 1. Tag first so O(k) invalidation never misses a committed entry.
        try writeTagMarker(endpointId: endpointId, cacheKey: cacheKey)
        // 2. Write temp file, fsync, close, and POSIX atomic rename().
        try writeAtomicFile(data: encodedNpf, to: entryUrl(for: cacheKey))
        // 3. Write-time bounded FIFO eviction.
        runWriteTimeEviction(maxCacheSizeMb: maxCacheSizeMb, nowMs: nowMs)
    }

    private func writeTagMarker(endpointId: String, cacheKey: String) throws {
        let dir = tagDirUrl(for: endpointId)
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            applyStorageAttributes(to: dir)
        }
        let tagUrl = dir.appendingPathComponent(cacheKey)
        if !fileManager.fileExists(atPath: tagUrl.path) {
            try writeAtomicFile(data: Data(), to: tagUrl)
        }
    }

    /// Writes `data` to `<dest>.tmp.<pid>.<tid>`, calls `fsync`, closes FD, and
    /// performs POSIX `rename()` to `<dest>`.
    public func writeAtomicFile(data: Data, to destination: URL) throws {
        let parent = destination.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: parent.path) {
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            applyStorageAttributes(to: parent)
        }

        let pid = getpid()
        var tid: UInt64 = 0
        pthread_threadid_np(nil, &tid)
        let tmpUrl = parent.appendingPathComponent("\(destination.lastPathComponent).tmp.\(pid).\(tid)")

        let fd = open(tmpUrl.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw DiskStoreError.ioFailure("open(\(tmpUrl.lastPathComponent)) failed with errno \(errno)")
        }

        var writeError: Error? = nil
        data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, basePtr.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = DiskStoreError.ioFailure("write() failed with errno \(errno)")
                    break
                }
                offset += written
                remaining -= written
            }
        }

        if writeError == nil {
            if fsync(fd) != 0 {
                writeError = DiskStoreError.ioFailure("fsync() failed with errno \(errno)")
            }
        }
        close(fd)

        if let writeError {
            unlink(tmpUrl.path)
            throw writeError
        }

        applyStorageAttributes(to: tmpUrl)

        if rename(tmpUrl.path, destination.path) != 0 {
            let err = errno
            unlink(tmpUrl.path)
            throw DiskStoreError.ioFailure("rename() failed with errno \(err)")
        }
    }

    private func pruneLogsIfNeeded() {
        guard let urls = try? fileManager.contentsOfDirectory(at: logsDir, includingPropertiesForKeys: nil) else {
            return
        }
        let jsonUrls = urls
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if jsonUrls.count > Self.maxLogFiles {
            let excess = jsonUrls.count - Self.maxLogFiles
            for url in jsonUrls.prefix(excess) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    private func applyStorageAttributes(to url: URL) {
        var mutableUrl = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableUrl.setResourceValues(values)
        #if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    private func sanitizePathComponent(_ value: String) -> String {
        value.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
    }
}
