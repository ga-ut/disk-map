import SwiftUI

/// The index reports allocated bytes. Only the last column measures a change
/// in free space, and only after a move or deletion has finished.
struct CleanupSpaceSummary: View {
    let bytes: Int64
    let estimate: ReclaimEstimate?
    let permanent: Bool
    var status: String?
    var receipt: SpaceReceipt?

    private var forecast: String {
        if let status { return status }
        guard let estimate else { return "추정 불가" }
        return byteText(estimate.bytes)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:12) {
                metric("파일 집계 용량",byteText(bytes))
                    .help("색인에 기록된 파일 할당량의 합계입니다. 다른 파일과 공유하는 공간이 포함될 수 있습니다.")
                Divider().frame(height:34)
                metric(permanent ? "삭제 후 확보 예상" : "휴지통 비운 뒤 확보 예상",forecast)
                    .help("선택한 항목을 완전히 삭제하면 회수할 수 있을 것으로 예상하는 공간입니다.")
                Divider().frame(height:34)
                if let receipt {
                    metric("실제 여유 공간 변화",SpaceReceipt.deltaText(receipt.delta))
                } else if permanent {
                    metric("실제 여유 공간 변화","삭제 후 측정")
                } else {
                    metric("이동 직후 확보 예상",byteText(0))
                }
            }
            if status == nil && estimate?.uncertain == true {
                Label("공유 공간을 정확히 구분하기 어려워 실제 확보량과 다를 수 있습니다.",systemImage:"info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .accessibilityElement(children:.combine)
    }
}

struct CleanupSpaceReceipt: View {
    let receipt: SpaceReceipt

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            CleanupSpaceSummary(bytes:receipt.bytes,estimate:receipt.estimate,permanent:receipt.permanent,receipt:receipt)
            if let before = receipt.before, let after = receipt.after {
                Text("해당 볼륨 여유 공간  \(byteText(before.free)) → \(byteText(after.free))")
                    .monospacedDigit()
            }
            Text((receipt.permanent ? "" : "휴지통은 비우지 않았습니다. ") +
                 "실제 변화는 정리 전후의 차이로, APFS 스냅샷과 다른 앱의 작업에도 영향을 받습니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
}

struct SpacePanel: View {
    @ObservedObject var monitor: SpaceMonitor
    let receipt: SpaceReceipt?
    @State private var trash: String?
    @State private var counting = false
    @State private var count: Task<Void, Never>?
    @State private var current: DiskSpace?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let space = monitor.reading {
                VStack(alignment:.leading, spacing:7) {
                    HStack(alignment:.firstTextBaseline) {
                        Label("시동 디스크", systemImage:"internaldrive").font(.headline)
                        Spacer()
                        Text("여유 \(byteText(space.free))").font(.title2.weight(.semibold)).monospacedDigit()
                        Text("/ \(byteText(space.total))").foregroundStyle(.secondary)
                    }
                    ProgressView(value:space.filled).tint(monitor.low ? .orange : .teal)
                }
            }
            if let receipt {
                GroupBox {
                    VStack(alignment:.leading, spacing:8) {
                        HStack {
                            Text(receipt.permanent ? "선택 항목 영구 삭제 완료" : "휴지통 이동 완료").fontWeight(.semibold)
                            Spacer()
                            Text(receipt.time.formatted(date:.abbreviated,time:.shortened)).foregroundStyle(.secondary)
                        }
                        CleanupSpaceReceipt(receipt:receipt)
                        if let before = receipt.before, let current {
                            Text("정리 전부터 지금까지의 변화  \(SpaceReceipt.deltaText(current.free - before.free))")
                                .fontWeight(.medium)
                        }
                    }.padding(6)
                }
            }
            HStack {
                Button("내 휴지통 용량 확인") { measureTrash() }.disabled(counting)
                if counting { ProgressView().controlSize(.small) }
                if let trash { Text(trash).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("다시 측정") {
                    monitor.sample()
                    if let receipt { current = DiskSpace.sample(receipt.folder) }
                    if trash != nil { measureTrash() }
                }.disabled(counting)
            }
            Divider()
            Toggle("시동 디스크 여유 공간 감시", isOn:Binding(get:{ monitor.enabled },set:monitor.setEnabled))
                .toggleStyle(.switch)
            HStack {
                Stepper("알림 기준  \(monitor.threshold)GB 미만", value:Binding(get:{ monitor.threshold },set:monitor.setThreshold),in:1...500)
                    .fixedSize()
                if monitor.low { Label("공간 부족",systemImage:"exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            Text("감시를 켜면 창을 닫아도 메뉴 막대에서 1분마다 남은 용량만 확인합니다. 앱을 종료하면 감시가 끝납니다. 폴더를 다시 스캔하거나 파일을 자동으로 지우지 않습니다.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if !monitor.notice.isEmpty { Text(monitor.notice).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { monitor.sample() }
        .onChange(of:receipt?.id) { _ in current = nil }
        .onDisappear { count?.cancel() }
    }

    private func measureTrash() {
        count?.cancel()
        counting = true; trash = nil
        count = Task {
            let request = Task.detached(priority:.utility) {
                let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
                return try DiskSpace.trashSize(at:path)
            }
            do {
                let size = try await withTaskCancellationHandler(operation:{ try await request.value },
                                                                 onCancel:{ request.cancel() })
                trash = byteText(size)
            } catch { trash = error.localizedDescription }
            counting = false
        }
    }
}

struct SpaceMenu: View {
    @ObservedObject var monitor: SpaceMonitor
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if let space = monitor.reading { Text("시동 디스크 여유 \(byteText(space.free))") }
        Button("용량 지도 열기") {
            openWindow(id:"map")
            NSApp.activate(ignoringOtherApps:true)
        }
        Button("여유 공간 다시 확인") { monitor.sample() }
        Button("감시 끄기") { monitor.setEnabled(false) }
        Divider()
        Button("Gaut Disk Map 종료") { NSApp.terminate(nil) }
    }
}
