import AppKit
import BastionClients
import BastionCore
import Foundation

extension AppDelegate {
    @MainActor
    func handleMCPTool(_ tool: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        switch tool {
        case "get_status":
            return mcpGetStatus()
        case "list_gateways":
            return mcpListGateways()
        case "list_resources":
            return mcpListResources(
                gateway: arguments["gateway"]?.stringValue,
                query: arguments["query"]?.stringValue,
                onlyActive: arguments["onlyActive"]?.boolValue ?? false
            )
        case "probe_tunnel":
            return await mcpProbeTunnel(
                id: arguments["id"]?.stringValue,
                localPort: arguments["localPort"]?.intValue,
                gateway: arguments["gateway"]?.stringValue
            )
        case "open_portal":
            return await mcpOpenPortal(gateway: arguments["gateway"]?.stringValue)
        case "login_portal":
            return await mcpLoginPortal(
                gateway: arguments["gateway"]?.stringValue,
                foreground: arguments["foreground"]?.boolValue ?? false
            )
        case "connect_mysql":
            return await mcpConnectMySQL(
                gateway: arguments["gateway"]?.stringValue,
                foreground: arguments["foreground"]?.boolValue ?? false,
                waitForProbeSeconds: arguments["waitForProbeSeconds"]?.intValue ?? 12
            )
        case "stop_tunnel":
            return await mcpStopTunnel(
                id: arguments["id"]?.stringValue,
                localPort: arguments["localPort"]?.intValue
            )
        case "stop_all_tunnels":
            return await mcpStopAllTunnels(gateway: arguments["gateway"]?.stringValue)
        case "sync_datagrip":
            return await mcpSyncDataGrip(
                gateway: arguments["gateway"]?.stringValue,
                ids: arguments["ids"]?.arrayValue?.compactMap(\.stringValue),
                allowRestartDataGrip: arguments["allowRestartDataGrip"]?.boolValue ?? false,
                customDriverID: arguments["customDriverId"]?.stringValue
            )
        default:
            return .failure(code: "unknown-tool", message: "未支持的 MCP 工具：\(tool)")
        }
    }

    // MARK: - Helpers

    private enum StepResult<T: Sendable>: Sendable {
        case ok(T)
        case err(MCPToolResult)
    }

    private func resolveGateway(_ host: String?) -> StepResult<GatewayPolicy> {
        guard let host, !host.isEmpty else { return .ok(selectedGateway) }
        guard let policy = GatewayPolicy.resolve(host) else {
            return .err(.failure(
                code: "invalid-gateway",
                message: "不支持的堡垒机网关：\(host)。仅支持：\(GatewayPolicy.supported.map(\.host).joined(separator: ", "))"
            ))
        }
        return .ok(policy)
    }

    private func gatewayLabel(_ policy: GatewayPolicy) -> String {
        policy.host == GatewayPolicy.current.host ? "公有云" : "私有云"
    }

    private func expectedMySQLSourceName(gateway: String, host: String, port: UInt16) -> String {
        let instance = gateway == GatewayPolicy.privateCloud.host ? " · \(gateway)" : ""
        return "Bastion\(instance) · MySQL · \(host):\(port)"
    }

    private func tunnelStateName(_ item: Active?, error: String?) -> String {
        if error != nil { return "warning" }
        guard let item else { return "idle" }
        if item.verified || item.session.kind != .mysql { return "ready" }
        return item.health.hasPrefix("正在") ? "checking" : "warning"
    }

