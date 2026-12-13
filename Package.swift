// swift-tools-version:5.10
import Foundation
import PackageDescription

// DuckDB comes from Homebrew (`brew install duckdb`). Apple Silicon → /opt/homebrew, Intel → /usr/local.
// Override with FSQ_DUCKDB_PREFIX=/path/to/prefix (must contain include/duckdb.h and lib/libduckdb.dylib).
let env = ProcessInfo.processInfo.environment
let guiOnly = env["FSQ_GUI_ONLY"] == "1"
let duckdbPrefix = env["FSQ_DUCKDB_PREFIX"]
    ?? ["/opt/homebrew", "/usr/local"].first { FileManager.default.fileExists(atPath: "\($0)/include/duckdb.h") }
    ?? "/opt/homebrew"

let products: [Product] = guiOnly
    ? [.executable(name: "GautDiskMap", targets: ["DiskMap"])]
    : [.executable(name: "gaut-fsq", targets: ["fsq"]),
       .executable(name: "GautDiskMap", targets: ["DiskMap"])]

let guiTargets: [Target] = [
    .target(name: "FSQScan"),
    .executableTarget(name: "DiskMap", dependencies: ["FSQScan"]),
    .testTarget(name: "DiskMapTests", dependencies: ["DiskMap"], path: "tests/DiskMapTests"),
]
let allTargets: [Target] = guiTargets + [
    .systemLibrary(name: "CDuckDB", path: "Sources/CDuckDB"),
    .executableTarget(
        name: "fsq",
        dependencies: ["CDuckDB", "FSQScan"],
        swiftSettings: [.unsafeFlags(["-Xcc", "-I\(duckdbPrefix)/include"])],
        linkerSettings: [
            .unsafeFlags(["-L\(duckdbPrefix)/lib", "-Xlinker", "-rpath", "-Xlinker", "\(duckdbPrefix)/lib"]),
            .linkedLibrary("duckdb"),
        ]
    ),
]

let package = Package(
    name: "gaut-fsq",
    platforms: [.macOS(.v13)],
    products: products,
    targets: guiOnly ? guiTargets : allTargets
)
