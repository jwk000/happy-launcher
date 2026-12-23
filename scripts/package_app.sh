#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/.build/release"
OUTPUT_DIR="$ROOT_DIR/app"
VERSION="${1:-2.35.0}"
BUILD_NUMBER=19
ICON_FILE="$ROOT_DIR/Assets/HappyLauncher.icns"
if [[ -n "${HAPPY_LAUNCHER_COMMANDS:-}" ]]; then
    echo "已停用命令配置文件，请取消 HAPPY_LAUNCHER_COMMANDS。" >&2
    exit 1
fi

if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    echo "无效版本号 '$VERSION'，示例 2.9.1" >&2
    exit 1
fi

cd "$ROOT_DIR"
if [[ -z "${DEVELOPER_DIR:-}" && -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
swift build -c release >&2

# Keep stdout for the bundle path consumed by package_dmg.sh.
mkdir -p "$OUTPUT_DIR"
for bundle in "$OUTPUT_DIR"/HappyLauncher-*-build*.app; do
    if [[ "$bundle" =~ -build([0-9]+)\.app$ ]]; then
        previous=$((10#${BASH_REMATCH[1]}))
        if (( previous >= BUILD_NUMBER )); then
            BUILD_NUMBER=$((previous + 1))
        fi
    fi
done

APP_DIR="${HAPPY_LAUNCHER_APP_DIR:-$OUTPUT_DIR/HappyLauncher-$VERSION-build$BUILD_NUMBER.app}"
if [[ -n "${HAPPY_LAUNCHER_APP_DIR:-}" ]]; then
    [[ "$APP_DIR" == *.app ]] || { echo "输出路径必须以 .app 结尾" >&2; exit 1; }
    mkdir -p "$(dirname "$APP_DIR")"
    rm -rf -- "$APP_DIR"
fi
mkdir "$APP_DIR"
trap 'rm -rf -- "$APP_DIR"' EXIT
MACOS_DIR="$APP_DIR/Contents/MacOS"
RESOURCES_DIR="$APP_DIR/Contents/Resources"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BUILD_DIR/HappyLauncher" "$MACOS_DIR/HappyLauncher"
cp "$ROOT_DIR/Sources/HappyLauncher/InstallTranslation.sh" "$RESOURCES_DIR/"
cp -R "$ROOT_DIR/Sources/HappyLauncher/Mermaid" "$RESOURCES_DIR/Mermaid"
if [[ -f "$ICON_FILE" ]]; then
    cp "$ICON_FILE" "$RESOURCES_DIR/HappyLauncher.icns"
fi

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>HappyLauncher</string>
    <key>CFBundleIdentifier</key>
    <string>com.happyelements.HappyLauncher</string>
    <key>CFBundleName</key>
    <string>HappyLauncher</string>
    <key>CFBundleDisplayName</key>
    <string>HappyLauncher</string>
    <key>CFBundleIconFile</key>
    <string>HappyLauncher</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>本地音频</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.mp3</string>
                <string>com.apple.m4a-audio</string>
                <string>public.aac-audio</string>
                <string>com.microsoft.waveform-audio</string>
                <string>public.aiff-audio</string>
                <string>org.xiph.flac</string>
                <string>com.apple.coreaudio-format</string>
            </array>
        </dict>
    </array>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>HappyLauncherSingleInstance</key>
    <true/>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>小乐在你确认后查询 Finder 选择、浏览器活动网页或终端标签，以验证操作结果。</string>
    <key>NSCalendarsFullAccessUsageDescription</key>
    <string>用于显示与核对系统日程，并在你确认指定日历、时间和标题后添加日程。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>小乐支持本机普通话指令，可选联网转写。本地语音记录保存在这台 Mac。语音转文字默认使用本机模型，联网转写需逐次确认。</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>HappyLauncher 在局域网发现并连接您确认配对的设备，经接收确认后传送文件。</string>
    <key>NSBonjourServices</key>
    <array><string>_happy-launch._tcp</string></array>
    <key>NSServices</key>
    <array>
        <dict>
            <key>NSMenuItem</key><dict><key>default</key><string>加入 HappyLauncher 接力盘</string></dict>
            <key>NSMessage</key><string>addToHandoff</string>
            <key>NSPortName</key><string>HappyLauncher</string>
            <key>NSRequiredContext</key><dict/>
            <key>NSSendFileTypes</key><array><string>public.item</string></array>
            <key>NSSendTypes</key><array>
                <string>public.utf8-plain-text</string><string>NSStringPboardType</string>
                <string>public.file-url</string><string>public.url</string><string>NSFilenamesPboardType</string>
                <string>public.png</string><string>public.tiff</string>
            </array>
        </dict>
        <dict>
            <key>NSMenuItem</key>
            <dict><key>default</key><string>用 HappyLauncher 处理</string></dict>
            <key>NSMessage</key><string>handleSelection</string>
            <key>NSPortName</key><string>HappyLauncher</string>
            <key>NSRequiredContext</key><dict/>
            <key>NSSendFileTypes</key><array><string>public.item</string></array>
            <key>NSSendTypes</key>
            <array>
                <string>public.utf8-plain-text</string>
                <string>public.file-url</string>
                <string>NSStringPboardType</string>
                <string>NSFilenamesPboardType</string>
            </array>
        </dict>
        <dict>
            <key>NSMenuItem</key><dict><key>default</key><string>复制文件路径（HappyLauncher）</string></dict>
            <key>NSMessage</key><string>copyFilePaths</string>
            <key>NSUserData</key><string>plain</string>
            <key>NSPortName</key><string>HappyLauncher</string>
            <key>NSRequiredContext</key><dict/>
            <key>NSSendFileTypes</key><array><string>public.item</string></array>
            <key>NSSendTypes</key><array><string>public.file-url</string><string>NSFilenamesPboardType</string></array>
        </dict>
        <dict>
            <key>NSMenuItem</key><dict><key>default</key><string>复制 Shell 文件路径（HappyLauncher）</string></dict>
            <key>NSMessage</key><string>copyFilePaths</string>
            <key>NSUserData</key><string>shell</string>
            <key>NSPortName</key><string>HappyLauncher</string>
            <key>NSRequiredContext</key><dict/>
            <key>NSSendFileTypes</key><array><string>public.item</string></array>
            <key>NSSendTypes</key><array><string>public.file-url</string><string>NSFilenamesPboardType</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
trap - EXIT
printf '%s\n' "$APP_DIR"
