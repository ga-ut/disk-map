import SwiftUI

struct IndexLibraryView: View {
    let directory: URL
    let active: DiskIndex?
    let busy: Bool
    let open: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var items: [IndexLibraryItem] = []
    @State private var loading = true
    @State private var error: String?
    @State private var deleting: IndexLibraryItem?
    @State private var removing = false

    private var totalBytes: Int64 { items.reduce(0) { $0 + $1.bytes } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("저장된 색인").font(.title2.weight(.semibold))
                    Text("색인은 폴더의 용량 정보를 빠르게 여는 데 사용됩니다.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(byteText(totalBytes)).font(.title3.weight(.medium)).monospacedDigit()
                    Text("색인 \(items.count)개").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(20)
            Divider()
            Group {
                if loading {
                    ProgressView("색인 목록 불러오는 중")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "externaldrive").font(.largeTitle).foregroundStyle(.secondary)
                        Text("저장된 색인이 없습니다").font(.headline)
                        Text("폴더를 열면 색인이 여기에 표시됩니다.").font(.subheadline).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(items) { item in row(item) }
                        .listStyle(.inset)
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.bottom, 8)
            }
            Divider()
            HStack {
                Button(action: reload) { Label("새로 고침", systemImage: "arrow.clockwise") }
                    .disabled(loading || removing)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
        }
        .frame(minWidth: 620, minHeight: 430)
        .task { reload() }
        .confirmationDialog("색인을 정리할까요?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible,
            presenting: deleting) { item in
                Button("색인 및 보조 파일 삭제", role: .destructive) { remove(item) }
                Button("취소", role: .cancel) { deleting = nil }
            } message: { item in
                Text("\(item.path ?? "식별할 수 없는 색인 · \(item.id.prefix(8))")의 저장된 색인 파일과 SQLite 보조 파일을 삭제합니다. 원본 폴더의 파일은 삭제하지 않습니다.")
            }
    }

    @ViewBuilder private func row(_ item: IndexLibraryItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.isActive ? "folder.fill.badge.gearshape" : "externaldrive.fill")
                .font(.title3).foregroundStyle(item.isActive ? Color.accentColor : Color.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.path ?? "식별할 수 없는 색인 · \(item.id.prefix(8))")
                    .font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    .help(item.path ?? item.id)
                HStack(spacing: 10) {
                    Text(byteText(item.bytes))
                    Text(item.updated?.formatted(date: .abbreviated, time: .shortened) ?? "날짜 정보 없음")
                    if item.isActive { Text("사용 중").foregroundStyle(.tint) }
                }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 4)
            if let path = item.path {
                Button("열기") { open(URL(fileURLWithPath: path, isDirectory: true)) }
                    .buttonStyle(.bordered).disabled(busy || removing)
            }
            Button(role: .destructive) { deleting = item } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless).help("이 색인 정리")
            .disabled(item.isActive || busy || removing)
            .accessibilityLabel("색인 정리")
        }.padding(.vertical, 5)
    }

    private func reload() {
        loading = true
        error = nil
        let dir = directory, activeIndex = active
        Task.detached(priority: .utility) {
            do {
                let result = try IndexLibrary.load(directory: dir, active: activeIndex)
                await MainActor.run { items = result; loading = false }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; items = []; loading = false }
            }
        }
    }

    private func remove(_ item: IndexLibraryItem) {
        deleting = nil
        removing = true
        let dir = directory, activeIndex = active, isBusy = busy
        Task.detached(priority: .utility) {
            do {
                try IndexLibrary.remove(item, directory: dir, active: activeIndex, busy: isBusy)
                let result = try IndexLibrary.load(directory: dir, active: activeIndex)
                await MainActor.run { items = result; removing = false; error = nil }
            } catch {
                await MainActor.run { removing = false; self.error = error.localizedDescription }
            }
        }
    }

    private func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