    private func resourceSnapshot(for policy: GatewayPolicy, query: String? = nil, onlyActive: Bool = false) -> [JSONValue] {
        var rows: [JSONValue] = []
        var displayed: Set<String> = []
        let filter = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        for resource in mysqlResources[policy.host] ?? [] {
            let identity = policy.host + "|" + resource.key
            let item = active.first { $0.id == identity }
            if onlyActive && item == nil { continue }
            let error = resourceErrors[identity]
            let port = item?.port ?? (try? fixedPorts?.port(for: identity))
            let sourceName = item?.session.sourceName ?? expectedMySQLSourceName(gateway: policy.host, host: resource.host, port: resource.port)
            let state = tunnelStateName(item, error: error)
            let detail = error ?? item?.health ?? "未连接（idle）"
            displayed.insert(identity)

            if !filter.isEmpty {
                let haystack = [
                    identity,
                    resource.name,
                    resource.host,
                    "\(resource.host):\(resource.port)",
                    resource.accountName,
                    port.map { "127.0.0.1:\($0)" } ?? "",
                    sourceName,
                ].joined(separator: " ").lowercased()
                if !haystack.contains(filter) { continue }
            }

            rows.append(.object([
                "id": .string(identity),
                "gateway": .string(policy.host),
                "kind": .string("MySQL"),
                "name": .string(resource.name),
                "remoteHost": .string(resource.host),
                "remotePort": .int(Int(resource.port)),
                "accountName": .string(resource.accountName),
                "localHost": .string("127.0.0.1"),
                "localPort": port.map { .int(Int($0)) } ?? .null,
                "active": .bool(item != nil),
                "verified": .bool(item?.verified ?? false),
                "state": .string(state),
                "health": .string(detail),
                "error": error.map { .string($0) } ?? .null,
                "dataGripSourceName": .string(sourceName),
            ]))
        }

        for item in active where item.session.gateway == policy.host && !displayed.contains(item.id) {
            let error = resourceErrors[item.id]
            let state = tunnelStateName(item, error: error)
            if !filter.isEmpty {
                let haystack = [
                    item.id,
                    item.session.sourceName,
                    item.session.kind.name,
                    "\(item.session.resourceHost):\(item.session.resourcePort)",
                    item.session.username,
                    "127.0.0.1:\(item.port)",
                ].joined(separator: " ").lowercased()
                if !haystack.contains(filter) { continue }
            }
            rows.append(.object([
                "id": .string(item.id),
                "gateway": .string(item.session.gateway),
                "kind": .string(item.session.kind.name),
                "name": .string(item.session.sourceName),
                "remoteHost": .string(item.session.resourceHost),
                "remotePort": .int(Int(item.session.resourcePort)),
                "accountName": .string(item.session.username),
                "localHost": .string("127.0.0.1"),
                "localPort": .int(Int(item.port)),
                "active": .bool(true),
                "verified": .bool(item.verified),
                "state": .string(state),
                "health": .string(error ?? item.health),
                "error": error.map { .string($0) } ?? .null,
                "dataGripSourceName": .string(item.session.sourceName),
            ]))
        }

        return rows
    }

    // MARK: - Read-only Tools

    private func mcpGetStatus() -> MCPToolResult {
        var gwStatuses: [String: JSONValue] = [:]
        var gwSummaries: [JSONValue] = []
        for policy in GatewayPolicy.supported {
            gwStatuses[policy.host] = .string(gatewayStatuses[policy.host] ?? initialStatus)
            let activeList = active.filter { $0.session.gateway == policy.host }
            let mysqlActive = activeList.filter { $0.session.kind == .mysql }
            let verifiedCount = mysqlActive.filter { $0.verified && resourceErrors[$0.id] == nil }.count
            gwSummaries.append(.object([
                "host": .string(policy.host),
                "label": .string(gatewayLabel(policy)),
                "discoveredMySQLCount": .int((mysqlResources[policy.host] ?? []).count),
                "activeTunnelCount": .int(activeList.count),
                "verifiedMySQLCount": .int(verifiedCount),
                "status": .string(gatewayStatuses[policy.host] ?? initialStatus),
            ]))
        }
        return .success([
            "ok": .bool(true),
            "appRunning": .bool(true),
            "selectedGateway": .string(selectedGateway.host),
            "extensionConnected": .bool(extensionConnected),
            "busy": .bool(syncing || portalLogin != nil || !requests.isEmpty),
            "syncing": .bool(syncing),
            "portalLoginInFlight": .bool(portalLogin != nil),
            "pendingSessionRequests": .int(requests.count),
            "activeTunnelCount": .int(active.count),
            "dataGripRunning": .bool(DataGripBridge.isRunning),
            "dataGripProject": project.map { .string($0.path) } ?? .null,
            "gatewayStatuses": .object(gwStatuses),
            "gateways": .array(gwSummaries),
        ])
    }

