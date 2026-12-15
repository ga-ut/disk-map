import SwiftUI
import QuickLook
import FSQScan

@main
struct DiskMapApp: App {
    @StateObject private var explorer = Explorer()
    @StateObject private var monitor = SpaceMonitor()
    var body: some Scene {
        Window(Bundle.main.bundleIdentifier == "com.ga-ut.fsq.diskmap.dev" ? "Gaut Disk Map Dev" : "Gaut Disk Map", id: "map") {
            ExplorerView(explorer: explorer)
                .environmentObject(monitor)
                .onAppear { explorer.launch() }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in
                    explorer.cleanup.flushForExit()
                }
        }
        .defaultSize(width: 1060, height: 690)
        .commands {
            CommandGroup(after: .newItem) {
                Button("폴더 열기…", action: explorer.choose).keyboardShortcut("o")
                    .disabled(explorer.movingToTrash)
                Button("선택 항목 또는 현재 폴더 갱신", action: explorer.rescan).keyboardShortcut("r")
                    .disabled(explorer.snapshot == nil || explorer.busy)
            }
            CommandMenu("탐색") {
                Button("뒤로", action: explorer.back).keyboardShortcut("[")
                    .disabled(!explorer.canGoBack)
                Button("앞으로", action: explorer.forward).keyboardShortcut("]")
                    .disabled(!explorer.canGoForward)
                Button("상위 폴더", action: explorer.up).keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(!explorer.canGoUp)
                Divider()
                Button("색인 검색…") { explorer.showingSearch = true }.keyboardShortcut("f")
                    .disabled(explorer.snapshot == nil)
                Button("스마트 정리…") { explorer.showingCleanup = true }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .disabled(explorer.snapshot == nil || !explorer.canStartCleanup)
                Button("홈 폴더 검사", action: explorer.startHomeCleanup)
                    .disabled(!explorer.canStartCleanup)
                Button("다른 폴더 검사…", action: explorer.chooseCleanup)
                    .disabled(!explorer.canStartCleanup)
                Button("디스크 상태 및 알림…") { explorer.showingReceipt = true }
                Button("읽기 상태…") { explorer.showingReadIssues = true }
                    .disabled(explorer.snapshot == nil || explorer.busy)
                Button("훑어보기") {
                    if let entry = explorer.selectedEntry { explorer.preview(entry) }
                }.keyboardShortcut(.space, modifiers: [])
                    .disabled(!explorer.canPreview)
                Button("Finder에서 보기") { explorer.reveal() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(explorer.snapshot == nil)
                Button("휴지통으로 이동…") {
                    if let entry = explorer.selectedEntry { explorer.requestTrash(entry) }
                }.keyboardShortcut(.delete, modifiers: .command)
                    .disabled(!explorer.canPreview || explorer.busy)
            }
        }
        MenuBarExtra(isInserted: Binding(get: { monitor.enabled }, set: monitor.setEnabled)) {
            SpaceMenu(monitor: monitor)
        } label: {
            Image(systemName: monitor.low ? "exclamationmark.triangle.fill" : "internaldrive")
                .accessibilityLabel("Gaut Disk Map")
        }
    }
}

struct ExplorerView: View {
    @ObservedObject var explorer: Explorer
    @EnvironmentObject private var monitor: SpaceMonitor
    @State private var library = false
    @State private var duplicates = false
    private enum ChangeTab: String, Identifiable {
        case comparison, events
        var id: String { rawValue }
    }
    @State private var changes: ChangeTab?

