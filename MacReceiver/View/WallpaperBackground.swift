import SwiftUI
import AppKit

/// 整窗背景：一张柔和的模糊壁纸
///
/// 资源 `Background` 是一张浅色模糊壁纸，等比铺满整个窗口（aspect fill，
/// 裁掉多出来的部分）。断开状态、正常显示状态共用同一张背景，不会出现纯黑。
/// 资源缺失时退回到暖灰渐变。
///
/// 背景铺在 SwiftUI 根视图上（见 `ContentView`），画布 `MirrorView` 自身
/// 不再重复绘制，这样画布与侧栏之间不会有接缝。
struct WallpaperBackground: View {
    var body: some View {
        GeometryReader { geo in
            if let image = WallpaperBackground.image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.89, green: 0.88, blue: 0.88),
                        Color(red: 0.76, green: 0.76, blue: 0.80)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        .ignoresSafeArea()
    }

    /// 背景图（只加载一次）
    static let image: NSImage? = NSImage(named: "Background")
}