    private func mcpListGateways() -> MCPToolResult {
        let items: [JSONValue] = GatewayPolicy.supported.map { policy in
            let activeList = active.filter { $0.session.gateway == policy.host }
            let mysqlActive = activeList.filter { $0.session.kind == .mysql }
            let verifiedCount = mysqlActive.filter { $0.verified && resourceErrors[$0.id] == nil }.count
            return .object([
                "host": .string(policy.host),
                "label": .string(gatewayLabel(policy)),
                "selected": .bool(policy.host == selectedGateway.host),
                "discoveredMySQLCount": .int((mysqlResources[policy.host] ?? []).count),
                "activeTunnelCount": .int(activeList.count),
                "activeMySQLCount": .int(mysqlActive.count),
                "verifiedMySQLCount": .int(verifiedCount),
                "status": .string(gatewayStatuses[policy.host] ?? initialStatus),
            ])
        }
        return .success([
            "ok": .bool(true),
            "selectedGateway": .string(selectedGateway.host),
            "extensionConnected": .bool(extensionConnected),
            "gateways": .array(items),
        ])
    }

    private func mcpListResources(gateway: String?, query: String?, onlyActive: Bool) -> MCPToolResult {
        let policies: [GatewayPolicy]
        if let gateway, !gateway.isEmpty {
            switch resolveGateway(gateway) {
            case .ok(let p): policies = [p]
            case .err(let err): return err
            }
        } else {
            policies = GatewayPolicy.supported
        }
        var all: [JSONValue] = []
        for p in policies {
            all.append(contentsOf: resourceSnapshot(for: p, query: query, onlyActive: onlyActive))
        }
        return .success([
            "ok": .bool(true),
            "count": .int(all.count),
            "resources": .array(all),
        ])
    }

    private func mcpProbeTunnel(id: String?, localPort: Int?, gateway: String?) async -> MCPToolResult {
        let targets: [Active]
        if let id, !id.isEmpty {
            guard let item = active.first(where: { $0.id == id }) else {
                return .failure(code: "not-found", message: "未找到活跃隧道：\(id)")
            }
            targets = [item]
        } else if let localPort {
            guard localPort > 0 && localPort <= Int(UInt16.max),
                  let item = active.first(where: { $0.port == UInt16(localPort) }) else {
                return .failure(code: "not-found", message: "未找到监听在端口 \(localPort) 的活跃隧道。")
            }
            targets = [item]
        } else {
            let policy: GatewayPolicy
            switch resolveGateway(gateway) {
            case .ok(let p): policy = p
            case .err(let err): return err
            }
            targets = active.filter { $0.session.gateway == policy.host && $0.session.kind == .mysql }
            if targets.isEmpty {
                return .success([
                    "ok": .bool(true),
                    "gateway": .string(policy.host),
                    "probedCount": .int(0),
                    "results": .array([]),
                    "message": .string("当前网关没有活跃的 MySQL 隧道可探测。"),
                ])
            }
        }

        var results: [JSONValue] = []
        for target in targets {
            guard target.session.kind == .mysql else {
                results.append(.object([
                    "id": .string(target.id),
                    "localPort": .int(Int(target.port)),
                    "kind": .string(target.session.kind.name),
                    "skipped": .bool(true),
                    "reason": .string("仅支持对 MySQL 隧道执行无认证协议握手探测。"),
                ]))
                continue
            }
            do {
                let version = try await MySQLProbe.check(localPort: target.port)
                if let idx = active.firstIndex(where: { $0.id == target.id }) {
                    active[idx].health = "握手通过 · \(version)"
                    active[idx].verified = true
                }
                resourceErrors.removeValue(forKey: target.id)
                results.append(.object([
                    "id": .string(target.id),
                    "gateway": .string(target.session.gateway),
                    "localPort": .int(Int(target.port)),
                    "dataGripSourceName": .string(target.session.sourceName),
                    "verified": .bool(true),
                    "version": .string(version),
                    "health": .string("握手通过 · \(version)"),
                ]))
            } catch {
                let health: String
                switch error {
                case MySQLProbeError.server(let code): health = "MySQL 返回错误 \(code)"
                case MySQLProbeError.timedOut: health = "MySQL 握手超时，可刷新重试"
                default: health = "未收到 MySQL 握手，可刷新重试"
                }
                if let idx = active.firstIndex(where: { $0.id == target.id }) {
                    active[idx].health = health
                    active[idx].verified = false
                }
                results.append(.object([
                    "id": .string(target.id),
                    "gateway": .string(target.session.gateway),
                    "localPort": .int(Int(target.port)),
                    "dataGripSourceName": .string(target.session.sourceName),
                    "verified": .bool(false),
                    "health": .string(health),
                ]))
            }
        }
        refreshRows()
        let verifiedCount = results.filter { $0["verified"]?.boolValue == true }.count
        return .success([
            "ok": .bool(true),
            "probedCount": .int(results.count),
            "verifiedCount": .int(verifiedCount),
            "results": .array(results),
        ])
    }