    private var content: some View {
        VStack(spacing: 0) {
            if explorer.snapshot != nil, monitor.low, let sample = monitor.reading {
                HStack {
                    Label("시동 디스크 여유 공간 \(byteText(sample.free))", systemImage: "exclamationmark.triangle.fill")
                    Spacer()
                    Button("디스크 상태") { explorer.showingReceipt = true }
                }.padding(10).background(.orange.opacity(0.13))
            }
            if let data = explorer.snapshot {
                browser(data)
                if !explorer.showingCleanup && !explorer.busy {
                    BackgroundCleanupStatus(model:explorer.cleanup)
                }
                if let target = explorer.scanning {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: (explorer.preparingCleanup ? "스마트 정리 · " : "") + target.path)
                                .lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(.secondary)
                            scanProgress
                        }
                        Button("취소", action: explorer.cancel)
                    }.font(.caption).padding(.horizontal, 14).padding(.vertical, 8)
                }
            } else if let folder = explorer.scanning {
                Spacer()
                Text(folder.path == "/" ? "시동 디스크 스캔 중" : "“\(folder.lastPathComponent)” 스캔 중").font(.title3).padding(.top, 12)
                scanProgress.frame(maxWidth: 440).padding(.vertical, 12)
                if explorer.preparingCleanup {
                    Text("지도가 준비되면 스마트 정리에서 후보를 자동으로 검사합니다.").foregroundStyle(.secondary)
                }
                if folder.path == "/" { Text("시스템 볼륨의 보조 마운트와 다른 디스크는 제외합니다.").font(.caption) }
                Button("취소", action: explorer.cancel).padding(.top, 6)
                Spacer()
            } else if explorer.loadingFirstPage {
                Spacer()
                ProgressView(explorer.preparingCleanup ? "스마트 정리 준비 중…" : "지도 여는 중…")
                Button("취소", action: explorer.cancel).padding(.top, 12)
                Spacer()
            } else {
                OnboardingView(explorer: explorer)
            }
        }
        .frame(minWidth: 740, minHeight: 470)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .quickLookPreview($explorer.previewURL)
    }

    private var tools: some View {
        content.toolbar {
            ToolbarItemGroup(placement: .navigation) {
                if explorer.snapshot != nil {
                    Button(action: explorer.back) { Label("뒤로", systemImage: "chevron.left") }
                        .disabled(!explorer.canGoBack).help("뒤로 (⌘[)")
                    Button(action: explorer.forward) { Label("앞으로", systemImage: "chevron.right") }
                        .disabled(!explorer.canGoForward).help("앞으로 (⌘])")
                }
            }
            ToolbarItemGroup {
                if explorer.snapshot != nil {
                    Button { explorer.showingCleanup = true } label: {
                        HStack(spacing: 5) { Image(systemName: "sparkles"); Text("스마트 정리") }
                    }.disabled(!explorer.canStartCleanup).help("현재 폴더에서 정리 후보 찾기 (⇧⌘K)")
                    Button { explorer.showingSearch = true } label: { Label("색인 검색", systemImage: "magnifyingglass") }
                        .disabled(explorer.preparingCleanup).help("색인에서 파일·폴더 검색 (⌘F)")
                    Button { duplicates = true } label: { Label("중복 파일", systemImage: "doc.on.doc") }
                        .disabled(explorer.busy).help("현재 폴더에서 중복 파일 찾기")
                }
                Button { library = true } label: { Label("저장된 색인", systemImage: "externaldrive") }
                    .disabled(explorer.movingToTrash || explorer.preparingCleanup).help("저장된 색인 관리")
                if explorer.snapshot != nil {
                    Button { changes = .comparison } label: {
                        Label("용량 변화", systemImage: explorer.changes.isEmpty ? "chart.bar" : "chart.bar.fill")
                    }.disabled(explorer.preparingCleanup).help("이전 색인과 비교하고 변경된 항목 확인")
                }
                Button(action: explorer.choose) { Label("폴더 열기", systemImage: "folder.badge.plus") }
                    .disabled(explorer.movingToTrash).help("폴더 열기 (⌘O)")
                if explorer.snapshot != nil {
                    Button(action: explorer.rescan) { Label("색인 갱신", systemImage: "arrow.clockwise") }
                        .disabled(explorer.busy).help("선택 항목 또는 현재 폴더 갱신 (⌘R)")
                }
            }
        }
    }

    private var sheets: some View {
        tools.sheet(isPresented: $explorer.showingCleanup) {
            if let store = explorer.index, let data = explorer.snapshot {
                CleanupView(store: store, data: data, explorer: explorer, monitor: monitor, model: explorer.cleanup)
            }
        }
        .sheet(isPresented: $explorer.showingReceipt) {
            VStack(alignment: .leading, spacing: 18) {
                Text("디스크 상태 및 알림").font(.title2.weight(.semibold))
                SpacePanel(monitor: monitor, receipt: explorer.lastMove)
                HStack { Spacer(); Button("닫기") { explorer.showingReceipt = false }.keyboardShortcut(.cancelAction) }
            }.padding(22).frame(width: 540)
        }
        .sheet(isPresented: $explorer.showingSearch) {
            if let index = explorer.index {
                IndexSearchView(index: index) { hit in
                    if hit.kind == kindDir { explorer.show(hit.path) } else { explorer.locate(hit.path) }
                }
            }
        }
        .sheet(isPresented: $duplicates) {
            if let index = explorer.index, let data = explorer.snapshot {
                DuplicateView(index: index, scope: data.path, onReveal: explorer.locate)
            }
        }
        .sheet(isPresented: $library) {
            IndexLibraryView(directory: explorer.directory, active: explorer.index, busy: explorer.scanning != nil) { url in
                library = false
                explorer.start(url, independent: true)
            }
        }
        .sheet(item: $changes) { tab in
            if let data = explorer.snapshot { ChangeView(data: data, explorer: explorer, pending: tab == .events) }
        }
        .sheet(isPresented: $explorer.showingReadIssues) {
            if let data = explorer.snapshot, let store = explorer.index {
                ReadIssueView(store:store, data:data, explorer:explorer)
            }
        }
        .onChange(of: library || duplicates || changes != nil) { explorer.presentingTools = $0 }
    }

    var body: some View {
        sheets.alert("저장한 색인을 사용할 수 없습니다", isPresented: Binding(
            get: { explorer.rebuild != nil }, set: { if !$0 { explorer.rebuild = nil } }),
            presenting: explorer.rebuild) { store in
                Button("전체 색인 다시 만들기") { explorer.rebuildIndex(store) }
                Button("취소", role: .cancel) { explorer.rebuild = nil }
            } message: { store in
                Text("기존 지도는 그대로 열어 둡니다. 계속하려면 다음 폴더를 다시 스캔하세요.\n" + store.root)
            }
        .alert("휴지통으로 이동할까요?", isPresented: Binding(
            get: { explorer.trashRequest != nil }, set: { if !$0 { explorer.trashRequest = nil } }),
            presenting: explorer.trashRequest) { request in
                Button("취소", role: .cancel) {}
                Button("휴지통으로 이동", role: .destructive) { explorer.confirmTrash(request) }
            } message: { request in
                Text(verbatim: request.entry.path + (request.entry.kind == kindDir
                     ? "\n\n이 폴더와 그 안의 모든 항목을 이동합니다." : "\n\n선택한 원본 파일을 이동합니다."))
            }
        .alert("작업을 완료할 수 없습니다", isPresented: Binding(get: { explorer.failure != nil }, set: { if !$0 { explorer.failure = nil } })) {
            Button("확인") { explorer.failure = nil }
        } message: { Text(explorer.failure ?? "") }
    }

    private var scanProgress: some View {
        let detail = explorer.scanDetail
        return VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: detail?.fraction, total: 1.0)
                .progressViewStyle(.linear)
                .accessibilityLabel("전체 색인 진행률")
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                VStack(alignment: .leading, spacing: 3) {
                    Text(detail?.label(at: clock.date) ?? (explorer.openingIndex ? "저장한 색인 확인 중" : "색인 갱신 준비 중"))
                    if let secondary = detail?.detail(at: clock.date) {
                        Text(secondary).font(.caption).foregroundStyle(.secondary)
                    }
                }.monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func browser(_ data: DiskSnapshot) -> some View {
        let dir = 0
        let path = data.path
        let rows = data.children[dir]
        let size = data.total
        let affected = explorer.changes.affectedChildren(of: path)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button(action: explorer.up) { Image(systemName: "arrow.up") }
                    .disabled(!explorer.canGoUp).help("상위 폴더").accessibilityLabel("상위 폴더")
                VStack(alignment: .leading, spacing: 3) {
                    Text(URL(fileURLWithPath: path).lastPathComponent.isEmpty ? "/" : URL(fileURLWithPath: path).lastPathComponent)
                        .font(.system(size: 25, weight: .semibold)).lineLimit(1)
                    Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                Spacer()
                if !affected.isEmpty || explorer.changes.pending[path] != nil || explorer.changes.uncertain {
                    Button { changes = .events } label: {
                        Label("변경 감지", systemImage: "circle.fill").font(.caption).foregroundStyle(.orange)
                    }.help("macOS가 알린 변경입니다. 갱신할 때 지도에 반영됩니다.")
                }
                VStack(alignment: .trailing, spacing: 3) {
                    Text(byteText(size)).font(.system(size: 24, weight: .medium)).monospacedDigit()
                    HStack(spacing: 6) {
                        Text("폴더 \(data.folders.formatted())개")
                        Text("파일 \(data.files.formatted())개")
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }.padding(16)
            Divider()
            HStack(spacing: 0) {
                ZStack {
                    MapView(snapshot: data, dir: dir, explorer: explorer)
                    if size == 0 {
                        Text("표시할 할당 용량이 없습니다").foregroundStyle(.white)
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    HStack { Text("용량순").fontWeight(.semibold); Spacer(); Text("\(rows.count.formatted())개").foregroundStyle(.secondary) }
                        .padding(12)
                    Divider()
                    ScrollViewReader { proxy in
                      List(rows, id: \.self, selection: $explorer.selected) { id in
                        let e = data.entries[id]
                        HStack(spacing: 7) {
                            Image(systemName: e.kind == kindDir ? "folder.fill" : (e.kind == kindLink ? "link" : "doc"))
                                .foregroundStyle(e.kind == kindDir ? Color.teal : Color.secondary)
                            if affected.contains(e.name) {
                                Circle().fill(Color.orange).frame(width: 6, height: 6).help("색인 후 변경 감지")
                                    .accessibilityLabel("변경 감지")
                            }
                            Text(verbatim: e.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 3)
                            Text(byteText(data.size(id))).font(.caption).monospacedDigit()
                            if e.kind == kindDir {
                                Button { explorer.enter(id) } label: { Image(systemName: "chevron.right") }
                                    .buttonStyle(.borderless).help("이 폴더로 이동").accessibilityLabel("\(e.name) 폴더로 이동")
                            }
                        }.tag(id)
                        .contextMenu {
                            Button("훑어보기") { explorer.selected = id; explorer.preview(e) }
                                .disabled(e.kind == kindLink)
                            Button("Finder에서 보기") { explorer.reveal(e.path) }
                            Button(e.kind == kindDir ? "이 폴더와 하위 항목 갱신" : "이 파일 갱신") { explorer.refreshItem(e.path) }
                                .disabled(explorer.busy)
                            Divider()
                            Button("휴지통으로 이동…", role: .destructive) {
                                explorer.selected = id; explorer.requestTrash(e)
                            }.disabled(e.kind == kindLink || explorer.busy)
                        }
                      }.listStyle(.plain)
                        .onChange(of: explorer.selectedPath) { _ in
                            if let id = explorer.selected, data.entries.indices.contains(id),
                               data.entries[id].path == explorer.selectedPath {
                                proxy.scrollTo(id)
                            }
                        }
                    }
                    Divider()
                    detail(data)
                }.frame(width: 278)
            }
            Divider()
            HStack {
                Text("면적 = 할당 용량").fontWeight(.medium)
                Text("·").foregroundStyle(.secondary)
                Text("두 번 클릭해 탐색 · ⌘F 검색").foregroundStyle(.secondary)
                Spacer()
                if explorer.index?.root == "/" { Text("시동 디스크 · 별도 마운트 제외").foregroundStyle(.secondary) }
                ReadStatusButton(data:data, explorer:explorer) { explorer.showingReadIssues = true }
                    .disabled(explorer.busy).layoutPriority(1)
                Text(explorer.movingToTrash ? "휴지통으로 이동 중…" : explorer.status).lineLimit(1)
                Button("용량 변화") { changes = .comparison }.buttonStyle(.link)
                Text("이 폴더 확인 " + time(data.details.scanned)).lineLimit(1)
                    .help("마지막 전체 스캔 " + time(data.details.full) + "\n최근 갱신 " + (data.details.scope ?? "이전 버전") + " · " + time(data.lastIndexUpdate))
            }.font(.caption).padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    private func time(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .standard) ?? "기록 없음"
    }

    private func detail(_ data: DiskSnapshot) -> some View {
        let id = explorer.selected.flatMap { data.entries.indices.contains($0) ? $0 : nil }
        let path = id.map { data.entries[$0].path } ?? data.path
        return VStack(alignment: .leading, spacing: 7) {
            Text(id == nil ? "현재 폴더" : "선택한 항목").font(.caption).foregroundStyle(.secondary)
            Text(path).font(.callout).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            if let id { Text(byteText(data.size(id))).font(.caption).monospacedDigit() }
            HStack {
                if let id, data.entries[id].kind == kindDir {
                    Button("폴더 탐색") { explorer.enter(id) }
                }
                Button("Finder에서 보기") { explorer.reveal() }.help("Finder에서 보기 (⇧⌘R)")
            }
            HStack {
                Button(id == nil ? "현재 폴더 갱신" : "선택 항목 갱신", action: explorer.rescan)
                    .disabled(explorer.busy)
                if let id, data.entries[id].kind != kindLink {
                    Button { explorer.preview(data.entries[id]) } label: { Label("훑어보기", systemImage: "eye") }
                        .labelStyle(.iconOnly).help("훑어보기 (스페이스바)")
                    Spacer()
                    Button { explorer.requestTrash(data.entries[id]) } label: {
                        Label("휴지통으로 이동", systemImage: "trash")
                    }.labelStyle(.iconOnly).disabled(explorer.busy).help("휴지통으로 이동 (⌘⌫)")
                }
            }
        }.padding(12)
    }
}
