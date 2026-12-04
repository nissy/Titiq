// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import AppKit
import SwiftUI

struct EnglishRulesTable: NSViewRepresentable {
    let rows: [EnglishRule]
    @Binding var selection: Set<UUID>
    @Binding var sort: [NSSortDescriptor]
    @Binding var newInput: UUID?
    let sorted: (KeyPath<EnglishRule, String>, Bool) -> Void
    let insert: (RuleInsertion) -> Void
    let remove: (Set<UUID>) -> Void
    let update: (EnglishRule) -> Void

    private struct Column {
        let title: String
        let display: KeyPath<EnglishRule, String>
        let order: KeyPath<EnglishRule, String>
    }
    private static let columns = [
        Column(title: "入力", display: \.input, order: \.input),
        Column(title: "優先表記", display: \.preferred, order: \.preferred),
        Column(title: "動作", display: \.behaviorLabel, order: \.mode),
        Column(title: "有効", display: \.enabledLabel, order: \.enabledLabel),
        Column(title: "管理区分", display: \.originLabel, order: \.originLabel)
    ]

    final class Table: NSTableView {
        var rowMenu: ((Int) -> NSMenu)?
        override func menu(for event: NSEvent) -> NSMenu? {
            let index = row(at: convert(event.locationInWindow, from: nil))
            if index >= 0 && !selectedRowIndexes.contains(index) {
                selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            }
            return rowMenu?(index)
        }
    }

