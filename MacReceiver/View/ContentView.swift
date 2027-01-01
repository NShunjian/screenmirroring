import SwiftUI
import AppKit

struct ContentView: View {
    /// 全局单例：避免视图重建时另起一个监听器去抢同一个端口
    @ObservedObject private var server = StreamServer.shared
    /// 画面旋转：-1 表示「自动」（用手机端上报的方向），其余为手动角度
    @State private var rotation = -1
    @State private var fps = 15
    @State private var maxWidth = 720
    @State private var quality = 0.6
    @State private var showQR = false
    @State private var snapshotHint: String?
    /// 右侧面板是否展开（折叠后画布占满整个窗口宽度）
    ///
    /// 调试时可用 `SCREENMIRROR_DEBUG_COLLAPSED=1` 启动成默认折叠，方便截图。
    @State private var showSidebar = ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_COLLAPSED"] == nil
    /// 专注模式：隐藏顶栏 / 侧栏 / 底栏，只留画面
    @State private var focusMode = false
    /// 是否处于 macOS 原生全屏
    @State private var isNativeFullscreen = false
    /// 当前缩放百分比（画布回调）
    @State private var zoomPercent = 100
    /// 变化时触发画布「还原」
    @State private var resetToken = 0
    /// 变化时触发画布「放大一级」
    @State private var zoomInToken = 0
    /// 变化时触发画布「缩小一级」
    @State private var zoomOutToken = 0
    /// 窗口是否跟随画面比例自动调整大小
    @State private var autoFitWindow = true
    /// 画面在画布里的摆放方式：适应（看全）/ 填满（铺到画布边缘）
    ///
    /// 进全屏、专注模式时自动切到「填满」，画面才能上下顶到屏幕边缘；
    /// 退出时恢复「适应」。用户也可以在侧栏里手动改。
    @State private var canvasFit: CanvasFit = {
        // 调试用：SCREENMIRROR_DEBUG_FIT=fill 启动时直接用「填满」
        switch ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_FIT"] {
        case "fill": return .fill
        default: return .fit
        }
    }()

    /// 顶栏 / 底栏占的高度（算窗口大小时要用）
    private let headerHeight: CGFloat = 52
    private let footerHeight: CGFloat = 34
    private let sidebarWidth: CGFloat = 289

    private var client: MirrorClient? { server.displayClient }

    /// 实际生效的旋转角度：手动优先，否则用手机端上报的方向
    ///
    /// 用 `server.displayRotation` 而不是 `client.rotation`：后者只是客户端对象里的
    /// 字段，变化时不会触发 SwiftUI 刷新，画布就不会跟着转。
    private var effectiveRotation: Int {
        if rotation >= 0 { return rotation }
        return server.displayRotation
    }

    var body: some View {
        VStack(spacing: 0) {
            if !focusMode {
                header
                Divider()
            }
            if let error = server.lastError, !focusMode {
                errorBanner(error)
                Divider()
            }
            HStack(spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    MirrorCanvas(
                        client: client,
                        rotation: effectiveRotation,
                        fit: canvasFit,
                        resetToken: resetToken,
                        zoomInToken: zoomInToken,
                        zoomOutToken: zoomOutToken,
                        onZoomChanged: { zoom in
                            zoomPercent = Int((zoom * 100).rounded())
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // 专注模式里没有顶栏了，用一个浮层按钮退出
                    if focusMode {
                        HStack(spacing: 8) {
                            Button {
                                toggleFocusMode()
                            } label: {
                                Image(systemName: "rectangle.on.rectangle")
                                    .font(.system(size: 13, weight: .medium))
                            }
                            .buttonStyle(.borderless)
                            .help("退出专注模式（Esc）")
                            Button {
                                toggleNativeFullscreen()
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 13, weight: .medium))
                            }
                            .buttonStyle(.borderless)
                            .help("全屏")
                        }
                        .padding(10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(12)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    // 画布右下角的缩放控件
                    //
                    // 以前缩放只能靠滚轮/捏合，界面上一点提示都没有，
                    // 顶栏那两个斜箭头按钮（专注模式、全屏）反倒很像「放大/缩小」，
                    // 很容易点错。这里放一组明确的 放大/百分比/缩小 按钮。
                    zoomControls
                }
                if showSidebar && !focusMode {
                    Divider()
                    sidePanel
                        .frame(width: 288)
                        .background(.regularMaterial)
                }
            }
            if !focusMode {
                Divider()
                footer
            }
        }
        .frame(minWidth: 480, minHeight: 420)
        .background {
            // 整窗铺一层柔和壁纸：断开时、投屏时都是同一张背景，不会出现纯黑
            WallpaperBackground()
        }
        .onAppear {
            server.start()
            captureDebugSnapshotIfNeeded()
            applyDebugWindowSize()
            applyDebugFullscreen()
            installKeyMonitor()
            // 调试用：SCREENMIRROR_DEBUG_ZOOM=3 启动后直接放大三级，
            // 用来验证「放大按钮 → 画布」整条链路
            if let raw = ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_ZOOM"],
               let times = Int(raw), times > 0 {
                // 延后一点再触发，确保画布已经创建好（指令是计数器，早了会被当成已执行）
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    zoomInToken += times
                }
            }
            if ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_SHEET"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { showQR = true }
            }
        }
        .onDisappear {
            removeKeyMonitor()
        }
        .onChange(of: fps) { _, _ in pushQuality() }
        .onChange(of: maxWidth) { _, _ in pushQuality() }
        .onChange(of: quality) { _, _ in pushQuality() }
        .onChange(of: videoAspectKey) { _, _ in applyWindowFit() }
        .onChange(of: showSidebar) { _, _ in applyWindowFit() }
        .onChange(of: focusMode) { _, _ in applyWindowFit() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isNativeFullscreen = true
            // 全屏时画面上下顶到屏幕边缘，不再留两条空壁纸
            withAnimation(.easeInOut(duration: 0.18)) { canvasFit = .fill }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isNativeFullscreen = false
            withAnimation(.easeInOut(duration: 0.18)) { canvasFit = .fit }
        }
        .sheet(isPresented: $showQR) {
            QRCodeSheet(text: connectionURL, caption: "扫描后会自动打开「投屏」并连接本机")
        }
    }

    // MARK: - 错误提示

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("重新启动服务") {
                server.restart()
            }
            .controlSize(.small)
            Button {
                server.clearError()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("忽略")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "iphone.and.arrow.forward")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 1) {
                Text("投屏接收器")
                    .font(.system(size: 15, weight: .semibold))
                Text(statusSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            sidebarToggle

            focusModeToggle

            fullscreenToggle

            resetButton

            statusPill
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// 画布右下角的缩放控件：放大 / 百分比（点一下还原）/ 缩小
    ///
    /// 缩放以前只能靠滚轮或捏合，界面上没有任何提示；
    /// 顶栏那两个斜箭头按钮（专注模式 / 全屏）长得像「放大 / 缩小」，很容易点错。
    /// 这里给一组看得见、点得准的按钮，常驻在画面右下角。
    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button {
                zoomOutToken += 1
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("缩小（快捷键 -）")

            Button {
                resetZoom()
            } label: {
                Text("\(zoomPercent)%")
                    .font(.system(size: 11, design: .monospaced))
                    .frame(minWidth: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("还原到 100%（快捷键 0）")

            Button {
                zoomInToken += 1
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("放大（快捷键 +）")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .padding(14)
    }

    /// 还原画面（缩放回 100%、回到正中）
    private func resetZoom() {
        resetToken += 1
        zoomPercent = 100
    }

    /// 键盘快捷键监听（放大 / 缩小 / 还原）
    ///
    /// `NSEvent.addLocalMonitorForEvents` 在 Swift 里返回的是 `Any?`。
    @State private var keyMonitor: Any?

    /// 装上快捷键：+ 放大、- 缩小、0 还原
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleKey(event)
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    /// 处理快捷键
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        // 正在输入框里打字时不抢快捷键
        if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView {
            return event
        }
        // 带 Cmd / Option / Control 的组合键不接管
        let flags = event.modifierFlags
        guard !flags.contains(.command), !flags.contains(.option), !flags.contains(.control) else {
            return event
        }
        switch event.characters {
        case "+", "=":
            zoomInToken += 1
            return nil
        case "-", "_":
            zoomOutToken += 1
            return nil
        case "0":
            resetZoom()
            return nil
        default:
            return event
        }
    }

    /// 还原：缩放回 100%、画面回正中
    private var resetButton: some View {
        Button {
            resetZoom()
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help("还原画面（缩放 100%、回到正中）")
    }

    /// 专注模式：只留画面
    private var focusModeToggle: some View {
        Button {
            toggleFocusMode()
        } label: {
            Image(systemName: focusMode ? "pip.exit" : "pip.enter")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(focusMode ? "退出专注模式" : "专注模式（隐藏界面元素）")
    }

    /// macOS 原生全屏
    private var fullscreenToggle: some View {
        Button {
            toggleNativeFullscreen()
        } label: {
            Image(systemName: isNativeFullscreen ? "arrow.down.forward.and.arrow.up.backward" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(isNativeFullscreen ? "退出全屏" : "全屏")
    }

    /// 右侧面板折叠按钮
    private var sidebarToggle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                showSidebar.toggle()
            }
        } label: {
            Image(systemName: showSidebar ? "sidebar.trailing" : "sidebar.leading")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(showSidebar ? "隐藏右侧面板" : "显示右侧面板")
    }

    /// 顶栏副标题：把「没接上 / 接上了但还没画面」区分开
    private var statusSubtitle: String {
        guard let client else { return "等待 iPhone 接入" }
        let suffix = client.hasFreshFrame ? resolutionText : "等待画面…"
        return "\(client.deviceName) · \(suffix)"
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusText)
                .font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(.quaternary))
    }

    /// 状态文案：区分「没接上」「接上了但还没画面」「正在投屏」
    private var statusText: String {
        guard let client else { return "未连接" }
        return client.hasFreshFrame ? "投屏中" : "等待画面"
    }

    private var statusColor: Color {
        guard let client else { return .orange }
        return client.hasFreshFrame ? .green : .orange
    }

    // MARK: - 侧栏

    private var sidePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                deviceSection
                qualitySection
                audioSection
                displaySection
                connectionSection
            }
            .padding(16)
        }
    }

    private var deviceSection: some View {
        section("设备") {
            if server.clients.isEmpty {
                Text("尚未连接。在 iPhone 上打开「投屏」App，它会自动发现本机。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(server.clients) { c in
                    Button {
                        server.selectedID = c.id
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: c.id == server.selectedID ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(c.id == server.selectedID ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(c.deviceName).font(.system(size: 12, weight: .medium))
                                HStack(spacing: 4) {
                                    Text("\(resolutionText(for: c)) · \(fpsText(for: c))fps")
                                    Text("· \(c.codec.uppercased())")
                                    if !c.peerAddress.isEmpty {
                                        Text("· \(c.peerAddress)")
                                    }
                                }
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                Text("已解码 \(c.frameCount) 帧")
                                    .font(.system(size: 10))
                                    .foregroundStyle(c.frameCount > 0 ? Color.secondary : Color.orange)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var qualitySection: some View {
        section("画质") {
            VStack(alignment: .leading, spacing: 10) {
                labeledSlider(title: "帧率", value: Double(fps), range: 5...30, format: { "\(Int($0)) fps" }) { newValue in
                    fps = Int(newValue.rounded())
                }
                labeledSlider(title: "清晰度", value: Double(maxWidth), range: 360...1280, format: { "\(Int($0)) px" }) { newValue in
                    maxWidth = Int((newValue / 20).rounded() * 20)
                }
                labeledSlider(title: "压缩", value: quality, range: 0.3...0.95, format: { String(format: "%.2f", $0) }) { newValue in
                    quality = (newValue / 0.05).rounded() * 0.05
                }
                Text("调整后会自动同步到手机端。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 声音：手机端 App 声音同步到本机
    ///
    /// 分成「电脑」「手机」两组：每个开关只管一组里的那个喇叭，
    /// 避免「播放手机声音」和「静音手机」看着像一对说同一件事的开关。
    private var audioSection: some View {
        section("声音") {
            VStack(alignment: .leading, spacing: 10) {
                // MARK: 电脑这边（手机传来的声音在这里播）
                subLabel("电脑", icon: "desktopcomputer")

                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { !server.audioMuted },
                        set: { server.audioMuted = !$0 }
                    )) {
                        Text("播放手机传来的声音").font(.system(size: 11))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    Spacer()
                }

                labeledSlider(
                    title: "音量",
                    value: server.audioVolume,
                    range: 0...1,
                    format: { "\(Int($0 * 100))%" }
                ) { newValue in
                    server.audioVolume = newValue
                }
                .disabled(server.audioMuted)

                Text(audioStatusText)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider().overlay(Color.white.opacity(0.08))

                // MARK: 手机那边（手机自己的喇叭）
                subLabel("手机", icon: "iphone")

                HStack(spacing: 8) {
                    Toggle(isOn: Binding(
                        get: { server.phoneMuted },
                        set: { server.requestPhoneMute($0) }
                    )) {
                        Text("静音手机").font(.system(size: 11))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    Spacer()
                }

                Text(phoneAudioStatusText)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("「播放手机传来的声音」管的是这台电脑的喇叭；「静音手机」管的是手机自己的喇叭。iPhone 端「投屏」App 里也有这两个开关和「电脑音量」，两边是同一份状态，哪边点都行。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 手机端实际声音状态（由手机自己上报，不是这边的意图）
    ///
    /// 只说「手机现在是什么状态」：已静音 / 响铃中。
    /// 以前还有「静音还没生效」「正在恢复音量」两种说法，
    /// 它们跟着状态一闪一闪（用户反馈），现在一律去掉。
    private var phoneAudioStatusText: String {
        let connected = !server.probeClients.isEmpty || client != nil
        if !connected { return "手机：未连接" }
        if server.phoneMutedActual { return "手机：已静音" }
        return "手机：响铃中（音量 \(Int(server.phoneVolumeActual * 100))%）"
    }

    /// 声音状态文案（说的是「收到多少音频」，不是开关本身）
    private var audioStatusText: String {
        guard let client else { return "尚未连接，连接后自动同步手机上的 App 声音。" }
        let player = client.audioPlayer
        guard player.receivedChunks > 0 else {
            return "还没收到音频：手机需要正在播放声音；系统广播里请允许「投屏广播」采集 App 声音"
        }
        let kb = Double(player.receivedBytes) / 1024
        return "已收到 \(player.receivedChunks) 段 · \(String(format: "%.0f", kb)) KB · \(player.formatDescription)"
    }

    // MARK: - 画面

    private var displaySection: some View {
        section("画面") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("旋转", selection: $rotation) {
                    Text("自动").tag(-1)
                    Text("0°").tag(0)
                    Text("90°").tag(90)
                    Text("180°").tag(180)
                    Text("270°").tag(270)
                }
                .pickerStyle(.segmented)
                .onChange(of: rotation) { _, _ in }

                Picker("画面填充", selection: $canvasFit) {
                    ForEach(CanvasFit.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(canvasFit == .fill
                     ? "填满：画面铺满整个画布，上下不留空；超出画布的部分会裁掉，可以拖动查看。"
                     : "适应：整幅画面完整显示，多余的地方留边。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("窗口跟随画面", isOn: $autoFitWindow)
                    .font(.system(size: 11))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .onChange(of: autoFitWindow) { _, on in
                        if on { applyWindowFit() }
                    }
                Text(autoFitWindow
                     ? "窗口会跟着画面比例自动调整，画面铺满不留黑边。"
                     : "窗口尺寸保持不变，画面在窗口里等比铺满。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button {
                        resetZoom()
                    } label: {
                        Label("还原画面", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 12))
                    }
                    Spacer()
                }

                Button {
                    saveSnapshot()
                } label: {
                    Label("保存当前画面", systemImage: "camera")
                        .font(.system(size: 12))
                }
                .disabled(client?.image == nil)
            }
        }
    }

    private var connectionSection: some View {
        section("连接") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(connectionURL)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        copyAddress()
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("复制连接地址")
                }

                HStack {
                    Button {
                        showQR = true
                    } label: {
                        Label("显示二维码", systemImage: "qrcode")
                            .font(.system(size: 12))
                    }
                    Spacer()
                    Button {
                        server.sendStop()
                    } label: {
                        Label("停止投屏", systemImage: "stop.circle")
                            .font(.system(size: 12))
                    }
                    .disabled(client == nil)
                }
            }
        }
    }

    // MARK: - 底部状态栏

    private var footer: some View {
        HStack(spacing: 16) {
            Label(server.isRunning ? "服务运行中" : "服务已停止", systemImage: server.isRunning ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
                .foregroundStyle(server.isRunning ? Color.green : Color.secondary)
            Divider().frame(height: 12)
            metric("延迟", client?.latencyMs.map { String(format: "%.0f ms", $0) } ?? "—")
            metric("帧率", client.map { "\(fpsText(for: $0)) fps" } ?? "—")
            metric("码率", client.map { String(format: "%.1f MB/s", $0.byteRate / 1024 / 1024) } ?? "—")
            metric("分辨率", client.map { resolutionText(for: $0) } ?? "—")

            Spacer()

            Text("iPhone 与本机需处于同一 Wi-Fi")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Text(value).fontWeight(.medium)
        }
    }

    // MARK: - 组件

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    /// 区块里的小标题（标清楚下面的控件管的是哪个设备）
    private func subLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    private func labeledSlider(title: String, value: Double, range: ClosedRange<Double>, format: @escaping (Double) -> String, onChange: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.system(size: 11))
                Spacer()
                Text(format(value))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { value }, set: onChange), in: range)
                .controlSize(.small)
        }
    }

    // MARK: - 窗口自适应

    /// 当前画面（旋转后）的尺寸
    private var rotatedVideoSize: CGSize {
        let size = rawVideoSize
        guard size.width > 0, size.height > 0 else { return .zero }
        let turned = ((effectiveRotation % 360) + 360) % 360
        return (turned == 90 || turned == 270)
            ? CGSize(width: size.height, height: size.width)
            : size
    }

    /// 手机端送来的画面尺寸（优先用上报的统计值，没有就用参数集里的）
    private var rawVideoSize: CGSize {
        guard let c = client else { return .zero }
        let width = c.stats.width > 0 ? c.stats.width : Int(c.videoSize.width)
        let height = c.stats.height > 0 ? c.stats.height : Int(c.videoSize.height)
        guard width > 0, height > 0 else { return .zero }
        return CGSize(width: width, height: height)
    }

    /// 画面比例变化时用来触发窗口跟随
    private var videoAspectKey: String {
        let size = rotatedVideoSize
        guard size.width > 0, size.height > 0 else { return "" }
        return "\(Int(size.width))x\(Int(size.height))"
    }

    /// 把窗口调整成刚好容下画面的比例
    ///
    /// 这样画面能铺满画布区，不会在上下（或左右）留出黑边。
    /// 尺寸会限制在屏幕可用范围内，窗口也不会跑出屏幕。
    private func applyWindowFit() {
        guard autoFitWindow else { return }
        // 原生全屏时窗口就是整个屏幕，再去改尺寸会把用户踢出全屏
        guard !isNativeFullscreen else { return }
        let size = rotatedVideoSize
        guard size.width > 0, size.height > 0 else { return }
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.contentView != nil }) else { return }

        let chrome = focusMode ? 0 : (headerHeight + footerHeight + 2)
        let sidebar = (showSidebar && !focusMode) ? sidebarWidth : 0
        let screen = window.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }

        let maxContentHeight = visible.height - chrome - 40
        let maxContentWidth = visible.width - sidebar - 40
        guard maxContentHeight > 120, maxContentWidth > 120 else { return }

        let scale = min(maxContentHeight / size.height, maxContentWidth / size.width)
        let target = NSSize(
            width: sidebar + size.width * scale,
            height: chrome + size.height * scale
        )

        window.setContentSize(target)
        // 别让窗口跑出屏幕：能放下就保持原位，放不下就贴边
        var frame = window.frame
        if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
        if frame.minX < visible.minX { frame.origin.x = visible.minX }
        if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
        if frame.minY < visible.minY { frame.origin.y = visible.minY }
        window.setFrame(frame, display: true)
    }

    /// 专注模式开关
    private func toggleFocusMode() {
        withAnimation(.easeInOut(duration: 0.18)) {
            focusMode.toggle()
            // 专注模式只留画面，同样让画面铺满
            canvasFit = focusMode ? .fill : .fit
        }
    }

    /// macOS 原生全屏
    private func toggleNativeFullscreen() {
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.contentView != nil }) else { return }
        window.toggleFullScreen(nil)
    }

    // MARK: - 数据

    private var resolutionText: String {
        guard let c = client else { return "" }
        let text = resolutionText(for: c)
        return text.isEmpty ? "已连接" : text
    }

    /// 分辨率：优先用手机端上报的，H.264 模式下退回参数集里的尺寸
    private func resolutionText(for c: MirrorClient) -> String {
        let width = c.stats.width > 0 ? c.stats.width : Int(c.videoSize.width)
        let height = c.stats.height > 0 ? c.stats.height : Int(c.videoSize.height)
        guard width > 0, height > 0 else { return "" }
        return "\(width)×\(height)"
    }

    /// 帧率：优先用手机端上报的，没有就用本机实测值
    private func fpsText(for c: MirrorClient) -> String {
        let fps = c.stats.fps > 0 ? c.stats.fps : c.localFps
        return String(format: "%.0f", fps)
    }

    private var connectionURL: String {
        let host = NetworkInfo.primaryAddress ?? NetworkInfo.hostName
        return "screenmirror://\(host):\(Wire.port)"
    }

    private func pushQuality() {
        server.sendQuality(fps: fps, maxWidth: maxWidth, quality: quality)
    }

    private func copyAddress() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(connectionURL, forType: .string)
    }

    /// 调试用：设置环境变量 SCREENMIRROR_DEBUG_SNAPSHOT=/path/to.png 后，
    /// 启动几秒后自动把界面渲染成 PNG（便于无屏幕录制权限时验证界面）；
    /// 再配合 SCREENMIRROR_DEBUG_SHEET=1 可自动弹出二维码弹窗并一并截图。
    /// SCREENMIRROR_DEBUG_SNAPSHOT_DELAY 可指定延后多少秒截图（默认 4 秒）。
    private func captureDebugSnapshotIfNeeded() {
        guard let path = ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_SNAPSHOT"] else { return }
        let delay = ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_SNAPSHOT_DELAY"].flatMap { Double($0) } ?? 4
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // 主窗口面积最大，其余（弹窗）另存
            let windows = NSApp.windows
                .filter { $0.contentView != nil }
                .sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }
            for (index, window) in windows.enumerated() {
                guard let view = window.contentView else { continue }
                view.layoutSubtreeIfNeeded()
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                // 先铺一层窗口底色，避免透明区域在 PNG 里变成黑色
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor.windowBackgroundColor.setFill()
                view.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
                view.cacheDisplay(in: view.bounds, to: rep)
                guard let data = rep.representation(using: .png, properties: [:]) else { continue }
                let out = index == 0 ? path : path.replacingOccurrences(of: ".png", with: "-\(index).png")
                try? data.write(to: URL(fileURLWithPath: out))
            }
        }
    }

    /// 调试用：设置窗口内容尺寸
    ///
    /// `SCREENMIRROR_DEBUG_WINDOW_SIZE=1600x1000` 启动时把窗口撑到指定大小，
    /// 用来复现「窗口比画面大、上下留白」的情况（没有鼠标合成工具时无法手动拉窗口）。
    /// 指定了尺寸就不再让窗口跟着画面比例自动缩放，否则刚设完就被改回去了。
    private func applyDebugWindowSize() {
        guard let raw = ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_WINDOW_SIZE"] else { return }
        let parts = raw.split(separator: "x")
        guard parts.count == 2,
              let width = Double(parts[0]), let height = Double(parts[1]),
              width > 200, height > 200 else { return }
        autoFitWindow = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.contentView != nil }) else { return }
            window.setContentSize(NSSize(width: width, height: height))
            window.center()
        }
    }

    /// 调试用：启动后自动进入原生全屏
    ///
    /// `SCREENMIRROR_DEBUG_FULLSCREEN=1` —— 用来验证「全屏时画面上下铺满」，
    /// 因为这个环境没有鼠标合成工具，点不到顶栏的全屏按钮。
    private func applyDebugFullscreen() {
        guard ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_FULLSCREEN"] != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            NSApp.activate(ignoringOtherApps: true)
            guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.contentView != nil }) else { return }
            window.toggleFullScreen(nil)
        }
    }

    private func saveSnapshot() {
        server.saveSnapshot()
    }
}
