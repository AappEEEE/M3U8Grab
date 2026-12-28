import SwiftUI
import UIKit

/// 全局环境光让 ultraThinMaterial 真正有内容可折射，而不是落在纯白底上。
/// 纯静态渐变与光斑只绘制一次；高频下载进度不会驱动这层刷新。
struct LiquidGlassBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.06, green: 0.08, blue: 0.16), Color(red: 0.02, green: 0.02, blue: 0.05)]
                    : [Color(red: 0.90, green: 0.95, blue: 1.0), Color(red: 0.98, green: 0.94, blue: 1.0)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Circle()
                .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.24 : 0.18))
                .frame(width: 300, height: 300)
                .blur(radius: 75)
                .offset(x: -130, y: -270)
            Circle()
                .fill(Color.purple.opacity(colorScheme == .dark ? 0.20 : 0.12))
                .frame(width: 280, height: 280)
                .blur(radius: 85)
                .offset(x: 150, y: 220)
        }
        .ignoresSafeArea()
    }
}

extension View {
    func liquidGlassScene() -> some View {
        background(LiquidGlassBackground())
    }

    /// iOS 16 起移除 List 的默认不透明底；iOS 15 保留兼容并仍使用玻璃行背景。
    @ViewBuilder
    func liquidGlassListScene() -> some View {
        if #available(iOS 16.0, *) {
            self
                .scrollContentBackground(.hidden)
                .background(LiquidGlassBackground())
        } else {
            self.background(LiquidGlassBackground())
        }
    }
}
