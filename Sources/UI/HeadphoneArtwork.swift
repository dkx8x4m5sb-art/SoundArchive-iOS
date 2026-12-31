import SwiftUI

/// 原生矢量绘制。外壳、泡棉、触控面、拾音网和高光均随视图缩放。
struct HeadphoneArtwork: View {
    let model: String
    var colorCode: UInt8? = nil
    var battery: MDRBatteryState? = nil

    var body: some View {
        Group {
            if model == SonyModel.xm5 {
                HStack(spacing: 14) {
                    bud(left: true, level: battery?.connectedLeft)
                    bud(left: false, level: battery?.connectedRight)
                }
                .frame(maxWidth: 325)
            } else {
                Image(systemName: SonyModel.isEarbud(model) ? "earbuds" : "headphones")
                    .resizable()
                    .scaledToFit()
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .padding(16)
            }
        }
        .accessibilityHidden(true)
    }

    private func bud(left: Bool, level: Int?) -> some View {
        XM5Unit(left: left, silver: colorCode == 3)
            .aspectRatio(1.22, contentMode: .fit)
            .opacity(battery?.hasEarbudReport == true && level == nil && (left ? battery?.leftOnline : battery?.rightOnline) != true ? 0.32 : 1)
    }
}

private struct XM5Unit: View {
    let left: Bool
    let silver: Bool

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 132, size.height / 108)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: left ? -scale : scale, y: scale)
            context.translateBy(x: -66, y: -54)
            draw(&context)
        }
        .shadow(color: .black.opacity(0.16), radius: 7, y: 9)
    }

    private func draw(_ c: inout GraphicsContext) {
        let dark = Color(red: 0.035, green: 0.044, blue: 0.055)
        let low = silver ? Color(red: 0.50, green: 0.47, blue: 0.43) : dark
        let mid = silver ? Color(red: 0.77, green: 0.75, blue: 0.71) : Color(white: 0.17)
        let high = silver ? Color(red: 0.99, green: 0.98, blue: 0.96) : Color(red: 0.37, green: 0.39, blue: 0.41)
        let metal = Color(red: 0.92, green: 0.73, blue: 0.51)
        let bronze = Color(red: 0.44, green: 0.26, blue: 0.16)

        func gradient(_ colors: [Color], _ start: CGPoint, _ end: CGPoint) -> GraphicsContext.Shading {
            .linearGradient(Gradient(colors: colors), startPoint: start, endPoint: end)
        }
        let foam = Path { p in
            p.move(to: CGPoint(x: 50, y: 35))
            p.addCurve(to: CGPoint(x: 18, y: 37), control1: CGPoint(x: 39, y: 34), control2: CGPoint(x: 26, y: 34))
            p.addCurve(to: CGPoint(x: 11, y: 75), control1: CGPoint(x: 3, y: 41), control2: CGPoint(x: 1, y: 65))
            p.addCurve(to: CGPoint(x: 45, y: 84), control1: CGPoint(x: 17, y: 81), control2: CGPoint(x: 37, y: 85))
            p.closeSubpath()
        }
        c.fill(foam, with: gradient([high, mid, low, low], CGPoint(x: 24, y: 34), CGPoint(x: 17, y: 84)))
        c.fill(Path(ellipseIn: CGRect(x: 32, y: 35, width: 26, height: 49)),
               with: gradient([mid, low], CGPoint(x: 31, y: 50), CGPoint(x: 45, y: 60)))
        c.fill(Path(ellipseIn: CGRect(x: 35, y: 40, width: 23, height: 39)), with: .color(dark.opacity(0.9)))

        let shell = Path { p in
            p.move(to: CGPoint(x: 44, y: 46))
            p.addCurve(to: CGPoint(x: 82, y: 9), control1: CGPoint(x: 48, y: 22), control2: CGPoint(x: 62, y: 9))
            p.addCurve(to: CGPoint(x: 125, y: 50), control1: CGPoint(x: 107, y: 8), control2: CGPoint(x: 125, y: 25))
            p.addCurve(to: CGPoint(x: 78, y: 96), control1: CGPoint(x: 126, y: 73), control2: CGPoint(x: 98, y: 96))
            p.addCurve(to: CGPoint(x: 40, y: 68), control1: CGPoint(x: 53, y: 96), control2: CGPoint(x: 39, y: 86))
            p.addCurve(to: CGPoint(x: 44, y: 46), control1: CGPoint(x: 40, y: 59), control2: CGPoint(x: 42, y: 55))
        }
        c.fill(shell, with: gradient([high, mid, low, dark, mid], CGPoint(x: 51, y: 13), CGPoint(x: 96, y: 102)))
        c.stroke(shell, with: .color(low.opacity(0.42)), lineWidth: 0.65)
        c.drawLayer { layer in
            layer.clip(to: shell)
            var highlight = layer
            highlight.translateBy(x: 60, y: 27)
            highlight.rotate(by: .degrees(35))
            highlight.fill(Path(ellipseIn: CGRect(x: -20, y: -47, width: 39, height: 96)),
                           with: gradient([.white.opacity(0.60), .white.opacity(0.02), .white.opacity(0.19)],
                                          CGPoint(x: -15, y: -6), CGPoint(x: 12, y: 16)))
            layer.stroke(shell, with: gradient([.white.opacity(0.7), .clear, .white.opacity(0.2)],
                                             CGPoint(x: 47, y: 9), CGPoint(x: 60, y: 93)), lineWidth: 2)
        }
        let panel = Path { p in
            p.move(to: CGPoint(x: 61, y: 54))
            p.addCurve(to: CGPoint(x: 91, y: 18), control1: CGPoint(x: 62, y: 32), control2: CGPoint(x: 73, y: 19))
            p.addCurve(to: CGPoint(x: 124, y: 51), control1: CGPoint(x: 111, y: 17), control2: CGPoint(x: 124, y: 32))
            p.addCurve(to: CGPoint(x: 78, y: 94), control1: CGPoint(x: 124, y: 70), control2: CGPoint(x: 98, y: 94))
            p.addCurve(to: CGPoint(x: 59, y: 80), control1: CGPoint(x: 64, y: 95), control2: CGPoint(x: 58, y: 89))
            p.closeSubpath()
        }
        c.fill(panel, with: .radialGradient(Gradient(colors: [high, mid, low]), center: CGPoint(x: 86, y: 31),
                                            startRadius: 1, endRadius: 97))
        c.stroke(panel, with: gradient([.white.opacity(0.22), .black.opacity(0.36)],
                                      CGPoint(x: 91, y: 18), CGPoint(x: 98, y: 90)), lineWidth: 0.7)

        var mesh = c
        mesh.translateBy(x: 73, y: 82)
        mesh.rotate(by: .degrees(12))
        mesh.scaleBy(x: 1, y: 0.84)
        let grille = Path(ellipseIn: CGRect(x: -9, y: -9, width: 18, height: 18))
        mesh.fill(grille, with: gradient([metal, bronze, metal], CGPoint(x: -5, y: -8), CGPoint(x: 7, y: 9)))
        mesh.stroke(grille, with: .color(dark.opacity(0.63)), lineWidth: 0.9)
        var holes = Path()
        for row in -5...5 {
            for col in -5...5 {
                let x = CGFloat(col) * 1.45 + (row.isMultiple(of: 2) ? 0 : 0.72)
                let y = CGFloat(row) * 1.36
                if x * x + y * y < 57 { holes.addEllipse(in: CGRect(x: x - 0.44, y: y - 0.44, width: 0.88, height: 0.88)) }
            }
        }
        mesh.fill(holes, with: .color(dark.opacity(0.78)))
        var word = c
        word.translateBy(x: 62, y: 26)
        word.rotate(by: .degrees(-46))
        if left { word.scaleBy(x: -1, y: 1) }
        word.draw(Text("SONY").font(.system(size: 7.4, weight: .bold, design: .serif))
            .tracking(0.55).foregroundStyle(silver ? bronze : metal), at: .zero)
    }
}
