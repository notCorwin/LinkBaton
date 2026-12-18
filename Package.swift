// swift-tools-version: 6.1
import Foundation
import PackageDescription

let localHotspot = ProcessInfo.processInfo.environment["LOCAL_HOTSPOT_PATH"]
let hotspotDep: Package.Dependency =
  (localHotspot?.isEmpty == false)
  ? .package(path: localHotspot!)
  : .package(
    url: "https://github.com/notCorwin/Sequoia-Hotspot.git",
    revision: "c61dbcbca15696b56f14ac8960cbb5ac585d03af")
let hotspotCore: Target.Dependency = .product(name: "HotspotCore", package: "sequoia-hotspot")

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
// A standalone checkout may have an unrelated Shared directory next to it.
let useWorkspace = FileManager.default.fileExists(atPath: "\(root)/../mono")
  && FileManager.default.fileExists(atPath: "\(root)/../Shared/MacSupport/Package.swift")
let supportPath = useWorkspace ? "../Shared/MacSupport" : "Vendor/MacSupport"

let package = Package(
  name: "LinkBaton",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "LinkBatonCore", targets: ["LinkBatonCore"]),
    .executable(name: "LinkBaton", targets: ["LinkBaton"]),
  ],
  dependencies: [hotspotDep, .package(path: supportPath)],
  targets: [
    .target(name: "LinkBatonCore"),
    .executableTarget(
      name: "LinkBaton",
      dependencies: [
        "LinkBatonCore", hotspotCore,
        .product(name: "AppLifecycle", package: "MacSupport"),
        .product(name: "LoginItems", package: "MacSupport"),
      ]
    ),
    .testTarget(name: "LinkBatonTests", dependencies: ["LinkBatonCore"]),
  ]
)