    // MARK: - Controlled Operational Tools

    private func mcpOpenPortal(gateway: String?) async -> MCPToolResult {
        let policy: GatewayPolicy
        switch resolveGateway(gateway) {
        case .ok(let p): policy = p
        case .err(let err): return err
        }
        guard requests.isEmpty, portalLogin == nil, !syncing else {
            return .failure(code: "busy", message: "Bastion 正在执行另一项操作，请稍候重试。")
        }
        guard let extensionBridge else {
            return .failure(code: "bridge-unavailable", message: "Ego 原生通信通道尚未启动。")
        }
        do {
            try await openPortalURL(for: policy)
            if policy.host == GatewayPolicy.privateCloud.host {
                try await PortalReporter(policy: policy).verifyGateway()
            }
            let outcome = try await extensionBridge.execute(action: "prepare", foreground: true, gateway: policy.host)
            switch outcome {
            case "ready": setStatus("已在 Ego 打开堡垒机网页，通信扩展已接入。", for: policy)
            case "busy": setStatus("堡垒机网页已在 Ego 打开，正在处理上一项操作，请稍候。", for: policy)
            case "needs-login": setStatus("堡垒机网页已在 Ego 打开，请登录。", for: policy)
            default: setStatus("堡垒机网页已打开，请处理网页中的登录或认证提示。", for: policy)
            }
            return .success([
                "ok": .bool(true),
                "gateway": .string(policy.host),
                "outcome": .string(outcome),
                "extensionConnected": .bool(extensionConnected),
                "status": .string(gatewayStatuses[policy.host] ?? initialStatus),
            ])
        } catch {
            let msg = errorMessage(error)
            setStatus(msg, for: policy)
            return .failure(code: "open-portal-failed", message: msg, extra: ["gateway": .string(policy.host)])
        }
    }

