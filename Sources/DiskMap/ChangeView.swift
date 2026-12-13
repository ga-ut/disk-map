import SwiftUI
import FSQScan

struct ChangeView: View {
    let data: DiskSnapshot
    @ObservedObject var explorer: Explorer
    @Environment(\.dismiss) private var dismiss
    @State var pending: Bool
    @State private var showingHistory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("용량 변화").font(.title2.weight(.semibold))
                Spacer()
                Picker("보기", selection: Binding(get: { showingHistory ? 2 : (pending ? 1 : 0) }, set: {
                    showingHistory = $0 == 2; pending = $0 == 1
                })) {
                    Text("최근 갱신").tag(0)
                    Text("변경 감지").tag(1)
                    Text("날짜별 기록").tag(2)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 304)
            }.padding(20)
            Divider()
            if showingHistory { history } else if pending { events } else { comparison }
            Divider()
            HStack {
                if let index = explorer.index {
                    Button("전체 갱신") { dismiss(); explorer.refreshItem(index.root) }
                        .disabled(explorer.scanning != nil)
                        .help(index.root)
                }
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
        }
        .frame(width: 655, height: 480)
    }

    private var comparison: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let scope = data.details.scope {
                Text(verbatim: scope).lineLimit(1).truncationMode(.middle).font(.headline).help(scope)
                Text("갱신한 항목과 바로 아래 폴더의 할당 용량을 직전 색인과 비교합니다.")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                if data.errors > 0 {
                    Text("읽지 못한 경로가 있어 용량이 작게 표시될 수 있습니다.").font(.caption).foregroundStyle(.orange)
                }
            }
            if !data.details.compared {
                placeholder("다음 갱신부터 변화량을 볼 수 있습니다.")
            } else if data.details.changes.isEmpty {
                placeholder("비교한 항목의 할당 용량이 그대로입니다.")
            } else {
                if data.details.changeCount > data.details.changes.count {
                    Text("변화량이 큰 항목 100개를 표시합니다.").font(.caption)
                }
                List(data.details.changes) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.removed ? "minus.circle" : item.folder ? "folder.fill" : "doc")
                            .foregroundStyle(item.removed ? Color.secondary : .teal)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.path == data.details.scope ? "갱신 범위 전체" : baseName(item.path))
                                .fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(item.path)
                            Text("\(byteText(item.before)) → \(byteText(item.after))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text((item.delta > 0 ? "+" : "−") + byteText(abs(item.delta)))
                            .foregroundStyle(item.delta > 0 ? Color.orange : .teal).monospacedDigit()
                        if item.folder && !item.removed {
                            Button("열기") { dismiss(); explorer.show(item.path) }
                        }
                    }.padding(.vertical, 5)
                }.listStyle(.plain).padding(.top, 12)
            }
        }.padding(18)
    }

    private var events: some View {
        let state = explorer.changes
        let paths = state.affectedChildren(of: data.path).sorted()
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: data.path).lineLimit(1).truncationMode(.middle).font(.headline)
            Text("지도를 연 뒤 macOS가 알려 준 변경입니다. 갱신한 범위만 지도에 반영됩니다.")
                .font(.caption).foregroundStyle(.secondary)
            if !explorer.monitoring || state.uncertain {
                Text("일부 변경을 확인할 수 없습니다. 최신 상태가 필요하면 전체 갱신을 선택하세요.")
                    .foregroundStyle(.orange)
            }
            if paths.isEmpty {
                placeholder(state.pending[data.path] != nil ? "현재 폴더에 변경이 있습니다." : "이 폴더에 감지된 변경이 없습니다.")
            } else {
                List(paths, id: \.self) { name in
                    HStack {
                        Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.orange)
                        Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("갱신") { dismiss(); explorer.refreshItem(joinPath(data.path, name)) }
                            .disabled(explorer.scanning != nil)
                    }.padding(.vertical, 4)
                }.listStyle(.plain)
            }
            if data.path != explorer.index?.root {
                Button("현재 폴더 갱신") { dismiss(); explorer.refreshItem(data.path) }
                    .disabled(explorer.scanning != nil)
            }
        }.padding(18)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: data.path).lineLimit(1).truncationMode(.middle).font(.headline)
            if explorer.index?.root == data.path {
                Text("오늘과 비교할 날짜에 모두 기록된 항목 중 용량이 달라진 폴더를 보여줍니다. 부분 갱신은 해당 범위만 반영합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let root = explorer.index?.root {
                HStack {
                    Text("시작 폴더에서 상위 폴더별 증감을 비교할 수 있습니다.").font(.caption)
                    Spacer()
                    Button("시작 폴더로 이동") { dismiss(); explorer.show(root) }
                }
            }
            if data.errors > 0 {
                Text("읽지 못한 경로가 있어 실제 용량과 다를 수 있습니다.").font(.caption).foregroundStyle(.orange)
            }
            if data.details.historyChanges.isEmpty && data.details.history.isEmpty {
                placeholder("아직 기록이 없습니다. 갱신할 때 시작 폴더와 바로 아래 폴더 최대 100개의 용량을 기록합니다.")
            } else {
                if data.details.historyChanges.isEmpty && data.path == explorer.index?.root {
                    Text("어제·7일 전·30일 전 기록과 비교할 수 있는 변화가 없습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                List {
                    ForEach([1, 7, 30], id: \.self) { days in
                        let items = data.details.historyChanges.filter { $0.days == days }.sorted { abs($0.delta) > abs($1.delta) }
                        if !items.isEmpty {
                            Section("\(days == 1 ? "어제" : "\(days)일 전") 대비 · \(items.count)개") {
                                ForEach(items) { item in
                                    HStack {
                                        Text(verbatim: item.path == data.path ? "전체 용량" : baseName(item.path))
                                            .fontWeight(item.path == data.path ? .semibold : .regular)
                                            .lineLimit(1).help(item.path)
                                        Spacer()
                                        Text((item.delta > 0 ? "+" : "−") + byteText(abs(item.delta)))
                                            .foregroundStyle(item.delta > 0 ? Color.orange : .teal).monospacedDigit()
                                    }
                                }
                            }
                        }
                    }
                    if !data.details.history.isEmpty {
                        Section("날짜별 마지막 색인 용량") {
                            ForEach(data.details.history.reversed()) { point in
                                HStack { Text(point.day.formatted(date: .abbreviated, time: .omitted)); Spacer(); Text(byteText(point.bytes)).monospacedDigit() }
                            }
                        }
                    }
                }.listStyle(.plain)
            }
        }.padding(18)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
