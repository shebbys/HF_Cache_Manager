// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "HFCacheManager",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "HFCacheManager", resources: [.copy("cache_tools.py")])]
)
