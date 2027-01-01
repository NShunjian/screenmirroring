// 列出当前屏幕上所有窗口的 id / 标题 / 位置（不需要辅助功能权限）
// 用法：swift tools/ListWindows.swift [进程名关键字]

import Foundation
import CoreGraphics

let keyword = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""

guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
    print("无法读取窗口列表")
    exit(1)
}

for info in list {
    let owner = info[kCGWindowOwnerName as String] as? String ?? ""
    let name = info[kCGWindowName as String] as? String ?? ""
    let number = info[kCGWindowNumber as String] as? Int ?? 0
    let layer = info[kCGWindowLayer as String] as? Int ?? 0
    let boundsDict = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let x = boundsDict["X"] as? Double ?? 0
    let y = boundsDict["Y"] as? Double ?? 0
    let w = boundsDict["Width"] as? Double ?? 0
    let h = boundsDict["Height"] as? Double ?? 0

    if keyword.isEmpty || owner.localizedCaseInsensitiveContains(keyword) {
        print("id=\(number) owner=\(owner) title=\(name) layer=\(layer) bounds=(\(Int(x)),\(Int(y)),\(Int(w))×\(Int(h)))")
    }
}
