import SwiftUI
import AppKit

/// 画面在画布里的摆放方式
enum CanvasFit: String, CaseIterable, Identifiable {
    /// 完整显示整个画面，多余的地方留边（能看全手机屏幕）
    case fit
    /// 铺满画布，超出的部分裁掉（全屏时把上下撑满）
    case fill

    var id: String { rawValue }
    /// 界面上的名字
    var title: String { self == .fit ? "适应" : "填满" }
}

/// 把镜像画面画出来：等比适配 + 可旋转 + 可缩放拖动 + 手机边框
final class MirrorView: NSView, MirrorCanvasTarget {
    var client: MirrorClient? {
        didSet {
            oldValue?.attachCanvas(nil)
            client?.attachCanvas(self)
            if oldValue !== client {
                updateFreshnessMonitor()
                resetZoom(animated: false)
                // 画面到达之前点过的「放大」，现在补上
                if pendingZoomFactor != 1 {
                    let factor = pendingZoomFactor
                    pendingZoomFactor = 1
                    zoomBy(factor)
                }
            }
            showingFrame = client?.hasFreshFrame ?? false
            needsDisplay = true
        }
    }
    var rotation: Int = 0 {
        didSet {
            if rotation != oldValue { resetZoom(animated: false) }
            needsDisplay = true
        }
    }
    /// 缩放比例变化时回调（界面用来显示「120%」）
    var onZoomChanged: ((CGFloat) -> Void)?

    override var isFlipped: Bool { false }

    // MARK: - 缩放与平移

    /// 当前缩放比例（1 = 刚好铺满）
    private(set) var zoom: CGFloat = 1
    /// 画面填充方式：适应（看全）/ 填满（铺到上下边）
    var fillMode: CanvasFit = .fit {
        didSet {
            if fillMode != oldValue {
                // 换填充方式后原来的平移就没意义了，回到正中
                pan = .zero
                needsDisplay = true
            }
        }
    }
    /// 当前平移偏移
    private var pan = CGSize.zero
    /// 画面还没到时先记下的缩放倍数（画面一来就套用）
    private var pendingZoomFactor: CGFloat = 1
    /// 缩放上限
    private let maxZoom: CGFloat = 6
    /// 拖动起点
    private var dragStartPan = CGSize.zero
    private var dragStartLocation = CGPoint.zero
    private var isDragging = false
    /// 回弹动画
    private var panAnimation: DispatchSourceTimer?

    /// 画布当前是否显示着画面（用来判断帧停住后要不要重绘）
    private var showingFrame = false
    /// 新鲜度监控：帧停住时（手机锁屏 / 广播结束）把画布切回占位状态
    private var freshnessTimer: DispatchSourceTimer?

    deinit {
        freshnessTimer?.cancel()
        panAnimation?.cancel()
        client?.attachCanvas(nil)
    }

    // MARK: - 交互

    override var acceptsFirstResponder: Bool { true }

