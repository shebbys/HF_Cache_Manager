import Darwin
import Foundation

enum ModelSize {
    private struct FileIdentity: Hashable {
        let volume: dev_t
        let inode: ino_t
    }

    static func inventory(for caches: [Cache]) -> [UUID: [String: Int64]] {
        var sizes: [UUID: [String: Int64]] = [:]
        for cache in caches where cache.available {
            for entry in Entry.list(in: cache) {
                if let bytes = cachedBytes(for: entry, in: cache) {
                    sizes[cache.id, default: [:]][entry.key] = bytes
                }
            }
        }
        return sizes
    }

    static func cachedBytes(for entry: Entry, in cache: Cache) -> Int64? {
        var seen: Set<FileIdentity> = []
        var bytes: Int64 = 0

        for target in VerificationTarget.candidates(for: entry, in: cache) {
            let files = (try? target.cachedModelFiles()) ?? []
            for file in files {
                var info = stat()
                guard stat(file.url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { continue }
                let id = FileIdentity(volume: info.st_dev, inode: info.st_ino)
                if seen.insert(id).inserted {
                    let result = bytes.addingReportingOverflow(info.st_size)
                    if result.overflow { return nil }
                    bytes = result.partialValue
                }
            }
        }
        return seen.isEmpty ? nil : bytes
    }

    static func label(_ bytes: Int64) -> String {
        let mb: Int64 = 1_000_000
        let gb: Int64 = 1_000_000_000
        let tb: Int64 = 1_000_000_000_000
        let unit: Int64
        let suffix: String
        switch bytes {
        case tb...: (unit, suffix) = (tb, "TB")
        case gb...: (unit, suffix) = (gb, "GB")
        default: (unit, suffix) = (mb, "MB")
        }
        if (1..<100_000).contains(bytes) {
            return "<\(0.1.formatted(.number)) MB"
        }
        let amount = Double(bytes) / Double(unit)
        return "\(amount.formatted(.number.precision(.fractionLength(0...1)))) \(suffix)"
    }
}
