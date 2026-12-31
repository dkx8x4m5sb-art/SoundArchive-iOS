import SwiftUI

extension View {
    /// 内容用系统分组底色，导航和交互控件沿用系统材质。
    func frostedCard(cornerRadius: CGFloat = 18) -> some View {
        background(Color(uiColor: .secondarySystemGroupedBackground),
                   in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
