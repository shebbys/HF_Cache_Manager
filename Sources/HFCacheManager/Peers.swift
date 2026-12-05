import AppKit
import Network

struct PeerCache: Codable, Identifiable, Hashable {
    let id: UUID
    let name: String
    let entries: [String]
    var hub: String?
    var verified: [String]?
    var freeBytes: Int64?
    var checksumVerification: Bool?
    var modelSizes: [String: Int64]?
    var cacheDeletion: Bool?
    var remoteDownloads: Bool?
    var verifying: String?
    var repairable: [String]?
    var repairing: [String]?
}

struct WireMessage: Codable {
    var caches: [PeerCache]?
    var ipv4: [String]?
    var receipt: UUID?
    var request: PullRequest?
    var modelRequest: ModelRequest?
    var modelResult: ModelResult?
    var rejected = false
    var rejectedCopy: UUID?
    var hello: Peers.Hello?
    var accepted: Bool?
    var downloads: [SharedDownload]?
    var downloadControl: DownloadControl?
}

struct DownloadControl: Codable {
    let id: UUID
    let status: JobStatus
}

struct PullRequest: Codable {
    let source: UUID
    let destination: PeerCache
    let entry: String
    let move: Bool
    var id: UUID?
}

struct IncomingRequest {
    let peer: PeerID
    let request: PullRequest
}

struct ModelRequest: Codable {
    enum Action: Codable {
        case verify
        case upgrade(String)
        case verifyAll
        case upgradeAll
        case delete
        case download(String)
        case repair

        var requestsDownload: Bool {
            switch self {
            case .download, .repair: return true
            default: return false
            }
        }

        var verifiesChecksums: Bool {
            switch self {
            case .verify, .verifyAll: return true
            case .upgrade, .upgradeAll, .delete, .download, .repair: return false
            }
        }

        var requiresEntry: Bool {
            switch self {
            case .verify, .upgrade, .delete, .repair: return true
            case .verifyAll, .upgradeAll, .download: return false
            }
        }
    }

    let id: UUID
    let cache: UUID
    let entry: String
    let action: Action
}

struct ModelResult: Codable {
    enum Status: String, Codable {
        case declined, unavailable, upgradeQueued, verified, verificationFailed, noUpdates, deleted, deletionFailed, downloadQueued, downloadRejected
    }

    let id: UUID
    let status: Status
    var detail: String?
}

struct IncomingModelRequest {
    let peer: PeerID
    let request: ModelRequest
}

struct Transfer: Codable {
    let id: UUID
    let cache: UUID
    let entry: String

    var name: String { "\(id.uuidString)/\(cache.uuidString)/\(entry)" }

    init(id: UUID, cache: UUID, entry: String) {
        self.id = id
        self.cache = cache
        self.entry = entry
    }

    init?(_ name: String) {
        let parts = name.components(separatedBy: "/")
        guard parts.count == 3, let id = UUID(uuidString: parts[0]), let cache = UUID(uuidString: parts[1]),
              Entry.valid(parts[2]) else { return nil }
        self.id = id
        self.cache = cache
        entry = parts[2]
    }
}

@MainActor
final class Peers: ObservableObject {
    private static let service = "_hfcache-lan._tcp"
    private static let alternateDialDelay = Duration.seconds(3)
    private static let manualConnectionDelay = Duration.seconds(18)

    @Published private(set) var nearby: [PeerID] = []
    @Published private(set) var downloadQueues: [PeerID: [SharedDownload]] = [:]
    @Published private(set) var inventories: [PeerID: [PeerCache]] = [:] {
        didSet {
            if inventories != oldValue { store?.refreshModelIndex() }
        }
    }
    @Published private(set) var invitation: PeerID?
    @Published private(set) var connecting: [PeerID: UUID] = [:]
    @Published private(set) var connectionFailures: Set<PeerID> = []
    @Published var incoming: IncomingRequest?
    @Published private(set) var incomingModel: IncomingModelRequest?
    @Published private var connectedAddresses: [PeerID: [UInt32]] = [:]
    @Published private var discovered: [PeerID: Discovery] = [:]
    @Published private var localInterfaces: [LocalIPv4] = []
    weak var store: Store?

