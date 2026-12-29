import AppKit

struct ConnectionRow {
    enum State { case ready, warning, checking, idle }
    let id: String
    let name: String
    let remote: String
    let localPort: UInt16?
    let state: State
    let detail: String
    let canSync: Bool
    let canStop: Bool

    var endpoint: String { localPort.map { "127.0.0.1:\($0)" } ?? "未分配" }
}

enum ConnectionCommand {
    case login, connectAll, syncAll, web, configure, token, project, stopAll
    case sync(String), stop(String), copyEndpoint(String), selectGateway(String)
}

@MainActor final class StatusLabel: NSTextField {
    override var stringValue: String { didSet { toolTip = stringValue } }

    init(_ message: String) {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = true
        isBordered = false
        drawsBackground = false
        font = .systemFont(ofSize: 13)
        textColor = .labelColor
        lineBreakMode = .byWordWrapping
        usesSingleLineMode = false
        cell?.wraps = true
        cell?.isScrollable = false
        stringValue = message
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
}

@MainActor final class ConnectionWindow: NSWindowController,
    NSTabViewDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    private let command: (ConnectionCommand) -> Void
    private let table = NSTableView()
    private let search = NSSearchField()
    private let gatewayTabs = NSTabView()
    private let gatewayContent = NSView()
    private let gatewayTitles: [String: String]
    private var gatewaySearches: [String: String] = [:]
    private let summary = NSTextField(labelWithString: "尚无资源")
    private let progress = NSProgressIndicator()
    private let empty = NSTextField(labelWithString: "点击上方“连接 / 刷新全部 MySQL”发现资源")
    private var rows: [ConnectionRow] = []
    private var visible: [ConnectionRow] = []
    private var busy = false
    private var buttons: [String: NSButton] = [:]

