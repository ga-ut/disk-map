import Darwin
import Foundation
import FSQScan

// A directory name and an ignore rule alone aren't enough for bulk cleanup.
// Check for the tool's own output without following any marker symlinks.
enum BatchEvidence {
    static func verifies(_ item: CleanupItem) -> Bool {
        guard CleanupPlan.allows(item), let project = item.project, CleanupReview.marker(for:item) else { return false }
        func has(_ dir: String, _ names: [String]) -> Bool {
            names.contains { name in
                var info = stat()
                return lstat(joinPath(dir,name),&info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
                    info.st_uid == getuid() && info.st_flags & UInt32(SF_DATALESS) == 0
            }
        }
        if BuildOutput(item.id) != nil { return true } // marker(for:) verified the scoped layout.
        switch item.category {
        case .swift:
            // An already cleaned build tree can still hold dependency sources.
            guard let contents = try? FileManager.default.contentsOfDirectory(atPath:item.id),
                  Set(contents).isDisjoint(with:["checkouts","repositories","artifacts","manifest.pif"]) else { return false }
            return has(item.id,["build.db","workspace-state.json","debug.yaml","release.yaml"])
        case .rust: return has(item.id,[".rustc_info.json","CACHEDIR.TAG"])
        case .web: return has(item.id,["BUILD_ID","build-manifest.json","routes-manifest.json","app-build-manifest.json"])
        case .packages:
            if has(item.id,[".package-lock.json"]) {
                return matchingNpmLocks(item)
            }
            guard has(item.id,[".modules.yaml",".yarn-integrity",".yarn-state.yml",".bun-tag"]) else { return false }
            var dir = parentDir(item.id)
            while DiskIndex.contained(dir,in:project) {
                if has(dir,["package-lock.json","npm-shrinkwrap.json","pnpm-lock.yaml","yarn.lock","bun.lock","bun.lockb"]) {
                    return true
                }
                if dir == project { break }
                dir = parentDir(dir)
            }
            return false
        default: return false
        }
    }

    // Compare installed artifacts against the project lock, allowing omitted
    // optional dependencies. Local links and ambiguous layouts stay manual.
    private static func matchingNpmLocks(_ item: CleanupItem) -> Bool {
        struct Lock: Decodable {
            struct Package: Decodable, Equatable {
                let version: String?
                let integrity: String?
                let resolved: String?
            }
            let packages: [String:Package]
        }
        func read(_ path: String) -> Lock? {
            let fd = open(path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            defer { try? handle.close() }
            var s = stat()
            guard fstat(fd,&s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == getuid(),
                  s.st_flags & UInt32(SF_DATALESS) == 0, (1...8_388_608).contains(s.st_size),
                  let data = try? handle.read(upToCount:Int(s.st_size)), data.count == s.st_size,
                  let lock = try? JSONDecoder().decode(Lock.self,from:data) else { return nil }
            return lock
        }
        let parent = parentDir(item.id)
        guard let installed = read(joinPath(item.id,".package-lock.json")), !installed.packages.isEmpty,
              let pinned = read(joinPath(parent,"package-lock.json")) ?? read(joinPath(parent,"npm-shrinkwrap.json"))
        else { return false }
        // A locally added package can be missing from both locks. Check
        // direct children, including scoped packages, without following links.
        func isDirectory(_ path: String) -> Bool {
            var s = stat()
            return lstat(path,&s) == 0 && s.st_mode & S_IFMT == S_IFDIR &&
                s.st_uid == getuid() && s.st_flags & UInt32(SF_DATALESS) == 0
        }
        guard let children = try? FileManager.default.contentsOfDirectory(atPath:item.id) else { return false }
        for name in children where !name.hasPrefix(".") {
            let path = joinPath(item.id,name)
            guard isDirectory(path) else { return false }
            if name.hasPrefix("@") {
                guard let scoped = try? FileManager.default.contentsOfDirectory(atPath:path),
                      scoped.allSatisfy({ installed.packages["node_modules/" + name + "/" + $0] != nil &&
                          isDirectory(joinPath(path,$0)) }) else { return false }
            } else if installed.packages["node_modules/" + name] == nil { return false }
        }
        return installed.packages.allSatisfy { key, package in
            key.hasPrefix("node_modules/") && !key.split(separator:"/").contains("..") &&
                package.version?.isEmpty == false && package.integrity?.isEmpty == false &&
                package.resolved?.hasPrefix("https://registry.npmjs.org/") == true &&
                package == pinned.packages[key]
        }
    }

    // Only after verifying npm locks, allow a package's own configuration.
    static func packageConfig(_ item: CleanupItem, directory: String, file: Entry) -> Bool {
        guard item.category == .packages, file.kind == kindFile, file.name == ".pre-commit-config.yaml",
              parentDir(directory) == item.id, !baseName(directory).hasPrefix(".") else { return false }
        var info = stat()
        guard lstat(joinPath(item.id,".package-lock.json"),&info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return lstat(joinPath(directory,"package.json"),&info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    // Leave unfamiliar hidden settings and data for individual review.
    private static let generated: Set<String> = [
        ".bin",".package-lock.json",".modules.yaml",".pnpm",".cache",".yarn-integrity",
        ".yarn-state.yml",".bun-tag",".rustc_info.json",".fingerprint",".cargo-lock",
        ".build",".next",".gitignore",".gitattributes",".ds_store",".eslintrc",".editorconfig",
        ".github",".npmignore",".vite",".vite-temp",".pnpm-workspace-state-v1.json",
        ".lock",".buildsystem_debug",".buildsystem_release",".tsbuildinfo",".rscinfo",
        ".travis.yml",".nycrc",".nycrc.json",".eslintcache",".eslintignore",".babelrc",".jshintrc",
        ".nvmrc",".eslintrc.json",".eslintrc.js",".eslintrc.yml",".eslintrc.cjs",".gitkeep",
        ".browserslistrc",".prettierignore",".prettierrc",".prettierrc.js",".prettierrc.json",
        ".istanbul.yml",".markdownlint.jsonc",".markdownlint.yaml",".build-commit",".lintstagedrc"
    ]

    static func sensitive(_ name: String) -> Bool {
        guard name.first == "." || name.utf8.count >= 3 && name.suffix(18).contains(".") else { return false }
        let file = name.lowercased()
        if file.hasPrefix(".") { return !generated.contains(file) }
        return [".key",".p8",".p12",".pem",".keychain-db",".sqlite",".keystore",".ipa",".dmg",".pkg",".xcarchive",".mobileprovision"].contains { file.hasSuffix($0) }
    }
}
