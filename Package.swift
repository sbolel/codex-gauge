// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CodexQuota",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "CodexQuota", targets: ["CodexQuota"])],
    targets: [
        .target(name: "QuotaCore"),
        .executableTarget(name: "CodexQuota", dependencies: ["QuotaCore"]),
        .testTarget(name: "QuotaCoreTests", dependencies: ["QuotaCore"]),
        .testTarget(name: "CodexQuotaTests", dependencies: ["CodexQuota", "QuotaCore"]),
    ]
)
