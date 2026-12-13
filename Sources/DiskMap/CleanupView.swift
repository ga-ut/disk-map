import SwiftUI
import FSQScan

private extension CleanupRisk {
    var title: String {
        switch self {
        case .candidate: return "정리 후보"
        case .review: return "확인 필요"
        case .busy: return "사용 중"
        case .protected: return "보호"
        case .unknown: return "판단 불가"
        }
    }
    var color: Color {
        switch self {
        case .candidate: return .green
        case .review: return .orange
        case .busy: return .red
        case .protected: return .blue
        case .unknown: return .secondary
        }
    }
}

@MainActor
private final class CleanupModel: ObservableObject {
    @Published var catalog: CleanupCatalog?
    @Published var reviews: [String:CleanupReview] = [:]
    @Published var issue: String?
    @Published var progress: String?
    private var job: Task<Void,Never>?

    func load(_ store: DiskIndex, scope: String) async {
        issue = nil
        let read = Task.detached(priority:.userInitiated) {
            try CleanupCatalog.load(store,scope:scope,cancelled:{ Task.isCancelled })
        }
        do {
            let result = try await withTaskCancellationHandler(operation:{ try await read.value },onCancel:{ read.cancel() })
            if !Task.isCancelled { catalog = result }
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    func cancel() { job?.cancel(); job = nil; progress = nil }

    func check(_ items: [CleanupItem], store: DiskIndex) {
        guard progress == nil, !items.isEmpty else { return }
        issue = nil; progress = "열린 파일 확인 중…"
        for item in items { reviews.removeValue(forKey:item.id) }
        job = Task.detached(priority:.utility) { [weak self] in
            do {
                let probe = try CleanupProbe.capture()
                let sims = items.contains { $0.category == .simulator } ? (try? SimulatorState.devices()) ?? [:] : [:]
                for (offset,item) in items.enumerated() {
                    try Task.checkCancellation()
                    await self?.update("검사 중  \(offset + 1) / \(items.count)  ·  \(item.entry.name)")
                    let result: CleanupReview
                    do { result = try CleanupReview.inspect(item,store:store,probe:probe,devices:sims) }
                    catch { result = .init(assessment:.init(risk:.unknown,reason:error.localizedDescription)) }
                    try Task.checkCancellation()
                    await self?.record(result, for:item.id)
                }
                await self?.update(nil)
            } catch {
                if !Task.isCancelled { await self?.fail(items) }
            }
        }
    }
    private func record(_ result: CleanupReview, for path:String) {
        if !Task.isCancelled { reviews[path] = result }
    }
    private func update(_ value:String?) { if !Task.isCancelled { progress = value } }
    private func fail(_ items:[CleanupItem]) {
        guard !Task.isCancelled else { return }
        issue = "열린 파일 목록을 확인하지 못했습니다. 잠시 후 다시 검사하세요."
        for item in items { reviews[item.id] = .init(assessment:.init(risk:.unknown,reason:issue!)) }
        progress = nil
    }
}

struct CleanupView: View {
    let store: DiskIndex
    let data: DiskSnapshot
    @ObservedObject var explorer: Explorer
    @ObservedObject var monitor: SpaceMonitor
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = CleanupModel()
    @State private var tab = 0
    @State private var group: CleanupKind?
    @State private var project: String?
    @State private var candidates = false
    @State private var worktreesOnly = false
    @State private var query = ""
    @State private var pending: TrashRequest?
    @State private var changes = false
    @State private var readIssues = false
    @State private var selected: String?

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:14) {
                VStack(alignment:.leading,spacing:4) {
                    Label("스마트 정리", systemImage:"sparkles").font(.title2.weight(.semibold))
                    Text(verbatim:data.path).lineLimit(1).truncationMode(.middle).help(data.path)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("도구",selection:$tab) {
                    Text("정리 항목").tag(0)
                    Text("개발 프로젝트").tag(1)
                    Text("디스크 상태").tag(2)
                }.pickerStyle(.segmented).labelsHidden().frame(width:335)
            }.padding(18)
            Divider()
            if tab == 2 {
                ScrollView {
                    SpacePanel(monitor:monitor,receipt:explorer.lastMove).frame(maxWidth:600).padding(24)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            } else if let catalog = model.catalog {
                summary(catalog)
                Divider()
                if tab == 0 { items(catalog) }
                else { projects(catalog) }
            } else if let message = model.issue {
                Text(message).foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ProgressView("저장된 색인에서 항목을 분류하는 중…")
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            Divider()
            HStack {
                if let progress = model.progress {
                    ProgressView().controlSize(.small)
                    Text(progress).lineLimit(1)
                    Button("검사 취소") { model.cancel() }
                } else if let issue = model.issue { Text(issue).foregroundStyle(.orange).lineLimit(2) }
                else if let catalog = model.catalog, tab != 2 {
                    Text("색인 갱신 \(catalog.updated.formatted(date:.abbreviated,time:.shortened))")
                        .help("최근 갱신 시각입니다. 부분 갱신 전의 다른 폴더 정보가 남아 있을 수 있습니다.")
                    ReadStatusButton(data:data, explorer:explorer) { readIssues = true }
                        .disabled(explorer.busy)
                    if catalog.truncated { Text("일부 항목만 표시 · 더 작은 폴더에서 확인하세요").foregroundStyle(.orange) }
                }
                Spacer()
                if data.path != "/", tab != 2,
                   model.catalog?.items.contains(where:{ $0.entry.inode == 0 && $0.category.buildOutput }) == true {
                    Button("이 폴더 갱신") { dismiss(); explorer.refreshItem(data.path) }
                        .help("이전 색인에 없는 식별 정보를 얻기 위해 현재 폴더와 하위 항목만 다시 읽습니다.")
                        .disabled(explorer.busy || model.progress != nil)
                }
                Button("증가 원인") { changes = true }
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }.font(.callout).padding(14)
        }
        .frame(width:860,height:596)
        .task { monitor.sample(); await model.load(store,scope:data.path) }
        .onDisappear { model.cancel() }
        .sheet(isPresented:$changes) { ChangeView(data:data,explorer:explorer,pending:false) }
        .sheet(isPresented:$readIssues) { ReadIssueView(store:store, data:data, explorer:explorer) }
        .onChange(of:explorer.snapshot?.path) { next in if next != data.path { dismiss() } }
        .onChange(of:explorer.scanning) { path in
            if path != nil { model.cancel(); dismiss() }
        }
        .alert("검토한 폴더를 휴지통으로 이동할까요?",isPresented:Binding(
            get:{ pending != nil },set:{ if !$0 { pending = nil } }),presenting:pending) { request in
                Button("취소",role:.cancel) {}
                Button("휴지통으로 이동",role:.destructive) { dismiss(); explorer.confirmTrash(request) }
            } message: { request in
                Text(verbatim:request.entry.path + "\n\n하위 항목을 포함합니다. 사용 여부와 변경 사항을 다시 검사한 뒤 이동합니다. 휴지통은 비우지 않습니다.")
            }
    }

    private func summary(_ catalog: CleanupCatalog) -> some View {
        let eligible = catalog.items.filter { model.reviews[$0.id]?.permit != nil }
        return HStack(spacing:18) {
            stat("시동 디스크 여유",monitor.reading.map { byteText($0.free) } ?? "—")
            Divider().frame(height:34)
            stat("분류한 항목 \(catalog.items.count.formatted())개",byteText(catalog.items.reduce(0){ $0 + $1.bytes }))
            Divider().frame(height:34)
            stat("검사한 정리 후보 \(eligible.count)개",byteText(eligible.reduce(0){ $0 + $1.bytes }))
                .help("검사한 항목의 색인 용량입니다. 실제 늘어나는 여유 공간과 다를 수 있습니다.")
            Spacer()
            TextField(tab == 0 ? "경로 검색" : "프로젝트 검색",text:$query)
                .textFieldStyle(.roundedBorder).frame(width:155)
        }.padding(.horizontal,18).padding(.vertical,12)
    }
    private func stat(_ title:String, _ text:String) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(text).font(.title3.weight(.semibold)).monospacedDigit()
        }
    }

