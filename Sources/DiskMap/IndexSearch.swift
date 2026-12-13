import SwiftUI
import FSQScan

struct SearchHit: Identifiable {
    let path: String
    let kind: UInt8
    let bytes: Int64
    var id: String { path }
}

extension DiskIndex {
    // Search names in one consistent SQLite snapshot. Only reconstruct paths for matches.
    func search(_ query: String, limit: Int = 200,
                cancelled: @escaping () -> Bool = { false }) throws -> [SearchHit] {
        guard !query.isEmpty, limit > 0 else { return [] }
        guard !cancelled() else { throw CancellationError() }
        let db = try Database(url, write: false)
        let cancellation = DatabaseCancellation(db, cancelled)
        defer { cancellation.stop() }
        return try db.transaction(write: false) {
            // macOS filenames can be decomposed while pasted text is precomposed.
            let nfc = query.precomposedStringWithCanonicalMapping
            let nfd = query.decomposedStringWithCanonicalMapping
            let patterns = nfc.utf8.elementsEqual(nfd.utf8) ? [nfc] : [nfc, nfd]
            let filter = patterns.map { _ in "name LIKE ? ESCAPE '!'" }.joined(separator: " OR ")
            let matches = try Statement(db, """
                SELECT parent,name,kind,bytes FROM node
                WHERE id>1 AND (\(filter)) ORDER BY id LIMIT ?
                """)
            for (i, text) in patterns.enumerated() {
                let escaped = text.replacingOccurrences(of: "!", with: "!!")
                    .replacingOccurrences(of: "_", with: "!_")
                    .replacingOccurrences(of: "%", with: "!%")
                try matches.bind(Int32(i + 1), "%\(escaped)%")
            }
            matches.bind(Int32(patterns.count + 1), Int64(limit))
            let parent = try Statement(db, "SELECT parent,name FROM node WHERE id=?")
            var paths: [Int64: String] = [1: root]
            func folder(_ id: Int64) throws -> String {
                var cursor = id, chain = [(Int64, String)]()
                while paths[cursor] == nil {
                    guard cursor > 1, chain.count < 1024 else { throw IndexUnavailable() }
                    parent.reset()
                    parent.bind(1, cursor)
                    guard try parent.next() else { throw IndexUnavailable() }
                    chain.append((cursor, parent.text(1)))
                    cursor = parent.int(0)
                }
                var path = paths[cursor]!
                for (key, name) in chain.reversed() {
                    path = joinPath(path, name)
                    paths[key] = path
                }
                return path
            }
            var results: [SearchHit] = []
            while try matches.next() {
                guard !cancelled() else { throw CancellationError() }
                let path = joinPath(try folder(matches.int(0)), matches.text(1))
                results.append(SearchHit(path: path, kind: UInt8(matches.int(2)), bytes: matches.int(3)))
            }
            return results
        }
    }
}

// The macOS field editor consumes ↑ and ↓ before SwiftUI's onMoveCommand.
private struct NameField: NSViewRepresentable {
    @Binding var text: String
    let move: (Int) -> Void
    let submit: () -> Void
    let close: () -> Void

    func makeCoordinator() -> Delegate { Delegate(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "파일 또는 폴더 이름 검색"
        field.controlSize = .large
        field.font = .systemFont(ofSize: 15)
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.owner = self
        if field.stringValue != text, field.currentEditor() == nil { field.stringValue = text }
    }
    final class Delegate: NSObject, NSSearchFieldDelegate {
        var owner: NameField
        init(_ owner: NameField) { self.owner = owner }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { owner.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveDown(_:)): owner.move(1)
            case #selector(NSResponder.moveUp(_:)): owner.move(-1)
            case #selector(NSResponder.insertNewline(_:)): owner.submit()
            case #selector(NSResponder.cancelOperation(_:)): owner.close()
            default: return false
            }
            return true
        }
    }
}

struct IndexSearchView: View {
    let index: DiskIndex
    let open: (SearchHit) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var rows = [SearchHit]()
    @State private var selection: String?
    @State private var loading = false
    @State private var error: String?
    private let limit = 200
    private var selected: SearchHit? { rows.first { $0.id == selection } }
    private func go(_ hit: SearchHit) {
        dismiss()
        open(hit)
    }
    private func move(_ offset: Int) {
        guard !rows.isEmpty else { return }
        let i = rows.firstIndex { $0.id == selection } ?? 0
        selection = rows[min(max(0, i + offset), min(limit, rows.count) - 1)].id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                NameField(text: $text, move: move, submit: { if let selected { go(selected) } },
                          close: { dismiss() }).frame(height: 32)
                if loading { ProgressView().controlSize(.small) }
            }.padding(18)
            HStack {
                Text(verbatim: "색인 전체 · \(index.root)").lineLimit(1).truncationMode(.middle)
                Spacer()
                if !rows.isEmpty { Text(rows.count > limit ? "처음 \(limit)개 표시" : "\(rows.count)개") }
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.bottom, 12)
            Divider()
            if rows.isEmpty {
                Text(error ?? (text.isEmpty ? "저장된 색인에서 파일과 폴더를 찾습니다." :
                                loading ? "검색 중…" : "일치하는 항목이 없습니다."))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(rows.prefix(limit), selection: $selection) { hit in
                        HStack(spacing: 10) {
                            Image(systemName: hit.kind == kindDir ? "folder.fill" : "doc")
                                .foregroundStyle(hit.kind == kindDir ? Color.teal : .secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: baseName(hit.path)).fontWeight(.medium).lineLimit(1)
                                Text(verbatim: parentDir(hit.path)).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(byteText(hit.bytes)).monospacedDigit()
                            Image(systemName: "return").opacity(selection == hit.id ? 1 : 0)
                        }.padding(.vertical, 4).contentShape(Rectangle())
                            .onTapGesture(count: 2) { go(hit) }.tag(hit.id)
                    }.listStyle(.plain).onChange(of: selection) { value in
                        if let value { proxy.scrollTo(value) }
                    }
                }
            }
            Divider()
            HStack {
                Text("↑ ↓ 선택   ↩ 지도로 이동").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("지도에서 보기") { if let selected { go(selected) } }
                    .disabled(selected == nil).keyboardShortcut(.defaultAction)
            }.padding(14)
        }
        .frame(width: 640, height: 435)
        .onChange(of: text) { _ in rows = []; selection = nil; error = nil }
        .task(id: text) {
            let query = text
            loading = !query.isEmpty
            guard !query.isEmpty else { return }
            do {
                try await Task.sleep(nanoseconds: 130_000_000)
                let store = index, count = limit
                let request = Task.detached(priority: .userInitiated) {
                    try store.search(query, limit: count + 1, cancelled: { Task.isCancelled })
                }
                let hits = try await withTaskCancellationHandler(operation: { try await request.value },
                                                                 onCancel: { request.cancel() })
                guard !Task.isCancelled, text == query else { return }
                rows = hits
                selection = hits.first?.id
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}