    private let identity: PeerIdentity?
    let hostName: String
    private var enabled = false
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connections: [UUID: PeerLink] = [:]
    private var links: [PeerID: PeerLink] = [:]
    private var connectedAt: [PeerID: ContinuousClock.Instant] = [:]
    private var reconnectAfter: [PeerID: ContinuousClock.Instant] = [:]
    private var invitationID: UUID?
    private var pending: [UUID: Pending] = [:]
    private var requestedCopies: [PeerID: PullRequest] = [:]
    private var receivingCopies: [PeerID: [UUID: UUID]] = [:]
    @Published private var modelRequests: [UUID: (peer: PeerID, request: ModelRequest)] = [:]
    private var lastInventory: [PeerCache]?
    private var lastDownloads: [SharedDownload]?
    private var lastPublishedAddresses: [String]?
    private var advertisedAddresses: [String]?

    private struct Discovery: Equatable {
        let endpoint: NWEndpoint
        let addresses: [UInt32]
        let fallbackAt: ContinuousClock.Instant
        let manualAt: ContinuousClock.Instant
    }

    struct Hello: Codable {
        let name: String
        let automatic: Bool
    }

    private struct Pending {
        let peer: PeerID
        let continuation: CheckedContinuation<Void, Error>
    }

    init() {
        let name = Host.current().localizedName ?? "Mac"
        hostName = name.isEmpty ? "Mac" : String(name.prefix(48))
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        identity = try? PeerIdentity.load(in: support.appendingPathComponent("HF Cache Manager Peer Identity", isDirectory: true))
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        if value {
            do { try startDiscovery() }
            catch { store?.report(error) }
        } else {
            listener?.cancel()
            browser?.cancel()
            listener = nil
            browser = nil
            for connection in Array(connections.values) {
                connection.close(AppError("Network sharing was disabled."))
            }
            nearby = []
            discovered = [:]
            inventories = [:]
            downloadQueues = [:]
            connectedAddresses = [:]
            localInterfaces = []
            connecting = [:]
            connectionFailures = []
            connectedAt = [:]
            reconnectAfter = [:]
            invitation = nil
            invitationID = nil
            incoming = nil
            incomingModel = nil
            modelRequests.removeAll()
            lastInventory = nil
            lastDownloads = nil
            lastPublishedAddresses = nil
            advertisedAddresses = nil
        }
    }

