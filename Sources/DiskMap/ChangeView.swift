import SwiftUI
import FSQScan

private extension GrowthReason {
    var label: String {
        switch self {
        case .measured: return ""
        case .added: return "새 경로"
        case .removed: return "사라진 경로"
        case .restored: return "접근 복구 포함"
        case .incomplete: return "읽기 오류 포함"
        case .uncertain: return "비교 불가"
        }
    }
}

struct ChangeView: View {
    let data: DiskSnapshot
    @ObservedObject var explorer: Explorer
    @Environment(\.dismiss) private var dismiss
    @State var pending: Bool
    @State private var showingHistory = false
    @State private var filter = 0
    @State private var days = 1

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
        .frame(width: 720, height: 520)
    }

    private var comparison: some View {
        let items = data.details.changes.filter { item in
            switch filter {
            case 1: return item.reason.comparable && item.delta > 0
            case 2: return item.regrew
            case 3: return !item.reason.comparable
            default: return true
            }
        }
        return VStack(alignment: .leading, spacing: 8) {
            if let scope = data.details.scope {
                HStack {
                    Text(verbatim: scope).lineLimit(1).truncationMode(.middle).font(.headline).help(scope)
                    Spacer()
                    Button("갱신 범위 열기") { open(scope) }
                }
            }
            if !data.details.compared {
                placeholder("첫 색인입니다. 다음 갱신부터 직전 색인과 비교합니다.")
            } else {
                Picker("변화 유형", selection: $filter) {
                    Text("전체").tag(0)
                    Text("용량 증가").tag(1)
                    Text("다시 증가").tag(2)
                    Text("읽기 범위 변경").tag(3)
                }.pickerStyle(.segmented).labelsHidden()
                Text(filterNote).font(.caption).foregroundStyle(.secondary)
                if data.details.changeCount > data.details.changes.count {
                    Text("변화량이 큰 100개 항목에서 표시합니다.").font(.caption)
                }
                if items.isEmpty {
                    placeholder(filter == 2 ? "최근 30일 안에 감소한 뒤 다시 증가한 기록이 없습니다." :
                                "비교한 항목 중 해당하는 변화가 없습니다.")
                } else {
                    List(items) { item in
                        HStack(spacing: 10) {
                            Image(systemName: icon(item)).foregroundStyle(item.reason.comparable ? Color.teal : .secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                pathLabel(item.path, under: data.details.scope ?? "", title: "갱신 범위 전체")
                                HStack {
                                    if item.reason.comparable {
                                        Text("\(byteText(item.before)) → \(byteText(item.after))")
                                    } else {
                                        Text("색인에 보이는 용량 \(byteText(item.before)) → \(byteText(item.after))")
                                    }
                                    if item.regrew { Text("다시 증가").foregroundStyle(.orange) }
                                    if !item.reason.label.isEmpty { Text(item.reason.label) }
                                }.font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if item.reason.comparable { delta(item.delta) }
                            if !item.removed {
                                Button(item.folder ? "열기" : "위치 보기") {
                                    open(item.folder ? item.path : parentDir(item.path))
                                }
                            }
                        }.padding(.vertical, 5)
                    }.listStyle(.plain)
                }
            }
        }.padding(18)
    }

    private var filterNote: String {
        switch filter {
        case 2: return "최근 30일 안에 용량 감소를 확인한 경로가 이번 갱신에서 다시 커졌습니다."
        case 3: return "읽을 수 있는 범위가 달라졌거나 불확실해 실제 증감에서 제외했습니다."
        default: return "직전 색인과 큰 하위 폴더까지 비교합니다. 상위 폴더 용량에는 하위 폴더가 포함됩니다."
        }
    }

    private func open(_ path: String) {
        dismiss()
        explorer.show(path)
    }

    private func icon(_ item: SizeChange) -> String {
        if !item.reason.comparable { return "exclamationmark.triangle" }
        if item.removed { return "minus.circle" }
        return item.folder ? "folder.fill" : "doc"
    }

    private func pathLabel(_ path: String, under scope: String, title: String) -> some View {
        let name = path == scope ? title : String(path.dropFirst(scope.count).drop(while: { $0 == "/" }))
        return Text(verbatim: name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(path)
    }

    private func delta(_ bytes: Int64) -> some View {
        Text((bytes > 0 ? "+" : bytes < 0 ? "−" : "") + byteText(abs(bytes)))
            .foregroundStyle(bytes > 0 ? Color.orange : .teal).monospacedDigit()
    }

    private var events: some View {
        let state = explorer.changes
        let paths = state.affectedChildren(of: data.path).sorted()
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: data.path).lineLimit(1).truncationMode(.middle).font(.headline)
            Text("주황색 점은 macOS가 이 폴더 안의 변경을 알렸다는 뜻입니다. 갱신하면 지도에 반영됩니다.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Toggle("변경된 항목 자동 갱신", isOn:$explorer.automaticRefreshEnabled)
                    .toggleStyle(.switch).controlSize(.small)
                Spacer()
                if let status = explorer.automaticRefreshStatus, explorer.automaticRefreshEnabled {
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Text("켜면 지도를 연 동안 변경을 모아 백그라운드에서 갱신합니다. 검토 창을 닫은 뒤 시작하며, 5만 항목을 넘거나 변경 범위가 불분명하면 직접 갱신해야 합니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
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
        let items = data.details.historyChanges.filter { $0.days == days }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: data.path).lineLimit(1).truncationMode(.middle).font(.headline).help(data.path)
                Spacer()
                if let root = explorer.index?.root, root != data.path {
                    Button("시작 폴더로 이동") { open(root) }
                }
            }
            Picker("오늘과 비교", selection: $days) {
                Text("어제 대비").tag(1)
                Text("7일 전 대비").tag(7)
                Text("30일 전 대비").tag(30)
                Text("날짜별 용량").tag(0)
            }.pickerStyle(.segmented).labelsHidden()
            Text("갱신한 날의 마지막 색인 기준입니다. 부분 갱신 시 상위 폴더 합계에는 이전 기록이 섞일 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
            if days == 0 {
                if data.details.history.isEmpty {
                    placeholder("이 폴더의 기록이 없습니다. 추적할 폴더를 선택하고 갱신해 보세요.")
                } else {
                    List(data.details.history.reversed()) { point in
                        HStack {
                            Text(point.day.formatted(date: .abbreviated, time: .omitted))
                            Spacer()
                            if point.regrew { Text("감소 후 다시 증가").font(.caption).foregroundStyle(.orange) }
                            Text(point.status.label).font(.caption).foregroundStyle(.secondary)
                            Text(byteText(point.bytes)).monospacedDigit()
                        }
                    }.listStyle(.plain)
                }
            } else if items.isEmpty {
                placeholder("오늘과 \(days)일 전에 모두 기록된 폴더 중 용량이 달라진 곳이 없습니다.")
            } else {
                Text("상위 폴더와 하위 폴더의 증감은 서로 겹칠 수 있습니다.").font(.caption).foregroundStyle(.secondary)
                List(items) { item in
                    HStack {
                        pathLabel(item.path, under: data.path, title: "현재 폴더 전체")
                        Spacer()
                        Text(item.reason.label).font(.caption).foregroundStyle(.secondary)
                        if item.reason.comparable { delta(item.delta) }
                        if item.path != data.path && item.reason != .removed && item.reason != .incomplete {
                            Button("열기") { open(item.path) }
                        }
                    }.padding(.vertical, 4)
                }.listStyle(.plain)
            }
        }.padding(18)
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
