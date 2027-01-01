// 生成 App 图标（矢量绘制，1024×1024）
//
// 输出：
//   build/icon-ios.png      iOS 用：满幅方图，无圆角（系统自己裁），无透明通道
//   build/icon-mac.png      macOS 用：Big Sur 风格圆角方形（squircle）+ 投影，背景透明
//
// 用法：swift tools/MakeIcon.swift <输出目录>

import Foundation
import CoreGraphics
import ImageIO
import CoreText

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath
let S: CGFloat = 1024

// MARK: - 颜色

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: r, green: g, blue: b, alpha: a)
}

let deepIndigo = rgb(0.106, 0.086, 0.353)
let vividViolet = rgb(0.392, 0.306, 0.961)
let cyan = rgb(0.251, 0.855, 0.949)
let teal = rgb(0.196, 0.812, 0.686)
let white = rgb(1, 1, 1)
let screenLight = rgb(0.878, 0.949, 1.0)

// MARK: - 绘图工具

func makeContext(size: CGFloat, opaque: Bool) -> CGContext? {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let info: UInt32 = opaque ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
    return CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
}

/// 背景：斜向渐变 + 中心柔光
func drawBackground(_ ctx: CGContext, rect: CGRect) {
    ctx.saveGState()
    ctx.clip(to: rect)
    let colors = [vividViolet, deepIndigo] as CFArray
    if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(gradient,
                               start: CGPoint(x: rect.minX, y: rect.maxY),
                               end: CGPoint(x: rect.maxX, y: rect.minY),
                               options: [])
    }
    // 中心柔光
    let glow = rgb(0.62, 0.51, 1.0, 0.45)
    if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [glow, glow.copy(alpha: 0)!] as CFArray, locations: [0, 1]) {
        let c = CGPoint(x: rect.midX, y: rect.midY + rect.height * 0.12)
        ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: rect.width * 0.55, options: [])
    }
    ctx.restoreGState()
}

/// 手机图形
func drawPhone(_ ctx: CGContext, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
    let body = CGRect(x: x, y: y, width: w, height: h)
    let radius: CGFloat = w * 0.16
    let path = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: rgb(0, 0, 0, 0.32))
    ctx.setFillColor(white)
    ctx.addPath(path)
    ctx.fillPath()
    ctx.restoreGState()

    // 屏幕
    let inset = w * 0.075
    let screen = body.insetBy(dx: inset, dy: inset)
    let screenPath = CGPath(roundedRect: screen, cornerWidth: radius * 0.7, cornerHeight: radius * 0.7, transform: nil)
    ctx.saveGState()
    ctx.addPath(screenPath)
    ctx.clip()
    let screenColors = [rgb(0.18, 0.72, 0.92), rgb(0.16, 0.42, 0.85)] as CFArray
    if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: screenColors, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: CGPoint(x: screen.minX, y: screen.maxY), end: CGPoint(x: screen.maxX, y: screen.minY), options: [])
    }
    ctx.restoreGState()

    // Home 指示条
    let bar = CGRect(x: body.midX - w * 0.11, y: body.minY + inset * 1.5, width: w * 0.22, height: h * 0.010)
    ctx.setFillColor(rgb(1, 1, 1, 0.75))
    ctx.addPath(CGPath(roundedRect: bar, cornerWidth: bar.height / 2, cornerHeight: bar.height / 2, transform: nil))
    ctx.fillPath()
}

