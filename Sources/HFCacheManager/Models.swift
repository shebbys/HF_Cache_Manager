import Foundation
import CryptoKit

struct Cache: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var home: String
    var hub: String
    var root: URL { URL(fileURLWithPath: hub, isDirectory: true) }

    var freeBytes: Int64? {
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: hub),
              let bytes = (attributes[.systemFreeSize] as? NSNumber)?.int64Value, bytes >= 0 else { return nil }
        return bytes
    }

    var available: Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: hub, isDirectory: &directory) && directory.boolValue
    }
}

struct Entry: Identifiable, Equatable {
    let key: String
    var id: String { key }
    var title: String {
        if key.hasPrefix("models--") {
            let name = String(key.dropFirst(8))
            return name.replacingOccurrences(of: "--", with: "/", range: name.range(of: "--"))
        }
        return key.split(separator: "--", maxSplits: 2).last.map(String.init) ?? key
    }

    var hfDeletionTarget: String? {
        guard key.hasPrefix("models--") else { return nil }
        let repo = title
        guard !repo.contains(".."), !repo.contains("--"),
              repo.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)?$"#,
                         options: .regularExpression) != nil else { return nil }
        return "model/" + repo
    }

    static func valid(_ key: String) -> Bool {
        key.range(of: #"^(models|file)--[A-Za-z0-9_.-][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
    }

    static func displayOrder(_ first: Entry, _ second: Entry) -> Bool {
        let order = first.title.localizedStandardCompare(second.title)
        return order == .orderedSame ? first.key < second.key : order == .orderedAscending
    }

    static func list(in cache: Cache) -> [Entry] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: cache.root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles
        )) ?? []
        return urls.compactMap { url in
            guard valid(url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { return nil }
            let key = url.lastPathComponent
            let entry = Entry(key: key)
            return (try? VerificationTarget.cachedTarget(for: entry, in: cache)) == nil ? nil : entry
        }.sorted(by: displayOrder)
    }
}

enum DownloadSource: Equatable {
    case repo(String)
    case hubFile(repo: String, revision: String, file: String)
    case direct(URL, String)

    init(_ input: String) throws {
        let repoPattern = #"^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*$"#
        if input.range(of: repoPattern, options: .regularExpression) != nil, !input.contains("--"), !input.contains("..") {
            self = .repo(input)
            return
        }
        guard let url = URL(string: input), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil,
              ["gguf", "mlx", "safetensors", "npz"].contains(url.pathExtension.lowercased()),
              url.lastPathComponent.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
        else { throw AppError("Enter owner/model or an HTTPS link to a GGUF or MLX weights file.") }
        let parts = url.path.split(separator: "/").map(String.init)
        if url.host == "huggingface.co", parts.count >= 5, ["resolve", "blob"].contains(parts[2]), (url.query == nil || url.query == "download=true") {
            let repo = parts.prefix(2).joined(separator: "/")
            guard repo.range(of: repoPattern, options: .regularExpression) != nil,
                  !repo.contains("--"), !repo.contains(".."),
                  !parts.dropFirst(3).contains(where: { $0 == "." || $0 == ".." }) else {
                throw AppError("Invalid Hugging Face file link.")
            }
            self = .hubFile(repo: repo, revision: parts[3], file: parts.dropFirst(4).joined(separator: "/"))
        } else {
            self = .direct(url, url.lastPathComponent)
        }
    }

    var operationLabel: String {
        if case .direct = self { return "Download" }
        return "HF Download"
    }

    var key: String {
        switch self {
        case .repo(let repo):
            return "models--" + repo.replacingOccurrences(of: "/", with: "--")
        case .hubFile(let repo, let revision, let file):
            return Self.fileKey(identity: "\(repo)/resolve/\(revision)/\(file)", name: (file as NSString).lastPathComponent)
        case .direct(let url, let name):
            return Self.fileKey(identity: url.absoluteString, name: name)
        }
    }

    private static func fileKey(identity: String, name: String) -> String {
        let hash = SHA256.hash(data: Data(identity.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "file--\(hash)--\(name)"
    }
}

enum JobStatus: String, Codable {
    case queued, downloading, paused, finished, failed, cancelled

    var isPending: Bool { self == .queued || self == .downloading || self == .paused }
}

struct RepositoryRepair: Codable, Equatable {
    let revision: String
    let missingFile: String
}

struct Job: Codable, Identifiable {
    var id = UUID()
    var input: String
    var cache: UUID
    var replaces: String?
    var status = JobStatus.queued
    var detail = ""
    var repair: RepositoryRepair?
}

struct SharedDownload: Codable, Identifiable, Equatable {
    let id: UUID
    let title: String
    let cacheName: String
    let status: JobStatus
    let percent: Int?
    let detail: String?
    var operation: String?
}

struct CopyActivity: Identifiable {
    enum Phase: String {
        case awaitingApproval = "Awaiting approval"
        case preparing = "Preparing"
        case copying = "Copying"
        case sending = "Sending"
        case receiving = "Receiving"
        case installing = "Installing"
        case removingSource = "Removing source"
        case finished = "Finished"
        case failed = "Failed"

        var isActive: Bool { self != .finished && self != .failed }
    }

    var id = UUID()
    let title: String
    let route: String
    let move: Bool
    var phase: Phase
    var percent: Int?
    var detail: String?
}

struct Settings: Codable {
    var caches: [Cache]
    var jobs: [Job] = []
    var python = "python3"
    var llama = "llama-cli"
    var sharing = false
    var verification: [UUID: [String: String]]?
    var publisherChecksums: [UUID: [String: String]]?
    var trustedPeers: [String: String]?
    var repairs: [UUID: [String: RepositoryRepair]]?
}

struct AppError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
