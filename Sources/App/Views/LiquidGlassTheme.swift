import SwiftUI
import UIKit

/// 全局环境光让 ultraThinMaterial 真正有内容可折射，而不是落在纯白底上。
/// 纯静态渐变与光斑只绘制一次；高频下载进度不会驱动这层刷新。
struct LiquidGlassBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            // 纯连续渐变打底：不用大半径 Circle.blur（其离屏阴影矩形边界会在滚屏时露出方块接缝）。
            LinearGradient(
                stops: [
                    .init(color: Color(red: 0.82, green: 0.90, blue: 1.00).opacity(colorScheme == .dark ? 0.26 : 1), location: 0.0),
                    .init(color: Color(red: 0.91, green: 0.93, blue: 0.99).opacity(colorScheme == .dark ? 0.16 : 1), location: 0.42),
                    .init(color: Color(red: 0.96, green: 0.91, blue: 0.98).opacity(colorScheme == .dark ? 0.12 : 1), location: 1.0)
                ],
                startPoint: UnitPoint(x: 0.15, y: 0.0),
                endPoint: UnitPoint(x: 0.85, y: 1.0)
            )
            RadialGradient(
                gradient: Gradient(colors: [Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.14), Color.accentColor.opacity(0)]),
                center: UnitPoint(x: 0.08, y: 0.12),
                startRadius: 10,
                endRadius: 420
            )
            RadialGradient(
                gradient: Gradient(colors: [Color.purple.opacity(colorScheme == .dark ? 0.12 : 0.09), Color.purple.opacity(0)]),
                center: UnitPoint(x: 0.92, y: 0.88),
                startRadius: 10,
                endRadius: 460
            )
        }
        .background(Color(uiColor: .systemBackground))
        .ignoresSafeArea()
    }
}

extension View {
    func liquidGlassScene() -> some View {
        background(LiquidGlassBackground())
    }

    /// 只让 List/Form 背景透明以露出外层唯一的 liquidGlassScene，绝不在 List 内部再画一层渐变（避免色块错位接缝）。
    @ViewBuilder
    func liquidGlassListScene() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self.background(Color.clear)
        }
    }
}
