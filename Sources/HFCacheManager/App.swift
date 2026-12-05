import SwiftUI

@main
struct HFCacheManagerApp: App {
    @StateObject private var store = Store()

    var body: some Scene {
        Window("HF Cache Manager", id: "manager") {
            ManagerView(store: store, peers: store.peers)
                .frame(minWidth: 790, minHeight: 510)
        }
        MenuBarExtra {
            QuickQueue(store: store, peers: store.peers)
        } label: {
            Label(store.status, systemImage: store.busy ? "arrow.down.circle.fill" : "externaldrive")
        }
        .menuBarExtraStyle(.window)
        SwiftUI.Settings {
            ToolSettings(store: store)
        }
    }
}

struct QuickQueue: View {
    @ObservedObject var store: Store
    @ObservedObject var peers: Peers
    @Environment(\.openWindow) var openWindow
    @State private var input = ""
    @State private var destination: CacheSelection?
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.status).font(.headline)
            DownloadDestinationPicker(store: store, peers: peers, selection: $destination)
            TextField("owner/model or weights link", text: $input).onSubmit(queue)
            HStack {
                Button("Open Manager") {
                    openWindow(id: "manager")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("Queue", action: queue).keyboardShortcut(.defaultAction)
            }
            if !feedback.isEmpty { Text(feedback).font(.caption).textSelection(.enabled) }
        }
        .padding()
        .frame(width: 340)
        .onAppear {
            if destination == nil, let cache = store.settings.caches.first { destination = .local(cache.id) }
        }
    }

    private func queue() {
        do {
            feedback = try queueDownload(input, destination: destination, store: store, peers: peers)
            input = ""
        } catch { feedback = error.localizedDescription }
    }
}

@MainActor
private func queueDownload(_ rawInput: String, destination: CacheSelection?, store: Store, peers: Peers) throws -> String {
    let input = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
    switch destination {
    case .local(let id):
        try store.enqueue(input, cache: id)
        return "Added to queue."
    case .remote(let peer, let id):
        guard let cache = peers.inventories[peer]?.first(where: { $0.id == id && $0.remoteDownloads == true }) else {
            throw AppError("The selected remote cache is unavailable.")
        }
        try peers.requestModelAction(.download(input), cache: cache, peer: peer)
        return "Download requested on \(peer.displayName)."
    case .combined, nil:
        throw AppError("Select a destination cache.")
    }
}

private struct DownloadDestinationPicker: View {
    @ObservedObject var store: Store
    @ObservedObject var peers: Peers
    @Binding var selection: CacheSelection?

    var body: some View {
        Picker("Destination", selection: $selection) {
            Text("Select a cache").tag(nil as CacheSelection?)
            Section("Local caches") {
                ForEach(store.settings.caches) { cache in
                    Text(cache.name).tag(Optional(CacheSelection.local(cache.id)))
                }
            }
            ForEach(peers.inventories.keys.sorted { $0.displayName < $1.displayName }, id: \.self) { peer in
                let caches = (peers.inventories[peer] ?? []).filter { $0.remoteDownloads == true }
                if !caches.isEmpty {
                    Section(peer.displayName) {
                        ForEach(caches) { cache in
                            Text("\(cache.name) · \(peer.displayName)").tag(Optional(CacheSelection.remote(peer, cache.id)))
                        }
                    }
                }
            }
            if case .remote(let peer, let id) = selection,
               peers.inventories[peer]?.contains(where: { $0.id == id && $0.remoteDownloads == true }) != true {
                Text("\(peer.displayName) unavailable").tag(selection)
            }
        }
    }
}

struct ToolSettings: View {
    @ObservedObject var store: Store
    @State private var python = ""

    var body: some View {
        Form {
            TextField("Python executable", text: $python)
            Button("Save") { store.saveTools(python: python) }
                .disabled(python.isEmpty || !store.canWrite)
            Button("Show Settings Backup in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([store.settingsBackup])
            }
            .disabled(!FileManager.default.fileExists(atPath: store.settingsBackup.path))
        }
        .padding(24)
        .frame(width: 550)
        .onAppear {
            python = store.settings.python
        }
    }
}

private struct UpgradeChoice: Identifiable {
    let id = UUID()
    let entry: Entry
    let cache: CacheSelection
}

struct ManagerView: View {
    private struct ModelJump {
        let id = UUID()
        let cache: CacheSelection
        let entry: String
    }

