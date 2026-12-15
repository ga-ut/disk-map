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
        let retry = model.recheckTotal > 0
        let count = "\(model.recordedCount.formatted()) / \(model.totalCount.formatted())개"
        ProgressView(value:Double(retry ? model.rechecked : model.recordedCount),
                     total:Double(max(1,retry ? model.recheckTotal : model.totalCount)))
            .frame(width:80).accessibilityLabel(retry ? "재확인 진행률" : "전체 검사 진행률")
        if let progress = model.progress, !progress.hasPrefix("검사 중") && !progress.hasPrefix("재확인 중") {
            Text(progress).lineLimit(1).help(count)
        } else {
            Text(model.progress != nil ? model.progressText : "일시정지  " + count)
                .monospacedDigit().lineLimit(1)
                .help("전체 검사 기록 " + count + " · 재확인이 필요한 항목도 포함합니다.")
        }
    }
}

struct CleanupControl: View {
    @ObservedObject var model: CleanupModel

    var body: some View {
        if model.progress != nil {
            Button("일시정지",action:model.cancel)
        } else if model.remainingCount > 0 {
            Button(model.recordedCount == model.totalCount ? "이전 결과 재검사" : "이어서 검사",action:model.resume)
                .help("이전 결과와 아직 검사하지 않은 항목을 모두 확인합니다.")
        }
    }
}
