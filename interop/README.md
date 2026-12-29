# Windows 关联令牌的一次性迁移

该流程只迁移 Windows Guard 门户配置中 `TotpTokenId` 指向的单枚令牌，保留 Mac 已保存的账号密码。需要用户明确授权、已有 Mac Keychain 门户配置，以及 Windows 当前交互用户会话。本机使用已有 PowerShell 7 / .NET 10；不安装运行时，不修改 Windows Guard 文件。

Mac 应用的专用命令：

```sh
Bastion.app/Contents/MacOS/Bastion --import-windows-token /private/temporary-directory/invitation.json
```

邀请文件只含一次性 ID、接收端公钥和地址。接收端绑定 Parallels 私有接口 `192.0.2.50`，只接受 `192.0.2.51`，120 秒后关闭。Windows 公开邀请配置还需填入预先核实的 `expectedUserSid`、`expectedSessionId`。导出脚本必须以该交互用户、普通权限执行。

两端以 P-256 ECDH 和 HKDF-SHA256 派生独立的加密、证明密钥。Windows 先验证接收端 HMAC 证明，再用当前用户 DPAPI 读取原配置和关联令牌。种子、算法、位数、周期及同一时刻验证码证明只通过 AES-256-GCM 加密 TCP 连接传输。账号必须与 Mac 配置一致；Mac 验证证明并写入 Keychain 后才发送成功确认。Windows 密码不导出，其他令牌不传输。

`--enable-automatic-login-after-import` 仅用于恢复用户已选择的自动登录选项。未指定时保持关闭。导入失败不会修改 Keychain。结束后删除专用临时任务和仅含公开代码、邀请与固定状态码的临时目录；不得把种子、验证码证明或异常正文写进日志、命令行、剪贴板或普通文件。

`Export-LinkedToken.ps1 -SelfTest` 只运行公开 RFC 测试向量，不读取 DPAPI。`CreatePublicInteropFixture()` 使用固定公开测试密钥和虚拟文本；生成的 Windows .NET fixture 已由 Mac CryptoKit 测试验证，不得改为接收真实凭据。