/// 显示器图形
func drawMonitor(_ ctx: CGContext, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
    let body = CGRect(x: x, y: y, width: w, height: h)
    let radius: CGFloat = h * 0.12
    let path = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: rgb(0, 0, 0, 0.32))
    ctx.setFillColor(white)
    ctx.addPath(path)
    ctx.fillPath()
    ctx.restoreGState()

    // 屏幕内容
    let inset = h * 0.075
    let screen = body.insetBy(dx: inset, dy: inset)
    let screenPath = CGPath(roundedRect: screen, cornerWidth: radius * 0.6, cornerHeight: radius * 0.6, transform: nil)
    ctx.saveGState()
    ctx.addPath(screenPath)
    ctx.clip()
    let screenColors = [rgb(0.14, 0.66, 0.92), rgb(0.24, 0.86, 0.78)] as CFArray
    if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: screenColors, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: CGPoint(x: screen.minX, y: screen.maxY), end: CGPoint(x: screen.maxX, y: screen.minY), options: [])
    }
    // 屏幕里的“镜像”小屏，暗示手机画面正在显示器上呈现
    let mirrored = CGRect(x: screen.minX + screen.width * 0.16, y: screen.minY + screen.height * 0.18,
                          width: screen.width * 0.26, height: screen.height * 0.64)
    ctx.setFillColor(rgb(1, 1, 1, 0.55))
    ctx.addPath(CGPath(roundedRect: mirrored, cornerWidth: mirrored.width * 0.18, cornerHeight: mirrored.width * 0.18, transform: nil))
    ctx.fillPath()
    ctx.restoreGState()

    // 支架与底座
    let neck = CGRect(x: body.midX - w * 0.035, y: body.minY - h * 0.16, width: w * 0.07, height: h * 0.17)
    ctx.setFillColor(white)
    ctx.addPath(CGPath(roundedRect: neck, cornerWidth: w * 0.02, cornerHeight: w * 0.02, transform: nil))
    ctx.fillPath()

    let base = CGRect(x: body.midX - w * 0.19, y: body.minY - h * 0.20, width: w * 0.38, height: h * 0.055)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: rgb(0, 0, 0, 0.3))
    ctx.addPath(CGPath(roundedRect: base, cornerWidth: base.height / 2, cornerHeight: base.height / 2, transform: nil))
    ctx.fillPath()
    ctx.restoreGState()
}

/// 手机 → 显示器 的弧形箭头
func drawArrow(_ ctx: CGContext, from: CGPoint, to: CGPoint, control: CGPoint, width: CGFloat) {
    // 三次贝塞尔：P0=from, P1=control, P2=control2, P3=to
    let c1 = control
    let c2 = CGPoint(x: control.x + (to.x - control.x) * 0.45, y: control.y + (to.y - control.y) * 0.45)
    let path = CGMutablePath()
    path.move(to: from)
    path.addCurve(to: to, control1: c1, control2: c2)

    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // 外发光
    ctx.setStrokeColor(rgb(0.35, 0.85, 1.0, 0.28))
    ctx.setLineWidth(width * 2.0)
    ctx.addPath(path)
    ctx.strokePath()

    // 沿路径渐变：用描边轮廓做裁剪
    let stroked = path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 0)
    ctx.saveGState()
    ctx.addPath(stroked)
    ctx.clip()
    let colors = [cyan, teal] as CFArray
    if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(g, start: from, end: to, options: [])
    }
    ctx.restoreGState()

    // 箭头：末端切线方向 = P3 - P2
    let tan = CGPoint(x: to.x - c2.x, y: to.y - c2.y)
    let tanLen = max(0.0001, sqrt(tan.x * tan.x + tan.y * tan.y))
    let dir = CGPoint(x: tan.x / tanLen, y: tan.y / tanLen)
    let normal = CGPoint(x: -dir.y, y: dir.x)

    let headLength = width * 2.3
    let headHalf = width * 1.25
    let baseCenter = CGPoint(x: to.x - dir.x * headLength, y: to.y - dir.y * headLength)
    let p1 = CGPoint(x: baseCenter.x + normal.x * headHalf, y: baseCenter.y + normal.y * headHalf)
    let p2 = CGPoint(x: baseCenter.x - normal.x * headHalf, y: baseCenter.y - normal.y * headHalf)

    ctx.setFillColor(teal)
    ctx.move(to: to)
    ctx.addLine(to: p1)
    ctx.addLine(to: p2)
    ctx.closePath()
    ctx.fillPath()

    ctx.restoreGState()
}

