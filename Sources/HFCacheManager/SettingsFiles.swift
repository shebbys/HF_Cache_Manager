import Foundation

struct CachePreferences: Codable, Equatable {
    let caches: [Cache]
    let python: String
    let llama: String
    let sharing: Bool
    let verification: [UUID: [String: String]]?
    let publisherChecksums: [UUID: [String: String]]?
    let trustedPeers: [String: String]?

    init(_ settings: Settings) {
        caches = settings.caches
        python = settings.python
        llama = settings.llama
        sharing = settings.sharing
        verification = settings.verification
        publisherChecksums = settings.publisherChecksums
        trustedPeers = settings.trustedPeers
    }

    var settings: Settings {
        Settings(caches: caches, python: python, llama: llama, sharing: sharing, verification: verification, publisherChecksums: publisherChecksums, trustedPeers: trustedPeers)
    }
}

struct SettingsFiles {
    enum Restoration {
        case saved(Settings)
        case recovered(Settings)
        case firstLaunch
    }

    let state: URL
    let backup: URL

    init(applicationSupport: URL) {
        let directory = applicationSupport.appendingPathComponent("HF Cache Manager", isDirectory: true)
        state = directory.appendingPathComponent("state.json")
        let backupDirectory = applicationSupport.appendingPathComponent("HF Cache Manager Backups", isDirectory: true)
        backup = backupDirectory.appendingPathComponent("settings.json")
    }

    func restore() throws -> Restoration {
        if let data = try readIfPresent(state) {
            do {
                return .saved(try JSONDecoder().decode(Settings.self, from: data))
            } catch let error as DecodingError {
                let readablePreferences = try? JSONDecoder().decode(CachePreferences.self, from: data)
                guard let preferences = try readablePreferences ?? readBackup() else { throw error }

                // Keep the original queue file available for recovery.
                let original = state.deletingLastPathComponent()
                    .appendingPathComponent("unreadable-state-\(UUID().uuidString).json")
                try data.write(to: original, options: [.withoutOverwriting])
                return .recovered(preferences.settings)
            }
        }

        if let preferences = try readBackup() {
            return .recovered(preferences.settings)
        }
        return .firstLaunch
    }

    func writeState(_ settings: Settings) throws {
        try write(settings, to: state)
    }

    func writeBackup(_ preferences: CachePreferences) throws {
        try write(preferences, to: backup)
    }

    private func write(_ value: some Encodable, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private func readBackup() throws -> CachePreferences? {
        guard let data = try readIfPresent(backup) else { return nil }
        return try JSONDecoder().decode(CachePreferences.self, from: data)
    }

    private func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }
}
