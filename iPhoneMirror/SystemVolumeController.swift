import AVFAudio
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

// ============================================================================
//  投屏时让 iPhone 静音
//
//  用户的诉求是「投屏到电脑端时由电脑端发声，手机不要再响」。
//  声音从手机传到电脑这条链路已经做好了（App 音 → 原始 PCM → 电脑播放），
//  但手机自己仍然会照常外放——那是系统行为，扩展和 App 都拦不住。
//
//  唯一可行的办法是把手机的**系统媒体音量**压到 0。
//  系统没有公开 API 直接改音量，业界通行的做法是：
//  把一个 `MPVolumeView` 放进界面，改它内部那个 `UISlider` 的值，
//  等价于用户自己把音量条拖到 0。
//
//  两个坑：
//  1. MPVolumeView 必须在界面里完成布局，否则它内部还没有滑块，改不动。
//  2. App 切到后台后 MPVolumeView 就不再响应系统的音量控制，
//     所以「静音」必须在 App 还在前台时做（点「开始投屏」的那一刻正好在前台），
//     「恢复音量」则要等 App 回到前台。
// ============================================================================

/// 系统媒体音量控制器
final class SystemVolumeController {

    /// 当前是否是我们自己把音量压到 0 的
    private(set) var mutedByUs = false
    /// 静音状态变化时的回调（给界面用）
    var onMuteChanged: ((Bool) -> Void)?
    /// 系统音量真的变了时的回调（用户按音量键也会触发）
    var onSystemVolumeChanged: ((Float) -> Void)?

    /// 静音之前记下的音量，恢复时用
    private var savedVolume: Float?
    /// 界面上的音量视图（用它内部的滑块改音量）
    private weak var volumeView: MPVolumeView?
    /// 观察系统音量的变化
    private var volumeObservation: NSKeyValueObservation?
    /// 音频会话是不是已经激活成功（激活后 outputVolume 才是可信的读数）
    private var sessionReady = false
    /// 上一次读到过的可信音量（读数失灵时兜底）
    private var lastKnownVolume: Float?
    /// 音频会话激活失败只提醒一次，免得日志刷屏
    private var sessionWarningLogged = false
    /// 上一次想设成多少
    private var lastAttemptTarget: Float?
    /// 上一次有没有找到滑块
    private var lastSliderFound = false
    /// 上一次失败的原因
    private var lastError: String?
    /// 我们自己最后一次设的目标音量
    private var ownChangeTarget: Float?
    /// 自己那次改动什么时候算过期（过期后同样的音量就算「用户自己动的」）
    private var ownChangeDeadline: Date?

    // MARK: - 挂载

    /// 把 MPVolumeView 交给控制器（SwiftUI 那边创建时调用）
    func attach(_ view: MPVolumeView) {
        volumeView = view
    }

    // MARK: - 静音 / 恢复

    /// 把系统音量压到 0
    ///
    /// `immediately` = true 表示**同步**改完，不排到下一个 runloop。
    /// 投屏开始前必须这样：系统广播面板一弹出来，App 就变成「非活跃」，
    /// `MPVolumeView` 的音量滑块会失效，排队等下一轮再改就来不及了
    /// （表现就是手机照样响，而开关显示已经打开）。
    func mute(immediately: Bool = false) {
        if !mutedByUs {
            let current = actualVolume
            // 原本就是静音的话没必要记，恢复了也只是静音
            savedVolume = current > 0.001 ? current : nil
            setMuted(true)
            NSLog("[投屏] 手机已静音（原来是 %.0f%%），声音改由电脑播放", current * 100)
        }
        if immediately {
            applyNow(0)
        } else {
            apply(0)
        }
    }

    /// 恢复到静音之前的音量
    ///
    /// **可以反复调用**：上一次没恢复成功时（比如 App 在后台、系统不采纳音量改动），
    /// 下一次调用会接着试，恢复成功才算完。
    ///
    /// 以前这里是「一次性的」：第一行 `guard mutedByUs` 过了之后就把标记清掉，
    /// 于是「恢复音量」按钮第二次点就什么也不干——
    /// 而按钮存在的意义恰恰就是「刚才没恢复成，再试一次」。
    func unmute(immediately: Bool = false) {
        // 恢复目标：我们自己静音的 → 用静音前记下的音量；
        // 手机是被别的方式静音的（用户按了静音键、系统自己静音的）→
        //   用最近一次读到的非零音量
        let target: Float
        if mutedByUs, let saved = savedVolume, saved > 0.001 {
            target = saved
        } else if let known = lastKnownVolume, known > 0.001 {
            target = known
        } else {
            // 没有任何可恢复的音量：手机本来就是静音的
            setMuted(false)
            NSLog("[投屏] 手机已解除静音（没有可恢复的音量，用音量键恢复）")
            return
        }
        if immediately {
            applyNow(target)
        } else {
            apply(target)
        }
        NSLog("[投屏] 正在把手机音量恢复到 %.0f%%", target * 100)
    }

