import SwiftUI

/// 磨砂卡片：直接使用系统的材质模糊（ultraThinMaterial），不使用玻璃高光效果。
struct FrostedCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 18

    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
            )
    }
}

extension View {
    func frostedCard(cornerRadius: CGFloat = 18) -> some View {
        modifier(FrostedCardModifier(cornerRadius: cornerRadius))
    }
}
