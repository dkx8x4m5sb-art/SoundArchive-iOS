import SwiftUI
import UIKit

/// 从窗口所属场景读取系统外观，避免后台快照的临时外观进入前台。
struct SceneAppearance: ViewModifier {
    @Environment(\.colorScheme) private var inherited
    @Environment(\.scenePhase) private var phase
    @State private var scheme: ColorScheme?

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, scheme ?? inherited)
            .preferredColorScheme(scheme)
            .background {
                AppearanceReader(active: phase == .active, scheme: $scheme)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            }
    }

    static func resolve(_ style: UIUserInterfaceStyle, active: Bool, previous: ColorScheme?) -> ColorScheme? {
        guard active else { return previous }
        switch style {
        case .dark: return .dark
        case .light: return .light
        default: return previous
        }
    }
}

private struct AppearanceReader: UIViewRepresentable {
    let active: Bool
    @Binding var scheme: ColorScheme?

    func makeUIView(context: Context) -> Observer { Observer() }

    func updateUIView(_ view: Observer, context: Context) {
        view.output = $scheme
        view.active = active
        view.refresh()
    }

    final class Observer: UIView {
        var output: Binding<ColorScheme?>?
        var active = false
        private weak var scene: UIWindowScene?
        private var registration: (any UITraitChangeRegistration)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let registration { scene?.unregisterForTraitChanges(registration) }
            scene = window?.windowScene
            registration = scene?.registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
                [weak self] (_: UIWindowScene, _: UITraitCollection) in
                self?.refresh()
            }
            refresh()
        }

        func refresh() {
            guard active else { return }
            // 等 SwiftUI 更新事务结束后再取值，防止修改正在构建的视图。
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active, let scene = self.scene,
                      scene.activationState == .foregroundActive, let output = self.output else { return }
                let next = SceneAppearance.resolve(scene.traitCollection.userInterfaceStyle,
                                                   active: true, previous: output.wrappedValue)
                if next != output.wrappedValue { output.wrappedValue = next }
            }
        }
    }
}
