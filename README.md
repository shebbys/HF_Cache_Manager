# HF Cache Manager

Native SwiftUI app for managing Hugging Face caches on Apple silicon and Intel Macs running macOS 13 Ventura or later. Built with **GPT-6.2 Sol (High)**.

## Features

- **Peer-to-peer (distributed) cache management.** Each Mac manages its own caches and download queue. Discover peers on the local network, reconnect automatically to approved Macs, and share cache inventories and download progress over encrypted connections.
- **Manage caches across drives.** Add independent Hugging Face home and hub folders, see free space for each cache, and browse local and peer model sizes.
- **Find duplicate models.** Browse **All Caches** or a single cache, see how many copies exist, and jump to a specific copy by cache and Mac name.
- **Queue downloads to a chosen cache.** Download Hugging Face repositories and files linked in GGUF, MLX, Safetensors, or NPZ format. Send Hub downloads to a local drive or a connected peer, and pause, resume, cancel, or retry jobs in the persistent queue.
- **Quick queue from the menu bar.** Check activity and add a download from the macOS menu bar.
- **Copy and move cached models.** Choose a destination in the transfer sheet and track progress for copies, moves, and downloads in **Transfers**, with copyable error details.
- **Verify and repair models.** Check model files and their shards against published checksums with bounded memory. Use **Verify All** for a cache or **Fix** to fetch missing files for the affected revision.
- **Upgrade and delete models.** Keep the old entry until an upgrade finishes, queue updates with **Upgrade All**, or delete a Hugging Face repository from the selected cache.
- **Keep your setup across updates.** Restore cache settings, peer approvals, verification records, and the download queue after a restart, with a separate preferences backup.

## Build

Open this folder in Xcode as a Swift package, or build a launchable app with:

```sh
./build-app.sh
open "dist/HF Cache Manager.app"
```

Build the Intel version with `./build-app.sh release x86_64`. The app bundle is written to `dist/intel/HF Cache Manager.app` and requires macOS 13 or later. Set `SDKROOT` to use a specific macOS SDK.

## Setup

Create a Python 3.12 or newer environment. Install the Hugging Face CLI on each cache host for Hub downloads, verification, and removal. Standalone checksum verification uses Python’s standard library.

```sh
python3 -m venv .venv
.venv/bin/pip install huggingface_hub
```

In the app’s Settings, enter the absolute path to `.venv/bin/python`. The app loads the cache host’s shell profile before running tools and uses the selected cache for all Hugging Face paths. For gated repositories, log in with `hf auth login` in the selected `HF_HOME`, or export `HF_TOKEN` from your shell profile.

## Caches and downloads

- Add each drive’s `HF_HOME` with **Add Cache**. The hub defaults to `HF_HOME/hub`. Enter a custom hub path for an existing layout such as `HF_HOME/cache/hub`.
- Queue `owner/model` or an HTTPS link to a GGUF, MLX, Safetensors, or NPZ file. The menu bar icon shows status and opens the quick queue. Use the destination picker in either queue to choose a local cache or a connected peer cache. The peer runs its own queue and shares progress and results with all connected peers. Remote requests accept Hugging Face repos and Hub file links.
- Repository downloads use the Hugging Face cache format. Individual links have their own cache entries, allowing one GGUF quantization to replace another from the same repository. Queue items wait while their drive is unavailable.
- Pause and resume use the Hub’s partial-file support or an HTTP range request when the server supplies a strong ETag. Cancelled Hub repositories may retain reusable blobs. An upgrade removes the selected old entry after a successful download. Upgrades target a different entry.
- **Verify** streams files from disk in 1 MiB chunks and compares them with published checksums. For a Hugging Face cache snapshot, the app stages links to the model files and runs `hf cache verify` against the selected revision. It also checks that all shards of a cached model are present. Repositories may contain alternative model formats, configs, and evaluation files outside the check. For a standalone file, **Verify** uses its recorded Hugging Face download link or a saved publisher checksum. To supply a checksum, copy the publisher’s SHA-256, Control-click the model, and select **Verify Using Copied SHA-256**. The app saves the checksum after a successful check. Older load-test records need to be verified again.
- A green check indicates verification succeeded for the current files. The toolbar’s **Cache Actions** menu applies to the selected cache. **Verify All** checks unverified entries in sequence, prefers the current main snapshot, and reports files that need a publisher checksum. **Upgrade All** queues the latest snapshots for Hugging Face repository entries, preserves existing revisions, and skips standalone file links.
- Settings and the queue are saved per macOS account in `~/Library/Application Support/HF Cache Manager/state.json`, outside the app bundle.
- Cache names and paths, tool paths, and the sharing toggle are also backed up to `~/Library/Application Support/HF Cache Manager Backups/settings.json`. Open **Settings → Show Settings Backup in Finder** to locate the file and save an extra copy elsewhere. If the main state file goes missing or becomes unreadable, the app restores these preferences automatically. The backup omits the download queue and model files.

## Transfers

Use **Model Actions → Transfer** to copy or move an entry to another cache. **Model Actions → Delete** permanently removes a Hugging Face repo from that one cache using the host’s `hf cache rm` command. A remote delete requires approval on the host. An existing destination entry is kept intact and the transfer reports a conflict.

For network transfers, click the network icon in the manager toolbar on each Mac to turn sharing on. The slashed icon indicates sharing is off. Find the other Mac under **Caches**, select **Connect**, and click **Accept** under the requesting Mac’s name in the other Mac’s Caches pane. Select a cache under its host name to browse its models in the right pane. Use the model’s **Transfer** menu to send a local entry or request a copy or move from a remote cache. Remote **Verify** runs on the connected cache host. Remote **Upgrade** requests need approval on the cache host. Both Macs need a checksum-capable build for remote verification. Update both Macs to see remote cache paths and enable remote verification and upgrades. A network move removes the source only after the destination confirms installation. The app transfers the files over the LAN because the Hugging Face CLI has no cache-to-cache transfer command. Both Macs need temporary disk space for the transfer archive, and the destination needs additional room for the unpacked entry. Use sharing with peers you recognize on trusted networks.

With the updated app on both Macs, the first connection pins the peer’s certificate after approval. With network sharing enabled, the app automatically reconnects when it discovers a previously approved peer with the same certificate. Remote transfer and upgrade requests still ask the cache host for approval.

Peer connections use encrypted TCP over the local network. Install this build on both Macs to use peer sharing. Existing peer certificates and approvals are kept across the update.

## License

HF Cache Manager is available free for permitted noncommercial use under the [PolyForm Noncommercial License 1.0.0](LICENSE). Commercial use requires separate permission from the copyright holder. Models managed by the app are subject to their own licenses.
