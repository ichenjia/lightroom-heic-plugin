// Disk cache for analysis metrics, keyed by source fingerprints + algorithm version.
// Scoring settings are deliberately NOT part of the key: metrics are settings-
// independent and re-scoring is instant.

import CryptoKit
import Foundation

public struct AnalysisCache {
    public let directory: URL
    public let maxBytes: Int

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.softmaxdata.heiclive/analysis", isDirectory: true)
    }

    public init(directory: URL = AnalysisCache.defaultDirectory, maxBytes: Int = 512 * 1024 * 1024) {
        self.directory = directory
        self.maxBytes = maxBytes
    }

    /// Path + size + modification date + inode + hash of the first and last 64 KB.
    public static func fingerprint(_ url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, let mtime = attrs[.modificationDate] as? Date else { return nil }
        let inode = (attrs[.systemFileNumber] as? Int) ?? 0
        var hasher = SHA256()
        hasher.update(data: Data("\(url.standardizedFileURL.path)|\(size)|\(mtime.timeIntervalSince1970)|\(inode)".utf8))
        if let h = try? FileHandle(forReadingFrom: url) {
            defer { try? h.close() }
            if let head = try? h.read(upToCount: 65536) { hasher.update(data: head) }
            if size > 65536, (try? h.seek(toOffset: UInt64(size - 65536))) != nil, let tail = try? h.read(upToCount: 65536) {
                hasher.update(data: tail)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func key(video: URL, still: URL?) -> String? {
        guard let v = AnalysisCache.fingerprint(video) else { return nil }
        let s = still.flatMap(AnalysisCache.fingerprint) ?? "-"
        let digest = SHA256.hash(data: Data("\(v)|\(s)|\(analysisAlgorithmVersion)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func file(_ key: String) -> URL { directory.appendingPathComponent("\(key).json") }

    public func load(video: URL, still: URL?) -> AnalysisMetrics? {
        guard let k = key(video: video, still: still), let data = try? Data(contentsOf: file(k)),
              let m = try? JSONDecoder().decode(AnalysisMetrics.self, from: data),
              m.algorithmVersion == analysisAlgorithmVersion else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file(k).path) // LRU touch
        return m
    }

    public func store(_ m: AnalysisMetrics, video: URL, still: URL?) {
        guard let k = key(video: video, still: still), let data = try? JSONEncoder().encode(m) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? writeAtomically(to: file(k)) { tmp in try data.write(to: tmp) }
        prune()
    }

    /// Evicts least-recently-used entries until the cache fits in maxBytes.
    @discardableResult
    public func prune() -> (files: Int, bytes: Int) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else {
            return (0, 0)
        }
        var entries = items.compactMap { u -> (URL, Int, Date)? in
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { return nil }
            return (u, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        entries.sort { $0.2 < $1.2 }
        for e in entries where total > maxBytes {
            try? FileManager.default.removeItem(at: e.0)
            total -= e.1
        }
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) ?? 0
        return (remaining, total)
    }
}
