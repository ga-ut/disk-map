import SwiftUI
import FSQScan

struct CleanupBatchView: View {
    let proposal: CleanupProposal
    let store: DiskIndex
    @ObservedObject var explorer: Explorer
    @ObservedObject var model: CleanupModel
    @StateObject private var batch = CleanupBatch()
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var destination = CleanupDestination.trash
    @State private var confirm = false
    @State private var understand = false

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:"checklist").font(.title2).foregroundStyle(.teal)
                VStack(alignment:.leading,spacing:4) {
                    Text(batch.outcome == nil ? "일괄 정리 검토" : "일괄 정리 결과").font(.title2.weight(.semibold))
                    Text(verbatim:proposal.scope).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(proposal.scope)
                }
                Spacer()
                if proposal.filtered { Label("현재 필터 범위만",systemImage:"line.3.horizontal.decrease.circle").foregroundStyle(.secondary) }
            }.padding(.horizontal,18).padding(.vertical,14)
            Divider()
            if let outcome = batch.outcome {
                result(outcome)
            } else if batch.running {
                VStack(spacing:16) {
                    Text(batch.indexing ? "지도에 반영하는 중" : batch.stopping ? "현재 항목을 마치는 중" : "사용 여부와 변경 사항을 다시 확인하고 있습니다.")
                    ProgressView(value:Double(batch.processed), total:Double(max(1,selected.count))).frame(width:340)
                    Text("\(batch.processed.formatted()) / \(selected.count.formatted())개 처리").monospacedDigit()
                    Button("다음 항목부터 중단",action:batch.stop).disabled(batch.stopping || batch.indexing)
                    Text("이미 처리한 항목은 그대로 유지됩니다.").foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            } else if let rows = batch.prepared, !rows.isEmpty {
                review(rows)
            } else {
                VStack(spacing:16) {
                    if batch.prepared == nil { ProgressView("빌드 도구의 생성 기록 확인 중…") }
                    else {
                        Label("일괄 정리할 항목이 없습니다.",systemImage:"shield")
                            .font(.headline)
                        Text("상태가 바뀌었거나 생성 기록과 재설치 정보를 확인할 수 없는 폴더는 제외했습니다.")
                            .foregroundStyle(.secondary)
                    }
                    Button("돌아가기") { dismiss() }.keyboardShortcut(.cancelAction)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }.frame(width:712,height:548)
        .interactiveDismissDisabled(batch.running)
        .task {
            await batch.prepare(proposal,store:store) { select($0,target:nil,days:3) }
        }
        .onChange(of:destination) { _ in understand = false }
        .onChange(of:selected) { _ in understand = false }
    }

    private func select(_ permits: [CleanupPermit], target: Int64?, days: Int = 1) {
        var paths = Set<String>(), total: Int64 = 0
        for permit in permits {
            if let target, total >= target { break }
            guard model.stillApproved(permit,in:store),
                  CleanupPlan.unchanged(model.reviews[permit.item.id],days:days) else { continue }
            paths.insert(permit.item.id)
            total += permit.item.bytes
        }
        selected = paths
    }

    private func review(_ rows: [CleanupPermit]) -> some View {
        let chosen = rows.filter { selected.contains($0.item.id) }
        let bytes = chosen.reduce(Int64(0)) { $0 + $1.item.bytes }
        let outside = proposal.plan.permits.count - rows.count
        let stale = chosen.filter { !model.stillApproved($0,in:store) }.count
        let permanent = destination == .erase
        let status: String? = chosen.isEmpty ? "선택 없음" : stale > 0 ? "재확인 필요" : batch.estimating ? "계산 중…" : nil
        let estimate = status == nil ? batch.estimate(for:selected) : nil
        return VStack(spacing:0) {
            CleanupSpaceSummary(bytes:bytes,estimate:estimate,permanent:permanent,status:status)
                .padding(.horizontal,18).padding(.vertical,12)
                .background(Color.teal.opacity(0.055))
            Divider()
            HStack(spacing:10) {
                Text("\(rows.count.formatted())개 중 \(chosen.count.formatted())개 선택")
                    .font(.headline).monospacedDigit()
                Spacer()
                Button("전체 선택") { select(rows,target:nil) }
                    .disabled(chosen.count == rows.count && stale == 0)
                    .help("이 목록에서 현재 검사를 통과한 항목을 모두 선택합니다.")
                Button("전체 해제") { selected.removeAll() }.disabled(chosen.isEmpty)
                Menu("오래된 항목") {
                    ForEach([3,7,14,30],id:\.self) { days in
                        Button("\(days)일 이상 변경 없는 항목만 선택") {
                            select(rows,target:nil,days:days)
                        }
                    }
                }.fixedSize().help("하위 파일과 폴더를 포함해 마지막 변경이 오래된 항목으로 선택을 바꿉니다.")
                Menu("색인 용량순") {
                    ForEach([1,5,10,20,50],id:\.self) { gb in
                        Button("파일 집계 \(gb) GB 목표") { select(rows,target:Int64(gb) * 1_000_000_000) }
                    }
                }.fixedSize().help("색인 용량의 합이 목표에 도달할 때까지 큰 폴더부터 선택합니다. 실제 확보량과 다를 수 있습니다.")
            }.padding(.horizontal,18).padding(.vertical,10)
            Divider()
            List(rows,id:\.item.id) { permit in
                let item = permit.item
                let ready = model.stillApproved(permit,in:store)
                HStack(spacing:12) {
                    Toggle(isOn:Binding(get:{ selected.contains(item.id) },set:{ value in
                        if value { selected.insert(item.id) } else { selected.remove(item.id) }
                    })) {
                        VStack(alignment:.leading,spacing:3) {
                            Text(verbatim:baseName(parentDir(item.id)) + " / " + item.entry.name)
                                .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Text(verbatim:item.id).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(item.id)
                        }
                    }.toggleStyle(.checkbox).disabled(!ready && !selected.contains(item.id))
                    Spacer()
                    if !ready { Text("재확인 필요").foregroundStyle(.orange) }
                    else if let modified = model.reviews[item.id]?.modified {
                        Text(modified,style:.relative).font(.caption).foregroundStyle(.secondary)
                            .help("마지막 변경 " + modified.formatted())
                    }
                    Text(byteText(item.bytes)).monospacedDigit()
                    Button { explorer.reveal(item.id) } label: { Image(systemName:"folder") }
                        .buttonStyle(.borderless).accessibilityLabel("Finder에서 보기")
                }.padding(.vertical,4)
            }.listStyle(.plain)
            Divider()
            VStack(alignment:.leading,spacing:9) {
                HStack {
                    Picker("처리 방법",selection:$destination) {
                        ForEach(CleanupDestination.allCases,id:\.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).frame(width:360)
                    Spacer()
                    if outside > 0 {
                        Text("재확인 중 \(outside)개 제외").foregroundStyle(.secondary)
                            .help("상태가 바뀌었거나 생성 기록과 재설치 정보를 확인할 수 없는 항목을 제외했습니다.")
                    }
                }
                Text("처음에는 3일 이상 변경 없는 항목만 선택합니다. 정리 후 재빌드나 의존성 재설치가 필요할 수 있습니다.")
                    .font(.callout)
                if permanent {
                    Toggle("선택한 폴더와 모든 하위 항목이 휴지통을 거치지 않고 영구 삭제됨을 이해했습니다.",isOn:$understand)
                        .toggleStyle(.checkbox).foregroundStyle(.red)
                } else {
                    Text("휴지통으로 옮겨도 바로 공간이 늘지는 않습니다. 앱은 휴지통을 비우지 않습니다.").foregroundStyle(.secondary)
                }
                HStack {
                    if let issue = batch.issue { Text(issue).foregroundStyle(.orange) }
                    else if stale > 0 { Text("변경 또는 만료 \(stale)개 · 다시 선택하세요.").foregroundStyle(.orange) }
                    else { Text("검토를 시작한 뒤 추가된 후보는 포함하지 않습니다.").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(permanent ? "영구 삭제…" : "휴지통으로 이동…") { confirm = true }
                        .buttonStyle(.borderedProminent).tint(permanent ? Color.red : .accentColor)
                        .disabled(batch.estimating || chosen.isEmpty || stale > 0 || explorer.busy || (permanent && !understand))
                }
            }.padding(16)
        }
        .alert(permanent ? "선택한 \(chosen.count)개를 영구 삭제할까요?" : "선택한 \(chosen.count)개를 휴지통으로 옮길까요?",isPresented:$confirm) {
            Button("취소",role:.cancel) {}
            Button(permanent ? "영구 삭제" : "휴지통으로 이동",role:.destructive) {
                let paths = selected, mode = destination
                Task { await batch.run(proposal,selected:paths,destination:mode,explorer:explorer,store:store) }
            }
        } message: {
            Text("선택한 폴더와 하위 항목의 집계 용량은 \(byteText(bytes))입니다. " +
                 (estimate.map { (permanent ? "삭제 후 " : "휴지통을 비운 뒤 ") + byteText($0.bytes) + " 확보 예상. " } ?? "") +
                 (permanent ? "영구 삭제하면 복원할 수 없습니다. " : "휴지통은 비우지 않아 바로 확보되는 공간은 0 B입니다. ") +
                 "사용 중이거나 변경된 항목은 건너뜁니다.")
        }
    }

    private func result(_ outcome: CleanupOutcome) -> some View {
        let receipt = outcome.receipt
        return VStack(alignment:.leading,spacing:13) {
            Label("\(outcome.destination.rawValue) \(outcome.completed.count)개 완료",
                  systemImage:outcome.skipped.isEmpty && outcome.stopped == 0 ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(.title2.weight(.semibold))
            CleanupSpaceReceipt(receipt:receipt)
            if let warning = outcome.indexWarning { Text(warning).foregroundStyle(.orange) }
            Text("건너뜀 또는 실패 \(outcome.skipped.count)개 · 미처리 \(outcome.stopped)개").font(.headline)
            List {
                ForEach(outcome.skipped,id:\.path) { row in
                    VStack(alignment:.leading) {
                        Text(verbatim:row.path).lineLimit(1).truncationMode(.middle).help(row.path)
                        Text(row.reason).foregroundStyle(.orange).font(.caption)
                    }
                }
                ForEach(outcome.completed) { item in
                    Label(item.id,systemImage:"checkmark").lineLimit(1).truncationMode(.middle).help(item.id)
                }
            }
            HStack {
                Spacer()
                Button("완료") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20)
    }
}
