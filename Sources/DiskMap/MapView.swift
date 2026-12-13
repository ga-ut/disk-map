import SwiftUI
import FSQScan

let tileColors = [
    NSColor(srgbRed: 0.08, green: 0.35, blue: 0.36, alpha: 1),
    NSColor(srgbRed: 0.15, green: 0.29, blue: 0.45, alpha: 1),
    NSColor(srgbRed: 0.42, green: 0.29, blue: 0.17, alpha: 1),
    NSColor(srgbRed: 0.34, green: 0.24, blue: 0.42, alpha: 1),
    NSColor(srgbRed: 0.23, green: 0.34, blue: 0.22, alpha: 1)
]

func byteText(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct MapView: NSViewRepresentable {
    let snapshot: DiskSnapshot
    let dir: Int
    @ObservedObject var explorer: Explorer

    func makeNSView(context: Context) -> TileCanvas { TileCanvas() }
    func updateNSView(_ view: TileCanvas, context: Context) {
        view.configure(snapshot, dir: dir, explorer: explorer)
    }
}

final class TileCanvas: NSView {
    override var isFlipped: Bool { true }
    private weak var explorer: Explorer?
    private var data: DiskSnapshot?
    private var dir = -1
    private var tiles: [MapTile] = []
    private var lastSize = NSSize.zero
    private var selected: Int?

    func configure(_ snapshot: DiskSnapshot, dir: Int, explorer: Explorer) {
        self.explorer = explorer
        if data !== snapshot || self.dir != dir {
            data = snapshot
            self.dir = dir
            lastSize = .zero
        }
        selected = explorer.selected
        needsDisplay = true
        setAccessibilityLabel("디스크 용량 지도. 오른쪽 목록에서도 항목을 선택할 수 있습니다.")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.06, green: 0.11, blue: 0.14, alpha: 1).setFill()
        bounds.fill()
        guard let data else { return }
        if lastSize != bounds.size {
            tiles = DiskLayout.tiles(data, dir: dir, in: bounds.insetBy(dx: 3, dy: 3))
            lastSize = bounds.size
        }
        var outline: NSRect?
        for tile in tiles where tile.box.intersects(dirtyRect) {
            let rect = tile.box.insetBy(dx: 0.6, dy: 0.6)
            guard rect.width > 0, rect.height > 0 else { continue }
            let color = tileColors[tile.family % tileColors.count]
            (color.blended(withFraction: 0.08 * Double(tile.level), of: .white) ?? color).setFill()
            rect.fill()
            if tile.id == selected { outline = rect }
            if rect.width < 42 || rect.height < 19 { continue }
            let e = data.entries[tile.id]
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: tile.level == 0 ? 13 : 11, weight: .medium),
                .foregroundColor: NSColor.white, .paragraphStyle: style]
            let label = e.name.replacingOccurrences(of: "\n", with: "↵")
            let textRect = NSRect(x: rect.minX + 5, y: rect.minY + 3, width: rect.width - 10, height: 17)
            (label as NSString).draw(in: textRect, withAttributes: attributes)
            if (e.kind != kindDir || tile.level == 2), rect.height > 39, rect.width > 58 {
                (byteText(data.size(tile.id)) as NSString).draw(in: textRect.offsetBy(dx: 0, dy: 17),
                    withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                     .foregroundColor: NSColor.white.withAlphaComponent(0.85)])
            }
        }
        if let outline {
            NSColor.white.setStroke()
            let path = NSBezierPath(rect: outline.insetBy(dx: 1, dy: 1))
            path.lineWidth = 2
            path.stroke()
        }
    }

    private func hit(_ event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        return tiles.last(where: { $0.box.contains(point) })?.id
    }

    override func mouseDown(with event: NSEvent) {
        guard let id = hit(event) else { explorer?.selected = nil; return }
        if event.clickCount == 2 { explorer?.enter(id) } else { explorer?.selected = id }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let id = hit(event), let explorer, let data, data.entries.indices.contains(id) else { return nil }
        explorer.selected = id
        let entry = data.entries[id]
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ selector: Selector, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            item.target = self
            item.representedObject = entry
            item.isEnabled = enabled
        }
        add("훑어보기", #selector(previewItem(_:)), enabled: entry.kind != kindLink)
        add("Finder에서 보기", #selector(showItem(_:)))
        add("선택 항목 갱신", #selector(refreshItem(_:)), enabled: !explorer.busy)
        menu.addItem(.separator())
        add("휴지통으로 이동…", #selector(trashItem(_:)), enabled: !explorer.busy && entry.kind != kindLink)
        return menu
    }
    @objc private func previewItem(_ sender: NSMenuItem) {
        if let entry = sender.representedObject as? MapEntry { explorer?.preview(entry) }
    }
    @objc private func showItem(_ sender: NSMenuItem) {
        if let entry = sender.representedObject as? MapEntry { explorer?.reveal(entry.path) }
    }
    @objc private func refreshItem(_ sender: NSMenuItem) {
        if let entry = sender.representedObject as? MapEntry { explorer?.refreshItem(entry.path) }
    }
    @objc private func trashItem(_ sender: NSMenuItem) {
        if let entry = sender.representedObject as? MapEntry { explorer?.requestTrash(entry) }
    }
}