    @ObservedObject var store: Store
    @ObservedObject var peers: Peers
    @State private var selection: CacheSelection?
    @State private var modelJump: ModelJump?
    @State private var downloadCache: CacheSelection?
    @State private var input = ""
    @State private var adding = false
    @State private var upgrade: UpgradeChoice?
    @State private var upgradeInput = ""
    @State private var transfer: TransferChoice?
    @State private var deletion: (Entry, ModelCache)?

    var body: some View {
        deleteAlert(content: remoteModelAlert(content: peerAlerts(content: managerWithSheets)))
    }

    private var splitLayout: some View {
        VSplitView {
            HSplitView {
                CacheSidebar(store: store, peers: peers, selection: selection, select: selectCache)
                    .frame(minWidth: 205, idealWidth: 310)
                modelsPane
                    .frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minHeight: 235, maxHeight: .infinity)

            transfersPane
                .frame(minHeight: 185, idealHeight: 215, maxHeight: .infinity)
        }
    }

    private var networkSharingButton: some View {
        let enabled = store.settings.sharing
        return Button {
            store.setSharing(!enabled)
        } label: {
            Label("Network Sharing", systemImage: enabled ? "network" : "network.slash")
                .labelStyle(.iconOnly)
        }
        .accessibilityValue(enabled ? "On" : "Off")
        .help(enabled ? "Turn off network sharing" : "Turn on network sharing")
        .disabled(!store.canWrite)
    }

    private var cacheActionsMenu: some View {
        Menu {
            Button("Verify All", systemImage: "checkmark.circle") { runBulk(.verifyAll) }
                .disabled(!bulkVerificationAvailable)
            Button("Upgrade All", systemImage: "arrow.triangle.2.circlepath") { runBulk(.upgradeAll) }
                .disabled(!bulkActionsAvailable)
        } label: {
            Label("Cache Actions", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .help("Actions for the selected cache")
    }

    private var bulkActionsAvailable: Bool {
        switch selection {
        case .local(let id):
            return store.canWrite && store.settings.caches.contains { $0.id == id && $0.available }
        case .remote(let peer, let id):
            return peers.inventories[peer]?.contains { $0.id == id && $0.verified != nil } == true
        case .combined, nil:
            return false
        }
    }

    private var bulkVerificationAvailable: Bool {
        if case .remote(let peer, let id) = selection {
            return peers.inventories[peer]?.contains { $0.id == id && $0.checksumVerification == true } == true &&
                !peers.isVerifying(in: id, on: peer)
        }
        return bulkActionsAvailable && !store.busy
    }

    private enum BulkAction {
        case verifyAll, upgradeAll
    }

    private func runBulk(_ action: BulkAction) {
        do {
            switch selection {
            case .local(let id):
                guard let cache = store.settings.caches.first(where: { $0.id == id }) else { return }
                switch action {
                case .verifyAll: store.verifyAll(in: cache)
                case .upgradeAll: try store.upgradeAll(in: cache)
                }
            case .remote(let peer, let id):
                guard let cache = peers.inventories[peer]?.first(where: { $0.id == id }) else {
                    throw AppError("The remote cache is unavailable.")
                }
                try peers.requestModelAction(action == .verifyAll ? .verifyAll : .upgradeAll, cache: cache, peer: peer)
            case .combined, nil:
                return
            }
        } catch { store.report(error) }
    }

    private var managerWithSheets: some View {
        splitLayout
        .toolbar {
            Button("Add Cache", systemImage: "plus") { adding = true }.disabled(!store.canWrite)
            Button("Refresh", systemImage: "arrow.clockwise") { store.refresh() }
            networkSharingButton
            cacheActionsMenu
        }
        .onAppear {
            if selection == nil, let cache = store.settings.caches.first {
                selection = .local(cache.id)
            }
            if downloadCache == nil, let cache = store.settings.caches.first { downloadCache = .local(cache.id) }
        }
        .sheet(isPresented: $adding) {
            AddCache(store: store) { selectCache(.local($0)) }
        }
        .sheet(item: $upgrade) { choice in upgradeSheet(choice) }
        .sheet(item: $transfer) { choice in
            TransferSheet(choice: choice, store: store, peers: peers)
        }
    }

    private func peerAlerts<Content: View>(content: Content) -> some View {
        content
        .alert("Cache transfer request", isPresented: Binding(get: { peers.incoming != nil }, set: { if !$0 { peers.approveTransfer(false) } }), presenting: peers.incoming) { _ in
            Button("Decline", role: .cancel) { peers.approveTransfer(false) }
            Button("Approve") { peers.approveTransfer(true) }.disabled(store.busy)
        } message: { item in
            let action = item.request.move ? "move" : "copy"
            Text("\(item.peer.displayName) requests to \(action) \(Entry(key: item.request.entry).title) to \(item.request.destination.name).")
        }
    }

    private func deleteAlert<Content: View>(content: Content) -> some View {
        content.alert("Delete cached repository?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { choice in
            Button("Delete", role: .destructive) {
                deletion = nil
                let (entry, cache) = choice
                switch cache {
                case .local(let cache):
                    store.delete(entry, in: cache)
                case .remote(let peer, let cache):
                    do { try peers.requestModelAction(.delete, entry: entry, cache: cache, peer: peer) }
                    catch { store.report(error) }
                }
            }
            Button("Cancel", role: .cancel) { deletion = nil }
        } message: { choice in
            Text("Delete \(choice.0.title) from \(choice.1.location)? This permanently removes its cached revisions from that cache.")
        }
    }

    private func remoteModelAlert<Content: View>(content: Content) -> some View {
        content
        .alert("Remote model request", isPresented: Binding(
            get: { peers.incomingModel != nil },
            set: { if !$0 { peers.declineModelRequest() } }
        ), presenting: peers.incomingModel) { item in
            Button("Decline", role: .cancel) { peers.declineModelRequest() }
            if case .delete = item.request.action {
                Button("Delete", role: .destructive) { peers.approveModelRequest() }
                    .disabled(!store.canWrite || store.busy)
            } else {
                Button("Approve") { peers.approveModelRequest() }.disabled(!store.canWrite)
            }
        } message: { item in
            let name = Entry(key: item.request.entry).title
            let cacheName = store.settings.caches.first { $0.id == item.request.cache }?.name ?? "the requested cache"
            switch item.request.action {
            case .upgrade(let replacement):
                Text("\(item.peer.displayName) requests to replace \(name) with \(replacement). The current entry is removed from its cache after a successful download.")
            case .upgradeAll:
                Text("\(item.peer.displayName) requests updates for every Hugging Face repository in \(cacheName).")
            case .delete:
                Text("\(item.peer.displayName) requests permanent deletion of \(name) from \(cacheName).")
            case .verify, .verifyAll, .download, .repair:
                EmptyView()
            }
        }
    }

    private func upgradeSheet(_ choice: UpgradeChoice) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Upgrade \(choice.entry.title)").font(.headline)
            if case .remote(let peer, _) = choice.cache {
                Text("\(peer.displayName) must approve the upgrade. The current entry is removed from its cache after the replacement downloads successfully.")
            } else {
                Text("The current entry is removed from its cache after the replacement downloads successfully.")
            }
            TextField("Replacement owner/model or weights link", text: $upgradeInput)
            HStack {
                Spacer()
                Button("Cancel") { upgrade = nil }
                Button(upgradeButtonTitle(choice.cache)) { submitUpgrade(choice) }
                    .keyboardShortcut(.defaultAction)
            }
            if !store.message.isEmpty { Text(store.message).font(.caption) }
        }.padding(20).frame(width: 460)
    }