    private struct TextEdit {
        let field: NSTextField
        let id: UUID
        let key: WritableKeyPath<EnglishRule, String>
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
        var parent: EnglishRulesTable
        var updating = false
        weak var table: NSTableView?
        private var textEdit: TextEdit?
        init(_ parent: EnglishRulesTable) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rows.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let id = tableColumn?.identifier, let column = columns.first(where: { $0.title == id.rawValue }),
                  parent.rows.indices.contains(row) else { return nil }
            let rule = parent.rows[row]
            let reusable = tableView.makeView(withIdentifier: id, owner: self)
            if column.display == \.behaviorLabel {
                let popup = reusable as? NSPopUpButton ?? NSPopUpButton()
                if popup.numberOfItems == 0 { popup.addItems(withTitles: ["自動英字化", "候補のみ"]) }
                popup.identifier = id
                popup.selectItem(at: rule.mode == "candidate" ? 1 : 0)
                popup.target = self
                popup.action = #selector(changeMode(_:))
                return popup
            }
            if column.display == \.enabledLabel {
                let button = reusable as? NSButton ?? NSButton(
                    checkboxWithTitle: "", target: self, action: #selector(changeEnabled(_:))
                )
                button.identifier = id
                button.setAccessibilityLabel("有効")
                button.state = rule.enabled ? .on : .off
                return button
            }
            let cell = reusable as? NSTextField ?? NSTextField(labelWithString: "")
            cell.identifier = id
            cell.lineBreakMode = .byTruncatingTail
            cell.stringValue = rule[keyPath: column.display]
            return cell
        }
        private func rule(for control: NSView) -> EnglishRule? {
            guard let index = table?.row(for: control), parent.rows.indices.contains(index) else { return nil }
            return parent.rows[index]
        }
        @objc private func changeMode(_ popup: NSPopUpButton) {
            guard var rule = rule(for: popup) else { return }
            rule.mode = popup.indexOfSelectedItem == 1 ? "candidate" : "auto"
            parent.update(rule)
        }
        @objc private func changeEnabled(_ checkbox: NSButton) {
            guard var rule = rule(for: checkbox) else { return }
            rule.enabled = checkbox.state == .on
            parent.update(rule)
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            parent.selection = Set(table.selectedRowIndexes.compactMap {
                parent.rows.indices.contains($0) ? parent.rows[$0].id : nil
            })
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating, let descriptor = tableView.sortDescriptors.first,
                  let column = columns.first(where: { $0.title == descriptor.key }) else { return }
            parent.sort = [descriptor]
            parent.sorted(column.order, descriptor.ascending)
        }
        @objc func editCell(_ sender: NSTableView) {
            beginEditing(in: sender, row: sender.clickedRow, column: sender.clickedColumn)
        }
        func beginEditing(in sender: NSTableView, row: Int, column: Int) {
            guard parent.rows.indices.contains(row), sender.tableColumns.indices.contains(column),
                  let field = sender.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTextField else {
                return
            }
            let key: WritableKeyPath<EnglishRule, String>
            switch sender.tableColumns[column].identifier.rawValue {
            case "入力": key = \.input
            case "優先表記": key = \.preferred
            default: return
            }
            if let edit = textEdit {
                if edit.field === field { return }
                guard sender.window?.makeFirstResponder(sender) == true else { return }
            }
            textEdit = TextEdit(field: field, id: parent.rows[row].id, key: key)
            field.delegate = self
            field.isEditable = true
            field.selectText(nil)
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let edit = textEdit, edit.field === field else { return }
            textEdit = nil
            field.isEditable = false
            field.isSelectable = false
            guard var rule = parent.rows.first(where: { $0.id == edit.id }) else { return }
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value != rule[keyPath: edit.key] else {
                field.stringValue = value
                return
            }
            rule[keyPath: edit.key] = value
            parent.update(rule)
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)), let field = control as? NSTextField,
                  let edit = textEdit, edit.field === field else { return false }
            textEdit = nil
            field.abortEditing()
            if let rule = parent.rows.first(where: { $0.id == edit.id }) { field.stringValue = rule[keyPath: edit.key] }
            field.isEditable = false
            field.isSelectable = false
            table?.window?.makeFirstResponder(table)
            return true
        }
        func menu(at index: Int, in table: NSTableView) -> NSMenu {
            let menu = NSMenu()
            func item(_ title: String, _ action: Selector, _ context: Any? = nil) {
                let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                entry.target = self
                entry.representedObject = context
            }
            guard parent.rows.indices.contains(index) else {
                item("末尾に追加", #selector(append))
                return menu
            }
            let id = parent.rows[index].id
            let ids = table.selectedRowIndexes.compactMap {
                parent.rows.indices.contains($0) ? parent.rows[$0].id : nil
            }
            item("この行の上に追加", #selector(above(_:)), id)
            item("この行の下に追加", #selector(below(_:)), id)
            menu.addItem(.separator())
            item(ids.count > 1 ? "選択した\(ids.count)行を削除" : "この行を削除", #selector(erase(_:)), ids)
            return menu
        }
        @objc private func append() { parent.insert(.end) }
        @objc private func above(_ item: NSMenuItem) {
            if let id = item.representedObject as? UUID { parent.insert(.before(id)) }
        }
        @objc private func below(_ item: NSMenuItem) {
            if let id = item.representedObject as? UUID { parent.insert(.after(id)) }
        }
        @objc private func erase(_ item: NSMenuItem) {
            if let ids = item.representedObject as? [UUID] { parent.remove(Set(ids)) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = Table()
        for column in Self.columns {
            let col = NSTableColumn(identifier: .init(column.title))
            col.title = column.title
            col.sortDescriptorPrototype = NSSortDescriptor(key: column.title, ascending: true)
            table.addTableColumn(col)
        }
        table.allowsMultipleSelection = true
        table.autoresizingMask = [.width]
        table.setAccessibilityLabel("英字表記辞書")
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.editCell(_:))
        context.coordinator.table = table
        table.rowMenu = { [weak table, weak coordinator = context.coordinator] index in
            guard let table, let coordinator else { return NSMenu() }
            return coordinator.menu(at: index, in: table)
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? Table else { return }
        let coordinator = context.coordinator
        coordinator.updating = true
        defer { coordinator.updating = false }
        let previous = coordinator.parent.rows
        coordinator.parent = self
        if table.numberOfRows != rows.count || !rows.elementsEqual(previous, by: { $0.id == $1.id }) {
            table.reloadData()
        } else {
            for (index, column) in Self.columns.enumerated() {
                let changed = IndexSet(rows.indices.filter {
                    rows[$0][keyPath: column.display] != previous[$0][keyPath: column.display]
                })
                if !changed.isEmpty {
                    table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: index))
                }
            }
        }
        if table.sortDescriptors != sort { table.sortDescriptors = sort }
        let indexes = IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
        if indexes != table.selectedRowIndexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
        if let id = newInput {
            DispatchQueue.main.async {
                guard coordinator.parent.newInput == id else { return }
                coordinator.parent.newInput = nil
                if let row = coordinator.parent.rows.firstIndex(where: { $0.id == id }) {
                    table.scrollRowToVisible(row)
                    coordinator.beginEditing(in: table, row: row, column: 0)
                }
            }
        }
    }
}
