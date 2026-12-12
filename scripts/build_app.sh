#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="/Users/green/.gemini/antigravity/scratch/WallyVoice"
APP_NAME="WallyVoice"
BUNDLE_DIR="/Applications/${APP_NAME}.app"
ICONSET_DIR="/tmp/${APP_NAME}.iconset"

cd "$PROJECT_DIR"

echo "==> [1/4] 编译 Swift Release 原生二进制 (arm64)..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "未找到编译产物: $BIN_PATH" >&2
  exit 1
fi

echo "==> [2/4] 生成 WallyVoice 应用图标 (AppIcon.icns)..."
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - <<'EOF'
import AppKit

let sizes = [16, 32, 64, 128, 256, 512, 1024]
let outDir = "/tmp/WallyVoice.iconset"

func renderIcon(px: Int) -> Data? {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let inset = CGFloat(px) * 0.06
    let bgPath = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset), xRadius: CGFloat(px) * 0.22, yRadius: CGFloat(px) * 0.22)
    let grad = NSGradient(colors: [
        NSColor(calibratedRed: 0.06, green: 0.56, blue: 0.58, alpha: 1.0),
        NSColor(calibratedRed: 0.14, green: 0.24, blue: 0.62, alpha: 1.0)
    ])!
    grad.draw(in: bgPath, angle: -45)

    // 绘制声波与 W 字母组合标识
    let barColor = NSColor.white.withAlphaComponent(0.95)
    barColor.setFill()
    let heights: [CGFloat] = [0.24, 0.46, 0.34, 0.52, 0.26]
    let barW = CGFloat(px) * 0.075
    let gap = CGFloat(px) * 0.055
    let totalW = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
    let startX = (CGFloat(px) - totalW) / 2.0

    for (i, hRatio) in heights.enumerated() {
        let h = CGFloat(px) * hRatio
        let x = startX + CGFloat(i) * (barW + gap)
        let y = (CGFloat(px) - h) / 2.0
        let barRect = NSRect(x: x, y: y, width: barW, height: h)
        NSBezierPath(roundedRect: barRect, xRadius: barW / 2, yRadius: barW / 2).fill()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let pairs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in pairs {
    if let data = renderIcon(px: px) {
        try data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
EOF

iconutil -c icns "$ICONSET_DIR" -o "/tmp/${APP_NAME}.icns"

echo "==> [3/4] 组装 ${BUNDLE_DIR} 应用包..."
rm -rf "$BUNDLE_DIR"
mkdir -p "${BUNDLE_DIR}/Contents/MacOS"
mkdir -p "${BUNDLE_DIR}/Contents/Resources/backend"

cp "$BIN_PATH" "${BUNDLE_DIR}/Contents/MacOS/${APP_NAME}"
chmod +x "${BUNDLE_DIR}/Contents/MacOS/${APP_NAME}"
cp "/tmp/${APP_NAME}.icns" "${BUNDLE_DIR}/Contents/Resources/AppIcon.icns"
cp "${PROJECT_DIR}/backend/voice_daemon.py" "${BUNDLE_DIR}/Contents/Resources/backend/voice_daemon.py"
chmod +x "${BUNDLE_DIR}/Contents/Resources/backend/voice_daemon.py"

cat > "${BUNDLE_DIR}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>WallyVoice</string>
    <key>CFBundleExecutable</key>
    <string>WallyVoice</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>ai.zuihao.wallyvoice</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>WallyVoice</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>WallyVoice 需要使用你的物理麦克风，将你说的中文实时翻译并合成英文语音送入会议。</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>WallyVoice 需要“仅系统录音”权限，以便在不录制任何屏幕画面的前提下直接识别会议英文原声并生成双语字幕。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>WallyVoice 需要系统音频捕获权限，以便直接内录会议软件中的英文原声并生成双语字幕。</string>
</dict>
</plist>
PLIST

echo "==> [4/4] 对 ${BUNDLE_DIR} 执行 Apple Development 开发者证书签名..."
SIGN_ID="$(security find-identity -v -p codesigning | awk -F '"' '/Apple Development/ {print $2; exit}')"
if [[ -n "$SIGN_ID" ]]; then
  echo "使用本机开发者证书签名: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" "$BUNDLE_DIR"
else
  codesign --force --deep --sign - "$BUNDLE_DIR"
fi
rm -rf "$ICONSET_DIR" "/tmp/${APP_NAME}.icns"

echo "✅ 打包完成: ${BUNDLE_DIR}"