    private func items(_ catalog: CleanupCatalog) -> some View {
        let matches = catalog.items.filter { item in
            (group == nil || group == item.category) && (project == nil || item.project == project) &&
            (query.isEmpty || item.id.localizedCaseInsensitiveContains(query))
        }
        let next = Array(matches.lazy.filter { model.reviews[$0.id] == nil }.prefix(10))
        let rows = candidates ? matches.filter { model.reviews[$0.id]?.permit != nil } : matches
        return HStack(spacing:0) {
            ScrollView {
                VStack(spacing:3) {
                    groupRow(nil, total:catalog.items.reduce(0){ $0 + $1.bytes },count:catalog.items.count)
                    ForEach(catalog.groups,id:\.kind) { value in
                        groupRow(value.kind,total:value.bytes,count:value.count)
                    }
                }.padding(8)
            }.frame(width:208).background(Color.primary.opacity(0.025))
            Divider()
            VStack(spacing:0) {
                HStack {
                    Toggle("정리 후보만",isOn:$candidates).toggleStyle(.checkbox)
                    Text("\(rows.count.formatted())개").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if project != nil { Button("프로젝트 필터 해제") { project = nil } }
                    Button(next.isEmpty ? (matches.isEmpty ? "검사할 항목 없음" : "검사 완료") : "큰 항목 \(next.count)개 검사") { model.check(next,store:store) }
                        .disabled(next.isEmpty || model.progress != nil || explorer.busy)
                }.padding(11)
                Divider()
                if rows.isEmpty {
                    Text(candidates ? "검사를 통과한 정리 후보가 없습니다." : "이 범위에 일치하는 항목이 없습니다.")
                        .foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    List(rows) { item in itemRow(item) }.listStyle(.plain)
                }
                Divider()
                Text("검사 시에만 사용 여부와 Git 상태 등을 확인합니다. 색인 용량은 실제 확보 용량과 다를 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary).padding(10)
            }
        }
    }

    private func groupRow(_ kind: CleanupKind?,total:Int64,count:Int) -> some View {
        Button {
            group = kind; project = nil; selected = nil; query = ""; candidates = false
        } label: {
            HStack(spacing:8) {
                Image(systemName:kind?.icon ?? "square.grid.2x2").foregroundStyle(Color.teal).frame(width:18)
                VStack(alignment:.leading,spacing:3) {
                    Text(kind?.rawValue ?? "전체 항목").fontWeight(group == kind ? .semibold : .regular)
                    Text("\(count.formatted())개 · \(byteText(total))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength:0)
            }.padding(8).contentShape(Rectangle())
                .background(group == kind ? Color.accentColor.opacity(0.14) : .clear, in:RoundedRectangle(cornerRadius:7))
        }.buttonStyle(.plain)
    }

    private func itemRow(_ item: CleanupItem) -> some View {
        let review = model.reviews[item.id]
        let expanded = selected == item.id
        return VStack(alignment:.leading,spacing:6) {
            HStack(spacing:10) {
                Button { selected = expanded ? nil : item.id } label: {
                    HStack {
                        Image(systemName:expanded ? "chevron.down" : "chevron.right").font(.caption).frame(width:11)
                        VStack(alignment:.leading,spacing:3) {
                            Text(item.entry.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Text(verbatim:parentDir(item.id)).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength:2)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(item.id)
                if let status = review?.assessment {
                    Text(status.risk.title).font(.caption.weight(.medium)).foregroundStyle(status.risk.color)
                        .help(status.reason)
                }
                Text(byteText(item.bytes)).monospacedDigit()
                Button(review == nil ? "검사" : "재검사") { selected = item.id; model.check([item],store:store) }
                    .disabled(model.progress != nil || explorer.busy)
                Button { dismiss(); explorer.locate(item.id) } label: { Image(systemName:"map") }
                    .help("지도에서 보기").accessibilityLabel("지도에서 보기")
            }
            if expanded {
                VStack(alignment:.leading,spacing:6) {
                    Text(verbatim:item.id).font(.caption).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    if let review { Text(review.assessment.reason).foregroundStyle(review.assessment.risk.color) }
                    Text(item.category.impact).foregroundStyle(.secondary)
                    HStack {
                        if item.category.buildOutput {
                            Text("재빌드 부담 \(item.cost) · 파일 \(item.files.formatted())개").font(.caption)
                                .help("파일 수와 할당 용량을 기준으로 추정합니다.")
                        }
                        Spacer()
                        Button("Finder") { explorer.reveal(item.id) }
                        Button("이 항목 갱신") { dismiss(); explorer.refreshItem(item.id) }.disabled(explorer.busy)
                        if let permit = review?.permit {
                            Button("휴지통으로 이동…") {
                                do { pending = try TrashRequest(store:store,entry:item.entry,permit:permit) }
                                catch { model.issue = error.localizedDescription }
                            }.disabled(model.progress != nil || explorer.busy)
                        }
                    }
                }.font(.callout).padding(10).background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:6))
            }
        }.padding(.vertical,6)
    }

    private func projects(_ catalog: CleanupCatalog) -> some View {
        let byProject = Dictionary(grouping:catalog.items.filter { $0.project != nil && $0.category.buildOutput },by:{ $0.project! })
        let groups = Dictionary(grouping:catalog.projects,by:\.repository)
        let visible = catalog.projects.filter { (!worktreesOnly || $0.linked) && (query.isEmpty || $0.path.localizedCaseInsensitiveContains(query)) }
        return VStack(spacing:0) {
            HStack {
                Toggle("연결된 워크트리만",isOn:$worktreesOnly).toggleStyle(.checkbox)
                Text("\(visible.count.formatted())곳").foregroundStyle(.secondary)
                Spacer()
                Text("저장소별 전체 크기 · 상위 프로젝트와 중첩될 수 있습니다.").foregroundStyle(.secondary)
            }.font(.callout).padding(12)
            Divider()
            if visible.isEmpty {
                Text("이 범위에 색인된 Git 프로젝트가 없습니다.").foregroundStyle(.secondary)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                List(visible) { value in
                    projectRow(value, items:byProject[value.path] ?? [], related:groups[value.repository] ?? [], byProject:byProject)
                }.listStyle(.plain)
            }
        }
    }

    private func projectRow(_ value:CleanupProject, items:[CleanupItem], related:[CleanupProject],
                            byProject:[String:[CleanupItem]]) -> some View {
        let repeated = Set(related.filter { $0.path != value.path }.flatMap { byProject[$0.path,default:[]].map(\.category) })
        let names = Set(items.map(\.category)).intersection(repeated).map(\.rawValue).sorted()
        let estimate = items.reduce(Int64(0)) { $0 + $1.bytes }
        return HStack {
            VStack(alignment:.leading,spacing:4) {
                HStack {
                    Image(systemName:value.linked ? "arrow.triangle.branch" : "folder.fill").foregroundStyle(.teal)
                    Text(baseName(value.path)).fontWeight(.semibold)
                    if related.count > 1 { Text("같은 저장소 \(related.count)곳").foregroundStyle(.secondary) }
                    Text("· \(byteText(value.bytes))").monospacedDigit()
                }
                Text(verbatim:value.path).lineLimit(1).truncationMode(.middle).font(.caption).textSelection(.enabled)
                Text("최근 활동 " + (value.activity?.formatted(date:.abbreviated,time:.shortened) ?? "확인 불가"))
                    .font(.caption).foregroundStyle(.secondary)
                    .help("색인에서 관찰한 가장 최근의 파일 변경과 폴더·Git 메타데이터 변경 시각입니다. 이전 색인은 폴더와 Git 시각만 사용합니다.")
                if !names.isEmpty {
                    Text("여러 작업 폴더에서 반복 · " + names.joined(separator:", ")).font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            VStack(alignment:.trailing,spacing:4) {
                Text("빌드·의존성 \(byteText(estimate))").monospacedDigit()
                if !items.isEmpty {
                    Text("재빌드 부담 " + (estimate >= 1_000_000_000 || items.contains { $0.cost == "높음" } ? "높음" :
                        estimate >= 100_000_000 || items.contains { $0.cost == "보통" } ? "보통" : "낮음"))
                        .font(.caption).foregroundStyle(.secondary)
                        .help("큰 빌드 폴더, 파일 수와 의존성 재설치 비용을 기준으로 한 추정입니다.")
                }
                HStack {
                    Button("항목 검토") { query = ""; group = nil; candidates = false; project = value.path; tab = 0 }
                        .disabled(items.isEmpty)
                    Button("열기") { dismiss(); explorer.show(value.path) }
                }
            }
        }.padding(.vertical,7)
    }
}
