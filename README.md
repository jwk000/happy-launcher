<img src="Assets/AppIcon-1024.png" width="88" height="88" align="right" alt="HappyLauncher 图标">

# HappyLauncher

HappyLauncher 是一款常驻 macOS 菜单栏的启动器。按 **Control + 空格** 打开开始屏幕，把同一个项目的仓库、命令、便签和文件放在一起。按 **Control + Option + K** 则可以直接搜索应用、窗口和工作资料。

[从源码安装](#从源码安装) · [第一次使用](#第一次使用) · [快捷键](#快捷键) · [命令示例](#命令示例) · [数据与备份](#数据与备份) · [开发与测试](#开发与测试)

## 从源码安装

应用支持 **macOS 14 及以上**。构建请使用完整的 Xcode，以下命令已在 Xcode 26.2（Swift 6.2.3）下验证。如果 Xcode 安装在其他位置，请相应调整 `DEVELOPER_DIR`。

```bash
git clone https://github.com/jwk000/happy-launcher.git
cd happy-launcher
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./scripts/package_app.sh
open ./app/
```

在打开的 Finder 窗口里，将新生成的 `HappyLauncher-<版本>-build<编号>.app` 拖到「应用程序」并打开。脚本使用本机临时签名，保留 `app/` 中的旧版本。首次正常启动会显示管理中心，关闭窗口后仍可从菜单栏打开。

## 第一次使用

用内置的「打印当前时间」试一次从搜索到固定卡片的完整流程。

1. 按 **Control + Option + K**，输入 `cmd: 打印当前时间`。按回车打开命令详情，检查脚本内容为 `date`。
2. 点「运行」或按 **⌘ Return**，在输出区查看本机日期和时间。
3. 点「贴到屏幕」把命令放到当前工作空间。展开按钮旁的菜单，可以指定其他工作空间和卡片尺寸。
4. 按 **Control + 空格** 打开开始屏幕，直接在卡片上运行命令。拖动标题栏调整位置，按 **Esc** 返回之前的应用。

已有工作空间可能没有这条示例命令。在「管理中心 → 命令与脚本」点「新建」，填入标题和脚本即可。命令会自动保存，移除卡片会保留原命令。

## 快捷键

| 默认组合 | 功能 |
| --- | --- |
| Control + 空格 | 打开或收起开始屏幕 |
| Control + Option + K | 打开万能搜索 |
| Control + Option + L | 打开「问小乐」 |
| Control + Option + J | 打开或收起悬浮接力盘 |
| Control + Option + A | 区域截图 |
| Control + Option + V | 开始听写，再按一次停止 |

如果快捷键与输入法或其他应用冲突，从菜单栏进入「管理中心 → 设置 → 通用」调整。搜索快捷键在「设置 → 万能搜索」里修改。

要缩小搜索范围，可以输入 `app: Safari`、`file: 报告`、`win: Xcode`、`note: 周会` 或 `tool: 硬盘扫描`。用 ↑ ↓ 选择结果，按回车打开，按 **⌘ K** 查看更多操作。在管理中心里，**⌘ K** 会聚焦侧栏的「查找功能」。

## 常用场景

| 想做的事 | 从管理中心进入 | 操作 |
| --- | --- | --- |
| 继续上次的工作 | 工作现场、Git 仓库 | 保存常用工程与窗口布局，切回项目后查看分支和工作区变更。 |
| 整理零散资料 | 接力盘与工作流、便签 | 把文字、图片和文件拖入接力盘，挑选材料生成便签。Markdown 便签可预览 Mermaid 图，也可用 JSON 或 YAML 格式记录配置。 |
| 找出占用空间的文件 | 文件工具 → 硬盘扫描 | 拖入目录，按扇形图或矩形图逐层查看，切到「全局大文件」后在 Finder 定位。扫描结果只保留在内存中。 |
| 比较文件或图片 | 文件工具、图片工具 | 保存常用的 Beyond Compare 文件比较预设，或将两张截图设为 A、B 做图片比较。文件比较需要另装 Beyond Compare。 |
| 处理语音和文本 | 语音中心、文本工具 | 听写、回看录音、处理文本，按翻译方向安装中英离线包。 |
| 跟进待办和自动化 | 小乐助手、任务中心 | 向小乐描述目标，核对计划和工具授权。在任务中心查看提醒、待确认步骤和后台进度。 |
| 在两台 Mac 间协作 | 设备与同步 | 先在局域网配对，再发送文件或选择配置同步范围。收到的配置需审核后应用。跨网络可选用[自建中转服务](relay/README.md)。 |

## 命令示例

在「命令与脚本」新建一条脚本，点「添加参数」，将文本参数命名为 `query`，填入以下脚本。运行时输入 `hello world`，输出会保留中间的空格。

```sh
printf '搜索词为 %s\n' "$HL_PARAM_query"
```

参数通过环境变量传入。引用变量时保留双引号，避免空格和通配符改变参数含义。也可以把命令类型切换到「网址」，用 `https://www.google.com/search?q={query}` 打开编码后的查询。

| 脚本变量 | 数据来源 |
| --- | --- |
| `HL_PARAM_query` | 名为 `query` 的运行参数 |
| `HL_INPUT` | 选中的文字 |
| `HL_FILE` / `HL_FILES` | 第一个文件路径 / 全部文件路径，每行一个 |
| `HL_PREVIOUS_OUTPUT` | 工作流上一步的标准输出和错误输出 |

在 Finder 选中文件，或在其他应用选中文字，通过「服务 → 用 HappyLauncher 处理」传入内容，再选择命令并确认。服务入口依赖打包后的 `.app`。如果看不到，请检查「系统设置 → 键盘 → 键盘快捷键 → 服务」。

工作流按顺序执行，每一步使用独立的 Shell。上一步的 `cd` 和 `export` 只对该步有效。步骤返回非零退出码或输出超过 1 MiB 时，后续步骤会停止。请先检查来自其他设备的脚本和插件，再授予运行权限。

## 数据与备份

工作空间默认保存在 `~/Library/Application Support/HappyLauncher/HappyLauncher.sqlite`。应用加密保存数据库记录，主密钥由本机钥匙串管理。支持安全隔区的 Mac 还可在当前用户登录后自动解锁。请保留原钥匙串，单独复制数据库无法在新 Mac 上解锁。

**换机前请在旧 Mac 仍能打开工作空间时创建密码备份。恢复会替换目标 Mac 的现有数据，无法合并。**

1. 打开「管理中心 → 设置 → 隐私与安全 → 本地数据与导出」，点「创建密码备份」。
2. 将 `.hlbackup` 文件与对应的恢复码或自设密码分开保存。应用无法找回遗失的恢复码。
3. 先备份目标 Mac 上需要保留的内容，再点「从密码备份恢复」。恢复后检查外部文件路径和权限，重新配置所需的钥匙串凭据，如 API 密钥、设备身份和中转令牌。

### 权限与联网

- **剪贴板历史**默认关闭，图片采集需另行开启。普通历史保留 24 小时，手动保留或贴到屏幕的片段会继续保存。备份可能包含创建时的剪贴板历史。
- **窗口、截图与听写**按功能需要辅助功能、屏幕录制或麦克风权限。本机普通话听写需要 macOS 26 及对应模型。选择 Codex 联网转写时，每次上传前都需确认。
- **快速翻译**按方向使用已安装的离线包。未安装对应语言包时，首次在线翻译会询问是否将原文和语言方向发送到 MyMemory。可在「文本工具 → 快速翻译」管理离线包和在线授权。
- **小乐助手**支持本地指令。要使用云端规划，请在「小乐设置」里配置 OpenAI 模型和密钥，发送前核对请求预览。普通搜索、便签和本地命令无需配置模型。

## 开发与测试

在仓库根目录执行。下面的开发启动命令使用独立数据目录，便于试用示例命令。运行前请先退出已安装的 HappyLauncher，避免快捷键冲突。

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
HAPPY_LAUNCHER_DATA_DIR="$PWD/tmp/dev-data" swift run HappyLauncher
```

| 任务 | 命令 |
| --- | --- |
| 运行 Swift 测试 | `swift test` |
| 运行中转服务测试（Python 标准库） | `python3 -m unittest discover -s relay -v` |
| 生成带版本号的应用 | `./scripts/package_app.sh` |
| 生成应用、DMG 和 SHA-256 校验文件 | `./scripts/package_dmg.sh` |

打包脚本接受可选版本号，例如 `./scripts/package_dmg.sh 2.35.0`。应用输出到 `app/`，磁盘映像和校验文件输出到 `dist/`。脚本使用 ad-hoc 签名，未做 Developer ID 签名和公证。

如果在 `RelayBridge.swift` 遇到 Swift 并发检查错误，请用 `swift --version` 和 `xcode-select -p` 检查工具链。本项目在独立 Command Line Tools 的 Swift 6.3.3 下未能通过编译，可按上面的方式指定 Xcode 26.2 后重试。

命令由应用管理。[示例 JSON](Assets/commands.example.json) 仅供查看格式，修改它不会改变工作空间。若打包提示已停用命令配置文件，请取消旧环境变量 `HAPPY_LAUNCHER_COMMANDS`。

## 深入阅读

- [版本记录与详细用法](docs/version-notes.md) · [管理中心与开始屏幕设计](docs/happy-launcher-management-and-cards.md)
- [小乐技能](docs/xiaole-skills.md) · [智能执行与插件](docs/xiaole-engine.md) · [项目知识库](docs/xiaole-knowledge.md) · [AI 工作空间](docs/xiaole-atlas.md)
- [局域网传输](docs/lan-transfer-implementation.md) · [配置同步](docs/config-sync-implementation.md) · [断点续传](docs/transfer-resume.md)
- [Swift 包定义](Package.swift) · [功能与卡片注册](Sources/HappyLauncher/FeatureRegistry.swift) · [Mermaid 许可证](Sources/HappyLauncher/Mermaid/LICENSE)
