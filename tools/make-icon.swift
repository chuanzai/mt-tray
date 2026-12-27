#!/usr/bin/env swift
// 生成 macOS 应用图标集（iconutil 命名的 PNG 序列），再由 iconutil 转 .icns。
// 用法: swift tools/make-icon.swift <iconset输出目录>
// 设计: 蓝色圆角矩形背景 + 白色 SF Symbol「translate」（缺符号时降级 globe）。
// 注意: 直接以 NSBitmapImageRep 为绘制目标，保证输出像素尺寸精确
//       （NSImage.lockFocus 在 Retina 屏会按 2x backing 渲染，导致尺寸翻倍）。
import AppKit

let args = CommandLine.arguments
guard args.count > 1 else {
    FileHandle.standardError.write("用法: swift tools/make-icon.swift <iconset目录>\n".data(using: .utf8)!)
    exit(1)
}
let outDir = args[1]
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

/// 渲染指定 SF Symbol 为白色（模板图 tint）
func tintedSymbol(_ name: String, pointSize: CGFloat) -> NSImage? {
    guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
    guard let configured = sym.withSymbolConfiguration(config) else { return nil }
    let size = configured.size
    guard size.width > 0, size.height > 0 else { return nil }
    let tinted = NSImage(size: size)
    tinted.lockFocus()
    configured.draw(at: .zero, from: NSRect(origin: .zero, size: size),
                    operation: .sourceOver, fraction: 1.0)
    NSColor.white.set()
    NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
    tinted.unlockFocus()
    return tinted
}

func renderIcon(pixelSize: Int) -> Data? {
    let px = pixelSize
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        NSGraphicsContext.restoreGraphicsState()
        return nil
    }
    NSGraphicsContext.current = ctx

    let size = CGFloat(px)
    // 背景：圆角矩形 + 蓝色渐变（macOS 应用图标风格）
    let inset = size * 0.08
    let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let path = NSBezierPath(roundedRect: rect, xRadius: size * 0.22, yRadius: size * 0.22)
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.36, green: 0.58, blue: 0.98, alpha: 1),
        NSColor(calibratedRed: 0.13, green: 0.32, blue: 0.80, alpha: 1),
    ])
    gradient?.draw(in: path, angle: -90)

    // 符号：translate 优先，降级 globe
    let symPoint = size * 0.52
    if let sym = tintedSymbol("translate", pointSize: symPoint)
        ?? tintedSymbol("globe", pointSize: symPoint) {
        let s = sym.size
        sym.draw(in: NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2,
                            width: s.width, height: s.height))
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

// iconutil 要求的命名
let specs: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in specs {
    guard let data = renderIcon(pixelSize: px) else {
        FileHandle.standardError.write("渲染失败: \(name)\n".data(using: .utf8)!)
        exit(1)
    }
    try data.write(to: URL(fileURLWithPath: "\(outDir)/\(name).png"))
    print("✓ \(name).png (\(px)px)")
}