import SwiftUI
import FSQScan

struct TrashReviewView: View {
    let request: TrashRequest
    @ObservedObject var explorer: Explorer
    @Environment(\.dismiss) private var dismiss
    @State private var estimating = true
    @State private var estimate: ReclaimEstimate?

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Label("휴지통으로 이동할까요?",systemImage:"trash").font(.title2.weight(.semibold))
            Text(verbatim:request.entry.path).lineLimit(3).truncationMode(.middle)
                .help(request.entry.path).textSelection(.enabled)
            Divider()
            CleanupSpaceSummary(bytes:request.entry.bytes,estimate:estimate,permanent:false,
                                status:estimating ? "계산 중…" : nil)
            Divider()
            Text(request.entry.kind == kindDir ? "하위 항목까지 이동합니다. 휴지통은 비우지 않습니다." :
                 "선택한 원본 파일을 이동합니다. 휴지통은 비우지 않습니다.")
            if request.reviewedItem != nil {
                Text("이동 직전에 사용 여부와 변경 사항을 다시 검사합니다.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("휴지통으로 이동",role:.destructive) {
                    dismiss()
                    explorer.confirmTrash(request,estimate:estimate)
                }.disabled(explorer.busy)
            }
        }.padding(22).frame(width:560)
        .task(id:request.id) {
            let path = request.entry.path
            let inventory = await ReclaimInventory.preview([path])
            guard !Task.isCancelled else { return }
            estimate = inventory?.estimate(for:[path])
            estimating = false
        }
    }
}
