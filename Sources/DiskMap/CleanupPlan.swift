import Foundation
import FSQScan

/// A proposal for the confirmation screen. Always pass the current reviews,
/// never the display-only fallback. Each move still requires live validation.
struct CleanupPlan {
    let permits: [CleanupPermit]
    let bytes: Int64

    // Ambiguous build/DerivedData folders and .gradle configuration stay manual.
    static func allows(_ item: CleanupItem) -> Bool {
        switch item.category {
        case .swift, .packages, .web, .rust: break
        case .build where BuildOutput(item.id) == .xcode: break
        default: return false
        }
        let path = item.id
        guard item.entry.kind == kindDir, item.entry.inode != 0,
              item.bytes > 0, (1...500_000).contains(item.files),
              let project = item.project, project.hasPrefix("/"), project != "/",
              path.hasPrefix(project + "/"), !path.contains("\\"),
              path.rangeOfCharacter(from:.controlCharacters) == nil,
              baseName(path) == item.entry.name else { return false }
        // These components also fail the live assessment. Reject a malformed
        // or inconsistent restored record before it enters the proposed list.
        for part in path.lowercased().split(separator:"/",omittingEmptySubsequences:false).dropFirst() {
            switch part {
            case "", ".", "..", ".git", ".trash", ".ssh", ".gnupg", ".aws": return false
            default: if part.hasSuffix(".app") { return false }
            }
        }
        return CleanupCatalog.category(path,folder:true,bytes:item.bytes) == item.category
    }

    static func unchanged(_ review: CleanupReview?, days: Int) -> Bool {
        guard days >= 1, let review, let modified = review.modified else { return false }
        return review.inspectedAt.timeIntervalSince(modified) >= Double(days) * 86_400
    }

    static func eligible(_ item: CleanupItem, review: CleanupReview?) -> Bool {
        guard let review, review.assessment.risk == .candidate, review.batchEligible != false, let permit = review.permit,
              permit.signature.count == 32, let modified = review.modified,
              modified.timeIntervalSince1970 > 0, unchanged(review,days:1),
              permit.item.entry.name == item.entry.name, CleanupReviewCache.matches(item,permit.item)
        else { return false }
        return allows(item)
    }

    init(items: [CleanupItem], reviews: [String:CleanupReview],
         excluded: Set<String> = [], targetBytes: Int64? = nil) {
        // The catalog normally contains only outermost matches. Group even
        // malformed overlaps defensively. A veto anywhere in a subtree also
        // prevents moving its parent. The slash keeps siblings independent.
        func prefix(_ path: String) -> String {
            path.lowercased() + (path.hasSuffix("/") ? "" : "/")
        }
        var rows = [(path:String, permit:CleanupPermit?)]()
        rows.reserveCapacity(items.count + excluded.count)
        for item in items {
            let review = reviews[item.id]
            rows.append((prefix(item.id), Self.eligible(item,review:review) ? review?.permit : nil))
        }
        for path in excluded { rows.append((prefix(path),nil)) }
        rows.sort { $0.path < $1.path }

        var ready = [CleanupPermit]()
        var i = 0
        while i < rows.count {
            let root = rows[i]
            var allowed = true
            i += 1
            while i < rows.count, rows[i].path.hasPrefix(root.path) {
                let other = rows[i]
                if other.permit == nil ||
                    (other.path == root.path && other.permit?.item.id != root.permit?.item.id) {
                    allowed = false
                }
                i += 1
            }
            if allowed, let permit = root.permit { ready.append(permit) }
        }
        ready.sort {
            let a = $0.item, b = $1.item
            return a.bytes == b.bytes ? a.id < b.id : a.bytes > b.bytes
        }

        var selected = [CleanupPermit]()
        var total: Int64 = 0
        for permit in ready {
            if let targetBytes, total >= targetBytes { break }
            guard permit.item.bytes <= Int64.max - total else { continue }
            selected.append(permit)
            total += permit.item.bytes
        }
        permits = selected
        bytes = total
    }
}
