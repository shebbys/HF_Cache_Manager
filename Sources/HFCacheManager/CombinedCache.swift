import Foundation

enum CacheSelection: Hashable {
    case combined
    case local(UUID)
    case remote(PeerID, UUID)
}

enum ModelCache: Identifiable, Equatable {
    case local(Cache)
    case remote(PeerID, PeerCache)

    var id: CacheSelection {
        switch self {
        case .local(let cache): return .local(cache.id)
        case .remote(let peer, let cache): return .remote(peer, cache.id)
        }
    }

    var hubPath: String? {
        switch self {
        case .local(let cache): return cache.hub
        case .remote(_, let cache): return cache.hub
        }
    }

    var location: String {
        switch self {
        case .local(let cache): return cache.name
        case .remote(let peer, let cache): return "\(cache.name) · \(peer.displayName)"
        }
    }

    func location(includingLocalHost hostName: String) -> String {
        if case .local(let cache) = self { return "\(cache.name) · \(hostName)" }
        return location
    }

    func entries(using localEntries: [UUID: [Entry]]) -> [Entry] {
        switch self {
        case .local(let cache):
            return localEntries[cache.id] ?? []
        case .remote(_, let cache):
            return Set(cache.entries.filter(Entry.valid)).map(Entry.init(key:))
                .sorted(by: Entry.displayOrder)
        }
    }
}

struct CombinedEntry: Identifiable, Equatable {
    let entry: Entry
    let caches: [ModelCache]

    var id: String { entry.id }
}

struct ModelIndex: Equatable {
    let combined: [CombinedEntry]
    private let entriesByCache: [CacheSelection: [Entry]]
    private let cachesByEntry: [String: [ModelCache]]

    init(caches: [ModelCache] = [], localEntries: [UUID: [Entry]] = [:]) {
        var entriesByCache: [CacheSelection: [Entry]] = [:]
        var cachesByEntry: [String: [ModelCache]] = [:]
        for cache in caches where entriesByCache[cache.id] == nil {
            let entries = cache.entries(using: localEntries)
            entriesByCache[cache.id] = entries
            for entry in entries {
                cachesByEntry[entry.key, default: []].append(cache)
            }
        }
        self.entriesByCache = entriesByCache
        self.cachesByEntry = cachesByEntry
        combined = cachesByEntry.map { CombinedEntry(entry: Entry(key: $0.key), caches: $0.value) }
            .sorted { Entry.displayOrder($0.entry, $1.entry) }
    }

    func entries(in cache: CacheSelection) -> [Entry] {
        entriesByCache[cache] ?? []
    }

    func caches(containing entry: Entry) -> [ModelCache] {
        cachesByEntry[entry.key] ?? []
    }
}
