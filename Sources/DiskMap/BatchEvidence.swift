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
        switch item.category {
        case .swift: return has(item.id,["build.db","workspace-state.json","debug.yaml","release.yaml"])
        case .rust: return has(item.id,[".rustc_info.json","CACHEDIR.TAG"])
        case .web: return has(item.id,["BUILD_ID","build-manifest.json","routes-manifest.json","app-build-manifest.json"])
        case .packages:
            guard has(item.id,[".package-lock.json",".modules.yaml",".yarn-integrity",".yarn-state.yml",".bun-tag"]) else { return false }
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
        guard name.first == "." || name.utf8.count >= 3 && name.suffix(12).contains(".") else { return false }
        let file = name.lowercased()
        if file.hasPrefix(".") { return !generated.contains(file) }
        return [".key",".p8",".p12",".pem",".keychain-db",".sqlite",".keystore"].contains { file.hasSuffix($0) }
    }
}