    /// 静音状态下也要能直接设音量（比如用户拖了音量条）
    func setVolume(_ value: Float) {
        let target = Float(max(0, min(1, value)))
        if mutedByUs, target > 0.001 {
            // 用户手动把音量拉起来了 → 不再是我们静音的状态
            savedVolume = nil
            setMuted(false)
        }
        apply(target)
    }

    /// 记住用户自己设的音量
    ///
    /// 用户在手机上用音量键调过之后，下次「恢复音量」就按他调过的那个值来，
    /// 而不是我们静音前记下的旧值。
    func rememberUserVolume(_ value: Float) {
        guard value > 0.001 else { return }
        savedVolume = value
    }

    /// 真实的系统输出音量（0~1）
    ///
    /// `AVAudioSession.outputVolume` 才是系统真正的输出音量，
    /// 但它只有音频会话处于活动状态时才是活的值，所以先激活一次。
    ///
    /// ⚠️ 0 是**合法值**（真的静音了），不能拿旧值顶替——
    /// 否则静音成功了反而会被报告成「没生效」。
    var actualVolume: Float {
        ensureAudioSession()
        var volume = AVAudioSession.sharedInstance().outputVolume
        if volume == 0, sessionReady {
            // 读数是 0 有两种可能：真的静音了，或者会话被系统停掉了（读数会变死值）。
            // 重新激活一次再读，拿到活的值。
            reactivateAudioSession()
            volume = AVAudioSession.sharedInstance().outputVolume
        }
        if sessionReady {
            // 会话是活的，读数可信：0 就是真的静音了
            if volume > 0 { lastKnownVolume = volume }
            return volume
        }
        // 读数不可信，退回滑块 / 上一次读到的值
        if let slider = systemSlider { return slider.value }
        // 从没读到过可信读数时按「不是静音」处理：
        // 宁可多报一次「还没生效」，也不能把没静音说成已静音
        return lastKnownVolume ?? 1
    }

    /// 现在的系统音量（0~1），同 `actualVolume`
    var currentVolume: Float { actualVolume }

    /// 激活音频会话，让 `outputVolume` 变成活的读数
    ///
    /// `.ambient` 类别不会打断其它 App 的声音，只是让读数可用。
    private func ensureAudioSession() {
        guard !sessionReady else { return }
        reactivateAudioSession()
    }

