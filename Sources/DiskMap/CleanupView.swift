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

struct CleanupView: View {
    let store: DiskIndex
    let data: DiskSnapshot
    @ObservedObject var explorer: Explorer
    @ObservedObject var monitor: SpaceMonitor
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: CleanupModel
    @State private var tab = 0
    @State private var group: CleanupKind?
    @State private var project: String?
    @State private var candidates = false
    @State private var worktreesOnly = false
    @State private var query = ""
    @State private var pending: TrashRequest?
    @State private var proposal: CleanupProposal?
    @State private var changes = false
    @State private var readIssues = false
    @State private var selected: String?

    private var working: Bool { explorer.busy || model.loading }
    private var filter: CleanupFilter {
        CleanupFilter(group:group, project:project, query:query, tab:tab)
    }

    private struct CleanupFilter: Equatable {
        let group: CleanupKind?
        let project: String?
        let query: String
        let tab: Int
    }

    private func matching(_ catalog: CleanupCatalog) -> [CleanupItem] {
        catalog.items.filter { item in
            (group == nil || group == item.category) && (project == nil || item.project == project) &&
            (query.isEmpty || item.id.localizedCaseInsensitiveContains(query))
        }
    }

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
                if explorer.movingToTrash {
                    ProgressView().controlSize(.small)
                    Text("다시 검사한 뒤 선택한 항목을 처리하는 중…")
                } else if explorer.scanning != nil || (model.loading && model.catalog != nil) {
                    ProgressView().controlSize(.small)
                    Text("변경된 항목을 색인에 반영하는 중…")
                } else if let issue = model.issue { Text(issue).foregroundStyle(.orange).lineLimit(2).help(issue) }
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
                    Button("이 폴더 갱신") { model.pauseForRefresh(); explorer.refreshItem(data.path) }
                        .help("이전 색인에 없는 식별 정보를 얻기 위해 현재 폴더와 하위 항목만 다시 읽습니다.")
                        .disabled(working)
                }
                if model.progress != nil || model.remainingCount > 0 {
                    CleanupControl(model:model).disabled(working)
                }
                if model.movedCount > 0 {
                    Label("휴지통 이동 \(model.movedCount)개 · \(byteText(model.movedBytes))",systemImage:"checkmark.circle")
                        .foregroundStyle(.teal).help("이 창에서 옮긴 항목의 색인 용량입니다. 디스크 상태에서 여유 공간을 확인하세요.")
                }
                Button("증가 원인") { changes = true }.disabled(working)
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction).disabled(explorer.movingToTrash)
            }.font(.callout).padding(14)
        }
        .frame(width:860,height:596)
        .task {
            monitor.sample()
            model.open(store,scope:data.path,monitored:explorer.monitoring,guided:explorer.guidedCleanup)
        }
        .task(id:model.nextExpiry) {
            // No polling when idle. Batch nearby deadlines within one second.
            guard let deadline = model.nextExpiry else { return }
            while deadline.timeIntervalSinceNow > 0 {
                let seconds = min(600,max(1,deadline.timeIntervalSinceNow.rounded(.up)))
                do { try await Task.sleep(for:.seconds(seconds)) } catch { return }
            }
            if !Task.isCancelled { model.expire() }
        }
        .onDisappear { model.close() }
        .onChange(of:filter) { _ in
            if tab == 0, !working, let catalog = model.catalog { model.focus(matching(catalog)) }
        }
        .onChange(of:model.movedCount) { _ in
            selected = nil
            monitor.sample()
        }
        .sheet(isPresented:$changes) { ChangeView(data:data,explorer:explorer,pending:false) }
        .sheet(item:$proposal,onDismiss:{ monitor.sample() }) { selection in
            CleanupBatchView(proposal:selection,store:store,explorer:explorer,model:model)
        }
        .sheet(isPresented:$readIssues) { ReadIssueView(store:store, data:data, explorer:explorer) }
        .onChange(of:explorer.snapshot?.path) { next in if next != data.path { dismiss() } }
        .onChange(of:explorer.index?.url) { if $0 != store.url { dismiss() } }
        .alert("검토한 폴더를 휴지통으로 이동할까요?",isPresented:Binding(
            get:{ pending != nil },set:{ if !$0 { pending = nil } }),presenting:pending) { request in
                Button("취소",role:.cancel) {}
                Button("휴지통으로 이동",role:.destructive) { explorer.confirmTrash(request) }
            } message: { request in
                Text(verbatim:request.entry.path + "\n\n하위 항목을 포함합니다. 사용 여부와 변경 사항을 다시 검사한 뒤 이동합니다. 휴지통은 비우지 않습니다.")
            }
    }

    private func summary(_ catalog: CleanupCatalog) -> some View {
        let eligible = catalog.items.filter(model.isCandidate)
        return HStack(spacing:18) {
            stat("시동 디스크 여유",monitor.reading.map { byteText($0.free) } ?? "—")
            Divider().frame(height:34)
            stat("분류한 항목 \(catalog.items.count.formatted())개",byteText(catalog.items.reduce(0){ $0 + $1.bytes }))
            Divider().frame(height:34)
            stat("정리 후보 \(eligible.count.formatted())개",byteText(eligible.reduce(0){ $0 + $1.bytes }))
                .help("이전 후보를 포함한 마지막 검사 결과입니다. 실제 늘어나는 여유 공간과 다를 수 있습니다.")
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
        let matches = matching(catalog)
        let rows = candidates ? matches.filter(model.isCandidate) : matches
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
                        .help("마지막 검사에서 후보였던 항목을 표시합니다. 전체 검사 진행에는 영향을 주지 않습니다.")
                    Text("\(rows.count.formatted())개").font(.caption).foregroundStyle(.secondary)
                    if !model.previous.isEmpty {
                        Text("이전 결과 \(model.previous.count.formatted())개").font(.caption).foregroundStyle(.orange)
                            .help("변경 알림으로 현재 상태를 확정할 수 없는 항목입니다. 마지막 판정만 표시하고, 다시 검사하기 전에는 정리에 사용하지 않습니다.")
                    } else if !model.restored.isEmpty {
                        Text("최근 결과 \(model.restored.count.formatted())개").font(.caption).foregroundStyle(.secondary)
                            .help("이전에 검사한 결과를 재사용했습니다. 휴지통으로 옮기기 직전에 다시 검사합니다.")
                    }
                    Spacer()
                    if project != nil { Button("프로젝트 필터 해제") { project = nil } }
                    if model.progress != nil || (model.paused && model.remainingCount > 0) {
                        CleanupProgress(model:model)
                    } else if model.remainingCount > model.previous.count {
                        Text("미검사 \((model.remainingCount - model.previous.count).formatted())개").foregroundStyle(.secondary)
                    } else if model.remainingCount > 0 {
                        Text("검사 기록 \(model.recordedCount.formatted())개").foregroundStyle(.secondary)
                    } else if model.totalCount > 0 {
                        Label("검사 완료 \(model.totalCount.formatted())개",systemImage:"checkmark.circle")
                            .foregroundStyle(.teal)
                    }
                }.padding(11)
                Divider()
                if rows.isEmpty {
                    Text(candidates ? (model.progress == nil ? "검사를 통과한 정리 후보가 없습니다." : "정리 후보를 확인하고 있습니다.") : "이 범위에 일치하는 항목이 없습니다.")
                        .foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    List(rows) { item in itemRow(item) }.listStyle(.plain).buttonStyle(.borderless)
                }
                Divider()
                selectionBar(rows)
            }
        }
    }

    private func selectionBar(_ rows: [CleanupItem]) -> some View {
        let ready = rows.filter { CleanupPlan.eligible($0,review:model.reviews[$0.id]) }
        let expired = rows.filter { model.isCandidate($0) && model.reviews[$0.id]?.permit == nil &&
            model.displayedReview($0)?.batchEligible != false && CleanupPlan.allows($0) }
        let filtered = group != nil || project != nil || !query.isEmpty || candidates
        return HStack(spacing:12) {
            Image(systemName:"sparkles").font(.title2).foregroundStyle(.teal)
            VStack(alignment:.leading,spacing:3) {
                if !ready.isEmpty {
                    Text("자동 정리 대상 \(ready.count.formatted())개 · 최대 \(byteText(ready.reduce(0) { $0 + $1.bytes }))")
                        .font(.headline).monospacedDigit()
                    Text(filtered ? "필터에 맞는 항목만 검토합니다." : "큰 항목부터 선택합니다. 검토 후 직접 승인하세요.")
                } else if model.progress != nil {
                    Text("재생성 가능한 폴더를 검사하고 있습니다.").font(.headline)
                    Text("창을 닫아도 앱을 실행하는 동안 검사가 이어집니다.")
                } else if !expired.isEmpty {
                    Text("이전 후보 \(expired.count)개").font(.headline)
                    Text("다시 검사한 뒤 자동 정리에 포함할 수 있습니다.")
                } else {
                    Text("이 범위에서 자동으로 선택할 폴더가 없습니다.").font(.headline)
                    Text("사용 중이거나 용도가 불확실한 항목은 개별 검토에 남습니다.")
                }
            }.font(.caption).lineLimit(2)
            Spacer(minLength:0)
            if !expired.isEmpty && model.progress == nil {
                Button("이전 후보 재검사") { model.check(expired) }.disabled(working)
            }
            if !ready.isEmpty {
                Button("자동 정리 검토…") {
                    model.expire()
                    let plan = CleanupPlan(items:rows,reviews:model.reviews)
                    if !plan.permits.isEmpty {
                        proposal = CleanupProposal(plan:plan,scope:data.path,filtered:filtered)
                    }
                }.buttonStyle(.borderedProminent).disabled(working)
            }
        }.padding(.horizontal,14).padding(.vertical,10).background(Color.teal.opacity(0.055))
    }

    private func groupRow(_ kind: CleanupKind?,total:Int64,count:Int) -> some View {
        Button {
            group = kind; project = nil; selected = nil; query = ""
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
        let review = model.displayedReview(item)
        let stale = model.previous[item.id] != nil || (review?.assessment.risk == .candidate && review?.permit == nil)
        let expanded = selected == item.id
        return VStack(alignment:.leading,spacing:6) {
            HStack(spacing:10) {
                Button {
                    selected = expanded ? nil : item.id
                    if !expanded, review == nil, !working { model.focus([item]) }
                } label: {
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
                if stale {
                    Text(model.isCandidate(item) ? "이전 후보" : "재확인 필요")
                        .font(.caption.weight(.medium)).foregroundStyle(.orange)
                        .help("이전 검사 결과입니다. 이 항목만 다시 검사할 수 있습니다.")
                } else if let status = review?.assessment {
                    Text(status.risk.title).font(.caption.weight(.medium)).foregroundStyle(status.risk.color)
                        .help(status.reason)
                }
                Text(byteText(item.bytes)).monospacedDigit()
                Button(review == nil ? "검사" : "재검사") { selected = item.id; model.check([item]) }
                    .disabled(working)
                Button { dismiss(); explorer.locate(item.id) } label: { Image(systemName:"map") }
                    .help("지도에서 보기").accessibilityLabel("지도에서 보기")
            }
            if expanded {
                VStack(alignment:.leading,spacing:6) {
                    Text(verbatim:item.id).font(.caption).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    if stale, let review {
                        Text("이전 검사 \(review.inspectedAt.formatted(date:.abbreviated,time:.shortened)) · \(review.assessment.risk.title)")
                        Text(model.previous[item.id] != nil ? "최신 상태를 확인하려면 이 항목을 다시 검사하세요." :
                            "검사 확인 후 10분이 지났습니다. 휴지통으로 옮기려면 이 항목을 다시 검사하세요.").foregroundStyle(.orange)
                    } else if let review { Text(review.assessment.reason).foregroundStyle(review.assessment.risk.color) }
                    if !stale && model.restored.contains(item.id) {
                        Label("최근 검사 결과 · 이동 직전에 다시 확인합니다.",systemImage:"clock.arrow.circlepath")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(item.category.impact).foregroundStyle(.secondary)
                    HStack {
                        if item.category.buildOutput {
                            Text("재빌드 부담 \(item.cost) · 파일 \(item.files.formatted())개").font(.caption)
                                .help("파일 수와 할당 용량을 기준으로 추정합니다.")
                        }
                        Spacer()
                        Button("Finder") { explorer.reveal(item.id) }
                        Button("이 항목 갱신") { model.pauseForRefresh(); explorer.refreshItem(item.id) }.disabled(working)
                        if let permit = model.reviews[item.id]?.permit {
                            Button("휴지통으로 이동…") {
                                do { pending = try TrashRequest(store:store,entry:item.entry,permit:permit) }
                                catch { model.changed([item.id],index:store); model.issue = error.localizedDescription }
                            }.disabled(working)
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
                }.listStyle(.plain).buttonStyle(.borderless)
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
