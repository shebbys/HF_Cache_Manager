import AppKit
import Foundation

@MainActor
final class Store: ObservableObject {
    @Published private(set) var settings: Settings
    @Published var message = ""
    @Published private(set) var busy = false
    @Published private(set) var modelIndex = ModelIndex()
    private(set) var localEntries: [UUID: [Entry]] = [:]
    @Published private(set) var canWrite = true
    @Published private(set) var downloadPercent: Int?
    @Published private(set) var copyActivities: [CopyActivity] = []
    @Published private(set) var modelSizes: [UUID: [String: Int64]] = [:]
    @Published private(set) var verifiedEntries: [UUID: Set<String>] = [:]
    @Published private var activeVerification: (cache: UUID, entry: String)?

    let peers = Peers()
    private let files: SettingsFiles
    private var lastBackup: CachePreferences?
    var settingsBackup: URL { files.backup }
    private var process: Process?
    private var active: UUID?
    private var interrupted: JobStatus?
    private var refreshTimer: Timer?
    private var measuringModelSizes = false

    init() {
        let fm = FileManager.default
        let applicationSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        files = SettingsFiles(applicationSupport: applicationSupport)
        let env = ProcessInfo.processInfo.environment
        let home = env["HF_HOME"] ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface").path
        let hub = env["HF_HUB_CACHE"] ?? URL(fileURLWithPath: home).appendingPathComponent("hub").path
        settings = Settings(caches: [Cache(name: "Default", home: home, hub: hub)])
        do {
            switch try files.restore() {
            case .saved(var restored):
                settings = restored
                for index in restored.jobs.indices where restored.jobs[index].status == .downloading {
                    restored.jobs[index].status = .queued
                }
                _ = commit(restored)
            case .recovered(let restored):
                settings = restored
                message = "Restored cache settings from backup. The download queue was unavailable."
                _ = commit(restored)
            case .firstLaunch:
                try fm.createDirectory(atPath: hub, withIntermediateDirectories: true)
                _ = commit(settings)
            }
        } catch {
            canWrite = false
            message = "Could not restore state: \(error.localizedDescription)"
        }
        peers.store = self
        peers.setEnabled(settings.sharing && canWrite)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    var status: String {
        if let active, let job = settings.jobs.first(where: { $0.id == active }) {
            return "Downloading \(job.input)"
        }
        if busy { return "Working…" }
        let remaining = settings.jobs.filter { $0.status == .queued || $0.status == .paused }.count
        return remaining == 0 ? "Idle" : "\(remaining) waiting"
    }

    var sharedDownloads: [SharedDownload] {
        let running = settings.jobs.filter { $0.status == .downloading }
        let waiting = settings.jobs.filter { [.queued, .paused].contains($0.status) }
        let finished = settings.jobs.filter { !$0.status.isPending }.suffix(40)
        return (running + waiting + finished).prefix(150).map { job in
            let source = try? DownloadSource(job.input)
            let title: String
            switch source {
            case .repo(let repo): title = repo
            case .hubFile(let repo, _, let file): title = "\(repo)/\(file)"
            case .direct(_, let file): title = file
            case nil: title = "Download"
            }
            let cache = settings.caches.first { $0.id == job.cache }
            return SharedDownload(id: job.id, title: String(title.prefix(512)), cacheName: cache?.name ?? "Cache",
                                  status: job.status, percent: progress(for: job),
                                  detail: job.status == .failed && !job.detail.isEmpty ? Self.peerErrorDetail(job.detail) : nil,
                                  operation: source?.operationLabel)
        }
    }

    func progress(for job: Job) -> Int? {
        if active == job.id, job.status == .downloading { return downloadPercent }
        return job.status == .finished ? 100 : nil
    }

    func report(_ error: Error) { message = error.localizedDescription }

    @discardableResult
    private func commit(_ next: Settings) -> Bool {
        guard canWrite else { return false }
        do {
            try files.writeState(next)
            settings = next
        } catch {
            report(error)
            return false
        }

        let preferences = CachePreferences(next)
        if preferences != lastBackup || !FileManager.default.fileExists(atPath: files.backup.path) {
            do {
                try files.writeBackup(preferences)
                lastBackup = preferences
            } catch {
                message = "Settings were saved, but the backup could not be updated: \(error.localizedDescription)"
            }
        }

        return true
    }

    func refresh() {
        refreshModelSizes()
        var verified: [UUID: Set<String>] = [:]
        var entries: [UUID: [Entry]] = [:]
        for cache in settings.caches where cache.available {
            entries[cache.id] = Entry.list(in: cache)
            for (key, fingerprint) in settings.verification?[cache.id] ?? [:] where Entry.valid(key) && fingerprint.hasPrefix(VerificationTarget.checksumVersion) {
                if (try? VerificationTarget.fingerprint(Entry(key: key), in: cache)) == fingerprint {
                    verified[cache.id, default: []].insert(key)
                }
            }
        }
        if verifiedEntries != verified { verifiedEntries = verified }
        localEntries = entries
        refreshModelIndex()
        peers.reconnectKnownPeers()
        peers.publish()
        startNext()
    }

    func refreshModelIndex() {
        let local = settings.caches.filter { localEntries[$0.id] != nil }.map(ModelCache.local)
        let remote = peers.inventories
            .sorted { $0.key.displayName.localizedStandardCompare($1.key.displayName) == .orderedAscending }
            .flatMap { peer, caches in caches.map { ModelCache.remote(peer, $0) } }
        let index = ModelIndex(caches: local + remote, localEntries: localEntries)
        if modelIndex != index { modelIndex = index }
    }

    private func refreshModelSizes() {
        guard !measuringModelSizes else { return }
        measuringModelSizes = true
        let caches = settings.caches
        Task { [weak self] in
            let sizes = await Task.detached(priority: .utility) { ModelSize.inventory(for: caches) }.value
            guard let self else { return }
            measuringModelSizes = false
            if sizes != modelSizes {
                modelSizes = sizes
                peers.publish()
            }
        }
    }

    func addCache(name: String, home: String, hub: String) throws -> UUID {
        guard canWrite, home.hasPrefix("/"), hub.hasPrefix("/") else {
            throw AppError("Choose absolute folders for HF_HOME and the hub cache.")
        }
        let homeURL = URL(fileURLWithPath: home).standardizedFileURL.resolvingSymlinksInPath()
        let hubURL = URL(fileURLWithPath: hub).standardizedFileURL.resolvingSymlinksInPath()
        guard !settings.caches.contains(where: {
            let existing = $0.root.resolvingSymlinksInPath().path
            return existing == hubURL.path || existing.hasPrefix(hubURL.path + "/") || hubURL.path.hasPrefix(existing + "/")
        }) else {
            throw AppError("This folder overlaps a registered hub cache.")
        }
        guard FileManager.default.fileExists(atPath: homeURL.path) else {
            throw AppError("Choose an existing HF_HOME folder on a mounted drive.")
        }
        try FileManager.default.createDirectory(at: hubURL, withIntermediateDirectories: true)
        var next = settings
        let cache = Cache(name: name.isEmpty ? homeURL.lastPathComponent : name, home: homeURL.path, hub: hubURL.path)
        next.caches.append(cache)
        guard commit(next) else { throw AppError("Could not save the cache.") }
        refresh()
        return cache.id
    }

    func saveTools(python: String) {
        var next = settings
        next.python = python
        commit(next)
    }

    func setSharing(_ sharing: Bool) {
        guard settings.sharing != sharing else { return }
        var next = settings
        next.sharing = sharing
        if commit(next) { peers.setEnabled(sharing) }
    }

    func rememberPeer(_ fingerprint: String, name: String) {
        guard settings.trustedPeers?[fingerprint] != name else { return }
        var next = settings
        var trusted = next.trustedPeers ?? [:]
        trusted[fingerprint] = name
        next.trustedPeers = trusted
        commit(next)
    }

    @discardableResult
    func upgradeAll(in cache: Cache) throws -> Int {
        guard cache.available else { throw AppError("The cache is unavailable.") }
        let pending = Set(settings.jobs.filter {
            $0.cache == cache.id && [.queued, .downloading, .paused].contains($0.status)
        }.map(\.input))
        let entries = Entry.list(in: cache)
        let jobs = entries.compactMap { entry -> Job? in
            guard entry.key.hasPrefix("models--"), !pending.contains(entry.title),
                  case .repo = try? DownloadSource(entry.title) else { return nil }
            return Job(input: entry.title, cache: cache.id)
        }
        guard !jobs.isEmpty else {
            message = "No Hugging Face repositories to queue. File links and already queued repositories were skipped."
            return 0
        }
        var next = settings
        next.jobs.append(contentsOf: jobs)
        guard commit(next) else { throw AppError("Could not save the upgrades.") }
        message = "Queued updates for \(jobs.count) Hugging Face repositories."
        startNext()
        return jobs.count
    }

    func repairingEntries(in cache: UUID) -> Set<String> {
        Set(settings.jobs.compactMap { job in
            guard job.cache == cache, job.repair != nil, [.queued, .downloading, .paused].contains(job.status) else {
                return nil
            }
            return try? DownloadSource(job.input).key
        })
    }

    func enqueueRepair(_ entry: Entry, in cache: Cache, id: UUID = UUID()) throws {
        guard cache.available, let repair = settings.repairs?[cache.id]?[entry.key],
              let source = try? DownloadSource(entry.title), case .repo = source, source.key == entry.key else {
            throw AppError("There is no missing-file repair recorded for this repository in the selected cache.")
        }
        guard !repairingEntries(in: cache.id).contains(entry.key) else { return }
        if let failed = settings.jobs.last(where: {
            $0.cache == cache.id && $0.input == entry.title && $0.repair == repair && $0.status == .failed
        }) {
            guard update(failed.id, .queued, "") else { throw AppError("Could not requeue the repair.") }
            startNext()
        } else {
            try enqueue(entry.title, cache: cache.id, id: id, repair: repair)
        }
        message = "Repair queued for \(entry.title)."
    }

    func enqueue(_ input: String, cache: UUID?, replaces: String? = nil, id: UUID = UUID(),
                 repair: RepositoryRepair? = nil) throws {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = try DownloadSource(input)
        guard let cache, settings.caches.contains(where: { $0.id == cache }) else {
            throw AppError("Select a local destination cache.")
        }
        if replaces == source.key {
            throw AppError("An upgrade must target a different cache entry.")
        }
        if settings.jobs.contains(where: { $0.id == id }) { return }
        var next = settings
        next.jobs.append(Job(id: id, input: input, cache: cache, replaces: replaces, repair: repair))
        guard commit(next) else { throw AppError("Could not save the download.") }
        if repair != nil { peers.publish() }
        else { peers.publishDownloads() }
        startNext()
    }

    func change(_ id: UUID, to status: JobStatus) {
        guard let job = settings.jobs.first(where: { $0.id == id }) else { return }
        switch (job.status, status) {
        case (.queued, .paused), (.queued, .cancelled), (.downloading, .paused), (.downloading, .cancelled),
             (.paused, .queued), (.paused, .cancelled), (.failed, .queued), (.failed, .cancelled):
            break
        default:
            return
        }
        if job.status == .failed, status == .queued, let repair = job.repair,
           let key = try? DownloadSource(job.input).key {
            guard settings.repairs?[job.cache]?[key] == repair,
                  !repairingEntries(in: job.cache).contains(key) else {
                message = "This repair was already queued or the missing-file record has changed."
                return
            }
        }
        if active == id {
            guard status == .paused || status == .cancelled, interrupted == nil else { return }
            guard update(id, status, "") else { return }
            interrupted = status
            if let process, process.isRunning { process.terminate() }
        } else {
            guard update(id, status, "") else { return }
            if status == .cancelled { cleanPartial(job) }
            startNext()
        }
    }

    @discardableResult
    private func update(_ id: UUID, _ status: JobStatus, _ detail: String) -> Bool {
        var next = settings
        guard let index = next.jobs.firstIndex(where: { $0.id == id }) else { return false }
        next.jobs[index].status = status
        next.jobs[index].detail = detail
        let job = next.jobs[index]
        if status == .finished, let repair = job.repair, let key = try? DownloadSource(job.input).key,
           next.repairs?[job.cache]?[key] == repair {
            next.repairs?[job.cache]?.removeValue(forKey: key)
        }
        guard commit(next) else { return false }
        if job.repair != nil { peers.publish() }
        else { peers.publishDownloads() }
        return true
    }

    private func cleanPartial(_ job: Job) {
        guard let cache = settings.caches.first(where: { $0.id == job.cache }),
              let source = try? DownloadSource(job.input) else { return }
        let fm = FileManager.default
        switch source {
        case .repo: break
        case .hubFile:
            try? fm.removeItem(at: cache.root.appendingPathComponent(".\(source.key).partial"))
        case .direct:
            try? fm.removeItem(at: cache.root.appendingPathComponent(".\(source.key).partial"))
            try? fm.removeItem(at: cache.root.appendingPathComponent(".\(source.key).etag"))
        }
    }

    private func startNext() {
        guard !busy, canWrite,
              let job = settings.jobs.first(where: { job in
                  job.status == .queued && settings.caches.contains { $0.id == job.cache && $0.available }
              }),
              let cache = settings.caches.first(where: { $0.id == job.cache }),
              update(job.id, .downloading, "") else { return }
        busy = true
        active = job.id
        downloadPercent = nil
        Task {
            do {
                let source = try DownloadSource(job.input)
                if interrupted == nil {
                    try await download(source, into: cache, repair: job.repair)
                }
                if interrupted == nil {
                    if let old = job.replaces, Entry.valid(old), old != source.key,
                       Entry.list(in: cache).contains(where: { $0.key == old }) {
                        try await removeCachedEntry(Entry(key: old), in: cache)
                    }
                    _ = update(job.id, .finished, "")
                }
            } catch {
                if interrupted == nil { _ = update(job.id, .failed, error.localizedDescription) }
            }
            if interrupted == .cancelled { cleanPartial(job) }
            interrupted = nil
            active = nil
            downloadPercent = nil
            busy = false
            refresh()
        }
    }

    private func download(_ source: DownloadSource, into cache: Cache, repair: RepositoryRepair?) async throws {
        let fm = FileManager.default
        let partial = cache.root.appendingPathComponent(".\(source.key).partial")
        let target = cache.root.appendingPathComponent(source.key)
        switch source {
        case .repo(let repo):
            var arguments = ["hf", hfExecutable, "download", "--cache-dir", cache.hub, "--max-workers", "1"]
            if let repair {
                guard VerificationTarget.isRevision(repair.revision), VerificationTarget.isModelArtifact(repair.missingFile) else {
                    throw AppError("The saved repair is invalid.")
                }
                arguments += ["--revision", repair.revision]
            }
            try await python(arguments + [repo], cache: cache, downloading: true)
            if let repair, interrupted == nil {
                let snapshot = target.appendingPathComponent("snapshots").appendingPathComponent(repair.revision)
                let file = snapshot.appendingPathComponent(repair.missingFile).resolvingSymlinksInPath()
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    throw AppError("The file is still missing after download: \(repair.missingFile)")
                }
            }
        case .hubFile(let repo, let revision, let path):
            let file = target.appendingPathComponent((path as NSString).lastPathComponent)
            guard !fm.fileExists(atPath: file.path) else { return }
            try await python(["hf", hfExecutable, "download", "--local-dir", partial.path, "--revision", revision,
                              "--", repo, path], cache: cache, downloading: true)
            guard interrupted == nil else { return }
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.moveItem(at: partial.appendingPathComponent(path), to: file)
            try? fm.removeItem(at: partial)
        case .direct(let url, let file):
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try await python(["direct", url.absoluteString, partial.path, target.appendingPathComponent(file).path,
                              cache.root.appendingPathComponent(".\(source.key).etag").path], cache: cache, downloading: true)
        }
    }

