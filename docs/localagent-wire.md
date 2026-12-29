# LocalAgent 兼容链路

来源为当前 Windows SsoTool 3.3.58.0 的方法体，以及 LocalAgent 3.3.56.0 的静态分析。原始二进制不随仓库分发；SHA-256 见 `protocol-verification.json`。

## 数据库会话

1. Mac 应用接收 `ssosecdb://` 系统事件，解开外层和资源层 AES-CBC 参数。
2. 仅接受预先配置的堡垒机主机。网页参数不能覆盖信任目标或证书。
3. 向该主机的 HTTPS `/3.0/authService/ssoToolReport` 提交 `{"b":{"sessionId":"…"},"c":{}}`。客户端使用固定叶证书和有效期检查，不跟随重定向，不复用浏览器 Cookie。当前网页的成功业务码为 `0`。
4. 监听本机 `127.0.0.1` 的独立端口，等待数据库客户端连接。
5. 每次客户端连接对应一条到堡垒机数据库代理端口的 TCP 连接。该连接先发送以下握手，得到成功应答后才转发客户端数据。

```text
79 61 62 | ticketLength:u8 | ticket:UTF-8 | usernameLength:u8 | username:UTF-8
   yab
```

长度指 UTF-8 字节数，范围为 1–255；不接受控制字符。成功应答为 7 个 ASCII 字节 `success`，允许任意 TCP 分包。后续字节属于原始数据库协议，不能丢弃首包问候数据。

| 类型 ID | 协议 | 堡垒机代理端口 |
| --- | --- | --- |
| 7 | DB2 | 50000 |
| 8 | MySQL | 33306 |
| 9 | SQL Server | 1433 |
| 10 | Oracle | 1521 |
| 13 | PostgreSQL | 15432 |
| 14 | GaussDB | 18000 |
| 15 | DM | 15236 |

这些是堡垒机代理端口，不是目标数据库的业务端口，也不使用资源参数中的 `proxyPort` 代替。`dbIp`、`dbPort`、数据库名用于标识 DataGrip 数据源。

双向转发保持背压和 TCP 半关闭。握手失败立即关闭连接，不向失败连接泄露客户端认证包。停止隧道会关闭本机监听与已接受的连接，不停止 Windows 客户端，也不影响原 Windows 桥接端口。

## 客户端交接

DataGrip 使用 `dataSources list/manage`，标准输入承载账号密码 JSON，结果通过进程管道读取。凭据不进入命令行、普通临时文件或 JDBC URL。只更新独立 `Bastion · …` 命名空间下、协议匹配且仍指向本机回环的数据源，保留已有 UUID。IDE 运行时不写项目。

Oracle `dbServiceType=2` 表示 SID，其余走 SERVICE_NAME；`oracleRole=2/3` 对应 SYSDBA/SYSOPER。GaussDB 和 DM 要求用户提供已配置的对应 JDBC 驱动 ID，不安装依赖、不代用其他数据库驱动。

历史 FTP / SFTP 客户端参数模型使用类型 ID 4 / 5、堡垒机主机和 `proxyPort`，以 `#sso` 和临时票据认证，不走数据库隧道；该模型尚未通过真实文件会话验证。当前应用已按用户要求移除 FTP / SFTP 界面和会话接入，文件传输使用堡垒机网页。

## 验证状态

- 已验证：Windows 生成的 12 组虚构参数（包括 JSON 数字字段）；本地真实 TCP 分包握手、首包、200 KB 双向数据、背压、半关闭、握手拒绝及停止清理；当前用户一次性 Unix socket；真实子进程标准输入/输出及超时；公开叶证书的指纹与日期解析；实际堡垒机固定证书 HTTPS GET；实际 DataGrip CLI 在隔离临时项目中创建、更新保持 UUID、核对与清理测试数据源。
- 真实 MySQL 已验证：Ego 中发起资源会话，Mac 应用成功回报、建立代理连接并收到 81 字节的 MySQL 协议 10 握手包（服务端 `8.0.43-260600`）；真实凭据通过 DataGrip CLI 交给 PasswordSafe，用户确认 DataGrip“测试连接”成功。没有执行业务表查询。
- 尚待现场验证：其他数据库认证、真实 FTP/SFTP 文件操作、SSH/RDP 网页操作。

Ego 页面适配脚本只在成功数据库回调中临时兼容 Mac 判断，保留真实的服务端状态检查，并接管未收到回报时的安装提示。当前 Ego 的外部协议导航返回 `ERR_UNKNOWN_URL_SCHEME`，联调助手以一次性内存交接及标准输入转发至本机系统协议处理器。打包应用另需仅对部署 IP 设置已批准的 ATS 私有证书例外；HTTPS 443、TLS 1.2+、叶证书固定指纹、有效期及拒绝重定向均保留。

新版新增页面自动交接通道：应用启动时生成临时 P-256 密钥，在 `127.0.0.1` 的动态端口接收 `POST /v1/sso`；公钥及端口由本机 Ego 助手注入已确认的堡垒机页面。请求 Origin 必须为当前 HTTPS 堡垒机，Host 必须为该回环端点，且只接受长度受限的 JSON。临时客户端公钥使用 X9.63 格式；ECDH 结果经 HKDF-SHA256（32 字节全零 salt、info `bastion-loopback-v1`）派生 AES-256-GCM 密钥。同一 context 作为 AAD，sealedBox 格式为 12 字节 nonce、密文、16 字节 tag。URI 只在本机内存中解封并交给现有会话验证流程。

此通道不信任仅占用相同端口的其他进程：网页使用原生进程通过 Ego 助手提供的公钥加密调用参数。HTTP 接收返回只确认本机交接，网页仍以堡垒机的真实回报状态判断客户端是否就绪。已验证本机真实 HTTP、来源拒绝、密文篡改拒绝及 WebCrypto/Node OpenSSL 互操作；Ego 实机自动交接及浏览器权限仍需验证。

本地测试全部使用虚构票据或公开证书，不包含生产账户凭据。新增真实协议验证后应更新这一状态，不能用本地 TCP 测试替代端到端结论。
