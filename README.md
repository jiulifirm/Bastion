# Bastion

macOS 原生华为云堡垒机客户端项目，逐步实现与现用 SsoTool / LocalAgent 的兼容能力。

> Bastion 是独立开发的非官方兼容客户端，不是华为云产品，也不隶属于或受其支持。请仅连接你有权使用的堡垒机网关。

## 界面预览

### 双网关多实例与 MySQL 固定端口管理

支持公有云与私有云多套堡垒机实例并发运行、自动发现授权 MySQL 资源、持久分配 `127.0.0.1:33060–33999` 固定回环端口、无认证 MySQL 协议握手健康探测，以及一键同步连接与凭据至 DataGrip `PasswordSafe`：

![双网关多实例与 MySQL 固定端口管理](docs/screenshots/connections.png)

### Keychain 凭据托管、Ego 通信扩展与原生动态令牌

支持 macOS 登录钥匙串托管账号密码与 TOTP 种子、单次受控自动登录（遇验证码或人工输入立即交回）、双向代码签名校验的 Ego 常驻通信扩展，以及内置 RFC 6238 动态令牌查看器：

| 本机 Keychain 登录与 TOTP 配置 | Ego 浏览器常驻通信扩展 |
| :---: | :---: |
| ![本机 Keychain 登录与 TOTP 配置](docs/screenshots/keychain-login.png) | ![Ego 浏览器常驻通信扩展](docs/screenshots/ego-extension.png) |

<p align="center">
  <img src="docs/screenshots/totp-token.png" width="380" alt="原生动态令牌窗口（RFC 6238 TOTP）">
</p>

## 项目范围

- 数据库：MySQL、PostgreSQL、Oracle、SQL Server、DB2、GaussDB、DM，交给 DataGrip。
- SSH / RDP：沿用堡垒机网页，并在原浏览器登录上下文内消费票据。
- 文件传输：沿用堡垒机网页，主界面不提供 FTP / SFTP 入口。

## 当前状态

已实现原生参数解包、会话回报、回环 TCP 隧道和 Mac 应用入口：

- `BastionProtocol`：在内存中解包 `ssosecdb://`。
- `BastionCore`：验证目标堡垒机及固定 HTTPS 证书，回报当前票据；按 LocalAgent 协议创建 `127.0.0.1` 隧道，支持分包、背压、半关闭和停止清理，不发送保活流量。
- `BastionClients`：通过 DataGrip `dataSources` CLI 和标准输入交接凭据。
- `BastionApp`：接收系统 URL 事件、管理多个数据库隧道，发现全部可自动登录的 MySQL 资源并分配持久固定端口，自动识别 DataGrip 当前项目。关闭窗口保留隧道，退出应用关闭隧道。
- Guard 登录初版：本机 Keychain 配置、密码或手机令牌登录、Base32 / otpauth TOTP（SHA1 / SHA256 / SHA512）。Ego 助手每次最多提交一次；手工输入、额外验证码、表单变化或失败都会停止自动提交。

MySQL 已完成真实现场联调：Ego 发起会话、Mac 客户端回报、LocalAgent 隧道及 MySQL 握手、DataGrip PasswordSafe 交接均通过，用户确认 DataGrip“测试连接”成功。此次没有执行业务表查询。其他数据库仍需逐项联调。GaussDB、DM 需先在 DataGrip 中配置匹配的 JDBC 驱动，再在同步时输入其 ID；程序不会自动下载驱动。Windows 域登录流程不在本机执行。

## 构建与测试

项目使用 Swift Package Manager，声明 macOS 14 为最低部署目标，需要 Swift 6.0 或以上，无第三方依赖。当前验证环境为 macOS ARM64、Swift 6.4；最低部署版本尚未单独实测。

```sh
swift build -Xswiftc -warnings-as-errors
swift test -Xswiftc -warnings-as-errors
```

本机 Command Line Tools 6.4 的默认构建引擎没有自动加载自带的 Swift Testing 宏插件。该环境下使用以下命令；无需安装依赖或修改全局工具链：

```sh
swift test --disable-xctest -Xswiftc -warnings-as-errors \
  -Xswiftc -load-plugin-library \
  -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
```

测试仅使用 Swift Testing。该工具链仍可能输出两条不存在的开发库搜索路径警告，不影响当前构建与测试通过。

浏览器适配和登录表单测试使用本机现有 Node.js，无额外包：

```sh
node --test browser/*.test.mjs
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts -p '*_test.py'
```