    /// 重新激活音频会话
    ///
    /// 会话被系统停掉后，`outputVolume` 会变成一个死值（一直是 0），
    /// 这时候要重新激活才读得到真值。
    private func reactivateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.ambient, mode: .default, options: [])
            try session.setActive(true, options: [])
            sessionReady = true
        } catch {
            if !sessionWarningLogged {
                sessionWarningLogged = true
                NSLog("[投屏] 音频会话激活失败（%@），音量读数可能不准", error.localizedDescription)
            }
        }
    }

    /// 开始观察系统音量的变化（用户按音量键也会触发）
    func startObservingSystemVolume() {
        volumeObservation = AVAudioSession.sharedInstance()
            .observe(\.outputVolume, options: [.new]) { [weak self] _, change in
                guard let value = change.newValue else { return }
                DispatchQueue.main.async {
                    self?.onSystemVolumeChanged?(value)
                }
            }
    }

    /// 这个音量变化是我们自己造成的吗
    ///
    /// 用来分辨「用户按了音量键」和「我们自己的改动被系统通知回来了」：
    /// 后者不该改掉「静音意图」这个共享状态，
    /// 否则用户明明把开关关掉了，界面却又被弹回「开」（用户看到的「开关失效」）。
    func isOwnChange(_ value: Float) -> Bool {
        guard let target = ownChangeTarget,
              let deadline = ownChangeDeadline,
              Date() < deadline else { return false }
        return abs(value - target) < 0.02
    }

    /// 排查用的状态快照（会跟着状态回报发给电脑端）
    ///
    /// 真机在后台时到底卡在哪一步，光看手机自己的日志不方便，
    /// 所以把关键状态一起报过去，电脑端的日志里就能直接看到。
    var diagnostics: String {
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "前台"
        case .inactive: state = "非活跃"
        case .background: state = "后台"
        @unknown default: state = "未知"
        }
        let target = lastAttemptTarget.map { "目标\(Int($0 * 100))%" } ?? "无目标"
        let slider = lastSliderFound ? "有滑块" : "无滑块"
        let ours = mutedByUs ? "我们静音=是" : "我们静音=否"
        let restore = savedVolume.map { "可恢复\(Int($0 * 100))%" } ?? "无可恢复音量"
        let error = lastError ?? "无"
        return "App=\(state) · \(target) · \(slider) · 系统音量\(Int(currentVolume * 100))% · \(ours) · \(restore) · \(error)"
    }

    private func setMuted(_ value: Bool) {
        guard mutedByUs != value else { return }
        mutedByUs = value
        onMuteChanged?(value)
    }

    // MARK: - 内部

    /// MPVolumeView 内部那个真正的音量滑块
    ///
    /// 前台时滑块是 MPVolumeView 的直接子视图，后台时可能被套进了
    /// UIScrollView 里，所以要递归找一遍。
    private var systemSlider: UISlider? {
        guard let view = volumeView else { return nil }
        return firstSlider(in: view)
    }

    /// 递归找出第一个 UISlider
    private func firstSlider(in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let slider = subview as? UISlider { return slider }
            if let found = firstSlider(in: subview) { return found }
        }
        return nil
    }

    /// 真正去改系统音量
    ///
    /// UIKit 的滑块必须在主线程上操作，所以统一排到主队列。
    /// （App 在后台时主队列也会跑，只是滑块已经被系统拆掉了。）
    private func apply(_ value: Float) {
        let target = Float(max(0, min(1, value)))
        DispatchQueue.main.async { [weak self] in
            self?.setVolumeOnMainThread(target, retriesLeft: 3)
        }
    }

    /// 立刻改系统音量（**同步**执行，不排下一个 runloop）
    ///
    /// 必须在 App 还「活跃」的时候用：系统广播面板一弹出来，
    /// App 就变成「非活跃」，`MPVolumeView` 的滑块随之失效，
    /// 这时候再排队去改就改不动了。
    private func applyNow(_ value: Float) {
        let target = Float(max(0, min(1, value)))
        if Thread.isMainThread {
            setVolumeOnMainThread(target, retriesLeft: 3)
        } else {
            DispatchQueue.main.sync { setVolumeOnMainThread(target, retriesLeft: 3) }
        }
    }

    /// 在主线程上改系统音量（暂时找不到滑块就稍后重试）
    ///
    /// 找不到滑块就说明 `MPVolumeView` 内部没有生成音量条
    /// （模拟器上一直没有，真机后台时也可能没有）。
    /// 这时改不动系统音量，只能等 App 回到前台再试。
    /// 到底卡在哪一步，会通过 `diagnostics` 报给电脑端。
    private func setVolumeOnMainThread(_ target: Float, retriesLeft: Int) {
        lastAttemptTarget = target
        // 记下「这是我们自己改的」，系统把变化通知回来时好区分
        ownChangeTarget = target
        ownChangeDeadline = Date().addingTimeInterval(2)
        guard let view = volumeView else {
            lastSliderFound = false
            lastError = "还没挂上 MPVolumeView"
            NSLog("[投屏] 音量：还没挂上 MPVolumeView，改不了")
            return
        }
        // MPVolumeView 必须先完成布局，内部才会生成滑块
        view.layoutIfNeeded()
        guard let slider = systemSlider else {
            lastSliderFound = false
            if retriesLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.setVolumeOnMainThread(target, retriesLeft: retriesLeft - 1)
                }
            } else {
                lastError = "找不到滑块（\(describe(view))）"
                NSLog("[投屏] 音量：MPVolumeView 没有滑块（%@），系统音量改不了（回到前台会自动重试）", describe(view))
            }
            return
        }
        lastSliderFound = true
        lastError = nil
        slider.setValue(target, animated: false)
        // 只改 value 不发动作，系统是不知道的
        slider.sendActions(for: .valueChanged)
        slider.sendActions(for: .touchUpInside)
        NSLog("[投屏] 系统音量 → %.0f%%", target * 100)
        // 过一会儿看系统到底跟上了没有
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let actual = self.actualVolume
            if abs(actual - target) > 0.02 {
                self.lastError = "目标 \(Int(target * 100))% 实际 \(Int(actual * 100))%"
                NSLog("[投屏] 系统音量没跟上：目标 %.0f%%，实际 %.0f%%", target * 100, actual * 100)
            } else {
                self.lastError = nil
                NSLog("[投屏] 系统音量已生效：%.0f%%", actual * 100)
                if target > 0.001 {
                    // 音量真的回来了：不再处于「我们静音的状态」
                    // （只有真的恢复成功才清，之前清早了会导致没法重试）
                    self.savedVolume = nil
                    self.setMuted(false)
                }
            }
        }
    }

    /// 描述一个视图的层级（排查「找不到滑块」时用）
    private func describe(_ view: UIView, depth: Int = 0) -> String {
        var text = ""
        for subview in view.subviews {
            text += String(repeating: "→", count: depth) + "\(type(of: subview)) "
            text += describe(subview, depth: depth + 1)
        }
        return text
    }
}

// MARK: - SwiftUI 包装
/// 把 MPVolumeView 放进界面（只用来改音量，界面上看不到）
struct SystemVolumeView: UIViewRepresentable {
    let controller: SystemVolumeController

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsRouteButton = false
        view.showsVolumeSlider = true
        controller.attach(view)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        controller.attach(uiView)
    }
}