    private func upgradeButtonTitle(_ cache: CacheSelection) -> String {
        if case .remote = cache { return "Request Upgrade" }
        return "Queue Upgrade"
    }

    private func submitUpgrade(_ choice: UpgradeChoice) {
        do {
            let replacement = upgradeInput.trimmingCharacters(in: .whitespacesAndNewlines)
            switch choice.cache {
            case .local(let id):
                try store.enqueue(replacement, cache: id, replaces: choice.entry.key)
            case .remote(let peer, let id):
                guard let cache = peers.inventories[peer]?.first(where: { $0.id == id }) else {
                    throw AppError("The remote cache is unavailable.")
                }
                try peers.requestModelAction(.upgrade(replacement), entry: choice.entry, cache: cache, peer: peer)
            case .combined:
                return
            }
            upgrade = nil
        } catch { store.report(error) }
    }

    private func beginUpgrade(_ entry: Entry, cache: CacheSelection) {
        upgradeInput = ""
        upgrade = UpgradeChoice(entry: entry, cache: cache)
    }

    private var modelsPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Repos")
                .font(.title2.bold())
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
            switch selection {
            case .combined:
                combinedModels
            case .local(let id):
                if let cache = store.settings.caches.first(where: { $0.id == id }) {
                    models(in: .local(cache))
                }
            case .remote(let peer, let id):
                if let cache = peers.inventories[peer]?.first(where: { $0.id == id }) {
                    models(in: .remote(peer, cache))
                } else if #available(macOS 14, *) {
                    ContentUnavailableView("Cache unavailable", systemImage: "externaldrive.badge.exclamationmark")
                } else {
                    Label("Cache unavailable", systemImage: "externaldrive.badge.exclamationmark")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case nil:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var combinedModels: some View {
        List(store.modelIndex.combined) { model in
            combinedModelRow(model)
        }
        .accessibilityLabel("Models in All Caches")
    }

    @ViewBuilder private func combinedModelRow(_ model: CombinedEntry) -> some View {
        if model.caches.count > 1 {
            DisclosureGroup {
                ForEach(model.caches) { cache in
                    let location = cache.location(includingLocalHost: peers.hostName)
                    HStack {
                        Button {
                            revealCopy(model.entry, in: cache.id)
                        } label: {
                            Label(location, systemImage: "arrow.up.right")
                                .lineLimit(1)
                        }
                        .help("Go to \(model.entry.title) in \(location)")
                        Spacer()
                        sizeLabel(modelSize(model.entry, in: cache).map(ModelSize.label))
                        modelActions(model.entry, in: cache)
                    }
                    .buttonStyle(.borderless)
                    .contextMenu { modelContextMenu(model.entry, in: cache) }
                }
            } label: {
                HStack {
                    Text(model.entry.title).lineLimit(1)
                    Spacer()
                    sizeLabel(combinedSize(of: model))
                    copyMenu(for: model.entry, in: model.caches)
                }
                .contextMenu { modelContextMenu(model.entry) }
            }
        } else if let cache = model.caches.first {
            modelRow(model.entry, bytes: modelSize(model.entry, in: cache)) {
                Text(cache.location)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(cache.location)
                modelActions(model.entry, in: cache)
            }
            .contextMenu { modelContextMenu(model.entry, in: cache) }
        }
    }

    private func models(in cache: ModelCache) -> some View {
        var entries = store.modelIndex.entries(in: cache.id)
        let jump = modelJump?.cache == cache.id ? modelJump : nil
        if let jump, let index = entries.firstIndex(where: { $0.id == jump.entry }), index > 0 {
            let entry = entries.remove(at: index)
            entries.insert(entry, at: 0)
        }
        return List(entries) { entry in
            let highlighted = jump?.entry == entry.id
            modelRow(entry, bytes: modelSize(entry, in: cache)) {
                let copies = store.modelIndex.caches(containing: entry)
                if copies.count > 1 { copyMenu(for: entry, in: copies) }
                modelActions(entry, in: cache)
            }
            .contextMenu { modelContextMenu(entry, in: cache) }
            .listRowBackground(highlighted ? Color.accentColor.opacity(0.19) : nil)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
        }
        .accessibilityLabel("Models")
        .id(jump?.id)
    }

    private func copyMenu(for entry: Entry, in caches: [ModelCache]) -> some View {
        Menu {
            ForEach(caches) { cache in
                let location = cache.location(includingLocalHost: peers.hostName)
                Button {
                    revealCopy(entry, in: cache.id)
                } label: {
                    if selection == cache.id {
                        Label(location, systemImage: "checkmark")
                    } else {
                        Text(location)
                    }
                }
            }
        } label: {
            Label("\(caches.count)", systemImage: "square.on.square")
                .font(.caption)
                .monospacedDigit()
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Show \(caches.count) copies")
        .help(caches.map { $0.location(includingLocalHost: peers.hostName) }.joined(separator: "\n"))
    }

    private func selectCache(_ cache: CacheSelection) {
        selection = cache
        modelJump = nil
    }

    private func revealCopy(_ entry: Entry, in cache: CacheSelection) {
        guard store.modelIndex.entries(in: cache).contains(entry) else {
            store.message = "This copy of \(entry.title) is no longer available."
            return
        }
        selection = cache
        modelJump = ModelJump(cache: cache, entry: entry.id)
    }

    @ViewBuilder private func modelContextMenu(_ entry: Entry, in cache: ModelCache? = nil) -> some View {
        Button("Copy Name", systemImage: "doc.on.doc") {
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            clipboard.setString(entry.title, forType: .string)
        }
        if let cache { publisherChecksumAction(entry, in: cache) }
    }

    @ViewBuilder private func publisherChecksumAction(_ entry: Entry, in location: ModelCache) -> some View {
        if case .local(let cache) = location, entry.key.hasPrefix("file--"),
           store.verifiedEntries[cache.id]?.contains(entry.key) != true {
            Button("Verify Using Copied SHA-256") {
                guard let copied = NSPasteboard.general.string(forType: .string),
                      let checksum = VerificationTarget.publisherSHA256(copied) else {
                    store.report(AppError("Copy the publisher’s 64-character SHA-256 checksum first."))
                    return
                }
                store.verify(entry, in: cache, expectedSHA256: checksum)
            }
            .disabled(store.busy || !store.canWrite)
        }
    }

    @ViewBuilder private func modelActions(_ entry: Entry, in location: ModelCache) -> some View {
        switch location {
        case .local(let cache):
            let verifying = store.verifyingEntry(in: cache.id) == entry.key
            if !verifying, let repair = store.settings.repairs?[cache.id]?[entry.key] {
                Button("Fix") {
                    do { try store.enqueueRepair(entry, in: cache) }
                    catch { store.report(error) }
                }
                .disabled(!store.canWrite || !cache.available || store.repairingEntries(in: cache.id).contains(entry.key))
                .help("Download missing model files, including \(repair.missingFile)")
            } else if !verifying, store.verifiedEntries[cache.id]?.contains(entry.key) == true {
                verifiedBadge
            } else {
                Button(verifying ? "Verifying…" : "Verify") { store.verify(entry, in: cache) }
                    .disabled(verifying || store.busy || !store.canWrite)
            }
            repoActionMenu(entry, in: location)
                .disabled(store.busy || !store.canWrite)
        case .remote(let peer, let cache):
            let verifying = peers.isVerifying(entry.key, in: cache.id, on: peer)
            if !verifying, cache.repairable?.contains(entry.key) == true {
                Button("Fix") {
                    do { try peers.requestModelAction(.repair, entry: entry, cache: cache, peer: peer) }
                    catch { store.report(error) }
                }
                .disabled(peers.isRepairQueued(entry.key, in: cache, on: peer))
                .help("Download missing model files on \(peer.displayName)")
            } else if !verifying, cache.checksumVerification == true, cache.verified?.contains(entry.key) == true {
                verifiedBadge
            } else {
                Button(verifying ? "Verifying…" : "Verify") {
                    do { try peers.requestModelAction(.verify, entry: entry, cache: cache, peer: peer) }
                    catch { store.report(error) }
                }
                .disabled(verifying || cache.checksumVerification != true)
                .help(cache.checksumVerification == true ? "Verify checksums" : "Update the cache host to enable checksum verification")
            }
            repoActionMenu(entry, in: location)
        }
    }

    private func repoActionMenu(_ entry: Entry, in location: ModelCache) -> some View {
        Menu {
            switch location {
            case .local:
                Button("Upgrade") { beginUpgrade(entry, cache: location.id) }
                Button("Transfer…") { transfer = TransferChoice(entry: entry, source: location) }
                Divider()
                Button("Delete…", role: .destructive) { deletion = (entry, location) }
                    .disabled(entry.hfDeletionTarget == nil)
            case .remote(_, let cache):
                Button("Upgrade") { beginUpgrade(entry, cache: location.id) }
                    .disabled(cache.hub == nil)
                Button("Transfer…") { transfer = TransferChoice(entry: entry, source: location) }
                    .disabled(store.busy || !store.canWrite)
                Divider()
                Button("Delete…", role: .destructive) { deletion = (entry, location) }
                    .disabled(entry.hfDeletionTarget == nil || cache.cacheDeletion != true)
            }
        } label: {
            Label("Model Actions", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Model Actions")
    }

    private var verifiedBadge: some View {
        Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.green)
            .accessibilityLabel("Checksum verified")
            .help("Checksum verified")
    }

    private func modelSize(_ entry: Entry, in cache: ModelCache) -> Int64? {
        let bytes: Int64?
        switch cache {
        case .local(let cache): bytes = store.modelSizes[cache.id]?[entry.key]
        case .remote(_, let cache): bytes = cache.modelSizes?[entry.key]
        }
        return bytes.flatMap { $0 >= 0 ? $0 : nil }
    }

    private func combinedSize(of model: CombinedEntry) -> String? {
        let sizes = model.caches.compactMap { modelSize(model.entry, in: $0) }
        guard sizes.count == model.caches.count, let smallest = sizes.min(), let largest = sizes.max() else { return nil }
        let low = ModelSize.label(smallest)
        let high = ModelSize.label(largest)
        return low == high ? low : "\(low)–\(high)"
    }

    @ViewBuilder private func sizeLabel(_ label: String?) -> some View {
        if let label {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize()
                .help("Size of the cached model files")
        }
    }

    private func modelRow<Actions: View>(_ entry: Entry, bytes: Int64?, @ViewBuilder actions: () -> Actions) -> some View {
        HStack {
            Text(entry.title).lineLimit(1)
            Spacer()
            sizeLabel(bytes.map(ModelSize.label))
            actions()
        }
        .buttonStyle(.borderless)
    }

    private var transfersPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Transfers").font(.title2.bold())
                Spacer()
                Text(store.status).foregroundStyle(.secondary)
            }
            HStack {
                TextField("owner/model or HTTPS weights link", text: $input).onSubmit { enqueue() }
                DownloadDestinationPicker(store: store, peers: peers, selection: $downloadCache)
                    .fixedSize()
                Button("Queue") { enqueue() }.disabled(!store.canWrite || downloadCache == nil)
            }
            List {
                Section("On this Mac") {
                    let copies = store.copyActivities.reversed()
                    let jobs = store.settings.jobs
                    ForEach(copies.filter { $0.phase.isActive }, content: copyRow)
                    ForEach(jobs.filter { $0.status.isPending }) { job in JobRow(store: store, job: job) }
                    ForEach(copies.filter { !$0.phase.isActive }, content: copyRow)
                    ForEach(jobs.filter { !$0.status.isPending }) { job in JobRow(store: store, job: job) }
                }
                ForEach(peers.downloadQueues.keys.sorted { $0.displayName < $1.displayName }, id: \.self) { peer in
                    let jobs = peers.downloadQueues[peer] ?? []
                    if !jobs.isEmpty {
                        Section(peer.displayName) {
                            ForEach(jobs) { job in
                                DownloadQueueRow(title: job.title, operation: job.operation ?? "Download",
                                                 summary: "\(job.cacheName) · \(job.status.rawValue.capitalized)",
                                                 status: job.status, percent: job.percent, detail: job.detail ?? "") { status in
                                    peers.controlDownload(job, on: peer, to: status)
                                }
                            }
                        }
                    }
                }
            }

            if !store.message.isEmpty {
                HStack {
                    Text(store.message).font(.caption).textSelection(.enabled).lineLimit(3)
                    Spacer()
                    Button("Dismiss") { store.message = "" }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func copyRow(_ activity: CopyActivity) -> some View {
        TransferRow(title: activity.title, operation: activity.move ? "Move" : "Copy",
                    summary: "\(activity.route) · \(activity.phase.rawValue)", running: activity.phase.isActive,
                    percent: activity.percent, detail: activity.detail ?? "") { EmptyView() }
    }

    private func enqueue() {
        do {
            let feedback = try queueDownload(input, destination: downloadCache, store: store, peers: peers)
            store.message = feedback
            input = ""
        } catch { store.report(error) }
    }
}

private struct JobRow: View {
    @ObservedObject var store: Store
    let job: Job

    private var summary: String {
        let cache = store.settings.caches.first { $0.id == job.cache }
        let waitingForDrive = job.status == .queued && cache?.available == false
        let status = waitingForDrive ? "Waiting for drive" : job.status.rawValue.capitalized
        return (cache?.name ?? "Cache") + " · " + status
    }

    var body: some View {
        DownloadQueueRow(title: job.input, operation: (try? DownloadSource(job.input))?.operationLabel ?? "Download",
                         summary: summary, status: job.status, percent: store.progress(for: job),
                         detail: job.detail) { store.change(job.id, to: $0) }
    }
}

private struct DownloadQueueRow: View {
    let title: String
    let operation: String
    let summary: String
    let status: JobStatus
    let percent: Int?
    let detail: String
    let change: (JobStatus) -> Void

    var body: some View {
        TransferRow(title: title, operation: operation, summary: summary,
                    running: status == .downloading, percent: percent, detail: status == .failed ? detail : "") {
            if status == .downloading || status == .queued {
                Button("Pause") { change(.paused) }
            }
            if status == .paused || status == .failed {
                Button(status == .failed ? "Retry" : "Resume") { change(.queued) }
            }
            if status != .cancelled && status != .finished {
                Button("Cancel") { change(.cancelled) }
            }
        }
    }
}

private struct TransferRow<Controls: View>: View {
    let title: String
    let operation: String
    let summary: String
    let running: Bool
    let percent: Int?
    let detail: String
    @ViewBuilder let controls: () -> Controls
    @State private var showingError = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(1).help(title)
                Text("\(operation) · \(summary)").foregroundStyle(.secondary)
            }
            Spacer()
            if running {
                if let percent, (0...100).contains(percent) {
                    ProgressView(value: Double(percent), total: 100)
                        .frame(width: 75)
                    Text("\(percent)%").font(.caption).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            if !detail.isEmpty {
                Button("View Error") { showingError = true }
            }
            controls()
        }
        .buttonStyle(.borderless)
        .sheet(isPresented: $showingError) {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(operation) Failed").font(.headline)
                Text(title).textSelection(.enabled)
                ScrollView {
                    Text(detail)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                HStack {
                    Button("Copy Error") {
                        let clipboard = NSPasteboard.general
                        clipboard.clearContents()
                        clipboard.setString(detail, forType: .string)
                    }
                    Spacer()
                    Button("Done") { showingError = false }
                        .keyboardShortcut(.defaultAction)
                }
                .buttonStyle(.bordered)
            }
            .padding(20)
            .frame(minWidth: 560, idealWidth: 680, minHeight: 320, idealHeight: 420)
        }
    }
}

private struct CacheSidebar: View {
    @ObservedObject var store: Store
    @ObservedObject var peers: Peers
    let selection: CacheSelection?
    let select: (CacheSelection) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Caches")
                .font(.title2.bold())
                .padding(.horizontal, 18)
                .padding(.top, 18)
            List {
                cacheRow("All Caches", path: nil, available: true, freeBytes: nil, id: .combined)
                Section("Local caches") {
                    ForEach(store.settings.caches) { cache in
                        let available = cache.available
                        cacheRow(cache.name, path: cache.hub, available: available,
                                 freeBytes: available ? cache.freeBytes : nil, id: .local(cache.id))
                    }
                }
                if store.settings.sharing {
                    networkSections
                }
            }
            .listStyle(.sidebar)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var networkSections: some View {
        let invitations = peers.invitation.map { [$0] } ?? []
        let servers = Set(peers.nearby).union(peers.inventories.keys).union(invitations)
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        ForEach(servers, id: \.self) { peer in
            Section {
                if let caches = peers.inventories[peer] {
                    ForEach(caches) { cache in
                        cacheRow(cache.name, path: cache.hub, available: true,
                                 freeBytes: cache.freeBytes, id: .remote(peer, cache.id))
                    }
                    if caches.isEmpty {
                        Text("No available caches").foregroundStyle(.secondary)
                    }
                } else {
                    connectionControls(for: peer)
                }
            } header: {
                HStack(spacing: 6) {
                    Text(peer.displayName)
                        .lineLimit(1)
                    if let address = peers.ipv4(for: peer) {
                        Text(address)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        if servers.isEmpty {
            Text("Looking for peers…").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func connectionControls(for peer: PeerID) -> some View {
        if peers.invitation == peer {
            VStack(alignment: .leading, spacing: 6) {
                Text("Wants to share caches")
                    .font(.caption)
                HStack {
                    Button("Accept") { peers.approve(true) }
                    Button("Decline") { peers.approve(false) }
                }
                .buttonStyle(.borderless)
            }
        } else if peers.connecting[peer] != nil {
            Label("Connecting…", systemImage: "hourglass")
                .foregroundStyle(.secondary)
                .help("Waiting for the other Mac to connect or approve the invitation")
        } else if !peers.offersManualConnection(to: peer) {
            Label("Reconnecting…", systemImage: "hourglass")
                .foregroundStyle(.secondary)
        } else {
            Button(peers.connectionFailures.contains(peer) ? "Retry Connection" : "Connect") { peers.connect(peer) }
            if peers.connectionFailures.contains(peer) {
                Text("Connection did not complete. You can also try connecting from the other Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func cacheRow(_ name: String, path: String?, available: Bool, freeBytes: Int64?, id: CacheSelection) -> some View {
        Button {
            select(id)
        } label: {
            HStack(spacing: 8) {
                Label(name, systemImage: cacheIcon(for: id, available: available))
                    .lineLimit(1)
                if let path {
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if let freeBytes, freeBytes >= 0 {
                    Text("\(diskCapacity(freeBytes)) free")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
            .background(selection == id ? Color.accentColor.opacity(0.19) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(available ? (path ?? name) : "Drive unavailable · \(path ?? name)")
    }

    private func cacheIcon(for id: CacheSelection, available: Bool) -> String {
        if id == .combined { return "externaldrive.fill.badge.plus" }
        return available ? "externaldrive" : "externaldrive.badge.exclamationmark"
    }

    private func diskCapacity(_ bytes: Int64) -> String {
        let terabyte: Int64 = 1_000_000_000_000
        let gigabyte: Int64 = 1_000_000_000
        let unit = bytes >= terabyte ? terabyte : gigabyte
        let suffix = bytes >= terabyte ? "TB" : "GB"
        if (1..<100_000_000).contains(bytes) {
            let threshold = 0.1.formatted(.number)
            return "<\(threshold) GB"
        }
        let amount = Double(bytes) / Double(unit)
        return "\(amount.formatted(.number.precision(.fractionLength(0...1)))) \(suffix)"
    }
}

private struct TransferChoice: Identifiable {
    let id = UUID()
    let entry: Entry
    let source: ModelCache
}

private struct TransferSheet: View {
    let choice: TransferChoice
    @ObservedObject var store: Store
    @ObservedObject var peers: Peers
    @Environment(\.dismiss) private var dismiss
    @State private var selection: CacheSelection?
    @State private var move = false

    private var targets: [ModelCache] {
        let local = store.settings.caches
            .filter { $0.available && CacheSelection.local($0.id) != choice.source.id }
            .map(ModelCache.local)
        guard case .local = choice.source else { return local }
        let remote = peers.inventories
            .sorted { $0.key.displayName.localizedStandardCompare($1.key.displayName) == .orderedAscending }
            .flatMap { peer, caches in caches.map { ModelCache.remote(peer, $0) } }
        return local + remote
    }

    private var actionTitle: String {
        if case .remote = choice.source { return move ? "Request Move" : "Request Copy" }
        return move ? "Move" : "Copy"
    }

    var body: some View {
        let destinations = targets
        let target = destinations.first { $0.id == selection }
        let sourceAvailable = store.modelIndex.entries(in: choice.source.id).contains(choice.entry)
        VStack(alignment: .leading, spacing: 12) {
            Text("Transfer \(choice.entry.title)").font(.headline).textSelection(.enabled)
            Text("From \(choice.source.location(includingLocalHost: peers.hostName))")
                .foregroundStyle(.secondary)

            if destinations.isEmpty {
                Text("No destination caches are available.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(destinations, selection: $selection) { cache in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(cache.location(includingLocalHost: peers.hostName))
                        if let hub = cache.hubPath {
                            Text(hub).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .tag(cache.id)
                }
                .accessibilityLabel("Destination caches")
            }

            Picker("Operation", selection: $move) {
                Text("Copy").tag(false)
                Text("Move").tag(true)
            }
            .pickerStyle(.segmented)
            if move {
                Text("The source is removed after the destination installs the copy.")
                    .font(.caption)
            }

            HStack {
                if !sourceAvailable {
                    Text("The source model is unavailable.").foregroundStyle(.secondary)
                } else if store.busy {
                    Text("Wait for the current operation to finish.").foregroundStyle(.secondary)
                } else if selection != nil && target == nil {
                    Text("The selected cache is unavailable.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(actionTitle) { startTransfer() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil || !sourceAvailable || store.busy || !store.canWrite)
            }
        }
        .padding(20)
        .frame(width: 545, height: 365)
    }

    private func startTransfer() {
        guard store.canWrite, !store.busy,
              let target = targets.first(where: { $0.id == selection }),
              let source = store.modelIndex.caches(containing: choice.entry).first(where: { $0.id == choice.source.id }) else {
            return
        }
        switch (source, target) {
        case (.local(let cache), .local(let destination)):
            store.copy(choice.entry, from: cache, to: destination, move: move)
        case (.local(let cache), .remote(let peer, let destination)):
            peers.send(choice.entry, from: cache, to: peer, destination: destination, move: move)
        case (.remote(let peer, let cache), .local(let destination)):
            peers.request(choice.entry.key, from: cache, peer: peer, to: destination, move: move)
        case (.remote, .remote):
            return
        }
        dismiss()
    }
}

private struct AddCache: View {
    @ObservedObject var store: Store
    var added: (UUID) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var home = ""
    @State private var hub = ""
    @State private var error = ""

    var body: some View {
        Form {
            TextField("Display name", text: $name)
            HStack {
                TextField("HF_HOME", text: $home)
                Button("Choose…") { choose { home = $0 } }
            }
            HStack {
                TextField("Hub cache (defaults to HF_HOME/hub)", text: $hub)
                Button("Choose…") { choose { hub = $0 } }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add") {
                    do {
                        let folder = hub.isEmpty ? URL(fileURLWithPath: home).appendingPathComponent("hub").path : hub
                        added(try store.addCache(name: name, home: home, hub: folder))
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(home.isEmpty)
            }
        }.padding(22).frame(width: 560)
    }

    private func choose(_ setPath: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { setPath(url.path) }
    }
}
