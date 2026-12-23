# HappyLauncher 内存中转服务

本服务只连接两个在线 HappyLauncher，将已经端到端加密的设备 TLS 字节流在内存中转发。没有配置数据库、文件接收目录或离线消息队列。服务器保存自己的程序、访问令牌和外层 TLS 证书；不保存用户配置或用户文件。

2.7.2 客户端可在 30 分钟到期前轮换会话，并在意外到期后重连。服务端继续按单会话计时，进度和文件始终由客户端保存。仅限回环测试模式的 `--test-session-seconds` 可缩短时限，参见 [跨会话验收](../docs/relay-session-renewal.md)。

## 部署参数

| 项目 | 值 |
| --- | --- |
| 地址 | `tls://<服务器 IP>:53320` |
| 服务 | `happy-launcher-relay.service` |
| 程序 | `/opt/happy-launcher-relay/server.py` |
| 配置 | `/etc/happy-launcher-relay/` |
| 运行时 | `/usr/bin/python3.11`，标准库，无 pip 依赖 |
| 运行账户 | `happy-relay`，禁止交互登录 |
| 数据缓冲 | 仅内存，按流背压；最多 128 连接 / 64 房间 |
| 超时 | 握手 10 秒、等待和空闲 120 秒、会话最长 30 分钟 |
| 系统限制 | 只读系统目录、192 MiB 内存、禁止 swap 和 core、服务输出日志关闭 |

TCP 中转不走 HTTP 反向代理，避免 HTTP 代理缓存和临时文件。

## 客户端使用

1. 两台 Mac 使用 2.6 或更新的 HappyLauncher，先通过局域网完成设备配对。
2. 在“设备与同步 → 配置同步”选择配对设备，双方分别设置发送范围、允许接收类型并启用同步。
3. 在“连接”页手动填写中转信息，或导入 `relay-connection.json`。导入文件需包含 `url`（含端口的 TLS 地址）、`fingerprint`（64 位十六进制 SHA-256 证书指纹）和 `token`（访问令牌）三个字符串字段。请限制文件权限为 `0600`，避免提交到 Git 或发送给第三方。
4. 把此连接配置安全地提供给自己的另一台设备并导入。应用将令牌放入本机钥匙串，工作空间只保存地址与公开证书指纹。
5. 两端同时点击“开启中转连接”。设备身份验证通过后，点击“立即对账”，再在接收端“待审核”查看并应用。
6. 断线后可重新开启两端中转连接；之前明确请求的等待对账会在连接成功后继续。传输中途断开会丢弃未收齐的批次，重新对账从头发送，不需要重新配对。

可以手工填写地址、指纹和令牌。使用公共 CA 证书时指纹可留空，由系统验证主机名与信任链；安装脚本生成的证书使用固定自签名证书指纹，必须填写或导入，不能跳过验证。证书有效期为 365 天，续期更换后需要通过可信渠道重新分发指纹。

中转访问令牌只允许进入服务，不能替代双方设备身份校验。共享令牌泄漏后应更换 `/etc/happy-launcher-relay/relay.env` 并重启服务，再更新自己设备的钥匙串令牌。不要将令牌写入 shell 历史或服务日志。

## 安装与更新

将本目录的 `server.py`、`happy-launcher-relay.service` 和 `install.sh` 上传到服务器独立临时目录，审查后以 root 在该目录执行：

```bash
# 首次安装请将示例 IP 换成客户端实际连接的服务器 IP
HAPPY_RELAY_IP=192.0.2.1 bash install.sh
systemctl status happy-launcher-relay
ss -ltn sport = :53320
```

脚本复用已有证书和令牌，不自动轮换。首次生成证书时必须指定 `HAPPY_RELAY_IP`。后续更新可直接运行 `bash install.sh`。变更 IP 时请另行更新证书 SAN 和客户端配置。脚本不会修改云安全组或现有 Web 服务。

服务运行输出不包含业务日志。只读状态检查：

```bash
systemctl show happy-launcher-relay \
  -p ActiveState -p SubState -p NRestarts -p ExecMainStatus \
  -p User -p ProtectSystem -p MemoryMax -p MemorySwapMax -p LimitCORE
```

若启动失败，检查程序语法、证书路径、文件权限与端口占用；不要临时加入握手内容或数据包日志。服务器可观测连接 IP、在线时间及流量大小，“不保存业务数据”不等于隐藏连接元数据。外部基础设施如网络流量日志只应记录必要元数据，不能配置明文请求体采集或业务载荷备份。

## 本地验证

```bash
python3 -m unittest discover -s relay -v
```

本机开发可使用 `--local-test --host 127.0.0.1`，外层明文模式只能绑定回环地址；它仍承载 HappyLauncher 设备之间的 TLS，不能用于公网部署。正式服务始终要求 TLS 证书与访问令牌。客户端同样只允许 `tcp://127.0.0.1:端口` 作为开发例外。

集成测试位于 `Tests/HappyLauncherTests/SyncTests.swift`。默认自动启动本机中转；指定 `HAPPY_SYNC_TEST_RELAY`、`HAPPY_SYNC_TEST_PIN`、`HAPPY_SYNC_TEST_TOKEN` 可连接真实中转，测试令牌应通过进程环境提供并避免记录。配置测试创建的是独立样本，不发送用户正式工作空间。


## 2.6.1 重连修复与验收

等待另一端加入时同时监听连接 EOF，断开后立即释放角色与房间；不再等满 120 秒才能使用原配对身份重连。客户端旧连接的关闭、状态与错误回调只作用于它所属的连接，不能覆盖替换后的新会话。

本次只更新 `/opt/happy-launcher-relay/server.py` 并重启对应服务；旧程序保留为 `server.py.previous`。证书、令牌、服务权限和端口保持原设置。部署后的程序摘要与本地源码一致，完整过程见 [公网验收记录](../docs/public-relay-acceptance.md)。


## 自动重连客户端兼容

2.6.2 客户端自动恢复网络中断，并识别握手阶段的单字节响应：`0x01` 会合成功，`0x02` 令牌错误（需修正），`0x03` 角色占用或连接上限（稍后重试）。关闭连接和等待超时仍通过 EOF 通知。旧客户端对非成功响应会报告连接失败；新客户端连接旧服务时无法区分无响应的令牌拒绝和网络断开，因此建议两端及中转一并升级。

2026-12-11 公网服务已更新，运行文件 SHA-256 为 `3868ed112abf219677bd7e9a7c33533bdac32c3f89c22915b0a1150958f97071`，前版保存在 `/opt/happy-launcher-relay/server.py.before-recovery`。仅改握手失败响应，内存转发、无业务日志、无业务数据落盘和 systemd 限制保持原配置。
