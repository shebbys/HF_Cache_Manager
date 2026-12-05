# HF Cache Manager

The model used for this project was **GPT-6.2 Sol (High)**.

This file defines the current product requirements and records known limitations. Use the current UI names and preserve existing cache contents, queue state, and peer trust when changing the app.

## Platform and tools

- Ship a native SwiftUI macOS app named **HF Cache Manager** for macOS 13.0 Ventura or later. Support Apple silicon and Intel Macs. Keep the Swift package deployment target and app bundle minimum version in sync.
- Use `./build-app.sh` for the native build and `./build-app.sh release x86_64` for the Intel build. The app bundles the Python helper and uses a configurable Python 3.12 or newer on each cache host.
- Run `hf download`, `hf cache verify`, and `hf cache rm` on the Mac that owns the selected cache. Use that account’s shell profile to resolve tools installed on its PATH. Prefer an executable `hf` next to the configured Python executable when available. Pass command arguments separately from shell code and apply the selected cache’s Hugging Face environment after startup files have loaded.

## Caches and window layout

- Support multiple mounted drives with independent `HF_HOME` and hub paths. Default a new hub path to `HF_HOME/hub` and accept explicit paths such as `HF_HOME/cache/hub`. Require absolute paths and reject overlapping hub folders.
- Keep **Caches** on the upper left, **Repos** on the upper right, and **Transfers** across the full width below. Show each cache’s hub path beside its name and its free capacity in GB or TB when available. Show repository rows in the right pane without repeating the selected cache’s name or path at the top.
- Group peer caches under their host names and show the host’s IPv4 address when available. Use the same cache row layout for local and peer caches. Display remote entries in **Repos** and route their actions to the owning host.
- Show cached model size in MB, GB, or TB. Within each cache entry, count a weight file once when several revisions refer to the same file. Use the host-reported sizes for peer entries.
- Put **All Caches** at the top of the sidebar. Build one index for the combined and individual cache views from available local caches and connected peer inventories. Group copies by cache-entry key and count each cache once. Update the index as entries and connections change, keep identically named entries in stable order, and publish changes when the index changes.
- Display a copy-count badge in both views when multiple caches contain an entry. Open a menu of **Cache Name · Mac Name** locations from the badge, including this Mac’s name. In **All Caches**, also make expanded copy locations clickable. On selection, open that cache and highlight the matching entry at the top. Offer **Copy Name** in the model row’s context menu.
- Put **Add Cache**, **Refresh**, the network sharing icon, and **Cache Actions** in the window toolbar. Scope **Verify All** and **Upgrade All** to the selected individual cache.

## Downloads and Transfers panel

- Accept `owner/model` and HTTPS weights links for GGUF, MLX, Safetensors, and NPZ. Offer a destination selector in both the main window and the macOS menu bar’s quick queue. Show the host’s status in the menu bar.
- Run one download at a time per host. Save queue state and destination before starting work. Support pause, resume, cancel, and retry of failed downloads. Leave jobs for unavailable drives queued and continue with eligible jobs. Resume eligible Hugging Face partial downloads and use an HTTP range request for other HTTPS downloads when a strong ETag is available.
- Let users queue Hugging Face repositories and recognized Hub file links directly on a trusted peer. That peer owns the queue, runs the download in the chosen cache, accepts download controls, and shares status, progress, and results with connected peers. Use the bundled helper for third-party HTTPS downloads queued locally. Give individually downloaded files their own cache entries.
- Label rows **HF Download**, **Download**, **Copy**, or **Move**. Keep active local operations prominent. Show download percentages when available and show the route, phase, and progress for copies and moves. Report network transfer progress at both endpoints and keep an approval-request row visible on the requesting Mac.
- Offer **View Error** and **Copy Error** for failed rows with diagnostics. Keep up to 32 KiB of recent subprocess output and indicate truncation. Redact recognized tokens, authorization values, and sensitive URL components before sharing download errors with peers. Give a clear cache-host error when the app cannot launch `hf`.

## Verification and repair