    var hfExecutable: String {
        let python = settings.python
        let sibling = URL(fileURLWithPath: python).deletingLastPathComponent().appendingPathComponent("hf")
        return python.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: sibling.path) ? sibling.path : "hf"
    }

    func removeCachedEntry(_ entry: Entry, in cache: Cache) async throws {
        let folder = cache.root.appendingPathComponent(entry.key)
        guard let target = entry.hfDeletionTarget else {
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
            return
        }
        try checkDeletionRevisions(in: cache, folder: folder)
        try await run(hfExecutable, ["cache", "rm", target, "--cache-dir", cache.hub, "--yes"], cache: cache)
        guard !FileManager.default.fileExists(atPath: folder.path) else {
            throw AppError("The Hugging Face CLI did not remove this repository from the selected cache.")
        }
    }

    func delete(_ entry: Entry, in cache: Cache, completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard canWrite, !busy, cache.available, entry.hfDeletionTarget != nil else {
            let error = AppError("The cache is busy, unavailable, or this entry is outside the Hugging Face cache format.")
            report(error)
            completion?(.failure(error))
            return
        }
        perform {
            do {
                let pending = self.settings.jobs.contains { job in
                    guard job.cache == cache.id, [.queued, .downloading, .paused].contains(job.status) else { return false }
                    return job.replaces == entry.key || (try? DownloadSource(job.input).key) == entry.key
                }
                guard !pending else {
                    throw AppError("Cancel the queued or paused download for this model before deleting it.")
                }
                let folder = cache.root.appendingPathComponent(entry.key)
                let fm = FileManager.default
                guard fm.fileExists(atPath: folder.path) else { throw AppError("This repository is no longer in the selected cache.") }
                try await self.removeCachedEntry(entry, in: cache)
                var next = self.settings
                let verified = next.verification?[cache.id]?.removeValue(forKey: entry.key)
                let repair = next.repairs?[cache.id]?.removeValue(forKey: entry.key)
                if verified != nil || repair != nil { _ = self.commit(next) }
                self.message = "Deleted \(entry.title) from \(cache.name)."
                completion?(.success(()))
            } catch {
                completion?(.failure(error))
                throw error
            }
        }
    }

    private func checkDeletionRevisions(in cache: Cache, folder: URL) throws {
        let fm = FileManager.default
        let snapshots = folder.appendingPathComponent("snapshots")
        let revisions = try fm.contentsOfDirectory(atPath: snapshots.path)
        let neighbors = try fm.contentsOfDirectory(at: cache.root, includingPropertiesForKeys: nil)
        for neighbor in neighbors where neighbor.lastPathComponent != folder.lastPathComponent {
            let key = neighbor.lastPathComponent
            guard ["models--", "datasets--", "spaces--"].contains(where: { key.hasPrefix($0) }) else { continue }
            let otherSnapshots = neighbor.appendingPathComponent("snapshots")
            // The HF CLI resolves revisions by hash and can select another repo with the same hash.
            if revisions.contains(where: { fm.fileExists(atPath: otherSnapshots.appendingPathComponent($0).path) }) {
                throw AppError("This cache contains another repository with the same revision hash. The Hugging Face CLI cannot safely isolate this deletion.")
            }
        }
    }

    func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, canWrite else { return }
        busy = true
        Task {
            do { try await operation() }
            catch { report(error) }
            busy = false
            refresh()
        }
    }

    func python(_ args: [String], cache: Cache? = nil, downloading: Bool = false) async throws {
        let bundled = Bundle.main.url(forResource: "cache_tools", withExtension: "py")
        guard let script = bundled ?? Bundle.module.url(forResource: "cache_tools", withExtension: "py") else {
            throw AppError("Python helper is missing.")
        }
        let lock = downloading ? files.state.deletingLastPathComponent().appendingPathComponent("download.lock").path : ""
        try await run(settings.python, [script.path, lock] + args, cache: cache, trackProgress: downloading)
    }

    private func run(_ tool: String, _ args: [String], cache: Cache? = nil, trackProgress: Bool = false) async throws {
        let task = Process()
        let fm = FileManager.default
        let log = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: log)
        defer { try? fm.removeItem(at: log) }
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        var env = ProcessInfo.processInfo.environment
        let userBin = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", userBin, env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        let accountShell = getpwuid(getuid())?.pointee.pw_shell.map { String(cString: $0) }
        let configuredShell = env["SHELL"] ?? accountShell ?? "/bin/zsh"
        let shell = configuredShell.hasPrefix("/") && fm.isExecutableFile(atPath: configuredShell) ? configuredShell : "/bin/zsh"
        let shellURL = URL(fileURLWithPath: shell)

        // Run startup files, then replace the shell so pause and cancel still signal the tool.
        // Keep command and cache arguments separate from the shell script.
        let shellArguments: [String]
        switch shellURL.lastPathComponent {
        case "fish":
            shellArguments = ["-ilc", "exec /usr/bin/env -- $argv"]
        case "csh", "tcsh":
            shellArguments = ["-ic", "if ( -r ~/.login ) source ~/.login\nexec /usr/bin/env -- $argv:q"]
        default:
            shellArguments = ["-ilc", #"exec /usr/bin/env -- "$@""#, "hf-cache-manager"]
        }

        // Apply the selected cache after the profile has loaded.
        var overrides: [String] = []
        if let cache {
            let xet = URL(fileURLWithPath: cache.home).appendingPathComponent("xet").path
            overrides += ["HF_HOME=\(cache.home)", "HF_HUB_CACHE=\(cache.hub)",
                          "HUGGINGFACE_HUB_CACHE=\(cache.hub)", "HF_XET_CACHE=\(xet)"]
        }
        if trackProgress { overrides.append("HF_HUB_DISABLE_PROGRESS_BARS=0") }
        task.executableURL = shellURL
        task.arguments = shellArguments + overrides + [tool] + args
        task.environment = env
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        process = task
        let progressTimer = trackProgress ? Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.readDownloadProgress(log, process: task) }
        } : nil
        defer {
            progressTimer?.invalidate()
            process = nil
        }
        let code: Int32 = try await withCheckedThrowingContinuation { continuation in
            task.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try task.run() }
            catch { continuation.resume(throwing: error) }
        }
        if code != 0 {
            let handle = try FileHandle(forReadingFrom: log)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            let limit: UInt64 = 32_768
            let truncated = end > limit
            try handle.seek(toOffset: truncated ? end - limit : 0)
            let output = String(decoding: try handle.read(upToCount: Int(limit)) ?? Data(), as: UTF8.self)
            let detail = Self.cleanToolOutput(output)
            let status = "Tool exited with status \(code)."
            let notice = truncated ? "\nEarlier output was truncated.\n" : ""
            throw AppError(detail.isEmpty ? status : "\(status)\n\(notice)\n\(detail)")
        }
    }

    private static let terminalEscapes = try! NSRegularExpression(pattern: #"\u001B\[[0-?]*[ -/]*[@-~]"#)
    private static let toolControls = try! NSRegularExpression(pattern: #"[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]"#)
    private static let peerErrorRedactions: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"\bhf_[A-Za-z0-9]{20,}\b"#), "[redacted token]"),
        (try! NSRegularExpression(pattern: #"(?i)(\bBearer\s+)[A-Za-z0-9._~+/=-]+"#), "$1[redacted]"),
        (try! NSRegularExpression(pattern: #"(?i)(https?://)[^\s/@?#\x22\x27]+@"#), "$1[redacted]@"),
        (try! NSRegularExpression(pattern: #"(?i)(https?://[^\s?#\x22\x27]+)[?#][^\s\x22\x27]+"#), "$1?[redacted]")
    ]

    private static func cleanToolOutput(_ output: String) -> String {
        let withoutEscapes = terminalEscapes.stringByReplacingMatches(in: output, range: NSRange(output.startIndex..., in: output), withTemplate: "")
        let lines = withoutEscapes.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return toolControls.stringByReplacingMatches(in: lines, range: NSRange(lines.startIndex..., in: lines), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func peerErrorDetail(_ detail: String) -> String {
        peerErrorRedactions.reduce(cleanToolOutput(detail)) { output, redaction in
            let (pattern, replacement) = redaction
            return pattern.stringByReplacingMatches(in: output, range: NSRange(output.startIndex..., in: output), withTemplate: replacement)
        }
    }

    private static let progressPattern = try! NSRegularExpression(pattern: #"(?:Fetching[^\r\n]*?:|Download in progress:|(?:Downloading|Reconstructing)[^\r\n]*?:|HF_CACHE_PROGRESS:)\s*([0-9]{1,3})\s*%"#)

    private func readDownloadProgress(_ log: URL, process task: Process) {
        guard process === task, interrupted == nil, let file = try? FileHandle(forReadingFrom: log) else { return }
        defer { try? file.close() }
        guard let end = try? file.seekToEnd() else { return }
        do {
            try file.seek(toOffset: end > 16_384 ? end - 16_384 : 0)
            let tail = String(decoding: try file.read(upToCount: 16_384) ?? Data(), as: UTF8.self)
            guard let match = Self.progressPattern.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
                  let range = Range(match.range(at: 1), in: tail), let percent = Int(tail[range]),
                  (0...100).contains(percent), percent != downloadPercent else { return }
            downloadPercent = percent
            peers.publishDownloads()
        } catch { return }
    }

    func recordCopy(_ activity: CopyActivity) {
        if copyActivities.count >= 30, let oldest = copyActivities.firstIndex(where: { !$0.phase.isActive }) {
            copyActivities.remove(at: oldest)
        }
        copyActivities.append(activity)
    }

    func updateCopy(_ id: UUID, to phase: CopyActivity.Phase, percent: Int? = nil, error: Error? = nil) {
        guard let index = copyActivities.firstIndex(where: { $0.id == id }), copyActivities[index].phase.isActive else { return }
        let current = copyActivities[index]
        if current.phase == phase {
            if let percent, let previous = current.percent, percent <= previous { return }
            guard current.percent != percent else { return }
        }
        var next = current
        next.phase = phase
        next.percent = percent
        next.detail = error?.localizedDescription
        copyActivities[index] = next
    }

    func copy(_ entry: Entry, from source: Cache, to destination: Cache, move: Bool) {
        guard !busy, canWrite else { return }
        let activity = CopyActivity(title: entry.title, route: "\(source.name) → \(destination.name)",
                                    move: move, phase: .preparing)
        recordCopy(activity)
        perform {
            do {
                let url = source.root.appendingPathComponent(entry.key)
                self.updateCopy(activity.id, to: .copying)
                try await Task.detached(priority: .utility) {
                    try Self.install(entry.key, into: destination) { temporary in
                        try CacheCopy.copy(url, to: temporary) { percent in
                            Task { @MainActor in
                                if self.copyActivities.first(where: { $0.id == activity.id })?.phase == .copying {
                                    self.updateCopy(activity.id, to: .copying, percent: percent)
                                }
                            }
                        }
                    }
                }.value
                if move {
                    self.updateCopy(activity.id, to: .removingSource)
                    try await self.removeCachedEntry(entry, in: source)
                }
                self.updateCopy(activity.id, to: .finished)
                self.message = move ? "Moved \(entry.title)." : "Copied \(entry.title)."
            } catch {
                self.updateCopy(activity.id, to: .failed, error: error)
                throw error
            }
        }
    }

    nonisolated static func install(_ key: String, into cache: Cache, populate: (URL) throws -> Void) throws {
        guard cache.available, Entry.valid(key) else { throw AppError("Destination cache is unavailable.") }
        let fm = FileManager.default
        let target = cache.root.appendingPathComponent(key)
        guard !fm.fileExists(atPath: target.path) else { throw AppError("An entry with this name already exists.") }
        let temporary = cache.root.appendingPathComponent(".transfer-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temporary) }
        try populate(temporary)
        try fm.moveItem(at: temporary, to: target)
    }

    private func publisherSHA256(for entry: Entry, in cache: Cache) -> String? {
        settings.publisherChecksums?[cache.id]?[entry.key]
    }

    private func hubSource(for entry: Entry) -> DownloadSource? {
        for job in settings.jobs.reversed() where job.status == .finished {
            if let source = try? DownloadSource(job.input), source.key == entry.key, case .hubFile = source {
                return source
            }
        }
        return nil
    }

    func verify(_ entry: Entry, in cache: Cache, expectedSHA256: String? = nil,
                completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard !busy, canWrite, cache.available else {
            completion?(.failure(AppError("The cache host is busy or the cache is unavailable.")))
            return
        }
        perform {
            do {
                self.message = "Verifying \(entry.title)…"
                try await self.checkAndRecord(entry, in: cache, expectedSHA256: expectedSHA256)
                self.message = "Checksums match for \(entry.title)."
                completion?(.success(()))
            } catch {
                completion?(.failure(error))
                throw error
            }
        }
    }

    func verifyAll(in cache: Cache, completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard !busy, canWrite, cache.available else {
            completion?(.failure(AppError("The cache host is busy or the cache is unavailable.")))
            return
        }
        let entries = Entry.list(in: cache).filter { !(verifiedEntries[cache.id]?.contains($0.key) ?? false) }
        guard !entries.isEmpty else {
            message = "No unverified models in \(cache.name)."
            completion?(.success(()))
            return
        }
        perform {
            var failures: [String] = []
            for (index, entry) in entries.enumerated() {
                self.message = "Verifying \(index + 1) of \(entries.count) · \(entry.title)"
                do {
                    try await self.checkAndRecord(entry, in: cache)
                } catch {
                    failures.append("\(entry.title): \(error.localizedDescription)")
                }
            }
            self.message = "Verified \(entries.count - failures.count) of \(entries.count) models in \(cache.name)."
            if let failure = failures.first { self.message += " First failure: \(failure)" }
            completion?(failures.isEmpty ? .success(()) : .failure(AppError(self.message)))
        }
    }

    func verifyingEntry(in cache: UUID) -> String? {
        activeVerification?.cache == cache ? activeVerification?.entry : nil
    }

    private func checkAndRecord(_ entry: Entry, in cache: Cache, expectedSHA256: String? = nil) async throws {
        activeVerification = (cache.id, entry.key)
        peers.publish()
        defer {
            activeVerification = nil
            peers.publish()
        }
        let (target, modelFiles) = try VerificationTarget.cachedTarget(for: entry, in: cache)
        do {
            try await verifyAndSave(entry, in: cache, target: target, modelFiles: modelFiles, expectedSHA256: expectedSHA256)
        } catch {
            if let revision = target.revision, let name = VerificationTarget.missingFile(from: error),
               let source = try? DownloadSource(entry.title), case .repo = source, source.key == entry.key {
                let repair = RepositoryRepair(revision: revision, missingFile: name)
                if settings.repairs?[cache.id]?[entry.key] != repair {
                    var next = settings
                    var repairs = next.repairs ?? [:]
                    repairs[cache.id, default: [:]][entry.key] = repair
                    next.repairs = repairs
                    _ = commit(next)
                }
            }
            throw error
        }
    }

    private func verifyAndSave(_ entry: Entry, in cache: Cache, target: VerificationTarget,
                               modelFiles: [CachedModelFile], expectedSHA256: String?) async throws {
        let fingerprint = try target.fingerprint(files: modelFiles)
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let manifest = stage.appendingPathComponent("manifest.json")
        let modelDir = stage.appendingPathComponent("model", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stage) }
        var confirmedSHA256: String?
        if let revision = target.revision {
            try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
            let paths = Dictionary(uniqueKeysWithValues: modelFiles.map { ($0.name, $0.url.path) })
            try JSONEncoder().encode(paths).write(to: manifest, options: .atomic)
            try await python(["stage-snapshot", entry.title, revision, target.url.path, manifest.path, modelDir.path], cache: cache)
            try await verifyWithHF(entry.title, revision: revision, modelDir: modelDir, cache: cache)
        } else if let expected = expectedSHA256 ?? publisherSHA256(for: entry, in: cache), !expected.isEmpty {
            guard let checksum = VerificationTarget.publisherSHA256(expected) else {
                throw AppError("Enter the publisher’s 64-character SHA-256 checksum.")
            }
            try await python(["verify-file", target.url.path, checksum], cache: cache)
            confirmedSHA256 = checksum
        } else if case .hubFile(let repo, let revision, let file) = hubSource(for: entry) {
            try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
            try await python(["stage-hub-file", file, target.url.path, modelDir.path], cache: cache)
            try await verifyWithHF(repo, revision: revision, modelDir: modelDir, cache: cache)
        } else {
            throw AppError("No publisher checksum is available. On the cache host, copy the publisher’s SHA-256, then Control-click the model and choose Verify Using Copied SHA-256.")
        }

        guard try VerificationTarget.fingerprint(entry, in: cache) == fingerprint else {
            throw AppError("The model files changed during verification.")
        }
        var next = settings
        var records = next.verification ?? [:]
        records[cache.id, default: [:]][entry.key] = fingerprint
        next.verification = records
        next.repairs?[cache.id]?.removeValue(forKey: entry.key)
        if let confirmedSHA256 {
            var digests = next.publisherChecksums ?? [:]
            digests[cache.id, default: [:]][entry.key] = confirmedSHA256
            next.publisherChecksums = digests
        }
        guard commit(next) else { throw AppError("Could not save the verification result.") }
        verifiedEntries[cache.id, default: []].insert(entry.key)
    }

    private func verifyWithHF(_ repo: String, revision: String, modelDir: URL, cache: Cache) async throws {
        try await run(hfExecutable, ["cache", "verify", repo, "--revision", revision,
                                     "--local-dir", modelDir.path, "--fail-on-extra-files"], cache: cache)
    }

}
