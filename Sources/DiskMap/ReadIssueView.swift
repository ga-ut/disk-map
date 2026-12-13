import SwiftUI
import FSQScan

struct ReadStatusButton: View {
    let data: DiskSnapshot
    @ObservedObject var explorer: Explorer
    let action: () -> Void

    var body: some View {
        let health = data.readHealth
        let failedIssues = explorer.readAttempts.issues.filter { DiskIndex.contained($0.path, in:data.path) }
        let failed = !failedIssues.isEmpty
        let critical = failedIssues.contains { ReadReason($0.code) != .permission } || health.ioFailures > 0
        let title = failed ? (critical ? "이 폴더 갱신 실패" : "접근 제한 · 이전 색인 유지") : health.label
        return Button(action:action) {
            Label(title,
                  systemImage:critical ? "exclamationmark.triangle" : (health.checked && !failed && health.local == 0 && health.retained == 0 ? "checkmark.circle" : "info.circle"))
                .lineLimit(1)
            .foregroundStyle(critical ? Color.orange : Color.secondary)
        }.buttonStyle(.plain)
            .help("읽기 상태 보기 · 전체 색인에 경로가 남은 항목 \(health.indexed)건 · 이전 버전의 위치 미상 기록 \(health.legacy)건")
            .accessibilityLabel("읽기 상태 · " + title)
    }
}

struct ReadIssueView: View {
    let store: DiskIndex
    let data: DiskSnapshot
    @ObservedObject var explorer: Explorer
    @Environment(\.dismiss) private var dismiss
    @State private var records: [ReadProblem]?
    @State private var message: String?
    @State private var tab = 0
    @State private var filter: ReadReason?
    @State private var query = ""
    @State private var confirming = false

    init(store: DiskIndex, data: DiskSnapshot, explorer: Explorer) {
        self.store = store
        self.data = data
        self.explorer = explorer
        _tab = State(initialValue: explorer.readAttempts.issues.isEmpty ? 0 : 2)
    }

    private var health: ReadHealth { data.readHealth }