- Verify model integrity with publisher checksums using bounded-memory file reads, including for models larger than RAM. Check model artifacts and their required shards. Exclude evaluation data, documentation, and unrelated repository files from the required set.
- Prefer the cached main snapshot with weights and fall back to other cached revisions with weights. Account for weight symlinks, cached tree manifests, and available shared blobs. Stage links to the relevant files and use `hf cache verify` for Hub-backed models. For a standalone file with a publisher SHA-256, let users supply it through **Verify Using Copied SHA-256** and save it after a successful check.
- Start verification directly from the row and report errors in the window. While an entry is being checked, show a disabled **Verifying…** control for that copy, including on peers. Show a green check when the saved verification matches the current files. Restore **Verify** after a failed check unless the entry has a recorded missing-file repair. **Verify All** checks unverified entries in sequence.
- When a check identifies a missing model file in a cached Hub repository, record the cache, entry, revision, and missing path and show **Fix**. Queue the same repository on its owning host with `hf download --revision <commit>` so the repair targets the affected snapshot. Reuse cached files and avoid duplicate repair jobs. Keep **Fix** available if the repair fails. When the missing file is restored, offer **Verify** for a fresh checksum check.

## Model actions

- Put **Upgrade**, **Transfer…**, and **Delete…** in each model’s action menu. An explicit **Upgrade** takes a different repository or weights link and downloads it into the selected cache before removing the old entry. Keep the old entry if the replacement fails. **Upgrade All** queues current snapshots for cached Hub repositories, keeps existing revisions, and skips standalone file entries and repositories already queued.
- Allow **Delete…** for Hugging Face repository entries. Confirm the action and use `hf cache rm` with the selected hub path. Leave copies in other caches intact. Reject deletion when a pending download would conflict or the CLI cannot reliably select the intended repository.
- Use a persistent destination sheet for **Transfer…**, with cache and host names, paths when available, and an explicit **Copy** or **Move** choice. Keep the sheet and valid selection through inventory refreshes. Require an available destination at submission. Support local-to-local transfers, sending a local entry to a peer, and requesting a peer entry into a local cache.
- Preserve the repository’s directory structure, refs, snapshots, and relative symlinks when copying cached files. Stage the destination entry before installing it and reject an existing entry with the same key. Keep the source on **Copy**. On **Move**, remove it only after installation succeeds, including receipt of the destination’s acknowledgment for a network transfer. Use filesystem copying locally and tar archives for peer transfers.

## Peer discovery, trust, and state

- Use the toolbar’s network icon to enable or disable Bonjour discovery and peer services. Carry peer communication over encrypted TCP. Approve a new peer on first connection and persist its certificate fingerprint. Automatically reconnect known peers with the same identity and expose **Connect** after an unresponsive period.
- Run remote operations on the cache owner. Trusted connections can request verification, downloads, and repairs without a new approval prompt. The source host approves incoming pull requests, and the cache host approves remote upgrades and deletions. Preserve compatibility with saved settings and older peer messages as fields and capabilities evolve.
- Store per-user state atomically at `~/Library/Application Support/HF Cache Manager/state.json`. Keep cache definitions, tools, sharing and trust settings, the download queue, verification records, and missing-file repair records across app updates and restarts. On restart, return interrupted active downloads to the queue and preserve paused jobs.
- Keep peer identity files in `~/Library/Application Support/HF Cache Manager Peer Identity/`. Save a preferences backup at `~/Library/Application Support/HF Cache Manager Backups/settings.json` and expose **Show Settings Backup in Finder**. Restore readable preferences or the backup when the main state is unavailable. Preserve an unreadable state file when recovering preferences. The backup covers preferences, verification records, and trust entries. The main state carries the queue and repair records.

## Known limitations

- Transfers copy the repository directory. Xet blobs stored in the hub-wide `blobs/` directory stay outside that transfer. A local copy can retain unresolved links if the destination lacks those blobs, and a peer copy rejects archive links that escape the repository. Keep this limitation visible when changing cache copy or move behavior.
- Network transfers require space for temporary archives and the destination entry. Copy and move history is kept for the current app session. Durable pause, resume, and retry controls apply to downloads.
- A checksum badge applies to the checked files in that cache. A destination copy earns its own verification result.
