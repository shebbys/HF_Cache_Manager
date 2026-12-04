# HF Cache Manager

Build a native Swift macOS application with these requirements.

1. Support multiple drives with independent HF_HOME directories and hub caches.
2. Download one item at a time. Support persistent queueing, pause, resume, and cancel. For an explicit upgrade, remove the selected old model only after the replacement downloads successfully.
3. Copy cache entries between local caches.
4. Verify models by loading them in Python, or with llama.cpp for GGUF.
5. Restore state after app restart.
6. Show status and quick queueing in the macOS menu bar. Accept owner/model names and direct GGUF or MLX file links.
7. Name the application HF Cache Manager.
8. Discover peer instances on the local network, list their caches, and support copying and moving cache entries between hosts.
