import SwiftUI

// Only the status strip observes the queue while browsing the map.
struct BackgroundCleanupStatus: View {
    @ObservedObject var model: CleanupModel

    var body: some View {
        if model.progress != nil || (model.paused && model.remainingCount > 0) {
            Divider()
            HStack(spacing:10) {
                Label("스마트 정리",systemImage:"sparkles")
                CleanupProgress(model:model)
                Spacer()
                CleanupControl(model:model)
            }.font(.callout).controlSize(.small).padding(.horizontal,14).padding(.vertical,7)
        }
    }
}

struct CleanupProgress: View {
    @ObservedObject var model: CleanupModel

    var body: some View {
        let count = "\(model.completedCount.formatted()) / \(model.totalCount.formatted())개"
        ProgressView(value:Double(model.completedCount),total:Double(max(1,model.totalCount)))
            .frame(width:80).accessibilityLabel("전체 검사 진행률")
        if let progress = model.progress, !progress.hasPrefix("검사 중") {
            Text(progress).lineLimit(1).help(count)
        } else {
            Text((model.progress != nil ? "검사 중  " : "일시정지  ") + count)
                .monospacedDigit().lineLimit(1)
        }
    }
}

struct CleanupControl: View {
    @ObservedObject var model: CleanupModel

    var body: some View {
        if model.progress != nil {
            Button("일시정지",action:model.cancel)
        } else if model.remainingCount > 0 {
            Button("이어서 검사",action:model.resume)
        }
    }
}