    private func performPortalAction(for policy: GatewayPolicy, connectMySQL: Bool, foreground: Bool) async -> StepResult<String> {
        guard requests.isEmpty else {
            return .err(.failure(code: "busy", message: "正在验证现有隧道，请完成后再试。"))
        }
        guard portalLogin == nil, !syncing else {
            return .err(.failure(code: "busy", message: "Bastion 当前正忙，请稍候重试。"))
        }
        guard let extensionBridge else {
            return .err(.failure(code: "bridge-unavailable", message: errorMessage(NativeBridgeError.unavailable)))
        }

        // Guard against concurrent GUI/MCP logins using the existing portalLogin slot.
        let resultBox = Task<StepResult<String>, Never> { @MainActor [self] in
            do {
                setStatus("正在通过 Ego 通信扩展检查堡垒机会话…", for: policy)
                if policy.host == GatewayPolicy.privateCloud.host {
                    try await PortalReporter(policy: policy).verifyGateway()
                }
                if !extensionConnected {
                    try await openPortalURL(for: policy)
                } else if foreground {
                    try await activateEgo()
                }
                let state = try await extensionBridge.execute(action: "prepare", foreground: foreground, gateway: policy.host)
                if state == "ready" {
                    if connectMySQL {
                        let outcome = try await extensionBridge.execute(action: "connect", foreground: foreground, gateway: policy.host)
                        setStatus(outcome == "logged-in" ? "MySQL 会话已交接，请查看固定端口连接状态。" : "部分 MySQL 需要处理认证或检查连接。", for: policy)
                        return .ok(outcome)
                    } else {
                        setStatus("Ego 已登录，通信扩展已接入。", for: policy)
                        return .ok("ready")
                    }
                }
                guard state == "needs-login" else {
                    let msg = state == "busy"
                        ? "Ego 网页正在处理另一项操作，请稍候再登录。"
                        : "Ego 通信已接通，请在网页中处理登录或认证提示。"
                    setStatus(msg, for: policy)
                    return .ok(state)
                }
                setStatus("正在读取本机登录配置；如有 Keychain 授权提示，请在系统窗口处理。", for: policy)
                let saved = try await Task.detached(priority: .userInitiated) { try PortalCredentialStore.load(for: policy) }.value
                guard let profile = saved else {
                    let msg = "尚未在 Bastion Keychain 中保存 \(policy.host) 的登录配置，请在 Bastion 窗口的“登录配置”中手动填写。"
                    setStatus(msg, for: policy)
                    return .err(.failure(code: "missing-credentials", message: msg, extra: ["gateway": .string(policy.host)]))
                }
                let lastAttempt = policy.settingKey("PortalLoginLastAttempt")
                let last = UserDefaults.standard.object(forKey: lastAttempt) as? Date
                try await waitForPortalLogin(seconds: profile.retryDelay(since: last), for: policy)
                if profile.phoneToken, let input = profile.otpInput {
                    let remaining = try TOTP(input).secondsRemaining()
                    if remaining <= 5 {
                        try await waitForPortalLogin(seconds: remaining + 1, for: policy)
                    }
                }
                setStatus("正在 Ego 中检查登录状态；本次最多提交一次。", for: policy)
                var payload = try profile.handoff()
                defer { payload.resetBytes(in: 0..<payload.count) }
                UserDefaults.standard.set(Date(), forKey: lastAttempt)
                let outcome = try await extensionBridge.execute(
                    action: "login",
                    login: payload,
                    connectMySQL: connectMySQL,
                    foreground: foreground,
                    gateway: policy.host
                )
                switch outcome {
                case "logged-in":
                    setStatus(connectMySQL ? "Ego 已登录，全部 MySQL 会话已交接，请查看固定端口连接状态。" : "Ego 已登录，可在堡垒机网页中继续操作。", for: policy)
                case "partial":
                    setStatus("Ego 已登录，部分 MySQL 需要处理认证或检查连接；其余隧道已交接。", for: policy)
                default:
                    setStatus("自动登录已停止，请在 Ego 中检查登录表单、验证码或认证提示。不会自动重试。", for: policy)
                }
                return .ok(outcome)
            } catch {
                let msg = errorMessage(error)
                setStatus(msg, for: policy)
                return .err(.failure(code: "portal-action-failed", message: msg, extra: ["gateway": .string(policy.host)]))
            }
        }

        let sentinel = Task { _ = await resultBox.value }
        portalLogin = sentinel
        defer { portalLogin = nil }
        return await resultBox.value
    }

