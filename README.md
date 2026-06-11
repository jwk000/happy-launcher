# HappyLauncher

HappyLauncher 是一个 macOS SwiftUI 小工具：启动后读取 `commands.json`，在界面中选择一条命令，然后通过 shell 执行对应脚本。

## 配置

默认读取顺序：

1. 环境变量 `HAPPY_LAUNCHER_CONFIG` 指向的 JSON 文件
2. 当前工作目录下的 `commands.json`
3. 可执行文件同目录下的 `commands.json`
4. App 内置的示例配置

配置格式：

```json
{
  "commands": [
    {
      "id": "open-textedit",
      "name": "打开 TextEdit",
      "description": "通过 shell 启动 macOS 自带应用。",
      "script": "open -a TextEdit",
      "workingDirectory": "/tmp",
      "environment": {
        "EXAMPLE": "1"
      }
    }
  ]
}
```

`workingDirectory` 和 `environment` 可省略。

## 运行

```bash
swift run HappyLauncher
```

## 打包成 .app

```bash
chmod +x scripts/package_app.sh
./scripts/package_app.sh
open dist/HappyLauncher.app
```

打包脚本会把根目录的 `commands.json` 复制到 app 可执行文件同目录，方便后续直接修改配置。

App 图标源文件在 `Assets/AppIcon.svg`，打包使用的 macOS 图标在 `Assets/HappyLauncher.icns`。

## 打包成网站发布用 DMG

```bash
chmod +x scripts/package_dmg.sh
./scripts/package_dmg.sh 1.0
```

产物：

- `dist/HappyLauncher-1.0.dmg`
- `dist/HappyLauncher-1.0.dmg.sha256`

当前脚本使用本机 ad-hoc 签名，适合内部测试。正式对外发布时，需要使用 Apple Developer ID 证书签名并完成 Apple notarization，否则用户首次打开时可能被 Gatekeeper 拦截。
