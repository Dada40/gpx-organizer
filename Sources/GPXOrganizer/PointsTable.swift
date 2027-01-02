import SwiftUI
import AppKit
import BCCore

// The list of the track points in the editor is a real AppKit table, like the folder tree and the file list: all rows have the same height
// and only the visible ones are made, so a track may have many thousand points. ⇧ / ⌘ click, ⇧ + arrow keys and ⌘A work as in the Finder.

final class PointsNSTableView: NSTableView {
    var onDelete: (() -> Void)?
    var onEscape: (() -> Void)?
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 51, 117: onDelete?()
        case 53: onEscape?()
        default: super.keyDown(with: e)
        }
    }
    @objc func delete(_ sender: Any?) { onDelete?() }              // menu Edit → Delete
}

private final class PointCell: NSTableCellView {
    let number = NSTextField(labelWithString: "")
    let position = NSTextField(labelWithString: "")
    let place = NSTextField(labelWithString: "")
    let leg = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        number.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); number.textColor = .secondaryLabelColor; number.alignment = .right
        position.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        for f in [place, leg] { f.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular); f.textColor = .secondaryLabelColor }
        for f in [number, position, place, leg] {
            f.lineBreakMode = .byTruncatingTail; f.allowsDefaultTighteningForTruncation = true
            f.allowsExpansionToolTips = true                      // a line that is too long is shown in full under the pointer
            f.translatesAutoresizingMaskIntoConstraints = false; addSubview(f)
        }
        for f in [position, place, leg] {
            f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            f.leadingAnchor.constraint(equalTo: number.trailingAnchor, constant: 8).isActive = true
            f.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2).isActive = true
        }
        NSLayoutConstraint.activate([
            number.leadingAnchor.constraint(equalTo: leadingAnchor), number.widthAnchor.constraint(equalToConstant: 42),
            number.centerYAnchor.constraint(equalTo: centerYAnchor),
            position.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            place.topAnchor.constraint(equalTo: position.bottomAnchor, constant: 0),
            leg.topAnchor.constraint(equalTo: place.bottomAnchor, constant: 0),
        ])
        textField = position
    }
    required init?(coder: NSCoder) { fatalError() }
}

struct PointsTable: NSViewRepresentable {
    @ObservedObject var edit: EditSession
    let model: AppModel

    func makeCoordinator() -> PointsTableController { PointsTableController(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let c = context.coordinator
        let t = PointsNSTableView()
        t.style = .inset
        t.headerView = nil
        t.rowHeight = 48
        t.usesAutomaticRowHeights = false
        t.gridStyleMask = .solidHorizontalGridLineMask
        t.allowsMultipleSelection = true
        t.allowsEmptySelection = true
        t.allowsTypeSelect = false
        t.intercellSpacing = NSSize(width: 0, height: 1)
        t.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let col = NSTableColumn(identifier: .init("point")); col.resizingMask = .autoresizingMask
        t.addTableColumn(col)
        t.dataSource = c; t.delegate = c
        t.target = c; t.doubleAction = #selector(PointsTableController.doubleClicked)
        t.onDelete = { [weak c] in c?.deleteSelected() }
        t.onEscape = { [weak model] in model?.escape() }
        c.table = t
        let s = NSScrollView(); s.documentView = t; s.hasVerticalScroller = true; s.autohidesScrollers = true; s.drawsBackground = false
        return s
    }

    func updateNSView(_ s: NSScrollView, context: Context) { context.coordinator.update(edit) }
}

@MainActor
final class PointsTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let model: AppModel
    weak var table: PointsNSTableView?
    private weak var edit: EditSession?
    private var rows: [EditSession.Row] = []
    private var revision = -1
    private var syncing = false

    init(model: AppModel) { self.model = model }

    func update(_ e: EditSession) {
        guard let t = table else { return }
        let now = e.rows
        if e !== edit || e.rowsRevision != revision {
            edit = e; rows = now; revision = e.rowsRevision
            syncing = true; t.reloadData(); syncing = false
        }
        // a selection made on the map or in the graph is marked here too, and its first point is brought into view
        // when none of the marked ones is visible.
        // The user's own marking in the list is already there, and the list stays where it is
        var want = IndexSet()
        for r in e.selectedRows { want.insert(r.n - 1) }
        guard want != t.selectedRowIndexes else { return }
        syncing = true; t.selectRowIndexes(want, byExtendingSelection: false); syncing = false
        if let first = want.first, let seen = Range(t.rows(in: t.visibleRect)), !want.intersects(integersIn: seen) {
            let y = min(t.rect(ofRow: first).minY - 30, t.bounds.height - t.visibleRect.height)
            t.scroll(NSPoint(x: 0, y: max(0, y)))
        }
    }

    func deleteSelected() { edit?.deleteSelected(); model.updateProfileIfEditing() }

    @objc func doubleClicked() {
        guard let t = table, rows.indices.contains(t.clickedRow) else { return }
        model.center(on: rows[t.clickedRow].lat, rows[t.clickedRow].lon)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("pointCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? PointCell) ?? { let c = PointCell(frame: .zero); c.identifier = id; return c }()
        let r = rows[row]
        cell.number.stringValue = "\(r.n)"
        cell.position.stringValue = String(format: "%.5f, %.5f", r.lat, r.lon)
        cell.place.stringValue = String(format: "%.2f km", r.dist / 1000) + (r.ele.map { String(format: " · %.0f m", $0) } ?? "")
        cell.leg.stringValue = PointsPanel.legText(r) ?? ""
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, let t = table, let e = edit else { return }
        e.selection = Set(t.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
    }
}
