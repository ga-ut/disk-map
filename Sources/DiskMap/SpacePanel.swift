import SwiftUI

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
                        Text("정리한 항목의 색인 용량  \(byteText(receipt.bytes))")
                        if let a = receipt.before, let b = receipt.after {
                            Text("해당 볼륨 여유 공간  \(byteText(a.free)) → \(byteText(b.free))  (\(SpaceReceipt.deltaText(receipt.delta)))")
                            if let current {
                                Text("지금 다시 측정한 차이  \(SpaceReceipt.deltaText(current.free - a.free))").fontWeight(.medium)
                            }
                        }
                        Text((receipt.permanent ? "" : "휴지통을 비우기 전에는 공간이 그대로일 수 있습니다. ") + "측정값에는 다른 앱의 쓰기와 APFS 공유 블록의 영향도 포함됩니다.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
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
