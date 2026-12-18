// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Standalone apps carry just the modules they import.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
func contains(_ directory: String) -> Bool {
    FileManager.default.fileExists(atPath: root.appendingPathComponent(directory).path)
}
let modules = ["AppLifecycle", "LoginItems", "SettingsUI", "WindowAccess"].filter { contains("Sources/\($0)") }
let tested = modules.filter { contains("Tests/\($0)Tests") }

let package = Package(
    name: "MacSupport",
    platforms: [.macOS(.v13)],
    products: modules.map { .library(name: $0, targets: [$0]) },
    targets: modules.map { .target(name: $0) }
        + tested.map { .testTarget(name: "\($0)Tests", dependencies: [.byName(name: $0)]) }
)
