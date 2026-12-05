import CryptoKit
import Foundation

struct CachedModelFile {
    let name: String
    let url: URL
}

struct VerificationTarget {
    private struct Tree: Decodable {
        let format_version: Int
        let files: [String: Blob]
    }

    private struct Blob: Decodable {
        let blob_id: String
        let lfs_sha256: String?
        let xet_hash: String?
    }

    let url: URL

    static let checksumVersion = "checksum-v2:"
    var revision: String? { url.hasDirectoryPath ? url.lastPathComponent : nil }

    static func publisherSHA256(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        } ? value : nil
    }

    static func candidates(for entry: Entry, in cache: Cache) -> [Self] {
        let root = cache.root.resolvingSymlinksInPath().appendingPathComponent(entry.key, isDirectory: true)
        let fm = FileManager.default
        if entry.key.hasPrefix("models--") {
            let snapshots = root.appendingPathComponent("snapshots", isDirectory: true)
            let snapshotNames = (try? fm.contentsOfDirectory(atPath: snapshots.path)) ?? []
            let manifests = (try? fm.contentsOfDirectory(atPath: root.appendingPathComponent("trees").path)) ?? []
            let treeNames = manifests.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
            let revisions = Set(snapshotNames).union(treeNames)
            let main = (try? String(contentsOf: root.appendingPathComponent("refs/main"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return revisions.filter { revision in
                guard Self.isRevision(revision) else { return false }
                let url = snapshots.appendingPathComponent(revision, isDirectory: true)
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { return false }
                return values?.isDirectory == true || treeNames.contains(revision)
            }.sorted { lhs, rhs in
                if (lhs == main) != (rhs == main) { return lhs == main }
                return lhs < rhs
            }.map { Self(url: snapshots.appendingPathComponent($0, isDirectory: true)) }
        }

        let files = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                 options: .skipsHiddenFiles)) ?? []
        guard files.count == 1, let file = files.first,
              ["gguf", "mlx", "safetensors", "npz"].contains(file.pathExtension.lowercased()),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return [] }
        return [Self(url: file)]
    }

    func cachedModelFiles() throws -> [CachedModelFile] {
        guard let revision else { return [CachedModelFile(name: url.lastPathComponent, url: url)] }

        let fm = FileManager.default
        var weights: [String: URL] = [:]
        if let paths = fm.enumerator(atPath: url.path) {
            for case let path as String in paths where Self.isModelArtifact(path) {
                let file = url.appendingPathComponent(path)
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values.isRegularFile == true || values.isSymbolicLink == true { weights[path] = file }
            }
        }

        let repo = url.deletingLastPathComponent().deletingLastPathComponent()
        let treeURL = repo.appendingPathComponent("trees/\(revision).json")
        if let data = try? Data(contentsOf: treeURL),
           let tree = try? JSONDecoder().decode(Tree.self, from: data), tree.format_version == 1 {
            let shared = repo.deletingLastPathComponent().appendingPathComponent("blobs")
            let snapshotGroups = Set(weights.keys.compactMap(Self.shard).map(\.group))
            let hasSnapshotWeights = weights.keys.contains(where: Self.isPrimaryWeight)
            var recovered: [String: URL] = [:]
            for (name, metadata) in tree.files where weights[name] == nil && Self.isModelArtifact(name) {
                if hasSnapshotWeights {
                    guard let shard = Self.shard(name), snapshotGroups.contains(shard.group) else { continue }
                }
                if let file = Self.cachedBlob(metadata, in: repo, shared: shared) { recovered[name] = file }
            }
            if !hasSnapshotWeights {
                // Shared blobs alone are evidence of a cached variant only when all its shards are present.
                var parts: [Shard.Group: Set<Int>] = [:]
                for name in recovered.keys {
                    if let shard = Self.shard(name) {
                        parts[shard.group, default: []].insert(shard.part)
                    }
                }
                recovered = recovered.filter { name, _ in
                    guard let shard = Self.shard(name) else { return true }
                    return parts[shard.group]?.count == shard.group.total
                }
            }
            weights.merge(recovered) { existing, _ in existing }
        }

        guard weights.keys.contains(where: Self.isPrimaryWeight) else { return [] }
        return weights.keys.sorted().compactMap { name in weights[name].map { CachedModelFile(name: name, url: $0) } }
    }

    private struct Shard {
        struct Group: Hashable {
            let prefix: String
            let suffix: String
            let total: Int
        }

        let group: Group
        let part: Int
    }

    private static let shardPattern = try! NSRegularExpression(pattern: #"^(.+)-([0-9]+)-of-([0-9]+)(\.[^./]+)$"#)

    private static func shard(_ name: String) -> Shard? {
        let range = NSRange(name.startIndex..., in: name)
        guard let match = shardPattern.firstMatch(in: name, range: range) else { return nil }
        let fields = (1...4).compactMap { Range(match.range(at: $0), in: name).map { String(name[$0]) } }
        guard fields.count == 4, let part = Int(fields[1]), let total = Int(fields[2]),
              total > 0, part > 0, part <= total else { return nil }
        return Shard(group: Shard.Group(prefix: fields[0], suffix: fields[3], total: total), part: part)
    }

    private static func isPrimaryWeight(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        return !name.hasPrefix("mmproj") && !name.hasSuffix(".onnx_data") && !name.hasSuffix(".onnx.data")
    }

    private static func cachedBlob(_ metadata: Blob, in repo: URL, shared: URL) -> URL? {
        var candidates: [URL] = []
        let digest = metadata.lfs_sha256 ?? metadata.blob_id
        if digest.range(of: #"^(?:[a-f0-9]{40}|[a-f0-9]{64})$"#, options: .regularExpression) != nil {
            candidates.append(repo.appendingPathComponent("blobs/\(digest)"))
        }
        if let xet = metadata.xet_hash, publisherSHA256(xet) == xet {
            candidates.append(shared.appendingPathComponent("\(xet.prefix(2))/\(xet)"))
        }
        let repoPath = repo.appendingPathComponent("blobs").resolvingSymlinksInPath().path + "/"
        let sharedPath = shared.resolvingSymlinksInPath().path + "/"
        return candidates.first { candidate in
            let resolved = candidate.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(repoPath) || resolved.path.hasPrefix(sharedPath) else { return false }
            return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    static func isRevision(_ revision: String) -> Bool {
        revision.utf8.count == 40 && revision.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func missingFile(from error: Error) -> String? {
        for line in error.localizedDescription.split(whereSeparator: \.isNewline) {
            // The snapshot helper reports "Missing file:"; the fingerprint check includes "model".
            for prefix in ["Missing file: ", "Missing model file: "] where line.hasPrefix(prefix) {
                let path = String(line.dropFirst(prefix.count))
                if isModelArtifact(path) { return path }
            }
        }
        return nil
    }

    static func isModelArtifact(_ path: String) -> Bool {
        guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
        let parts = path.lowercased().split(separator: "/")
        let excluded = [".eval_results", ".github", "docs", "eval_results", "examples", "tests"]
        if parts.dropLast().contains(where: { excluded.contains(String($0)) }) { return false }
        guard let name = parts.last else { return false }
        if name.hasSuffix(".onnx_data") || name.hasSuffix(".onnx.data") { return true }
        let file = String(name) as NSString
        if file.pathExtension == "bin" {
            let stem = file.deletingPathExtension
            return stem.contains("model") || stem.contains("weight") || stem.hasPrefix("ggml")
        }
        return ["gguf", "ggml", "safetensors", "nemo", "onnx", "mlx", "npz",
                "pt", "pth", "ckpt", "h5", "msgpack", "tflite", "mlmodel"].contains(file.pathExtension)
    }

    static func cachedTarget(for entry: Entry, in cache: Cache) throws -> (target: Self, files: [CachedModelFile]) {
        let revisions = candidates(for: entry, in: cache)
        guard !revisions.isEmpty else {
            throw AppError("No cached revision or standalone weights file was found.")
        }
        for target in revisions {
            let files = try target.cachedModelFiles()
            // Some downloaders cache metadata for main and store the weights under another commit.
            if !files.isEmpty { return (target, files) }
        }
        throw AppError("Only repository metadata is cached. Download the model weights before verifying.")
    }

    static func fingerprint(_ entry: Entry, in cache: Cache) throws -> String {
        let (target, files) = try cachedTarget(for: entry, in: cache)
        return try target.fingerprint(files: files)
    }

    func fingerprint(files: [CachedModelFile]) throws -> String {
        let fm = FileManager.default
        var keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                         .contentModificationDateKey, .creationDateKey]
        if #available(macOS 13.3, *) { keys.insert(.fileIdentifierKey) }
        var records: [String] = [revision ?? ""]
        for artifact in files {
            let file = artifact.url
            let path = artifact.name
            let resolved = file.resolvingSymlinksInPath()
            let original: URLResourceValues
            let values: URLResourceValues
            do {
                original = try file.resourceValues(forKeys: keys)
                values = try resolved.resourceValues(forKeys: keys)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw AppError("Missing model file: \(path)")
            }
            guard values.isRegularFile == true else { throw AppError("Missing model file: \(path)") }
            let link = original.isSymbolicLink == true ? try fm.destinationOfSymbolicLink(atPath: file.path) : ""
            let fileIdentifier: UInt64
            if #available(macOS 13.3, *) {
                fileIdentifier = values.fileIdentifier ?? 0
            } else {
                let attributes = try fm.attributesOfItem(atPath: resolved.path)
                fileIdentifier = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            }
            let metadata = [link, String(values.fileSize ?? 0), String(fileIdentifier),
                            String(values.contentModificationDate?.timeIntervalSince1970 ?? 0),
                            String(values.creationDate?.timeIntervalSince1970 ?? 0)]
            records.append(([path] + metadata).joined(separator: "\u{0}"))
        }
        let digest = SHA256.hash(data: Data(records.joined(separator: "\u{1}").utf8))
        return Self.checksumVersion + digest.description
    }
}