    /// 触控板双指捏合缩放
    ///
    /// AppKit 没有给 NSView 提供 magnification 的重写入口，
    /// 得自己挂一个手势识别器。
    private lazy var magnifyGesture: NSMagnificationGestureRecognizer = {
        let gesture = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnify(_:)))
        return gesture
    }()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            addGestureRecognizer(magnifyGesture)
        } else {
            removeGestureRecognizer(magnifyGesture)
        }
    }

    @objc private func handleMagnify(_ recognizer: NSMagnificationGestureRecognizer) {
        zoom(by: 1 + recognizer.magnification, at: recognizer.location(in: self))
    }

    /// 服务端收到新帧时回调
    func mirrorNeedsRedisplay() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.needsDisplay = true
            // 画面刚到：把之前记下的缩放倍数补上
            if self.pendingZoomFactor != 1, self.client?.image != nil {
                let factor = self.pendingZoomFactor
                self.pendingZoomFactor = 1
                self.zoomBy(factor)
            }
        }
    }

    /// 还原：缩放回 100%、画面回正中
    func resetZoom(animated: Bool = true) {
        panAnimation?.cancel()
        panAnimation = nil
        if animated {
            animatePan(to: .zero)
            zoom = 1
            onZoomChanged?(zoom)
        } else {
            pan = .zero
            zoom = 1
            needsDisplay = true
            onZoomChanged?(zoom)
        }
    }

    /// 放大一级（以画面中心为锚）
    func zoomIn() {
        zoomBy(1.25)
    }

    /// 缩小一级（以画面中心为锚）
    func zoomOut() {
        zoomBy(1 / 1.25)
    }

    /// 以画布中心为锚按倍数缩放
    ///
    /// 按钮点出来的缩放不跟鼠标位置走，所以锚点固定在画面中心，
    /// 这样连点几下画面不会往一边跑。
    func zoomBy(_ factor: CGFloat) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
        zoom(by: factor, at: center)
    }

    /// 开启/关闭新鲜度监控
    ///
    /// 手机锁屏时 iOS 会终止系统广播，连接可能还挂着但帧已经停了。
    /// 这里每 0.5 秒查一次，一旦帧不再新鲜就把画布切回占位状态，
    /// 不再显示最后一帧。
    private func updateFreshnessMonitor() {
        freshnessTimer?.cancel()
        freshnessTimer = nil
        guard client != nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let fresh = self.client?.hasFreshFrame ?? false
            if fresh != self.showingFrame {
                self.showingFrame = fresh
                self.needsDisplay = true
            }
        }
        timer.resume()
        freshnessTimer = timer
    }

    // MARK: - 鼠标

    override func mouseDown(with event: NSEvent) {
        // 双击：还原（AppKit 没有单独的 mouseDoubleClick 回调，看点击次数）
        if event.clickCount >= 2 {
            resetZoom()
            return
        }
        window?.makeFirstResponder(self)
        isDragging = true
        dragStartPan = pan
        dragStartLocation = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let location = convert(event.locationInWindow, from: nil)
        let free = CGSize(
            width: dragStartPan.width + (location.x - dragStartLocation.x),
            height: dragStartPan.height + (location.y - dragStartLocation.y)
        )
        pan = rubberBanded(free)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        // 松手后回弹到合法位置
        animatePan(to: clampedPan())
    }

    // 双击已在 mouseDown 里处理（看 event.clickCount）

    /// 触控板双指捏合（手势识别器在 viewDidMoveToWindow 里挂上）
    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }
        let factor: CGFloat = delta > 0 ? 1.08 : 1 / 1.08
        zoom(by: factor, at: event.locationInWindow)
    }

    // MARK: - 缩放实现

    /// 以某个点为锚缩放（那个点下的画面保持不动）
    private func zoom(by factor: CGFloat, at windowPoint: CGPoint) {
        guard let image = client?.image, client?.hasFreshFrame == true else {
            // 画面还没到：先把倍数记下来，等画面来了再套用。
            // （以前这里直接 return，用户在画面出现前点「放大」会毫无反应）
            pendingZoomFactor *= factor
            return
        }
        let newZoom = min(maxZoom, max(1, zoom * factor))
        guard abs(newZoom - zoom) > 0.0001 else { return }

        let anchor = convert(windowPoint, from: nil)
        let base = baseRect(for: image)
        let oldContent = contentRect(base: base)

        // 锚点下的画面归一化坐标
        let nx = oldContent.width > 0 ? (anchor.x - oldContent.minX) / oldContent.width : 0.5
        let ny = oldContent.height > 0 ? (anchor.y - oldContent.minY) / oldContent.height : 0.5

        zoom = newZoom
        let newContent = contentRect(base: base)
        // 让锚点下的画面还是停在锚点上
        pan.width += anchor.x - (newContent.minX + nx * newContent.width)
        pan.height += anchor.y - (newContent.minY + ny * newContent.height)

        pan = clampedPan(base: base)
        needsDisplay = true
        onZoomChanged?(zoom)
    }

    /// 平移的合法范围
    ///
    /// 画面比窗口小 → 居中；比窗口大 → 不允许拖出可视区（留边）。
    private func clampedPan(base: CGRect? = nil) -> CGSize {
        guard let image = client?.image else { return .zero }
        let base = base ?? baseRect(for: image)
        let content = contentRect(base: base, applyingPan: false)
        var result = CGSize.zero

        if content.width > bounds.width {
            result.width = min(max(pan.width, bounds.width - content.maxX), -content.minX)
        }
        if content.height > bounds.height {
            result.height = min(max(pan.height, bounds.height - content.maxY), -content.minY)
        }
        return result
    }

    /// 拖动时的阻尼：拖过头了只跟一部分，松手再回弹
    private func rubberBanded(_ free: CGSize) -> CGSize {
        guard let image = client?.image else { return .zero }
        let target = clampedPan()
        func band(_ value: CGFloat, _ limit: CGFloat) -> CGFloat {
            // 拖过头了只跟三分之一，松手再弹回
            if value > limit { return limit + (value - limit) / 3 }
            if value < limit { return limit + (value - limit) / 3 }
            return value
        }
        // 画面比窗口小的时候没有可拖的范围，直接居中
        let content = contentRect(base: baseRect(for: image), applyingPan: false)
        var result = CGSize.zero
        result.width = content.width > bounds.width ? band(free.width, target.width) : 0
        result.height = content.height > bounds.height ? band(free.height, target.height) : 0
        return result
    }

    /// 平移到某个位置（带动画）
    private func animatePan(to target: CGSize) {
        panAnimation?.cancel()
        let start = pan
        guard start != target else { return }
        let startTime = CACurrentMediaTime()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0 / 60.0)
        timer.setEventHandler { [weak self] in
            guard let self else {
                timer.cancel()
                return
            }
            let t = min(1.0, (CACurrentMediaTime() - startTime) / 0.18)
            let eased = 1 - pow(1 - t, 3)
            self.pan = CGSize(
                width: start.width + (target.width - start.width) * eased,
                height: start.height + (target.height - start.height) * eased
            )
            self.needsDisplay = true
            if t >= 1.0 {
                timer.cancel()
                self.panAnimation = nil
            }
        }
        timer.resume()
        panAnimation = timer
    }

    // MARK: - 绘制

    /// 画面摆放的基准矩形（缩放、平移之前）
    ///
    /// - `.fit`（适应）：等比缩放到画布内，四周留一点边距，能看全整个手机屏幕。
    /// - `.fill`（填满）：等比缩放到**盖住**画布，短边贴边、长边溢出并被裁掉。
    ///   全屏时手机画面是 2.17:1 的宽条，屏幕上会上下留两条空壁纸，
    ///   切到「填满」后画面就能上下顶到屏幕边缘（左右多出来的部分可以拖动查看）。
    private func baseRect(for image: CGImage) -> CGRect {
        let turned = ((rotation % 360) + 360) % 360
        let rotatedSize = (turned == 90 || turned == 270)
            ? CGSize(width: image.height, height: image.width)
            : CGSize(width: image.width, height: image.height)

        switch fillMode {
        case .fill:
            // 铺满：不留边，短边贴住画布、长边溢出（超出部分在绘制时被裁掉）
            return Self.aspectFill(rotatedSize, in: bounds.size)
        case .fit:
            // 横屏时画面本身很宽，边距收紧一点让它尽量占满；
            // 竖屏时留点边距，手机边框看起来更自然。
            let isLandscape = rotatedSize.width > rotatedSize.height
            let margin: CGFloat = isLandscape ? 8 : 12
            let available = CGSize(
                width: max(1, bounds.width - margin * 2),
                height: max(1, bounds.height - margin * 2)
            )
            return Self.aspectFit(rotatedSize, in: available).offsetBy(dx: margin, dy: margin)
        }
    }

    /// 缩放 + 平移之后的画面矩形
    private func contentRect(base: CGRect, applyingPan: Bool = true) -> CGRect {
        let w = base.width * zoom
        let h = base.height * zoom
        let offset = applyingPan ? pan : .zero
        return CGRect(
            x: base.midX - w / 2 + offset.width,
            y: base.midY - h / 2 + offset.height,
            width: w,
            height: h
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        drawBackground(in: ctx)

        // 断线、或帧已经停了（超时），都不再显示最后一帧
        guard let client, client.hasFreshFrame, let image = client.image else {
            showingFrame = false
            drawPlaceholder(in: ctx)
            return
        }
        showingFrame = true

        let turned = ((rotation % 360) + 360) % 360
        let base = baseRect(for: image)
        let content = contentRect(base: base)

        ctx.saveGState()
        // 裁到画布范围内，画面放大后也不会溢出到侧栏那边
        ctx.clip(to: bounds)
        ctx.translateBy(x: content.midX, y: content.midY)
        ctx.rotate(by: CGFloat(turned) * .pi / 180)

        // 绘制矩形的尺寸必须从**图片自身的比例**反推，不能直接用容器的宽高。
        //
        // baseRect 算出来的 content 比例本来就等于图片（旋转后）的比例，两者是相等的；
        // 但这里再从图片本身推一次，等于把「等比展示」变成硬性保证：
        // 以后不管填充方式怎么改，都不可能把画面拉变形——
        // 万一对不上，也是留一条细缝，而不是把画面拉伸。
        let swapped = (turned == 90 || turned == 270)
        // 图片在屏幕上显示出来的宽高比（考虑旋转）
        let screenAspect = swapped
            ? CGFloat(image.height) / CGFloat(image.width)
            : CGFloat(image.width) / CGFloat(image.height)

        // 屏幕上的那块矩形：宽高比必须是 screenAspect
        let screenWidth: CGFloat
        let screenHeight: CGFloat
        if content.height > 0, content.width / content.height >= screenAspect {
            screenHeight = content.height
            screenWidth = content.height * screenAspect
        } else {
            screenWidth = content.width
            screenHeight = content.width / screenAspect
        }

        // 旋转 90°/270° 时，图像自身的宽高要和绘制矩形互换
        let drawWidth = swapped ? screenHeight : screenWidth
        let drawHeight = swapped ? screenWidth : screenHeight

        // 注意：CGContext 绘制 CGImage 时本来就是正的（首行落在矩形顶边），
        // 这里不要再做垂直翻转，否则画面会上下颠倒。
        ctx.interpolationQuality = .low
        // 手机浮在壁纸上的柔和投影
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 10),
            blur: 22,
            color: NSColor.black.withAlphaComponent(0.26).cgColor
        )
        ctx.draw(image, in: CGRect(x: -drawWidth / 2, y: -drawHeight / 2, width: drawWidth, height: drawHeight))
        ctx.restoreGState()
        ctx.restoreGState()

        // 手机边框（浅色底上用深色描边才看得清）
        //
        // 「填满」模式下画面边���在画布之外，描边会被裁掉、反而留下一圈多余的线，
        // 所以只有整幅画面都露在画布里的时候才画边框。
        if bounds.contains(content) {
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.16).cgColor)
            ctx.setLineWidth(1.5)
            ctx.addPath(CGPath(roundedRect: content, cornerWidth: 20 * zoom, cornerHeight: 20 * zoom, transform: nil))
            ctx.strokePath()
        }
    }

    private func drawPlaceholder(in ctx: CGContext) {
        let text: String
        if let client {
            text = client.frameCount == 0
                ? "已连接，等待手机画面…"
                : "画面已停止 · 手机可能已锁屏或停止广播"
        } else {
            text = "等待 iPhone 接入 · 请在 iPhone 上开始「投屏广播」"
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.black.withAlphaComponent(0.42)
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let size = attributed.size()
        attributed.draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }

    // MARK: - 背景

    /// 画布背景
    ///
    /// 壁纸已经铺在整个窗口底上（见 `WallpaperBackground`），画布自身保持透明，
    /// 这样画布与右侧侧栏之间不会出现接缝。只有壁纸资源缺失时才补一层暖灰渐变。
    private func drawBackground(in ctx: CGContext) {
        guard WallpaperBackground.image == nil else { return }

        let space = CGColorSpaceCreateDeviceRGB()
        if let base = CGGradient(
            colorsSpace: space,
            colors: [
                NSColor(srgbRed: 0.89, green: 0.88, blue: 0.88, alpha: 1).cgColor,
                NSColor(srgbRed: 0.76, green: 0.76, blue: 0.80, alpha: 1).cgColor
            ] as CFArray,
            locations: [0, 1]
        ) {
            ctx.drawLinearGradient(
                base,
                start: CGPoint(x: 0, y: bounds.maxY),
                end: CGPoint(x: bounds.maxX, y: 0),
                options: []
            )
        }
    }

    static func aspectFit(_ size: CGSize, in bounds: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale
        let h = size.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    /// 等比缩放到**盖住**给定区域（cover）
    ///
    /// 短边贴边、长边溢出，溢出的部分在绘制时会被裁掉。
    /// 这样画面能铺满整个画布（上下不留空），代价是长边方向会裁掉一点。
    static func aspectFill(_ size: CGSize, in bounds: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = max(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale
        let h = size.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }
}

/// SwiftUI 包装
struct MirrorCanvas: NSViewRepresentable {
    let client: MirrorClient?
    let rotation: Int
    /// 画面填充方式：适应（看全）/ 填满（铺到画布边缘）
    var fit: CanvasFit = .fit
    /// 变化时触发「还原」
    var resetToken: Int = 0
    /// 变化时触发「放大」
    var zoomInToken: Int = 0
    /// 变化时触发「缩小」
    var zoomOutToken: Int = 0
    /// 缩放比例回调
    var onZoomChanged: ((CGFloat) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// 记录上一次已经执行过的指令
    ///
    /// 指令用「计数器」而不是「枚举」来传，是因为连点两次放大时
    /// 两次的值是一样的，用枚举就分不清「点了两次」和「点了一次」。
    final class Coordinator {
        var lastReset = -1
        var lastZoomIn = -1
        var lastZoomOut = -1
    }

    func makeNSView(context: Context) -> MirrorView {
        let view = MirrorView()
        view.client = client
        view.rotation = rotation
        view.fillMode = fit
        view.onZoomChanged = onZoomChanged
        context.coordinator.lastReset = resetToken
        context.coordinator.lastZoomIn = zoomInToken
        context.coordinator.lastZoomOut = zoomOutToken
        return view
    }

    func updateNSView(_ nsView: MirrorView, context: Context) {
        nsView.client = client
        nsView.rotation = rotation
        nsView.fillMode = fit
        nsView.onZoomChanged = onZoomChanged

        // 还原（以前 resetToken 传进来根本没被用过，界面上「还原画面」是死的）
        //
        // 注意：这几个动作都要挪到下一个 runloop 再做。
        // updateNSView 是在 SwiftUI 的更新过程中调用的，这时候直接改
        // SwiftUI 的 @State 会被系统丢掉（画面放大了，但百分比标签不更新）。
        if context.coordinator.lastReset != resetToken {
            context.coordinator.lastReset = resetToken
            DispatchQueue.main.async { nsView.resetZoom(animated: true) }
        }
        if context.coordinator.lastZoomIn != zoomInToken {
            context.coordinator.lastZoomIn = zoomInToken
            DispatchQueue.main.async { nsView.zoomIn() }
        }
        if context.coordinator.lastZoomOut != zoomOutToken {
            context.coordinator.lastZoomOut = zoomOutToken
            DispatchQueue.main.async { nsView.zoomOut() }
        }

        nsView.needsDisplay = true
    }
}
