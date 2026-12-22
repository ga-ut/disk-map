import Darwin
import Foundation
import FSQScan

/// Narrow targets inside build trees. Path recognition only drives the index.
/// Both inspection and the final move must verify the live tool layout.
enum BuildOutput {
    case swiftPM, swiftBuild, xcode

    init?(_ path: String) {
        switch baseName(path) {
        case "out" where path.hasSuffix("/.build/out"): self = .swiftBuild
        case "arm64-apple-macosx", "x86_64-apple-macosx":
            guard baseName(parentDir(path)) == ".build" else { return nil }
            self = .swiftPM
        case "Intermediates.noindex" where path.hasSuffix("/Build/Intermediates.noindex"): self = .xcode
        default: return nil
        }
        for component in path.lowercased().split(separator:"/") {
            if [".git",".trash","node_modules","checkouts","repositories","artifacts"].contains(component) ||
                component.hasSuffix(".app") || component.hasSuffix(".xcarchive") { return nil }
        }
    }

    var category: CleanupKind { self == .xcode ? .build : .swift }

    func verifies(_ item: CleanupItem) -> Bool {
        let path = item.id, parent = parentDir(path)
        guard let project = item.project, category == item.category,
              DiskIndex.contained(parentDir(parent), in:project) else { return false }
        func exists(_ dir: String, _ name: String, _ type: mode_t = S_IFREG) -> Bool {
            var s = stat()
            return lstat(joinPath(dir,name), &s) == 0 && s.st_mode & S_IFMT == type &&
                s.st_uid == getuid() && Int64(s.st_dev) == item.entry.device &&
                s.st_flags & UInt32(SF_DATALESS) == 0
        }
        if self == .xcode {
            return exists(parent,"Products",S_IFDIR) && exists(path,"XCBuildData",S_IFDIR)
        }
        guard exists(parentDir(parent),"Package.swift"),
              let names = try? FileManager.default.contentsOfDirectory(atPath:path) else { return false }
        if self == .swiftBuild {
            let known = ["CompilationCache.noindex","Intermediates.noindex","ModuleCache.noindex",
                         "PCH","Products","SDKExplicitPrecompiledModules","SDKStatCaches.noindex","v5"]
            return exists(parent,"manifest.pif") && exists(parent,"workspace-state.json") &&
                exists(path,"Intermediates.noindex",S_IFDIR) && exists(path,"Products",S_IFDIR) &&
                names.allSatisfy { known.contains($0) && exists(path,$0,S_IFDIR) }
        }
        return exists(parent,"build.db") && !names.isEmpty &&
            names.allSatisfy { ["debug","release"].contains($0) && exists(path,$0,S_IFDIR) &&
                exists(joinPath(path,$0),"description.json") }
    }
}