TOTP 测试覆盖 [RFC 6238 附录 B](https://www.rfc-editor.org/rfc/rfc6238#appendix-B) 的全部 18 组标准向量；登录测试使用合成表单，不向真实服务提交测试凭据。

构建并打开应用：

```sh
bash scripts/build-app.sh
open .build/Bastion.app
```

应用使用原创“堡垒＋钥匙孔”图标，资源位于 `assets/`。修改矢量绘图源 `scripts/build-icon.swift` 后，运行 `swift scripts/build-icon.swift` 重新生成 PNG 和各尺寸 ICNS，再打包应用。

“打开堡垒机网页”通过 macOS 的标准应用打开接口，指定 ego lite 并打开堡垒机网址，直接显示普通浏览器标签页，不依赖后台空间的显示状态。数据库正在连接或同步时也可打开网页。通信扩展接入后，启用自动登录时可完成登录，但不会刷新数据库隧道。“连接 / 刷新全部 MySQL”会分页读取可登录主机列表，按协议识别 MySQL（包括名称里没有“MySQL”的资源），逐个申请当前账号的资源会话并等待服务端确认客户端回报。需要手工密码、二次认证或存在账号歧义的资源不自动提交。

每个 MySQL 资源及账号分配一个 `127.0.0.1` 固定端口，首次从 `33060–33999` 中选取空闲端口，映射及资源元数据保存在本机偏好设置中。刷新会话和重启应用复用该端口；占用冲突明确报错，不悄悄改端口。原生监听器直接为新连接切换票据，已有连接保留原会话，无需额外的 TCP 转发层。界面区分端口已监听与 MySQL 握手通过；握手验证不提交数据库认证或 SQL。

首次点击“同步全部 MySQL 到 DataGrip”，将全部当前隧道及凭据一次交接给 DataGrip；之后端口不随会话变化。若数据库凭据发生轮换，仍需重新同步凭据。若 IDE 正在运行，会先要求用户确认正常退出，完成同步后重新打开项目。保留已有受管理数据源的 UUID，其他数据源保持不变。所有数据源使用独立的 `Bastion · …` 名称，不复用旧 Windows 桥接数据源。应用重启后保留资源与端口列表，但票据和密码不落入普通配置；已安装通信扩展且网页登录仍有效时可自动获取新会话，否则需登录后再次连接。

上方保留原有标题、说明、登录配置、动态令牌和连接操作按钮；仅下方 MySQL 资源区使用分列表格，支持名称、远端地址和本机地址搜索。单个连接的复制地址、同步和停止位于行末菜单。状态通过文字、图标和颜色共同表示，详细原因可悬停查看。

网页适配由 Ego 通信扩展常驻加载，覆盖指定堡垒机首页的普通标签页、窗口及任务空间。刷新或重新打开网页会自动恢复适配，不需要临时注入脚本或恢复某个任务空间。页面加载仅发现资源元数据，不刷新数据库会话；点击网页资源登录、应用的 MySQL 连接按钮或扩展中的连接按钮才申请会话。

“自动登录 Ego”仅负责唤起 Ego 并登录，在当前可见的堡垒机页执行；若当前显示其他网站，则打开堡垒机页并切到前台，不另外申请数据库会话。“连接 / 刷新全部 MySQL”和应用重启后的自动恢复继续使用后台页面。网页正忙或需要处理认证时会明确提示，不再误报为扩展未接入；等待登录或 Keychain 时，资源发现消息不会覆盖当前进度。

## 堡垒机实例

> 公开仓库默认使用 RFC 2606 标准示例域名（`bastion.example.com` 与 `bastion-internal.example.com`）及离线合成测试证书指纹。实际编译部署前，请在 `Sources/BastionCore/PortalReporter.swift`、`scripts/build-app.sh`、`scripts/install-ego-extension.py` 及 `browser/` 中将其替换为获授权堡垒机的实际地址与叶证书 SHA-256 指纹；切勿将真实网关证书、凭据或会话票据提交到公开仓库。

主窗口为公有云 `bastion.example.com` 和私有云 `bastion-internal.example.com` 各提供一个签页。每个签页显示该实例的连接状态和 MySQL 列表，两套实例的隧道可同时运行。Keychain 条目、自动登录设置、资源缓存和固定端口按网关区分。原实例继续使用已有的端口及 DataGrip 数据源名称，内网实例的数据源名称包含网关地址。

应用访问内网实例 `bastion-internal.example.com:443` 时，使用 TLS 1.2 或更高版本，并验证叶证书的固定 SHA-256 指纹和有效期。应用在转交自动登录凭据前先检查 HTTPS。Ego 仍执行自身的证书校验，网页登录需要由 Ego 信任的证书。首次从仅支持公网实例的版本升级时，需要更新 Ego 扩展。

公有云使用新版 SsoTool 会话格式。私有云 MySQL 使用旧版加密会话，经 Ego 扩展的原生通道交接。票据省略目标地址或端口时，Bastion 使用该会话对应的已发现资源补齐，并核对目标和账号。

## Ego 通信扩展

构建应用会同时生成无第三方依赖的 Manifest V3 扩展。安装新版应用到 `/Applications/Bastion.app` 后运行：

```sh
python3 scripts/install-ego-extension.py
```

脚本注册 `io.github.jiulifirm.bastion` Native Messaging 宿主，并将扩展复制到 `~/Library/Application Support/Bastion/ego-extension`。实测 Ego 0.6.2.5 读取 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts` 兼容注册目录；其自身数据目录下的同名注册不会被读取。宿主仍强制校验 Ego 的签名和 Team ID，Chrome 无法通过此校验。在 Ego 的 `chrome://extensions` 打开开发者模式，选择“加载已解压的扩展程序”并选中该目录；此步骤首次安装时需要完成一次。应用菜单“Ego 通信扩展…”可再次显示该目录。更新后在扩展管理页重新加载该扩展。

扩展固定 ID 为 `odjmnmlpmiecdlecphmjhneednjnjcig`，请求 `nativeMessaging`、`storage`、`scripting`，站点权限限于 `https://bastion.example.com/*` 和 `https://bastion-internal.example.com/*`。网页脚本仅在顶层首页和 `index.html` 接入。浏览器与应用通过标准输入输出和当前用户专用 Unix socket 通信。宿主校验扩展来源及 Ego 的 Developer ID，应用校验对端进程签名。Socket 目录权限为 0700，文件权限为 0600。

密码、单次验证码、数据库凭据和票据只在内存中交接，TOTP 种子始终留在本机 Keychain。扩展存储仅包含应用实例 ID 与已连接资源的身份键。应用重启后，扩展会为此前连接的资源申请一次新会话，复用原固定端口；网页刷新不会重建隧道。若网页登录已失效，等待登录后通过连接按钮恢复，不重复提交密码或验证码。宿主异常退出采用有限退避重连，重连不重放登录或票据；应用正常退出不会被后台扩展立即拉起。

2026-10-31 已在 Ego 0.6.2.5 实机验证：扩展与已安装应用通过双向签名校验；Keychain 手机令牌登录成功；普通标签页点击 MySQL 登录后收到真实客户端回报。刷新网页时没有新的资源登录请求，10 个 TCP 监听句柄保持不变。正常退出应用后未被扩展拉起，重新打开后自动恢复 `33060–33069` 全部端口，无需再次读取 Keychain。最终 7 个资源通过 MySQL 握手，3 个仍未收到握手，与此前已知异常一致；此次未执行数据库认证或业务 SQL，也未重新同步 DataGrip。

DataGrip 项目从当前版本的近期项目记录自动识别：优先使用唯一已打开项目，否则使用最后打开的有效项目。多个项目同时打开时，在同步连接前询问；需要固定其他项目时，可从 Bastion 菜单的“DataGrip 项目…”选择。

文件传输使用堡垒机网页中的入口。按用户要求，主界面的 FTP / SFTP 区域已移除；历史文件客户端基础代码未接入当前应用，不代表已经完成真实 SFTP 联调。

## Guard 登录初版

在“登录配置”中手工输入账号、密码及可选 TOTP 种子或 otpauth URI，并保存到本机 Keychain。手机令牌模式同时提交账号、密码和一次性验证码；种子不传给 Ego。只在用户启用“打开堡垒机网页时自动登录”后自动执行，也可点击“自动登录 Ego”单次发起；数据库会话通过“连接 / 刷新全部 MySQL”恢复。

登录助手通过扩展复用 Ego 中已登录的堡垒机首页；仅网页确实需要登录时读取 Keychain，通过原生通道交接本次所需凭据，不经过文件、命令行或剪贴板。遇到手工输入、CAPTCHA、表单差异或登录失败就交回用户处理；不自动重试。2026-10-28 已验证全新会话：正常退出后从空登录表单启动原生应用，使用 Keychain 凭据和手机令牌完成一次自动提交，成功回到堡垒机桌面。Windows 的二维码迁移导入、多个令牌管理和完整资产界面尚未移植。

旧的 Ego CLI 助手保留用于兼容性诊断，主界面操作不再依赖该助手或其任务空间。人工通过 Ego 自动化工具诊断时，仍遵守该工具的控制权规则。

已在用户明确授权后完成 Windows 当前关联令牌到 Mac Keychain 的一次性加密迁移，原配置文件保持不变。迁移在双方进程内完成，验证同一时刻验证码证明和账号匹配后才保存。迁移机制和清理要求见 [interop/README.md](interop/README.md)。

源代码位于 `Sources/`，测试位于 `Tests/`，原始验证记录位于 `docs/protocol-verification.json`，线协议说明见 [localagent-wire.md](docs/localagent-wire.md)。

## 本地 MCP 控制通道

应用内置零依赖的 Stdio MCP 宿主（`Bastion --mcp`），与运行中的 `Bastion.app` 通过当前用户专用 Unix Socket（`~/Library/Application Support/Bastion/mcp.sock`，目录 `0700`、Socket `0600`）通信。双方连接时均验证同用户 UID 与当前可执行文件代码签名（`NativeCodeIdentity.matchesCurrentExecutable`），不监听本地 TCP 端口，也不向外部暴露密码、TOTP 种子、单次验证码、Keychain 条目或 `ssosecdb://` 票据原文。

已暴露 11 个工具：只读诊断（`get_status`、`list_gateways`、`list_resources`、`probe_tunnel`）与受控操作（`launch_app`、`open_portal`、`login_portal`、`connect_mysql`、`stop_tunnel`、`stop_all_tunnels`、`sync_datagrip`）。应用未运行时仍可响应协议握手与 `get_status`/`launch_app`；`sync_datagrip` 在 DataGrip 运行时默认拒绝退出 IDE，仅在调用方显式确认 `allowRestartDataGrip: true` 时无弹窗优雅重启同步。

## 验证依据与边界

2026-10-28，在现有 Windows 虚拟机上调用 SsoTool 3.3.58.0 的实际加密和解析方法，生成并验证了首批 10 组虚构参数，覆盖七种数据库、FTP、SFTP、RDP；另补充 2 组数字字段样本，验证与 Windows 的标量转字符串行为一致。这里的覆盖指参数解包，不代表上述协议已经完成真实网络联调。参考 LocalAgent 版本为 3.3.56.0。

测试样本只使用文档地址 `192.0.2.0/24` 和明确标注的虚构票据、密码，不包含生产账户数据，不访问堡垒机或数据库。常规构建和离线测试不依赖 Windows 虚拟机。实机 HTTPS、DataGrip 测试默认不运行，只能显式启用。

兼容协议使用客户端内置的固定 AES 常量。成功解密不证明调用者身份或票据有效；后续网络实现仍须验证目标堡垒机、证书和服务端授权。调用方不得记录解密后的参数，也不得把真实凭据或票据写入源码、测试样本或普通配置文件。

## 联调与兼容性

- DataGrip 交接前必须关闭 IDE；只使用其受支持接口，不直接修改数据源 XML。
- JDBC URL 中不嵌入账号、密码或票据；Oracle 的 SID / SERVICE_NAME 和登录角色单独处理。
- GaussDB URL 参照[华为 JDBC 连接说明](https://support.huaweicloud.com/intl/en-us/distributed-devg-v10-gaussdb/gaussdb-12-0081.html)，DM 的 `schema` 参数参照[达梦 JDBC 编程指南](https://eco.dameng.com/document/dm/zh-cn/pm/jdbc-rogramming-guide.html)。
- 各数据库需要可用资源逐项联调；不能把未验证协议标记为已完成端到端验证。
- SSH / RDP 从同一个浏览器登录上下文中的网页入口发起，应用不复制资源票据到另一个浏览器。
- `browser/portal-bridge.js` 接管当前部署版本的数据库调用和安装提醒，仅在成功回调执行期间兼容 Mac 判断，随后恢复真实 User-Agent。它不改变服务端成功码或认证结果。
- 当前默认使用 Ego 扩展的 Native Messaging 通道，捕获厂商 URI 后直接交接给已验证的本机宿主，不放进导航地址或 iframe。旧的加密 HTTP 回环接入口保留用于兼容性诊断，使用 P-256 ECDH、HKDF-SHA256 和 AES-GCM，限制来源、Host、消息大小、并发、超时及频率。
- 首次真实 MySQL 联调使用的 `browser/ego-forward.mjs` 和 `Bastion --forward-sso` 保留为标准输入交接方式。不要把 `takePendingURI()` 的返回值打印、保存或放入命令行。
- 打包应用仅对 `bastion.example.com` 与 `bastion-internal.example.com` 配置经用户批准的 ATS 私有证书例外，继续强制 HTTPS 443、TLS 1.2+、固定叶证书指纹及有效期检查；不设置全局 ATS 放行，也不修改系统证书信任。