    private func mcpLoginPortal(gateway: String?, foreground: Bool) async -> MCPToolResult {
        let policy: GatewayPolicy
        switch resolveGateway(gateway) {
        case .ok(let p): policy = p
        case .err(let err): return err
        }
        switch await performPortalAction(for: policy, connectMySQL: false, foreground: foreground) {
        case .ok(let outcome):
            return .success([
                "ok": .bool(outcome == "ready" || outcome == "logged-in"),
                "gateway": .string(policy.host),
                "outcome": .string(outcome),
                "status": .string(gatewayStatuses[policy.host] ?? initialStatus),
            ])
        case .err(let err):
            return err
        }
    }

    private func mcpConnectMySQL(gateway: String?, foreground: Bool, waitForProbeSeconds: Int) async -> MCPToolResult {
        let policy: GatewayPolicy
        switch resolveGateway(gateway) {
        case .ok(let p): policy = p
        case .err(let err): return err
        }
        switch await performPortalAction(for: policy, connectMySQL: true, foreground: foreground) {
        case .ok(let outcome):
            let clampedWait = max(0, min(30, waitForProbeSeconds))
            if clampedWait > 0 {
                // Give incoming session deliveries a brief window to arrive, then wait for in-flight probes to finish.
                try? await Task.sleep(for: .milliseconds(400))
                let deadline = Date().addingTimeInterval(TimeInterval(clampedWait))
                while Date() < deadline && (!requests.isEmpty || !connecting.isEmpty) {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            let resources = resourceSnapshot(for: policy)
            let activeList = active.filter { $0.session.gateway == policy.host && $0.session.kind == .mysql }
            let verifiedCount = activeList.filter { $0.verified && resourceErrors[$0.id] == nil }.count
            return .success([
                "ok": .bool(outcome == "logged-in" || outcome == "partial"),
                "gateway": .string(policy.host),
                "outcome": .string(outcome),
                "status": .string(gatewayStatuses[policy.host] ?? initialStatus),
                "activeMySQLCount": .int(activeList.count),
                "verifiedMySQLCount": .int(verifiedCount),
                "pendingSessionRequests": .int(requests.count),
                "resources": .array(resources),
            ])
        case .err(let err):
            return err
        }
    }

    private func mcpStopTunnel(id: String?, localPort: Int?) async -> MCPToolResult {
        let match: Active?
        if let id, !id.isEmpty {
            match = active.first { $0.id == id }
        } else if let localPort, localPort > 0 && localPort <= Int(UInt16.max) {
            match = active.first { $0.port == UInt16(localPort) }
        } else {
            return .failure(code: "invalid-arguments", message: "请提供 id 或 localPort。")
        }
        guard let item = match else {
            return .failure(code: "not-found", message: "未找到匹配的活跃隧道。")
        }
        await item.tunnel.stop()
        active.removeAll { $0.id == item.id }
        refreshRows()
        return .success([
            "ok": .bool(true),
            "stoppedId": .string(item.id),
            "gateway": .string(item.session.gateway),
            "localPort": .int(Int(item.port)),
            "remainingActiveCount": .int(active.count),
        ])
    }

    private func mcpStopAllTunnels(gateway: String?) async -> MCPToolResult {
        let toStop: [Active]
        if let gateway, !gateway.isEmpty {
            let policy: GatewayPolicy
            switch resolveGateway(gateway) {
            case .ok(let p): policy = p
            case .err(let err): return err
            }
            toStop = active.filter { $0.session.gateway == policy.host }
            active.removeAll { $0.session.gateway == policy.host }
            setStatus("已停止该网关全部数据库隧道。", for: policy)
        } else {
            synchronization?.cancel()
            requests.values.forEach { $0.cancel() }
            toStop = active
            active.removeAll()
            for policy in GatewayPolicy.supported {
                setStatus("已停止全部数据库隧道。", for: policy)
            }
        }
        refreshRows()
        for item in toStop {
            await item.tunnel.stop()
        }
        return .success([
            "ok": .bool(true),
            "stoppedCount": .int(toStop.count),
            "stoppedIds": .array(toStop.map { .string($0.id) }),
            "remainingActiveCount": .int(active.count),
        ])
    }

    private func mcpSyncDataGrip(gateway: String?, ids: [String]?, allowRestartDataGrip: Bool, customDriverID: String?) async -> MCPToolResult {
        let policy: GatewayPolicy
        switch resolveGateway(gateway) {
        case .ok(let p): policy = p
        case .err(let err): return err
        }
        guard !syncing else {
            return .failure(code: "busy", message: "正在执行 DataGrip 同步，请稍候。")
        }
        guard requests.isEmpty, portalLogin == nil else {
            return .failure(code: "busy", message: "请等待当前隧道连接或登录完成后再同步 DataGrip。")
        }

        let items: [Active]
        if let ids, !ids.isEmpty {
            let idSet = Set(ids)
            items = active.filter { idSet.contains($0.id) }
            if items.isEmpty {
                return .failure(code: "not-found", message: "指定的隧道 ID 中没有活跃连接。")
            }
        } else {
            items = active.filter { $0.session.kind == .mysql && $0.session.gateway == policy.host }
            if items.isEmpty {
                return .failure(code: "no-active-tunnels", message: "网关 \(policy.host) 当前没有活跃的 MySQL 隧道可同步。")
            }
        }

        guard let targetProject = project else {
            return .failure(code: "missing-datagrip-project", message: "未自动检测到 DataGrip 项目，请先在 DataGrip 打开目标项目或在 Bastion 菜单中指定项目目录。")
        }

        if let needDriver = items.first(where: { $0.session.kind == .gaussDB || $0.session.kind == .dm }),
           (customDriverID ?? "").isEmpty {
            return .failure(code: "missing-driver", message: "同步 \(needDriver.session.kind.name) 需要提供 customDriverId。")
        }

        let wasRunning = DataGripBridge.isRunning
        if wasRunning && !allowRestartDataGrip {
            return .failure(
                code: "datagrip-running",
                message: "DataGrip 当前正在运行。同步连接需要先优雅退出并重启 DataGrip（会短暂中断 datagrip-mcp）。请向用户确认后以 allowRestartDataGrip=true 重试。",
                extra: [
                    "needsRestartConfirmation": .bool(true),
                    "dataGripProject": .string(targetProject.path),
                    "tunnelCount": .int(items.count),
                ]
            )
        }

        syncing = true
        setStatus("正在通过 MCP 同步 DataGrip…", for: policy)
        defer { syncing = false }

        do {
            if wasRunning {
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.jetbrains.datagrip").forEach { _ = $0.terminate() }
                for _ in 0..<150 {
                    if !DataGripBridge.isRunning { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
                guard !DataGripBridge.isRunning else { throw ClientError.running }
            }
            let syncedIDs = try await DataGripBridge.synchronize(
                connections: items.map { DataGripBridge.Connection(session: $0.session, localPort: $0.port) },
                project: targetProject,
                customDriverID: customDriverID
            )
            if wasRunning {
                _ = try await NSWorkspace.shared.open(
                    [targetProject],
                    withApplicationAt: URL(fileURLWithPath: "/Applications/DataGrip.app"),
                    configuration: .init()
                )
            }
            setStatus("连接已保存到 DataGrip，凭据由 PasswordSafe 保管。Bastion 需保持运行。", for: policy)
            return .success([
                "ok": .bool(true),
                "gateway": .string(policy.host),
                "dataGripProject": .string(targetProject.path),
                "restartedDataGrip": .bool(wasRunning),
                "syncedCount": .int(syncedIDs.count),
                "dataSourceIds": .array(syncedIDs.map { .string($0) }),
                "sourceNames": .array(items.map { .string($0.session.sourceName) }),
            ])
        } catch {
            let msg = errorMessage(error)
            setStatus(msg, for: policy)
            return .failure(code: "sync-failed", message: msg)
        }
    }
}
