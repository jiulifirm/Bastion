import AppKit
import BastionClients
import BastionCore
import BastionProtocol
import Darwin

@main
enum BastionMain {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--mcp") {
            Darwin.signal(SIGPIPE, SIG_IGN)
            let host = MCPStdioHost(
                serverValidator: { NativeCodeIdentity.matchesCurrentExecutable($0) },
                launch: { activate in try await launchNativeApplication(activates: activate) },
                ended: { exit(0) }
            )
            host.start()
            withExtendedLifetime(host) { dispatchMain() }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--native-messaging") {
            guard CommandLine.arguments.indices.contains(index + 1), NativeCodeIdentity.isEgoParent(),
                  let resources = Bundle.main.resourceURL else { exit(1) }
            do {
                Darwin.signal(SIGPIPE, SIG_IGN)
                let origin = try EgoExtension.origin(resources: resources)
                let host = try NativeMessagingHost(origin: CommandLine.arguments[index + 1], allowedOrigin: origin,
                    serverValidator: { NativeCodeIdentity.matchesCurrentExecutable($0) },
                    launch: { try await launchNativeApplication() }, ended: { exit(0) })
                try host.start()
                withExtendedLifetime(host) { dispatchMain() }
            } catch { exit(1) }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--import-windows-token"),
           CommandLine.arguments.indices.contains(index + 1) {
            let file = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let automatic = CommandLine.arguments.contains("--enable-automatic-login-after-import")
            Task.detached {
                do {
                    try await WindowsTokenMigration.run(invitationFile: file, enableAutomaticLogin: automatic)
                    FileHandle.standardOutput.write(Data("{\"imported\":true}\n".utf8))
                    exit(0)
                } catch {
                    let value = ["imported": "false", "code": WindowsTokenMigration.failureCode(error)]
                    if let data = try? JSONSerialization.data(withJSONObject: value) {
                        FileHandle.standardOutput.write(data + Data([10]))
                    }
                    exit(1)
                }
            }
            dispatchMain()
        }
        if CommandLine.arguments.contains("--forward-sso") {
            forwardSSO()
            return
        }
        if CommandLine.arguments.contains("--ssh-askpass") {
            askpass()
            return
        }
        if CommandLine.arguments.contains("--help") {
            print("Bastion: launch the macOS app, then open a database from the bastion portal. --mcp runs the local stdio MCP bridge; --forward-sso forwards one encrypted URL from stdin through the system URL handler.")
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor private static func launchNativeApplication(activates: Bool = true) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activates
        _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
    }

    @MainActor private static func forwardSSO() {
        var input = Data()
        defer { input.resetBytes(in: 0..<input.count) }
        do {
            while let part = try FileHandle.standardInput.read(upToCount: 4096), !part.isEmpty {
                guard input.count + part.count <= 65_536 else { exit(1) }
                input.append(part)
            }
            guard let uri = String(data: input, encoding: .utf8), let url = URL(string: uri) else { exit(1) }
            _ = try SsoEnvelope.decode(uri)
            guard NSWorkspace.shared.open(url) else { exit(1) }
        } catch { exit(1) }
    }