/// 整体图形（手机 + 箭头 + 显示器），按给定区域等比排布
func drawGlyph(_ ctx: CGContext, in rect: CGRect) {
    let phoneW = rect.width * 0.255
    let phoneH = rect.height * 0.56
    let phoneX = rect.minX + rect.width * 0.015
    let phoneY = rect.midY - phoneH * 0.48

    let monW = rect.width * 0.38
    let monH = monW * 0.72
    let monX = rect.maxX - rect.width * 0.02 - monW
    let monY = rect.midY - monH * 0.44

    drawPhone(ctx, x: phoneX, y: phoneY, w: phoneW, h: phoneH)
    drawMonitor(ctx, x: monX, y: monY, w: monW, h: monH)

    let from = CGPoint(x: phoneX + phoneW + rect.width * 0.035, y: phoneY + phoneH * 0.62)
    let to = CGPoint(x: monX - rect.width * 0.055, y: monY + monH * 0.42)
    let control = CGPoint(x: (from.x + to.x) / 2, y: max(from.y, to.y) + rect.height * 0.20)
    drawArrow(ctx, from: from, to: to, control: control, width: rect.width * 0.042)
}

// MARK: - squircle（macOS 圆角方形）

/// 连续圆角矩形：用超椭圆采样生成，接近 macOS Big Sur 的 squircle
func squirclePath(in rect: CGRect, exponent: CGFloat = 5.0, samples: Int = 480) -> CGPath {
    let path = CGMutablePath()
    let cx = rect.midX, cy = rect.midY
    let a = rect.width / 2, b = rect.height / 2
    let n = 2.0 / Double(exponent)

    for i in 0..<samples {
        let t = Double(i) / Double(samples) * 2 * Double.pi
        let ct = cos(t), st = sin(t)
        let x = cx + a * CGFloat(pow(abs(ct), n) * sign(ct))
        let y = cy + b * CGFloat(pow(abs(st), n) * sign(st))
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

func sign(_ v: Double) -> Double { v < 0 ? -1 : 1 }

// MARK: - 输出

func writePNG(_ ctx: CGContext, to path: String) {
    guard let image = ctx.makeImage() else { return }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return }
    try? (data as Data).write(to: URL(fileURLWithPath: path))
}

let fm = FileManager.default
let iosSet = "iPhoneMirror/Assets.xcassets/AppIcon.appiconset"
let macSet = "MacReceiver/Assets.xcassets/AppIcon.appiconset"
try? fm.createDirectory(atPath: iosSet, withIntermediateDirectories: true)
try? fm.createDirectory(atPath: macSet, withIntermediateDirectories: true)

// iOS：满幅方图，不透明（系统自己裁圆角），单尺寸 1024
if let ctx = makeContext(size: S, opaque: true) {
    let full = CGRect(x: 0, y: 0, width: S, height: S)
    drawBackground(ctx, rect: full)
    drawGlyph(ctx, in: full.insetBy(dx: S * 0.06, dy: S * 0.10))
    writePNG(ctx, to: "\(iosSet)/AppIcon.png")
}

// macOS：squircle + 投影，背景透明
func drawMacIcon(_ ctx: CGContext) {
    let shape = CGRect(x: S * 0.10, y: S * 0.10, width: S * 0.80, height: S * 0.80)
    let path = squirclePath(in: shape)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 34, color: rgb(0, 0, 0, 0.40))
    ctx.setFillColor(white)
    ctx.addPath(path)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    drawBackground(ctx, rect: shape)
    drawGlyph(ctx, in: shape.insetBy(dx: shape.width * 0.07, dy: shape.height * 0.11))
    ctx.restoreGState()
}

for size in [16, 32, 64, 128, 256, 512, 1024] {
    guard let ctx = makeContext(size: CGFloat(size), opaque: false) else { continue }
    ctx.scaleBy(x: CGFloat(size) / S, y: CGFloat(size) / S)
    drawMacIcon(ctx)
    writePNG(ctx, to: "\(macSet)/icon_\(size).png")
}

print("已写入图标：\n  \(iosSet)/AppIcon.png\n  \(macSet)/icon_*.png")