    init(status: NSTextField, gateways: [(host: String, title: String)], selectedGateway: String,
         command: @escaping (ConnectionCommand) -> Void) {
        self.command = command
        gatewayTitles = Dictionary(uniqueKeysWithValues: gateways.map { ($0.host, $0.title) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Bastion"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 850, height: 540)
        super.init(window: window)
        gatewayTabs.setAccessibilityLabel("堡垒机实例")
        for gateway in gateways {
            let item = NSTabViewItem(identifier: gateway.host)
            item.label = gateway.title
            item.view = NSView()
            gatewayTabs.addTabViewItem(item)
        }
        gatewayTabs.selectTabViewItem(withIdentifier: selectedGateway)
        gatewayContent.autoresizingMask = [.width, .height]
        if let panel = gatewayTabs.selectedTabViewItem?.view {
            gatewayContent.frame = panel.bounds
            panel.addSubview(gatewayContent)
        }
        gatewayTabs.delegate = self
        buildContent(status: status)
        window.center()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func update(rows: [ConnectionRow]) {
        self.rows = rows
        let ready = rows.filter { $0.state == .ready }.count
        let warnings = rows.filter { $0.state == .warning }.count
        summary.stringValue = "\(rows.count) 个资源" + (ready > 0 ? "  ·  \(ready) 已就绪" : "") +
            (warnings > 0 ? "  ·  \(warnings) 需关注" : "")
        applySearch()
        updateButtons()
    }

    func setBusy(_ value: Bool) {
        busy = value
        progress.isHidden = !value
        if value { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        updateButtons()
    }

    func updateGatewayCounts(_ ready: [String: Int]) {
        for item in gatewayTabs.tabViewItems {
            guard let host = item.identifier as? String, let title = gatewayTitles[host] else { continue }
            let count = ready[host, default: 0]
            item.label = count > 0 ? "\(title) · \(count) 已就绪" : title
        }
    }

    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        if let host = tabView.selectedTabViewItem?.identifier as? String {
            gatewaySearches[host] = search.stringValue
        }
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let host = tabViewItem?.identifier as? String, let panel = tabViewItem?.view else { return }
        gatewayContent.removeFromSuperview()
        gatewayContent.frame = panel.bounds
        panel.addSubview(gatewayContent)
        search.stringValue = gatewaySearches[host] ?? ""
        command(.selectGateway(host))
    }

    private func buildContent(status: NSTextField) {
        guard let content = window?.contentView else { return }
        let heading = NSTextField(labelWithString: "Bastion · Mac 原生连接")
        heading.font = .systemFont(ofSize: 22, weight: .semibold)
        let description = NSTextField(labelWithString: "数据库交给 DataGrip；SSH / RDP 和文件传输在堡垒机网页中操作。")
        let introduction = NSStackView(views: [heading, description])
        introduction.orientation = .vertical
        introduction.alignment = .leading
        introduction.spacing = 10
        introduction.translatesAutoresizingMaskIntoConstraints = false
        gatewayTabs.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(introduction)
        content.addSubview(gatewayTabs)

        let web = actionButton("打开堡垒机网页", action: .web)
        let login = actionButton("自动登录 Ego", action: .login)
        let refresh = actionButton("连接 / 刷新全部 MySQL", action: .connectAll)
        let sync = actionButton("同步全部 MySQL 到 DataGrip", action: .syncAll)
        buttons = ["web": web, "connect": login, "refresh": refresh, "sync": sync]
        let loginRow = NSStackView(views: [actionButton("登录配置…", action: .configure), login,
                                         actionButton("查看动态令牌", action: .token)])
        let mysqlRow = NSStackView(views: [refresh, sync])
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        progress.isHidden = true
        progress.widthAnchor.constraint(equalToConstant: 14).isActive = true
        progress.heightAnchor.constraint(equalToConstant: 14).isActive = true
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let statusRow = NSStackView(views: [progress, status])
        let controls = NSStackView(views: [web, loginRow, mysqlRow, statusRow])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 14
        controls.translatesAutoresizingMaskIntoConstraints = false
        gatewayContent.addSubview(controls)
        statusRow.widthAnchor.constraint(equalTo: controls.widthAnchor).isActive = true

        let header = NSView()
        let title = NSTextField(labelWithString: "MySQL 资源")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        summary.font = .systemFont(ofSize: 12)
        summary.textColor = .secondaryLabelColor
        search.placeholderString = "搜索名称或地址"
        search.setAccessibilityLabel("搜索数据库资源")
        search.target = self
        search.action = #selector(searchChanged)
        search.sendsSearchStringImmediately = true
        for view in [title, summary, search] { view.translatesAutoresizingMaskIntoConstraints = false; header.addSubview(view) }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        table.style = .fullWidth
        table.rowHeight = 44
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.usesAlternatingRowBackgroundColors = false
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("数据库连接列表")
        for (key, label, width) in [("resource", "数据库", 510.0), ("endpoint", "本机地址", 190.0),
                                     ("state", "状态", 130.0), ("actions", "", 40.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = label
            column.width = width
            column.minWidth = key == "resource" ? 270 : width
            column.resizingMask = key == "resource" ? [.autoresizingMask, .userResizingMask] : []
            table.addTableColumn(column)
        }
        scroll.documentView = table
        empty.font = .systemFont(ofSize: 13)
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        for view in [header, scroll, empty] { view.translatesAutoresizingMaskIntoConstraints = false; gatewayContent.addSubview(view) }
        NSLayoutConstraint.activate([
            introduction.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            introduction.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            introduction.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            gatewayTabs.topAnchor.constraint(equalTo: introduction.bottomAnchor, constant: 12),
            gatewayTabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            gatewayTabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            gatewayTabs.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
            controls.topAnchor.constraint(equalTo: gatewayContent.topAnchor, constant: 15),
            controls.leadingAnchor.constraint(equalTo: gatewayContent.leadingAnchor, constant: 14),
            controls.trailingAnchor.constraint(equalTo: gatewayContent.trailingAnchor, constant: -14),
            header.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 40),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            summary.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 12),
            summary.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            search.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            search.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            search.widthAnchor.constraint(equalToConstant: 210),
            search.leadingAnchor.constraint(greaterThanOrEqualTo: summary.trailingAnchor, constant: 16),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: gatewayContent.bottomAnchor, constant: -14),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    private func actionButton(_ title: String, action: ConnectionCommand) -> NSButton {
        let button = CommandButton(title: title, command: action, target: self, action: #selector(buttonInvoked(_:)))
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 13)
        return button
    }

    private func updateButtons() {
        buttons["connect"]?.isEnabled = !busy
        buttons["refresh"]?.isEnabled = !busy
        buttons["web"]?.isEnabled = true
        buttons["sync"]?.isEnabled = !busy && rows.contains { $0.canSync }
    }
    @objc private func buttonInvoked(_ sender: CommandButton) { command(sender.command) }
    @objc private func menuInvoked(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? ConnectionCommand { command(value) }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let value = item.representedObject as? ConnectionCommand else { return true }
        switch value {
        case .sync(let id): return !busy && rows.contains { $0.id == id && $0.canSync }
        case .stop(let id): return !busy && rows.contains { $0.id == id && $0.canStop }
        case .stopAll: return !busy && rows.contains { $0.canStop }
        case .copyEndpoint, .web: return true
        default: return !busy
        }
    }
    private func menuItem(_ title: String, _ value: ConnectionCommand) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(menuInvoked(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = value
        return item
    }

    @objc private func searchChanged() { applySearch() }
    private func applySearch() {
        let selected = visible.indices.contains(table.selectedRow) ? visible[table.selectedRow].id : nil
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        visible = query.isEmpty ? rows : rows.filter {
            $0.name.localizedStandardContains(query) || $0.remote.localizedStandardContains(query) || $0.endpoint.localizedStandardContains(query)
        }
        table.reloadData()
        if let selected, let index = visible.firstIndex(where: { $0.id == selected }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        empty.stringValue = rows.isEmpty ? "点击上方“连接 / 刷新全部 MySQL”发现资源" : "没有匹配的数据库"
        empty.isHidden = !visible.isEmpty
    }
    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        guard visible.indices.contains(index) else { return nil }
        let row = visible[index]
        switch tableColumn?.identifier.rawValue {
        case "resource": return ResourceCell(name: row.name, remote: row.remote)
        case "endpoint":
            let cell = NSTableCellView()
            let label = NSTextField(labelWithString: row.endpoint)
            label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            label.isSelectable = true
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.textField = label
            cell.addSubview(label)
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        case "state": return StateCell(state: row.state, detail: row.detail)
        case "actions":
            let menu = NSMenu()
            if row.localPort != nil { menu.addItem(menuItem("复制本机地址", .copyEndpoint(row.endpoint))) }
            menu.addItem(menuItem("同步到 DataGrip", .sync(row.id)))
            menu.addItem(.separator())
            menu.addItem(menuItem("停止连接", .stop(row.id)))
            let cell = NSTableCellView()
            let button = RowMenuButton(menu: menu)
            button.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(button)
            NSLayoutConstraint.activate([button.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
                button.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 28), button.heightAnchor.constraint(equalToConstant: 28)])
            return cell
        default: return nil
        }
    }
}

@MainActor private final class CommandButton: NSButton {
    let command: ConnectionCommand
    init(title: String, command: ConnectionCommand, target: AnyObject, action: Selector) {
        self.command = command
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
}

@MainActor private final class RowMenuButton: NSPopUpButton {
    init(menu: NSMenu) {
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28), pullsDown: true)
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "连接操作")
        menu.insertItem(title, at: 0)
        self.menu = menu
        imagePosition = .imageOnly
        isBordered = false
        (cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        contentTintColor = .secondaryLabelColor
        setAccessibilityLabel("连接操作")
        toolTip = "连接操作"
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
}

@MainActor private final class ResourceCell: NSTableCellView {
    init(name: String, remote: String) {
        super.init(frame: .zero)
        let title = NSTextField(labelWithString: name)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingMiddle
        let subtitle = NSTextField(labelWithString: remote)
        subtitle.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        subtitle.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [title, subtitle])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        textField = title
        toolTip = name + "\n" + remote
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
}

@MainActor private final class StateCell: NSTableCellView {
    private let tint: NSColor
    private let pill = NSView()
    init(state: ConnectionRow.State, detail: String) {
        let title: String, symbol: String
        switch state {
        case .ready: title = "已就绪"; symbol = "checkmark.circle.fill"; tint = .systemGreen
        case .warning: title = "需关注"; symbol = "exclamationmark.triangle.fill"; tint = .systemOrange
        case .checking: title = "验证中"; symbol = "arrow.triangle.2.circlepath"; tint = .systemBlue
        case .idle: title = "未连接"; symbol = "circle.dashed"; tint = .secondaryLabelColor
        }
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .labelColor
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        icon.contentTintColor = tint
        let stack = NSStackView(views: [icon, label])
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 5
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(stack)
        addSubview(pill)
        toolTip = detail
        setAccessibilityLabel(title + "，" + detail)
        NSLayoutConstraint.activate([pill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            pill.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 7),
            stack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -7),
            stack.topAnchor.constraint(equalTo: pill.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -4),
            icon.widthAnchor.constraint(equalToConstant: 11), icon.heightAnchor.constraint(equalToConstant: 11)])
        updateTint()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateTint() }
    private func updateTint() {
        effectiveAppearance.performAsCurrentDrawingAppearance { pill.layer?.backgroundColor = tint.withAlphaComponent(0.11).cgColor }
    }
}