    private func startDiscovery() throws {
        guard let identity else { throw AppError("The local peer certificate is unavailable.") }
        let listener = try NWListener(using: PeerLink.parameters(identity))
        self.listener = listener
        refreshAdvertisement()
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            Task { @MainActor in
                guard let self, self.enabled, self.listener === listener, self.connections.count < 24 else {
                    connection.cancel()
                    return
                }
                self.attach(connection, expected: nil, automatic: false)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { @MainActor in self?.store?.report(error) }
            }
        }
        listener.start(queue: .main)

        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: nil), using: parameters)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor in
                guard let self, self.enabled, self.browser === browser else { return }
                self.updateDiscovery(results)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { @MainActor in self?.store?.report(error) }
            }
        }
        browser.start(queue: .main)
    }

    private func updateDiscovery(_ results: Set<NWBrowser.Result>) {
        let now = ContinuousClock.now
        var updated: [PeerID: Discovery] = [:]
        for result in results {
            guard case .bonjour(let record) = result.metadata,
                  let fingerprint = PeerIdentity.validFingerprint(record["identity"]), fingerprint != identity?.fingerprint,
                  let name = record["name"], !name.isEmpty else { continue }
            let peer = PeerID(fingerprint: fingerprint, displayName: String(name.prefix(48)))
            let addresses = record["ipv4"]?.split(separator: ",", maxSplits: 8).map(String.init) ?? []
            let previous = discovered[peer]
            updated[peer] = Discovery(endpoint: result.endpoint, addresses: LocalIPv4.parse(addresses),
                                      fallbackAt: previous?.fallbackAt ?? now.advanced(by: Self.alternateDialDelay),
                                      manualAt: previous?.manualAt ?? now.advanced(by: Self.manualConnectionDelay))
        }
        if discovered != updated { discovered = updated }
        nearby = updated.keys.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        reconnectKnownPeers()
    }

    func offersManualConnection(to peer: PeerID) -> Bool {
        guard store?.settings.trustedPeers?[peer.fingerprint] != nil else { return true }
        guard let discovery = discovered[peer] else { return false }
        return ContinuousClock.now >= discovery.manualAt
    }

    func connect(_ peer: PeerID) { invite(peer, automatic: false) }

    func reconnectKnownPeers() {
        guard enabled, let identity, let trusted = store?.settings.trustedPeers else { return }
        let now = ContinuousClock.now
        for (peer, discovery) in discovered where trusted[peer.fingerprint] != nil {
            guard identity.fingerprint < peer.fingerprint || now >= discovery.fallbackAt,
                  reconnectAfter[peer].map({ $0 <= now }) ?? true else { continue }
            invite(peer, automatic: true)
        }
    }

    private func invite(_ peer: PeerID, automatic: Bool) {
        guard enabled, let discovery = discovered[peer], let identity,
              links[peer] == nil, connecting[peer] == nil, invitation != peer else { return }
        do {
            let parameters = try PeerLink.parameters(identity, expected: peer.fingerprint)
            let connection = NWConnection(to: discovery.endpoint, using: parameters)
            attach(connection, expected: peer, automatic: automatic)
        } catch { store?.report(error) }
    }

    private func attach(_ connection: NWConnection, expected: PeerID?, automatic: Bool) {
        let id = UUID()
        let link = PeerLink(connection: connection)
        connections[id] = link
        var peer = expected
        var fingerprint: String?
        var needsHello = true
        if let expected { connecting[expected] = id; connectionFailures.remove(expected) }

        link.ready = { [weak self, weak link] certificate in
            guard let self, let link else { return }
            fingerprint = certificate
            do {
                let hello = Hello(name: self.hostName, automatic: automatic)
                try link.send(JSONEncoder().encode(WireMessage(hello: hello)))
            } catch { link.close(error) }
        }
        link.message = { [weak self, weak link] data in
            guard let self, let link else { return }
            let packet = try JSONDecoder().decode(WireMessage.self, from: data)
            if needsHello {
                guard let hello = packet.hello, let fingerprint, fingerprint != self.identity?.fingerprint,
                      expected?.fingerprint == nil || expected?.fingerprint == fingerprint else {
                    throw AppError("The peer certificate or greeting did not match.")
                }
                needsHello = false
                let remote = PeerID(fingerprint: fingerprint, displayName: String(hello.name.prefix(48)))
                peer = remote
                if expected == nil {
                    try self.handleInvitation(remote, id: id, link: link, automatic: hello.automatic)
                }
                return
            }
            guard let peer else { throw AppError("The peer identity is unavailable.") }
            if self.links[peer] === link {
                self.receiveMessage(packet, from: peer)
            } else if expected != nil, packet.accepted == true {
                self.authorize(peer, link: link)
            } else {
                throw AppError("The peer declined the connection.")
            }
        }
        link.acceptsArchive = { [weak self, weak link] name in
            guard let self, let peer, self.links[peer] === link else { return false }
            return Transfer(name) != nil
        }
        link.archiveProgress = { [weak self, weak link] archive, percent in
            guard let self, let peer, self.links[peer] === link, let transfer = Transfer(archive.name) else { return }
            self.receiveCopyProgress(transfer, archive: archive, from: peer, percent: percent)
        }
        link.archiveReceived = { [weak self, weak link] file, name in
            guard let self, let peer, self.links[peer] === link, let transfer = Transfer(name) else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            self.receive(file, transfer: transfer, from: peer)
        }
        link.closed = { [weak self, weak link] error in
            guard let self, let link else { return }
            self.connections.removeValue(forKey: id)
            if let peer { self.didClose(peer, id: id, link: link, error: error) }
        }
        link.start()
        Task { [weak self, weak link] in
            try? await Task.sleep(for: .seconds(automatic ? 12 : 40))
            guard let self, let link, self.connections[id] === link,
                  peer.map({ self.links[$0] !== link }) ?? true else { return }
            link.close(AppError("The connection timed out."))
        }
    }

    private func handleInvitation(_ peer: PeerID, id: UUID, link: PeerLink, automatic: Bool) throws {
        guard enabled, links[peer] == nil, invitation != peer else { throw AppError("The peer is already connected.") }
        if let other = connecting[peer], other != id {
            guard let identity, peer.fingerprint < identity.fingerprint else {
                throw AppError("The peer is already connecting.")
            }
            connections[other]?.close()
        }
        if store?.settings.trustedPeers?[peer.fingerprint] != nil {
            try link.send(JSONEncoder().encode(WireMessage(accepted: true)))
            authorize(peer, link: link)
        } else {
            guard !automatic, invitation == nil else { throw AppError("This peer has not been approved.") }
            invitation = peer
            invitationID = id
        }
    }

    func approve(_ accept: Bool) {
        guard let peer = invitation, let id = invitationID, let link = connections[id] else { return }
        invitation = nil
        invitationID = nil
        guard accept else { link.close(); return }
        do {
            try link.send(JSONEncoder().encode(WireMessage(accepted: true)))
            authorize(peer, link: link)
        } catch { link.close(error) }
    }

    private func authorize(_ peer: PeerID, link: PeerLink) {
        guard enabled, links[peer] == nil else { link.close(); return }
        links[peer] = link
        connecting.removeValue(forKey: peer)
        reconnectAfter.removeValue(forKey: peer)
        connectionFailures.remove(peer)
        connectedAt[peer] = ContinuousClock.now
        store?.rememberPeer(peer.fingerprint, name: peer.displayName)
        inventories[peer] = []
        publish(force: true)
    }

    private func didClose(_ peer: PeerID, id: UUID, link: PeerLink, error: Error) {
        if invitationID == id { invitationID = nil; invitation = nil }
        let attempted = connecting[peer] == id
        let wasConnected = links[peer] === link
        if attempted { connecting.removeValue(forKey: peer) }
        guard attempted || wasConnected else { return }
        let now = ContinuousClock.now
        let shortConnection = connectedAt.removeValue(forKey: peer).map { $0.duration(to: now) < .seconds(10) } ?? true
        if enabled {
            if error is LocalNetworkDenied { store?.report(error) }
            reconnectAfter[peer] = now.advanced(by: shortConnection ? .seconds(20) : .seconds(5))
            if shortConnection { connectionFailures.insert(peer) }
            if let discovery = discovered[peer], wasConnected {
                discovered[peer] = Discovery(endpoint: discovery.endpoint, addresses: discovery.addresses,
                                             fallbackAt: now.advanced(by: Self.alternateDialDelay),
                                             manualAt: shortConnection ? discovery.manualAt : now.advanced(by: Self.manualConnectionDelay))
            }
        }
        links.removeValue(forKey: peer)
        inventories.removeValue(forKey: peer)
        downloadQueues.removeValue(forKey: peer)
        connectedAddresses.removeValue(forKey: peer)
        if incoming?.peer == peer { incoming = nil }
        if incomingModel?.peer == peer { incomingModel = nil }
        modelRequests = modelRequests.filter { $0.value.peer != peer }
        for id in pending.filter({ $0.value.peer == peer }).map(\.key) { fail(id, error) }
        if let id = requestedCopies.removeValue(forKey: peer)?.id {
            store?.updateCopy(id, to: .failed, error: error)
        }
        if let copies = receivingCopies.removeValue(forKey: peer) {
            for id in copies.values { store?.updateCopy(id, to: .failed, error: error) }
        }
    }

    func ipv4(for peer: PeerID) -> String? {
        let addresses = connectedAddresses[peer] ?? discovered[peer]?.addresses ?? []
        return LocalIPv4.preferred(addresses, on: localInterfaces)
    }

    @discardableResult
    private func refreshAdvertisement() -> [String] {
        let interfaces = LocalIPv4.interfaces()
        if interfaces != localInterfaces { localInterfaces = interfaces }
        var seen: Set<UInt32> = []
        let addresses = interfaces.map(\.address).filter { seen.insert($0).inserted }.prefix(8).map(LocalIPv4.text)
        if addresses != advertisedAddresses, let identity {
            advertisedAddresses = addresses
            let record = NWTXTRecord(["name": hostName, "identity": identity.fingerprint, "ipv4": addresses.joined(separator: ",")])
            listener?.service = NWListener.Service(type: Self.service, txtRecord: record)
        }
        return addresses
    }

    func publish(force: Bool = false) {
        guard enabled else { return }
        let addresses = refreshAdvertisement()
        guard !links.isEmpty, let store else { return }
        let caches = store.settings.caches.filter(\.available).map { cache in
            PeerCache(id: cache.id, name: cache.name, entries: (store.localEntries[cache.id] ?? []).map(\.key), hub: cache.hub,
                      verified: (store.verifiedEntries[cache.id] ?? []).sorted(), freeBytes: cache.freeBytes,
                      checksumVerification: true, modelSizes: store.modelSizes[cache.id], cacheDeletion: true,
                      remoteDownloads: true, verifying: store.verifyingEntry(in: cache.id),
                      repairable: store.settings.repairs?[cache.id]?.keys.sorted(),
                      repairing: store.repairingEntries(in: cache.id).sorted())
        }
        let downloads = store.sharedDownloads
        guard force || caches != lastInventory || addresses != lastPublishedAddresses || downloads != lastDownloads else { return }
        do {
            let data = try JSONEncoder().encode(WireMessage(caches: caches, ipv4: addresses, downloads: downloads))
            for link in Array(links.values) { try link.send(data, inventory: true) }
            lastInventory = caches
            lastDownloads = downloads
            lastPublishedAddresses = addresses
        } catch { store.report(error) }
    }

    func publishDownloads() {
        guard enabled, !links.isEmpty, let store else { return }
        let downloads = store.sharedDownloads
        guard downloads != lastDownloads else { return }
        do {
            let data = try JSONEncoder().encode(WireMessage(downloads: downloads))
            for link in Array(links.values) { try link.send(data) }
            lastDownloads = downloads
        } catch { store.report(error) }
    }

    private func sendMessage(_ data: Data, to peer: PeerID) throws {
        guard let link = links[peer] else { throw AppError("The peer disconnected.") }
        try link.send(data)
    }

    func request(_ key: String, from cache: PeerCache, peer: PeerID, to target: Cache, move: Bool) {
        guard let store, Entry.valid(key) else { return }
        guard requestedCopies[peer] == nil else {
            store.report(AppError("A transfer request is already awaiting approval on \(peer.displayName)."))
            return
        }
        let activity = CopyActivity(title: Entry(key: key).title,
                                    route: "\(cache.name) · \(peer.displayName) → \(target.name)",
                                    move: move, phase: .awaitingApproval)
        store.recordCopy(activity)
        do {
            let destination = PeerCache(id: target.id, name: target.name, entries: [])
            let request = PullRequest(source: cache.id, destination: destination, entry: key, move: move, id: activity.id)
            let data = try JSONEncoder().encode(WireMessage(request: request))
            try sendMessage(data, to: peer)
            requestedCopies[peer] = request
            store.message = "Transfer requested from \(peer.displayName)."
        } catch {
            store.updateCopy(activity.id, to: .failed, error: error)
            store.report(error)
        }
    }

    func approveTransfer(_ accept: Bool) {
        guard let item = incoming else { return }
        incoming = nil
        let request = item.request
        if accept, let store, store.canWrite, !store.busy,
           let cache = store.settings.caches.first(where: { $0.id == request.source && $0.available }),
           Entry.list(in: cache).contains(where: { $0.key == request.entry }) {
            send(Entry(key: request.entry), from: cache, to: item.peer, destination: request.destination,
                 move: request.move, requestID: request.id)
        } else {
            rejectRequest(item.peer, id: request.id)
        }
    }

    func isVerifying(_ entry: String? = nil, in cache: UUID, on peer: PeerID) -> Bool {
        if let active = inventories[peer]?.first(where: { $0.id == cache })?.verifying,
           entry == nil || active == entry {
            return true
        }
        return modelRequests.values.contains { pending in
            pending.peer == peer && pending.request.cache == cache && pending.request.action.verifiesChecksums &&
                (entry == nil || pending.request.entry == entry)
        }
    }

    func isRepairQueued(_ entry: String, in cache: PeerCache, on peer: PeerID) -> Bool {
        if cache.repairing?.contains(entry) == true { return true }
        return modelRequests.values.contains { pending in
            guard case .repair = pending.request.action else { return false }
            return pending.peer == peer && pending.request.cache == cache.id && pending.request.entry == entry
        }
    }

    func requestModelAction(_ action: ModelRequest.Action, entry: Entry? = nil, cache: PeerCache, peer: PeerID) throws {
        guard links[peer] != nil,
              inventories[peer]?.contains(where: { $0.id == cache.id && $0.hub != nil && (action.requiresEntry || $0.verified != nil) }) == true else {
            throw AppError("The cache host is disconnected or needs an updated app.")
        }
        if case .download(let input) = action {
            guard cache.remoteDownloads == true else { throw AppError("Update the destination Mac to queue remote downloads.") }
            _ = try Self.remoteSource(input)
        }
        if case .repair = action {
            guard let entry, let current = inventories[peer]?.first(where: { $0.id == cache.id }),
                  current.repairable?.contains(entry.key) == true else {
                throw AppError("There is no missing-file repair recorded on the cache host.")
            }
            guard !isRepairQueued(entry.key, in: current, on: peer) else { return }
        }
        if action.verifiesChecksums {
            guard cache.checksumVerification == true else {
                throw AppError("Update the cache host to enable checksum verification.")
            }
            guard !isVerifying(entry?.key, in: cache.id, on: peer) else {
                throw AppError("Verification is already in progress.")
            }
        }
        if case .delete = action, (cache.cacheDeletion != true || entry?.hfDeletionTarget == nil) {
            throw AppError("The cache host does not support deleting this entry.")
        }
        if case .upgrade(let replacement) = action {
            let source = try DownloadSource(replacement)
            guard source.key != entry?.key else { throw AppError("An upgrade must target a different cache entry.") }
        }

        let request = ModelRequest(id: UUID(), cache: cache.id, entry: entry?.key ?? "", action: action)
        let data = try JSONEncoder().encode(WireMessage(modelRequest: request))
        try sendMessage(data, to: peer)
        modelRequests[request.id] = (peer, request)
        store?.message = "Model request sent to \(peer.displayName)."
    }

    private static func remoteSource(_ input: String) throws -> DownloadSource {
        guard input.utf8.count <= 2_048 else { throw AppError("The download link is too long.") }
        let source = try DownloadSource(input)
        if case .direct = source { throw AppError("Remote downloads require a Hugging Face repo or file link.") }
        return source
    }

    func controlDownload(_ job: SharedDownload, on peer: PeerID, to status: JobStatus) {
        do {
            let message = WireMessage(downloadControl: DownloadControl(id: job.id, status: status))
            try sendMessage(JSONEncoder().encode(message), to: peer)
        } catch { store?.report(error) }
    }

    func declineModelRequest() {
        guard let item = incomingModel else { return }
        incomingModel = nil
        reply(to: item, status: .declined)
    }

    func approveModelRequest() {
        guard let item = incomingModel else { return }
        incomingModel = nil
        runModelRequest(item)
    }

    private func runModelRequest(_ item: IncomingModelRequest) {
        let request = item.request
        guard let store, store.canWrite,
              let cache = store.settings.caches.first(where: { $0.id == request.cache && $0.available }) else {
            reply(to: item, status: .unavailable)
            return
        }
        let entry = Entry.list(in: cache).first { $0.key == request.entry }
        if request.action.requiresEntry && entry == nil {
            reply(to: item, status: .unavailable)
            return
        }
        let verified: (Result<Void, Error>) -> Void = { [weak self] result in
            switch result {
            case .success:
                self?.reply(to: item, status: .verified)
            case .failure(let error):
                self?.reply(to: item, status: .verificationFailed, detail: error.localizedDescription)
            }
        }
        do {
            switch request.action {
            case .download(let input):
                _ = try Self.remoteSource(input)
                try store.enqueue(input, cache: cache.id, id: request.id)
                reply(to: item, status: .downloadQueued)
            case .repair:
                if let entry {
                    try store.enqueueRepair(entry, in: cache, id: request.id)
                    reply(to: item, status: .downloadQueued)
                }
            case .verify:
                if let entry { store.verify(entry, in: cache, completion: verified) }
            case .upgrade(let replacement):
                try store.enqueue(replacement, cache: cache.id, replaces: entry?.key)
                reply(to: item, status: .upgradeQueued)
            case .verifyAll:
                store.verifyAll(in: cache, completion: verified)
            case .upgradeAll:
                let count = try store.upgradeAll(in: cache)
                reply(to: item, status: count > 0 ? .upgradeQueued : .noUpdates)
            case .delete:
                if let entry {
                    store.delete(entry, in: cache) { [weak self] result in
                        switch result {
                        case .success: self?.reply(to: item, status: .deleted)
                        case .failure(let error): self?.reply(to: item, status: .deletionFailed, detail: error.localizedDescription)
                        }
                    }
                }
            }
        } catch {
            store.report(error)
            if request.action.requestsDownload {
                reply(to: item, status: .downloadRejected, detail: error.localizedDescription)
            } else {
                reply(to: item, status: .unavailable)
            }
        }
    }

    private func reply(to item: IncomingModelRequest, status: ModelResult.Status, detail: String? = nil) {
        let result = ModelResult(id: item.request.id, status: status, detail: detail.map { String($0.prefix(512)) })
        if let data = try? JSONEncoder().encode(WireMessage(modelResult: result)) {
            try? sendMessage(data, to: item.peer)
        }
    }

    private func receiveModelResult(_ result: ModelResult, from peer: PeerID) {
        guard modelRequests[result.id]?.peer == peer else { return }
        modelRequests.removeValue(forKey: result.id)
        let name = peer.displayName
        switch result.status {
        case .declined: store?.message = "\(name) declined the model request."
        case .unavailable: store?.message = "\(name) could not start the model request."
        case .upgradeQueued: store?.message = "Upgrade queued on \(name)."
        case .noUpdates: store?.message = "No repository updates to queue on \(name)."
        case .downloadQueued: store?.message = "Download queued on \(name)."
        case .downloadRejected: store?.message = "Could not queue the download on \(name)." + (result.detail.map { " " + String($0.prefix(512)) } ?? "")
        case .deleted: store?.message = "Repository deleted from the selected cache on \(name)."
        case .deletionFailed: store?.message = "Delete failed on \(name)." + (result.detail.map { " " + String($0.prefix(512)) } ?? "")
        case .verified: store?.message = "Model verified on \(name)."
        case .verificationFailed:
            let detail = result.detail.map { " " + String($0.prefix(512)) } ?? ""
            store?.message = "Model verification failed on \(name)." + detail
        }
    }

    private func rejectRequest(_ peer: PeerID, id: UUID?) {
        if let data = try? JSONEncoder().encode(WireMessage(rejected: true, rejectedCopy: id)) {
            try? sendMessage(data, to: peer)
        }
    }

    func send(_ entry: Entry, from cache: Cache, to peer: PeerID, destination: PeerCache, move: Bool,
              requestID: UUID? = nil) {
        guard let store, store.canWrite, !store.busy else { return }
        let activity = CopyActivity(title: entry.title,
                                    route: "\(cache.name) → \(destination.name) · \(peer.displayName)",
                                    move: move, phase: .preparing)
        store.recordCopy(activity)
        store.perform {
            do {
                guard self.links[peer] != nil else { throw AppError("The destination disconnected.") }
                let fm = FileManager.default
                let source = cache.root.appendingPathComponent(entry.key)
                let archive = cache.root.appendingPathComponent(".outgoing-\(UUID().uuidString).tar")
                defer { try? fm.removeItem(at: archive) }
                try await store.python(["pack", source.path, archive.path])
                let transfer = Transfer(id: requestID ?? activity.id, cache: destination.id, entry: entry.key)
                store.updateCopy(activity.id, to: .sending, percent: 0)
                try await self.sendArchive(archive, transfer: transfer, to: peer, from: cache, activity: activity)
                if move {
                    store.updateCopy(activity.id, to: .removingSource)
                    try await store.removeCachedEntry(entry, in: cache)
                }
                store.updateCopy(activity.id, to: .finished)
                store.message = move ? "Moved \(entry.title) to \(peer.displayName)." : "Copied \(entry.title) to \(peer.displayName)."
            } catch {
                store.updateCopy(activity.id, to: .failed, error: error)
                if let requestID { self.rejectRequest(peer, id: requestID) }
                throw error
            }
        }
    }

    private func sendArchive(_ archive: URL, transfer: Transfer, to peer: PeerID, from cache: Cache,
                             activity: CopyActivity) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pending[transfer.id] = Pending(peer: peer, continuation: continuation)
            guard let link = links[peer] else {
                fail(transfer.id, AppError("Could not start network transfer."))
                return
            }
            let source = String(decoding: cache.name.utf8.prefix(64), as: UTF8.self)
            link.sendArchive(archive, name: transfer.name, source: source, move: activity.move) { [weak self] percent in
                self?.store?.updateCopy(activity.id, to: .sending, percent: percent)
            } completion: { [weak self] error in
                guard let self, self.pending[transfer.id] != nil else { return }
                if let error {
                    self.fail(transfer.id, error)
                } else {
                    self.store?.updateCopy(activity.id, to: .installing)
                }
            }
            Task {
                try? await Task.sleep(for: .seconds(6 * 3600))
                fail(transfer.id, AppError("Destination did not confirm the transfer."))
            }
        }
    }

    private func fail(_ id: UUID, _ error: Error) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.continuation.resume(throwing: error)
    }

    private func receiveCopyProgress(_ transfer: Transfer, archive: PeerLink.Archive, from peer: PeerID, percent: Int) {
        guard let store else { return }
        if let id = receivingCopies[peer]?[transfer.id] {
            store.updateCopy(id, to: .receiving, percent: percent)
            return
        }
        // Older peers keep the original archive format and choose their own transfer ID.
        if let request = requestedCopies[peer], let id = request.id, request.entry == transfer.entry,
           request.destination.id == transfer.cache, id == transfer.id || archive.source == nil {
            requestedCopies.removeValue(forKey: peer)
            receivingCopies[peer, default: [:]][transfer.id] = id
            store.updateCopy(id, to: .receiving, percent: percent)
        } else {
            let destination = store.settings.caches.first(where: { $0.id == transfer.cache })?.name ?? "Cache"
            let source = archive.source.map { "\($0) · \(peer.displayName)" } ?? peer.displayName
            let activity = CopyActivity(title: Entry(key: transfer.entry).title, route: "\(source) → \(destination)",
                                        move: archive.move == true, phase: .receiving, percent: percent)
            receivingCopies[peer, default: [:]][transfer.id] = activity.id
            store.recordCopy(activity)
        }
    }

    private func receive(_ archive: URL, transfer: Transfer, from peer: PeerID) {
        let activity = receivingCopies[peer]?.removeValue(forKey: transfer.id)
        let fm = FileManager.default
        guard enabled, links[peer] != nil, let store, !store.busy, store.canWrite,
              let cache = store.settings.caches.first(where: { $0.id == transfer.cache && $0.available }) else {
            try? fm.removeItem(at: archive)
            if let activity {
                store?.updateCopy(activity, to: .failed, error: AppError("The destination cache is busy or unavailable."))
            }
            reject(transfer.id, peer: peer)
            return
        }
        if let activity { store.updateCopy(activity, to: .installing) }
        store.perform {
            let stage = cache.root.appendingPathComponent(".incoming-\(transfer.id.uuidString)")
            defer {
                try? fm.removeItem(at: stage)
                try? fm.removeItem(at: archive)
            }
            do {
                try fm.createDirectory(at: stage, withIntermediateDirectories: false)
                try await store.python(["unpack", archive.path, stage.path])
                try Store.install(transfer.entry, into: cache) { temporary in
                    try fm.moveItem(at: stage.appendingPathComponent("entry"), to: temporary)
                }
                let reply = try JSONEncoder().encode(WireMessage(receipt: transfer.id))
                try self.sendMessage(reply, to: peer)
                if let activity { store.updateCopy(activity, to: .finished) }
                store.message = "Received \(Entry(key: transfer.entry).title) from \(peer.displayName)."
            } catch {
                if let activity { store.updateCopy(activity, to: .failed, error: error) }
                self.reject(transfer.id, peer: peer)
                throw error
            }
        }
    }

    private func reject(_ id: UUID, peer: PeerID) {
        let reply = WireMessage(caches: [], receipt: id)
        if let data = try? JSONEncoder().encode(reply) {
            try? sendMessage(data, to: peer)
        }
    }

    private func receiveMessage(_ packet: WireMessage, from peerID: PeerID) {
        if let id = packet.receipt {
            guard pending[id]?.peer == peerID else { return }
            if packet.caches != nil { fail(id, AppError("The destination rejected the transfer. Check its cache and status.")) }
            else { pending.removeValue(forKey: id)?.continuation.resume() }
        } else if let request = packet.request {
            if incoming == nil, Entry.valid(request.entry) {
                incoming = IncomingRequest(peer: peerID, request: request)
            } else {
                rejectRequest(peerID, id: request.id)
            }
        } else if let command = packet.downloadControl {
            if store?.settings.trustedPeers?[peerID.fingerprint] != nil {
                store?.change(command.id, to: command.status)
            }
        } else if let request = packet.modelRequest {
            let item = IncomingModelRequest(peer: peerID, request: request)
            if request.action.requiresEntry && !Entry.valid(request.entry) {
                reply(to: item, status: .unavailable)
            } else if request.action.verifiesChecksums {
                runModelRequest(item)
            } else if request.action.requestsDownload {
                if store?.settings.trustedPeers?[peerID.fingerprint] != nil {
                    runModelRequest(item)
                } else {
                    reply(to: item, status: .unavailable)
                }
            } else if incomingModel == nil {
                incomingModel = item
            } else {
                reply(to: item, status: .unavailable)
            }
        } else if let result = packet.modelResult {
            receiveModelResult(result, from: peerID)
        } else if packet.rejected {
            let error = AppError("\(peerID.displayName) declined or could not start the transfer.")
            if let id = requestedCopies[peerID]?.id, packet.rejectedCopy == nil || packet.rejectedCopy == id {
                requestedCopies.removeValue(forKey: peerID)
                store?.updateCopy(id, to: .failed, error: error)
            }
            store?.report(error)
        } else if let caches = packet.caches {
            inventories[peerID] = caches
            connectedAddresses[peerID] = packet.ipv4.map(LocalIPv4.parse)
            if let downloads = packet.downloads { downloadQueues[peerID] = Array(downloads.prefix(150)) }
            else { downloadQueues.removeValue(forKey: peerID) }
        } else if let downloads = packet.downloads {
            downloadQueues[peerID] = Array(downloads.prefix(150))
        }
    }
}