    @MainActor private static func askpass() {
        let prompt = CommandLine.arguments.dropFirst(2).joined(separator: " ")
        if prompt.lowercased().contains("yes/no") {
            let alert = NSAlert()
            alert.messageText = "核对 SFTP 主机密钥"
            alert.informativeText = prompt + "\n\n请与管理员提供的指纹核对。"
            alert.addButton(withTitle: "指纹一致，信任此主机")
            alert.addButton(withTitle: "取消")
            let accepted = alert.runModal() == .alertFirstButtonReturn
            FileHandle.standardOutput.write(Data((accepted ? "yes\n" : "no\n").utf8))
            return
        }
        guard prompt.lowercased().contains("password"),
              let path = ProcessInfo.processInfo.environment["BASTION_ASKPASS_SOCKET"],
              var value = try? AskpassBroker.receive(socketPath: path) else { exit(1) }
        FileHandle.standardOutput.write(value)
        FileHandle.standardOutput.write(Data([10]))
        value.resetBytes(in: 0..<value.count)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    struct Active {
        let id: String
        var session: DatabaseSession
        let tunnel: BastionTunnel
        let port: UInt16
        var health = "端口已就绪"
        var verified = false
    }

    var selectedGateway = GatewayPolicy.resolve(UserDefaults.standard.string(forKey: "SelectedGateway") ?? "") ?? .current
    var window: NSWindow!
    var tray: NSStatusItem!
    let initialStatus = "点击“连接 / 刷新全部 MySQL”恢复数据库连接。"
    private lazy var status = StatusLabel(initialStatus)
    var gatewayStatuses: [String: String] = [:]
    var connectionWindow: ConnectionWindow?
    var active: [Active] = []
    var mysqlResources: [String: [MySQLResource]] = [:]
    var fixedPorts: FixedPortStore?
    var connecting: Set<String> = []
    var resourceErrors: [String: String] = [:]
    var syncing = false { didSet { updateActivity() } }
    var synchronization: Task<Void, Never>?
    var requests: [UUID: Task<Void, Never>] = [:] { didSet { updateActivity() } }
    var pendingURIs: [String] = []
    var portalLogin: Task<Void, Never>? { didSet { updateActivity() } }
    var tokenWindow: TokenWindow?
    var portalBridge: PortalBridge?
    var portalConfiguration: PortalBridge.Configuration?
    var portalStartup: Task<Void, Never>?
    var extensionBridge: NativeBridgeServer?
    var extensionConnected = false
    var mcpServer: MCPControlServer?

    var project: URL? {
        if let path = UserDefaults.standard.string(forKey: "DataGripProject") {
            let selected = URL(fileURLWithPath: path, isDirectory: true)
            if DataGripProjects.isProject(selected) { return selected }
        }
        return DataGripProjects.automatic()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(receiveURL(_:reply:)),
                                                   forEventClass: AEEventClass(kInternetEventClass),
                                                   andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let applicationMenu = NSMenuItem()
        menu.addItem(applicationMenu)
        let submenu = NSMenu()
        let projectItem = submenu.addItem(withTitle: "DataGrip 项目…", action: #selector(chooseProject), keyEquivalent: "")
        projectItem.target = self
        let extensionItem = submenu.addItem(withTitle: "Ego 通信扩展…", action: #selector(showExtension), keyEquivalent: "")
        extensionItem.target = self
        submenu.addItem(.separator())
        submenu.addItem(withTitle: "退出 Bastion", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        applicationMenu.submenu = submenu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        for (title, action, key) in [("剪切", #selector(NSText.cut(_:)), "x"),
                                     ("拷贝", #selector(NSText.copy(_:)), "c"),
                                     ("粘贴", #selector(NSText.paste(_:)), "v"),
                                     ("全选", #selector(NSText.selectAll(_:)), "a")] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        editItem.submenu = editMenu
        menu.addItem(editItem)
        NSApp.mainMenu = menu
        tray = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        tray.button?.title = "Bastion"
        tray.menu = NSMenu()
        for (title, selector) in [("显示连接", #selector(showWindow)), ("打开堡垒机网页", #selector(openPortal)),
                                  ("停止全部隧道", #selector(stopAll)), ("退出", #selector(quit))] {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            tray.menu?.addItem(item)
        }
        buildWindow()
        do {
            fixedPorts = try FixedPortStore()
            for gateway in GatewayPolicy.supported {
                if let data = UserDefaults.standard.data(forKey: gateway.settingKey("MySQLResourcesV1")),
                   let saved = try? JSONDecoder().decode([MySQLResource].self, from: data),
                   saved.count <= 256, saved.allSatisfy(\.isValid), Set(saved.map(\.key)).count == saved.count {
                    mysqlResources[gateway.host] = saved
                }
            }
            refreshRows()
        } catch { show(error) }
        showWindow()
        do {
            guard let resources = Bundle.main.resourceURL else { throw NativeBridgeError.unavailable }
            extensionBridge = try NativeBridgeServer(origin: EgoExtension.origin(resources: resources),
                peerValidator: { NativeCodeIdentity.matchesCurrentExecutable($0) }, connection: { [weak self] connected in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.extensionConnected = connected
                    if self.portalLogin == nil && self.requests.isEmpty {
                        self.setStatus(connected ? "Ego 通信扩展已连接。网页刷新后会自动重新接入。" : "Ego 通信扩展已断开，正在等待自动重新接入。")
                    }
                }
            }, delivery: { [weak self] message in
                Task { @MainActor [weak self] in
                    switch message {
                    case .uri(let uri, let gateway): self?.handleURI(uri, gateway: gateway)
                    case .structured(let delivery, let gateway): self?.receiveDelivery(delivery, gateway: gateway)
                    }
                }
            })
        } catch { show(error) }
        do {
            mcpServer = try MCPControlServer(
                peerValidator: { NativeCodeIdentity.matchesCurrentExecutable($0) },
                handler: { [weak self] tool, arguments in
                    await MainActor.run { [weak self] in self }?.handleMCPTool(tool, arguments: arguments)
                        ?? .failure(code: "app-unavailable", message: "Bastion 应用实例正在退出。")
                }
            )
        } catch {
            // Do not fail app startup if an auxiliary MCP listener cannot bind; user still has full GUI.
        }
        portalStartup = Task { [self] in
            do {
                let bridge = try PortalBridge(deliveryHandler: { [weak self] delivery in
                    Task { @MainActor [weak self] in self?.receiveDelivery(delivery) }
                }) { [weak self] uri in
                    Task { @MainActor [weak self] in self?.handleURI(uri) }
                }
                portalBridge = bridge
                portalConfiguration = try await bridge.start()
            } catch { if !Task.isCancelled { setStatus("本机网页接入口未启动，请重新打开程序。") } }
        }
        for uri in pendingURIs { handleURI(uri) }
        pendingURIs.removeAll()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    private func buildWindow() {
        let gateways = GatewayPolicy.supported.map { policy in
            (host: policy.host, title: (policy.host == GatewayPolicy.current.host ? "公有云" : "私有云") + " · " + policy.host)
        }
        let controller = ConnectionWindow(status: status, gateways: gateways,
                                          selectedGateway: selectedGateway.host) { [weak self] command in self?.perform(command) }
        connectionWindow = controller
        window = controller.window
        refreshRows()
    }

    private func updateActivity() {
        connectionWindow?.setBusy(syncing || portalLogin != nil || !requests.isEmpty)
    }

    func setStatus(_ message: String, for policy: GatewayPolicy? = nil) {
        let host = (policy ?? selectedGateway).host
        gatewayStatuses[host] = message
        if host == selectedGateway.host { status.stringValue = message }
    }

    private func perform(_ command: ConnectionCommand) {
        switch command {
        case .login: loginPortal(for: selectedGateway, connectMySQL: false, foreground: true)
        case .connectAll: loginPortal(for: selectedGateway)
        case .syncAll: synchronize(active.filter { $0.session.kind == .mysql && $0.session.gateway == selectedGateway.host })
        case .web: openPortal()
        case .configure: configurePortal(for: selectedGateway)
        case .token: showToken()
        case .project: chooseProject()
        case .stopAll: stopAll()
        case .selectGateway(let host):
            guard let gateway = GatewayPolicy.resolve(host) else { return }
            selectedGateway = gateway
            UserDefaults.standard.set(host, forKey: "SelectedGateway")
            status.stringValue = gatewayStatuses[host] ?? initialStatus
            refreshRows()
        case .sync(let id):
            if let item = active.first(where: { $0.id == id }) { synchronize(item) }
        case .stop(let id):
            guard let item = active.first(where: { $0.id == id }) else { return }
            Task { await item.tunnel.stop(); active.removeAll { $0.id == id }; refreshRows() }
        case .copyEndpoint(let endpoint):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(endpoint, forType: .string)
        }
    }

    @objc func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openPortal() {
        let policy = selectedGateway
        Task {
            do {
                try await openPortalURL(for: policy)
                setStatus("已在 Ego 打开堡垒机网页。", for: policy)
                preparePortal(for: policy)
            } catch { setStatus("未能打开 Ego 堡垒机网页，请检查浏览器后重试。", for: policy) }
        }
    }

    func openPortalURL(for policy: GatewayPolicy) async throws {
        guard let browser = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.citrolabs.ego.lite"),
              let url = URL(string: "https://\(policy.host)/") else { throw PortalLoginError.helperMissing }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: configuration)
    }

    func activateEgo() async throws {
        guard let browser = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.citrolabs.ego.lite") else {
            throw PortalLoginError.helperMissing
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: browser, configuration: configuration)
    }

    @objc private func showExtension() {
        let folder = NativeSocket.directory.appendingPathComponent("ego-extension", isDirectory: true)
        NSWorkspace.shared.open(folder)
        let alert = NSAlert()
        alert.messageText = "Ego 通信扩展"
        alert.informativeText = "首次使用时，在 Ego 的扩展管理页启用开发者模式，选择“加载已解压的扩展程序”，然后选择刚打开的 ego-extension 文件夹。安装后会自动接入堡垒机页面，无需重复注入。"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func preparePortal(for policy: GatewayPolicy) {
        guard requests.isEmpty, portalLogin == nil, !syncing else { return }
        guard let extensionBridge else { setStatus("堡垒机网页已打开，原生通信通道尚未启动。", for: policy); return }
        setStatus("堡垒机网页已打开，正在连接 Ego 通信扩展…", for: policy)
        portalLogin = Task {
            var shouldLogin = false
            do {
                if policy.host == GatewayPolicy.privateCloud.host { try await PortalReporter(policy: policy).verifyGateway() }
                let outcome = try await extensionBridge.execute(action: "prepare", foreground: true, gateway: policy.host)
                switch outcome {
                case "ready": setStatus("已在 Ego 打开堡垒机网页，通信扩展已接入。", for: policy)
                case "busy": setStatus("堡垒机网页已在 Ego 打开，正在处理上一项操作，请稍候。", for: policy)
                case "needs-login":
                    shouldLogin = UserDefaults.standard.bool(forKey: policy.settingKey("PortalAutomaticLogin"))
                    setStatus("堡垒机网页已在 Ego 打开，请登录。", for: policy)
                default: setStatus("堡垒机网页已打开，请处理网页中的登录或认证提示。", for: policy)
                }
            } catch { if !Task.isCancelled { show(error, for: policy) } }
            portalLogin = nil
            if shouldLogin, !Task.isCancelled { loginPortal(for: policy, connectMySQL: false, foreground: true) }
        }
    }

    private func configurePortal(for policy: GatewayPolicy) {
        do {
            let saved = try PortalCredentialStore.load(for: policy)
            let alert = NSAlert()
            alert.messageText = "堡垒机登录配置"
            alert.informativeText = "目标：\(policy.host)\n账号、密码和令牌种子保存在本机 Keychain。密码和种子留空可保留已保存项。"
            let username = NSTextField(string: saved?.username ?? "")
            username.placeholderString = "登录名"
            let password = NSSecureTextField(string: "")
            password.placeholderString = "密码（留空保留）"
            let seed = NSSecureTextField(string: "")
            seed.placeholderString = "TOTP Base32 种子或 otpauth:// URI（留空保留）"
            let phone = NSButton(checkboxWithTitle: "使用手机令牌登录（账号、密码和 TOTP）", target: nil, action: nil)
            phone.state = saved?.phoneToken == true ? .on : .off
            let automatic = NSButton(checkboxWithTitle: "打开堡垒机网页时自动登录", target: nil, action: nil)
            automatic.state = UserDefaults.standard.bool(forKey: policy.settingKey("PortalAutomaticLogin")) ? .on : .off
            let feedback = NSTextField(wrappingLabelWithString: "")
            feedback.textColor = .systemRed
            let fields = NSStackView(views: [username, password, seed, phone, automatic, feedback])
            fields.orientation = .vertical
            fields.alignment = .leading
            fields.spacing = 10
            fields.frame = NSRect(x: 0, y: 0, width: 440, height: 210)
            for field in [username, password, seed] { field.widthAnchor.constraint(equalToConstant: 440).isActive = true }
            feedback.widthAnchor.constraint(equalToConstant: 440).isActive = true
            alert.accessoryView = fields
            alert.addButton(withTitle: "保存到 Keychain")
            alert.addButton(withTitle: "取消")
            defer { password.stringValue = ""; seed.stringValue = "" }
            while alert.runModal() == .alertFirstButtonReturn {
                for field in [username, password, seed] { field.validateEditing() }
                do {
                    let profile = try PortalLoginProfile(username: username.stringValue,
                        password: password.stringValue.isEmpty ? saved?.password ?? "" : password.stringValue,
                        otpInput: seed.stringValue.isEmpty ? saved?.otpInput : seed.stringValue, phoneToken: phone.state == .on)
                    try PortalCredentialStore.save(profile, for: policy)
                    UserDefaults.standard.set(automatic.state == .on, forKey: policy.settingKey("PortalAutomaticLogin"))
                    setStatus("登录配置已保存到本机 Keychain。可点击“自动登录 Ego”进行验证。", for: policy)
                    return
                } catch {
                    show(error, for: policy)
                    feedback.stringValue = errorMessage(error)
                }
            }
        } catch { show(error, for: policy) }
    }

    private func loginPortal(for policy: GatewayPolicy, connectMySQL: Bool = true, foreground: Bool = false) {
        guard requests.isEmpty else { setStatus("正在验证现有隧道，请完成后再刷新。", for: policy); return }
        guard portalLogin == nil, !syncing else { return }
        setStatus("正在通过 Ego 通信扩展检查堡垒机会话…", for: policy)
        portalLogin = Task {
            defer { portalLogin = nil }
            do {
                guard let extensionBridge else { throw NativeBridgeError.unavailable }
                if policy.host == GatewayPolicy.privateCloud.host { try await PortalReporter(policy: policy).verifyGateway() }
                if !extensionConnected { try await openPortalURL(for: policy) }
                else if foreground { try await activateEgo() }
                let state = try await extensionBridge.execute(action: "prepare", foreground: foreground, gateway: policy.host)
                if state == "ready" {
                    if connectMySQL {
                        let outcome = try await extensionBridge.execute(action: "connect", foreground: foreground, gateway: policy.host)
                        setStatus(outcome == "logged-in" ? "MySQL 会话已交接，请查看固定端口连接状态。" : "部分 MySQL 需要处理认证或检查连接。", for: policy)
                    } else { setStatus("Ego 已登录，通信扩展已接入。", for: policy) }
                    return
                }
                guard state == "needs-login" else {
                    setStatus(state == "busy"
                        ? "Ego 网页正在处理另一项操作，请稍候再登录。"
                        : "Ego 通信已接通，请在网页中处理登录或认证提示。", for: policy)
                    return
                }
                setStatus("正在读取本机登录配置；如有 Keychain 授权提示，请在系统窗口处理。", for: policy)
                let saved = try await Task.detached(priority: .userInitiated) { try PortalCredentialStore.load(for: policy) }.value
                try Task.checkCancellation()
                guard let profile = saved else { configurePortal(for: policy); return }
                let lastAttempt = policy.settingKey("PortalLoginLastAttempt")
                let last = UserDefaults.standard.object(forKey: lastAttempt) as? Date
                try await waitForPortalLogin(seconds: profile.retryDelay(since: last), for: policy)
                if profile.phoneToken, let input = profile.otpInput {
                    let remaining = try TOTP(input).secondsRemaining()
                    if remaining <= 5 { try await waitForPortalLogin(seconds: remaining + 1, for: policy) }
                }
                try Task.checkCancellation()
                setStatus("正在 Ego 中检查登录状态；本次最多提交一次。", for: policy)
                var payload = try profile.handoff()
                defer { payload.resetBytes(in: 0..<payload.count) }
                UserDefaults.standard.set(Date(), forKey: lastAttempt)
                let outcome = try await extensionBridge.execute(action: "login", login: payload,
                    connectMySQL: connectMySQL, foreground: foreground, gateway: policy.host)
                switch outcome {
                case "logged-in": setStatus(connectMySQL ? "Ego 已登录，全部 MySQL 会话已交接，请查看固定端口连接状态。" : "Ego 已登录，可在堡垒机网页中继续操作。", for: policy)
                case "partial": setStatus("Ego 已登录，部分 MySQL 需要处理认证或检查连接；其余隧道已交接。", for: policy)
                default: setStatus("自动登录已停止，请在 Ego 中检查登录表单、验证码或认证提示。不会自动重试。", for: policy)
                }
            } catch { if !Task.isCancelled { show(error, for: policy) } }
        }
    }

    func waitForPortalLogin(seconds: Int, for policy: GatewayPolicy) async throws {
        guard seconds > 0 else { return }
        for remaining in (1...seconds).reversed() {
            try Task.checkCancellation()
            setStatus("正在等待登录间隔，\(remaining) 秒后自动继续…", for: policy)
            try await Task.sleep(for: .seconds(1))
        }
    }

    @objc private func showToken() {
        do {
            guard let profile = try PortalCredentialStore.load(for: selectedGateway), let input = profile.otpInput else {
                setStatus("请先在登录配置中保存动态令牌种子。")
                return
            }
            let token = try TOTP(input)
            tokenWindow?.close()
            tokenWindow = TokenWindow(token: token)
            tokenWindow?.showWindow(nil)
        } catch { show(error) }
    }

    @objc private func chooseProject() {
        let panel = NSOpenPanel()
        panel.message = "通常会自动使用 DataGrip 当前项目；也可在这里指定其他项目文件夹。"
        panel.directoryURL = project
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            guard DataGripProjects.isProject(url) else {
                setStatus("请选择包含 .idea 的 DataGrip 项目文件夹。")
                return
            }
            UserDefaults.standard.set(url.path, forKey: "DataGripProject")
            setStatus("后续连接将保存到 DataGrip 项目“\(url.lastPathComponent)”。")
        }
    }

    @objc func receiveURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let uri = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { return }
        if window == nil { pendingURIs.append(uri); return }
        handleURI(uri)
    }

    private func receiveDelivery(_ delivery: PortalDelivery, gateway policy: GatewayPolicy = .current) {
        guard delivery.isValid(for: policy) else { return }
        if delivery.kind == "mysql-catalog", let resources = delivery.resources {
            mysqlResources[policy.host] = resources
            if let data = try? JSONEncoder().encode(resources) {
                UserDefaults.standard.set(data, forKey: policy.settingKey("MySQLResourcesV1"))
            }
            do {
                for resource in resources { _ = try fixedPorts?.port(for: policy.host + "|" + resource.key) }
                refreshRows()
                if portalLogin == nil && requests.isEmpty && !syncing {
                    setStatus("发现 \(resources.count) 个 MySQL 资源，固定端口已准备。", for: policy)
                }
            } catch { show(error, for: policy) }
        } else if let resource = delivery.resource, mysqlResources[policy.host]?.contains(resource) == true {
            if let uri = delivery.uri {
                handleURI(uri, resource: resource, gateway: policy)
            } else if let encryptedDB = delivery.encryptedDB {
                handleSession(resource: resource, gateway: policy, legacyMySQL: true) {
                    try SsoEnvelope.decodeDatabasePayload(encryptedDB)
                }
            }
        }
    }

    private func handleURI(_ uri: String, resource suppliedResource: MySQLResource? = nil, gateway policy: GatewayPolicy = .current) {
        handleSession(resource: suppliedResource, gateway: policy) { try SsoEnvelope.decode(uri) }
    }

    private func handleSession(resource suppliedResource: MySQLResource?, gateway policy: GatewayPolicy, legacyMySQL: Bool = false,
                               decode: @escaping () throws -> [String: String]) {
        showWindow()
        let requestID = UUID()
        requests[requestID] = Task {
            defer { requests.removeValue(forKey: requestID) }
            do {
                let fields = try decode()
                guard fields["action"] == "db" else {
                    setStatus("SSH / RDP 请在堡垒机网页选择 Web 运维。此处不会转移浏览器会话票据。", for: policy)
                    return
                }
                if let type = fields["type"].flatMap(Int.init), [4, 5].contains(type) {
                    setStatus("文件传输请在堡垒机网页中操作。", for: policy)
                    return
                }
                let session = try DatabaseSession(fields: fields, allowedGateway: policy.host,
                                                  legacyMySQLResource: legacyMySQL ? suppliedResource : nil)
                let matches = (mysqlResources[policy.host] ?? []).filter { $0.matches(session) }
                let resource = suppliedResource ?? (matches.count == 1 ? matches[0] : nil)
                if let resource, !resource.matches(session) { throw BastionError.invalidSession }
                let identity = policy.host + "|" + (resource?.key ?? session.sourceName + "|" + session.username)
                guard !connecting.contains(identity) else { return }
                connecting.insert(identity)
                defer { connecting.remove(identity) }
                resourceErrors.removeValue(forKey: identity)
                setStatus("正在验证堡垒机会话…", for: policy)
                try await PortalReporter(policy: policy).report(session)
                try Task.checkCancellation()
                if let index = active.firstIndex(where: { $0.id == identity }) {
                    try await active[index].tunnel.replaceSession(session)
                    if let current = active.firstIndex(where: { $0.id == identity }) { active[current].session = session }
                } else {
                    let port: UInt16
                    if session.kind == .mysql {
                        guard let fixedPorts else { throw FixedPortError.invalidStore }
                        port = try fixedPorts.port(for: identity)
                    } else { port = 0 }
                    let tunnel = BastionTunnel(session: session)
                    let boundPort = try await tunnel.start(localPort: port)
                    if Task.isCancelled { await tunnel.stop(); return }
                    active.append(Active(id: identity, session: session, tunnel: tunnel, port: boundPort))
                }
                if session.kind == .mysql, let item = active.first(where: { $0.id == identity }) {
                    if let index = active.firstIndex(where: { $0.id == identity }) {
                        active[index].health = "正在验证 MySQL 握手"
                        active[index].verified = false
                    }
                    refreshRows()
                    do {
                        let version = try await MySQLProbe.check(localPort: item.port)
                        if let index = active.firstIndex(where: { $0.id == identity }) {
                            active[index].health = "握手通过 · \(version)"
                            active[index].verified = true
                        }
                    } catch {
                        if let index = active.firstIndex(where: { $0.id == identity }) {
                            switch error {
                            case MySQLProbeError.server(let code): active[index].health = "MySQL 返回错误 \(code)"
                            case MySQLProbeError.timedOut: active[index].health = "MySQL 握手超时，可刷新重试"
                            default: active[index].health = "未收到 MySQL 握手，可刷新重试"
                            }
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                refreshRows()
                let sessions = active.filter { $0.session.kind == .mysql && $0.session.gateway == policy.host }
                let count = sessions.count
                let verified = sessions.filter(\.verified).count
                setStatus(session.kind == .mysql
                    ? "MySQL 固定端口 \(count) 个，握手通过 \(verified) 个。可同步全部到 DataGrip。"
                    : "本机端口已就绪，可同步到 DataGrip。", for: policy)
            } catch {
                if !Task.isCancelled {
                    let message = errorMessage(error)
                    setStatus(message, for: policy)
                    if let resource = suppliedResource {
                        resourceErrors[policy.host + "|" + resource.key] = message
                        refreshRows()
                    }
                }
            }
        }
    }

    func refreshRows() {
        var result: [ConnectionRow] = []
        var displayed: Set<String> = []
        func state(_ item: Active?, error: String? = nil) -> ConnectionRow.State {
            if error != nil { return .warning }
            guard let item else { return .idle }
            if item.verified || item.session.kind != .mysql { return .ready }
            return item.health.hasPrefix("正在") ? .checking : .warning
        }
        let policy = selectedGateway
        for resource in mysqlResources[policy.host] ?? [] {
            let identity = policy.host + "|" + resource.key
            let item = active.first { $0.id == identity }
            let error = resourceErrors[identity]
            displayed.insert(identity)
            result.append(ConnectionRow(id: identity, name: resource.name,
                remote: "\(resource.host):\(resource.port) · \(resource.accountName)",
                localPort: try? fixedPorts?.port(for: identity), state: state(item, error: error),
                detail: error ?? item?.health ?? "连接全部以恢复此资源的会话。",
                canSync: item != nil, canStop: item != nil))
        }
        for item in active where item.session.gateway == policy.host && !displayed.contains(item.id) {
            result.append(ConnectionRow(id: item.id, name: item.session.sourceName,
                remote: "\(item.session.kind.name) · \(item.session.resourceHost):\(item.session.resourcePort)",
                localPort: item.port, state: state(item), detail: item.health, canSync: true, canStop: true))
        }
        connectionWindow?.update(rows: result)
        let ready = active.filter { $0.session.kind == .mysql && $0.verified && resourceErrors[$0.id] == nil }
        connectionWindow?.updateGatewayCounts(Dictionary(grouping: ready, by: { $0.session.gateway }).mapValues(\.count))
        extensionBridge?.updateResourceKeys(active.filter { $0.session.kind == .mysql }.map(\.id))
    }

    private func synchronize(_ item: Active) { synchronize([item]) }

    private func synchronize(_ items: [Active]) {
        let policy = selectedGateway
        guard !syncing else { return }
        guard requests.isEmpty, portalLogin == nil else { setStatus("请等待当前隧道连接完成后再同步 DataGrip。", for: policy); return }
        guard let item = items.first else { setStatus("请先连接 MySQL 隧道。", for: policy); return }
        if project == nil { chooseProject() }
        guard let targetProject = project else {
            setStatus("请先在 DataGrip 打开目标项目，再同步连接。", for: policy)
            return
        }
        var driver: String?
        if item.session.kind == .gaussDB || item.session.kind == .dm {
            let alert = NSAlert()
            alert.messageText = "选择已配置的 \(item.session.kind.name) 驱动"
            alert.informativeText = "输入 DataGrip 中对应 JDBC 驱动的 ID。Bastion 不会自动下载或替换驱动。"
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
            alert.accessoryView = field
            alert.addButton(withTitle: "使用此驱动")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
            driver = field.stringValue
        }
        if DataGripBridge.isRunning {
            let alert = NSAlert()
            alert.messageText = "同步前需正常退出 DataGrip"
            alert.informativeText = "同步将通过 DataGrip 的受支持接口保存连接和凭据。请先保存工作；退出后会重新打开项目。"
            alert.addButton(withTitle: "正常退出并同步")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.jetbrains.datagrip").forEach { _ = $0.terminate() }
        }
        syncing = true
        setStatus("正在同步 DataGrip…", for: policy)
        synchronization = Task {
            defer { syncing = false; synchronization = nil }
            do {
                for _ in 0..<150 {
                    if !DataGripBridge.isRunning { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
                guard !DataGripBridge.isRunning else { throw ClientError.running }
                _ = try await DataGripBridge.synchronize(connections: items.map {
                    DataGripBridge.Connection(session: $0.session, localPort: $0.port)
                }, project: targetProject, customDriverID: driver)
                _ = try await NSWorkspace.shared.open([targetProject], withApplicationAt: URL(fileURLWithPath: "/Applications/DataGrip.app"),
                                                      configuration: .init())
                setStatus("连接已保存到 DataGrip，凭据由 PasswordSafe 保管。Bastion 需保持运行。", for: policy)
            } catch { show(error, for: policy) }
        }
    }

    private func show(_ error: any Error, for policy: GatewayPolicy? = nil) {
        setStatus(errorMessage(error), for: policy)
    }

    func errorMessage(_ error: any Error) -> String {
        switch error {
        case SsoProtocolError.malformedEnvelope, SsoProtocolError.decryptionFailed:
            "SSO 参数无法解包，可能存在格式或客户端版本差异。请重新从网页发起连接。"
        case BastionError.invalidSession: "会话参数不完整或格式无效，请重新从网页发起连接。"
        case BastionError.unsupportedProtocol: "此连接类型不受当前客户端支持。"
        case BastionError.untrustedGateway: "已拒绝不受信任的堡垒机地址。"
        case BastionError.certificateRejected: "无法验证内网堡垒机的 HTTPS 证书。请核对证书指纹和有效期。"
        case BastionError.portalRejected: "堡垒机会话校验失败。请检查网络、证书或重新从网页发起连接。"
        case BastionError.portalTransport(let code): "堡垒机回报网络失败（\(code)），请检查网络或证书。"
        case BastionError.portalHTTP(let code): "堡垒机回报被拒绝（HTTP \(code)）。"
        case BastionError.portalBusiness(let code): "堡垒机回报被拒绝（业务码 \(code)），请重新从网页发起连接。"
        case FixedPortError.invalidStore: "固定端口配置无效，请检查本机配置；为保护现有 DataGrip 连接，不会重置端口。"
        case FixedPortError.exhausted: "固定端口范围已无可用端口。"
        case FixedPortError.occupied(let port): "固定端口 \(port) 已被其他程序占用；请释放该端口后重试，程序不会擅自换端口。"
        case ClientError.running: "DataGrip 仍在运行，请处理未保存工作或提示后重试。"
        case ClientError.missingDriver: "需要先在 DataGrip 配置对应 JDBC 驱动。"
        case ClientError.cancelled: "操作已取消。"
        case TOTPError.invalidConfiguration: "动态令牌格式无效，请检查 Base32 种子或 otpauth TOTP 参数。"
        case PortalLoginError.invalidCredentials: "登录配置不完整，请填写账号、密码，并为手机令牌模式配置 TOTP。"
        case PortalLoginError.missingUsername: "配置未保存：请填写登录名。"
        case PortalLoginError.missingPassword: "配置未保存：请填写密码。"
        case PortalLoginError.missingToken: "配置未保存：手机令牌模式需要 TOTP 种子或 otpauth URI。"
        case PortalLoginError.keychain(let code): "无法访问本机 Keychain（\(code)），请处理系统提示后重试。"
        case PortalLoginError.unavailable: "登录助手不可用，请确认 Ego CLI 已安装，并使用完整的 Bastion.app。"
        case PortalLoginError.helperMissing: "未找到可执行的本机 Ego CLI，请检查 Ego 安装。"
        case PortalLoginError.scriptMissing: "应用内的浏览器助手资源缺失，请重新构建完整应用。"
        case PortalLoginError.helperResponseMissing: "Ego 连接尚未完成。请在 Ego 打开堡垒机页面后重试。"
        case PortalLoginError.rateLimited: "本周期已启动过登录，请等待下一个周期或在 Ego 中手工处理。"
        case NativeBridgeError.unavailable: "Ego 通信扩展尚未接入。请在 Ego 启用 Bastion 扩展，并打开堡垒机网页。"
        case NativeBridgeError.invalidMessage: "Ego 通信扩展未确认当前实例。请确认应用与扩展均已更新。"
        case NativeBridgeError.busy: "Ego 通信已接通，正在处理上一项网页操作，请稍候再试。"
        case NativeBridgeError.disconnected: "Ego 通信暂时中断，扩展会自动重新接入；本次登录不会自动重复提交。"
        case NativeBridgeError.timedOut: "本次网页操作未完成，请检查登录或认证提示；不会自动重复提交。"
        default: "操作未完成。请检查会话是否过期、网络及客户端配置，然后重试。"
        }
    }

    @objc func stopAll() {
        synchronization?.cancel()
        requests.values.forEach { $0.cancel() }
        let previous = active
        active.removeAll()
        refreshRows()
        Task { for item in previous { await item.tunnel.stop() } }
        for gateway in GatewayPolicy.supported {
            setStatus("已停止全部数据库隧道。", for: gateway)
        }
    }

    @objc func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        portalLogin?.cancel()
        portalStartup?.cancel()
        portalBridge?.stop()
        extensionBridge?.stop()
        mcpServer?.stop()
        tokenWindow?.close()
        synchronization?.cancel()
        requests.values.forEach { $0.cancel() }
        let previous = active
        Task {
            for item in previous { await item.tunnel.stop() }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