    var body: some View {
        VStack(spacing:0) {
            VStack(alignment:.leading, spacing:12) {
                HStack {
                    Label("읽기 상태", systemImage:"doc.text.magnifyingglass").font(.title2.weight(.semibold))
                    Spacer()
                    TextField("경로 검색",text:$query).textFieldStyle(.roundedBorder).frame(width:205)
                }
                Text(verbatim:tab == 0 ? data.path : store.root)
                    .font(.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Picker("범위",selection:$tab) {
                    Text(health.checked || health.local > 0 ? "이 폴더  \(health.local.formatted())건" : "이 폴더  기록 불충분").tag(0)
                    Text("전체 색인  \(health.indexed.formatted())건").tag(1)
                    if !explorer.readAttempts.issues.isEmpty {
                        Text("최근 갱신  \(explorer.readAttempts.issues.count.formatted())건").tag(2)
                    }
                }.labelsHidden().pickerStyle(.segmented)
                if tab == 2 {
                    Text("선택한 경로를 확인하지 못해 이전 색인을 유지했습니다. 최근 갱신 기록은 앱을 종료하면 사라집니다.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("읽지 못한 경로는 이전에 확인한 용량을 유지합니다. 처음부터 접근이 제한된 항목은 합계에서 빠질 수 있습니다.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.padding(18)
            Divider()
            if let records {
                list(records)
            } else if let message {
                Text(message).foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ProgressView("읽기 기록을 불러오는 중…").frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            Divider()
            if health.legacy > 0 || health.retained > 0 || health.denied > 0 {
                HStack(alignment:.top,spacing:10) {
                    Image(systemName:"clock.arrow.circlepath").foregroundStyle(.secondary)
                    VStack(alignment:.leading,spacing:4) {
                        Text("보존 경로 \(health.retained.formatted())건 · 반복 접근 거부 \(health.denied.formatted())건 · 이전 버전 위치 미상 \(health.legacy.formatted())건").fontWeight(.medium)
                        Text("보존 경로는 이전 확인 상태입니다. 자동 갱신 대상에서 반복 거부 경로는 제외됩니다.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                    Spacer()
                    if health.legacy > 0 { Button("전체 갱신…") { confirming = true }.disabled(explorer.busy) }
                }.padding(16).background(.quaternary.opacity(0.3))
                Divider()
            }
            HStack {
                if !health.checked, data.path != store.root, health.local == 0 {
                    Button("이 폴더만 갱신") { retry(data.path) }.disabled(explorer.busy)
                }
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(14)
        }
        .frame(width:740,height:534)
        .task { await load() }
        .onChange(of:tab) { _ in filter = nil; query = "" }
        .alert("전체 색인을 갱신할까요?",isPresented:$confirming) {
            Button("취소",role:.cancel) {}
            Button("전체 갱신") { retry(store.root) }
        } message: {
            Text(verbatim:"시작 폴더 \(store.root) 전체를 다시 읽습니다. 항목이 많으면 시간이 오래 걸릴 수 있습니다.")
        }
    }

    private func load() async {
        let attempts = explorer.readAttempts.issues
        let request = Task.detached(priority:.userInitiated) {
            try ReadIssueStore.problems(store, attempts:attempts, cancelled:{ Task.isCancelled })
        }
        do {
            let result = try await withTaskCancellationHandler(operation:{ try await request.value },
                                                               onCancel:{ request.cancel() })
            if !Task.isCancelled { records = result }
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func list(_ problems: [ReadProblem]) -> some View {
        let scoped = problems.filter { item in
            if tab == 2 { return item.id < 0 && item.source == .current }
            let matchesScope = tab == 1 || DiskIndex.contained(item.issue.path, in:data.path) ||
                (item.source == .retained && DiskIndex.contained(data.path,in:item.issue.path))
            return matchesScope && (item.source != .current || item.id > 0)
        }
        let counts = Dictionary(grouping:scoped, by:\.reason).mapValues(\.count)
        let matches = scoped.filter {
            (filter == nil || $0.reason == filter) && (query.isEmpty || $0.issue.path.localizedCaseInsensitiveContains(query))
        }
        return VStack(spacing:0) {
            if !scoped.isEmpty {
                HStack {
                    Picker("원인",selection:$filter) {
                        Text("모든 원인  \(scoped.count.formatted())건").tag(nil as ReadReason?)
                        ForEach(ReadReason.allCases) { reason in
                            if let count = counts[reason] {
                                Text("\(reason.rawValue)  \(count.formatted())건").tag(Optional(reason))
                            }
                        }
                    }.frame(width:230)
                    Spacer()
                    Text("\(matches.count.formatted())건").foregroundStyle(.secondary)
                }.padding(.horizontal,18).padding(.vertical,10)
                Divider()
            }
            if matches.isEmpty {
                empty(filtered:!scoped.isEmpty)
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:0) {
                        ForEach(matches) { record in
                            row(record).padding(.horizontal,18).padding(.vertical,5)
                            Divider()
                        }
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
    }

    private func empty(filtered: Bool) -> some View {
        let incomplete = !filtered && health.legacy > 0 && (tab == 1 || !health.checked)
        return VStack(spacing:9) {
            Image(systemName:filtered ? "magnifyingglass" : incomplete ? "clock" : "checkmark.circle")
                .font(.system(size:30)).foregroundStyle(incomplete || filtered ? Color.secondary : Color.teal)
            Text(filtered ? "일치하는 경로가 없습니다." :
                    incomplete ? "경로가 기록된 읽기 문제는 없습니다." : "이 범위에서 읽지 못한 항목이 없습니다.")
                .font(.headline)
            if incomplete {
                Text("이전 기록만으로는 어느 폴더에서 문제가 생겼는지 알 수 없습니다.")
                    .foregroundStyle(.secondary)
            } else if !filtered && tab == 0 && health.indexed > 0 {
                Button("전체 색인에서 \(health.indexed.formatted())건 보기") { tab = 1 }.buttonStyle(.link)
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private func row(_ record: ReadProblem) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:8) {
                Text(record.reason.rawValue).fontWeight(.medium)
                if record.issue.code != 0 {
                    Text("POSIX \(record.issue.code)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                if let target = record.retryPath {
                    Button(target == record.issue.path ? "재검사" : "상위 경로 재검사") { retry(target) }
                        .buttonStyle(.bordered).controlSize(.small).disabled(explorer.busy)
                        .accessibilityLabel("재검사 · " + baseName(target))
                        .help("다시 읽을 범위 " + target)
                }
            }
            Text(verbatim:record.issue.path).textSelection(.enabled).font(.callout).fixedSize(horizontal:false,vertical:true)
            if record.source == .retained || record.checkedAt != nil {
                Text(record.checkedAt.map { "이전 스캔에서 보존됨 · " + $0.formatted(date:.abbreviated,time:.shortened) } ?? "이전 스캔에서 보존됨 · 확인 시각 미상")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text(record.systemManaged
                 ? "시스템이 관리하는 경로입니다. 권한을 변경할 필요가 없습니다."
                 : record.reason.advice)
                .font(.callout).foregroundStyle(record.reason == .io ? .orange : .secondary).fixedSize(horizontal:false,vertical:true)
            if record.denialAttempts >= 2 { Text("반복 거부 · 자동 갱신에서 제외됨").font(.caption).foregroundStyle(.secondary) }
            if let target = record.retryPath, target != record.issue.path {
                Text(verbatim:"재검사 범위  " + target).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical,6)
    }

    private func retry(_ path: String) {
        guard explorer.index?.url == store.url, !explorer.busy else { return }
        dismiss()
        explorer.refreshItem(path)
    }
}
