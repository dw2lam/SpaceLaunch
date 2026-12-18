import AppKit
import SwiftUI

/// One keyboard key, drawn like a physical keycap. Pressed keys sink and turn coral.
struct Keycap: View {
    let label: String
    var pressed = false
    var size: CGFloat = 1   // 1 = onboarding size; the HUD uses smaller caps

    private var isWide: Bool { label.count > 2 }

    var body: some View {
        let h = 54 * size
        Text(label)
            .font(.system(size: (label.count > 1 && !isSymbol ? 15 : 22) * size, weight: .semibold, design: .rounded))
            .foregroundStyle(pressed ? Color.white : Color(white: 0.22))
            .frame(minWidth: isWide ? 104 * size : h, minHeight: h)
            .padding(.horizontal, isWide ? 10 * size : 0)
            .background(
                RoundedRectangle(cornerRadius: 12 * size, style: .continuous)
                    .fill(pressed
                          ? AnyShapeStyle(LinearGradient(colors: [Orb.apricot, Orb.coral], startPoint: .top, endPoint: .bottom))
                          : AnyShapeStyle(LinearGradient(colors: [.white, Color(white: 0.95)], startPoint: .top, endPoint: .bottom)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12 * size, style: .continuous)
                    .strokeBorder(Color.black.opacity(pressed ? 0 : 0.08), lineWidth: 1)
            )
            // The key's "side": a darker band under it that disappears when pressed.
            .background(
                RoundedRectangle(cornerRadius: 12 * size, style: .continuous)
                    .fill(pressed ? Orb.coral.opacity(0.35) : Color(white: 0.78))
                    .offset(y: pressed ? 1 * size : 4 * size)
            )
            .offset(y: pressed ? 3 * size : 0)
            .shadow(color: .black.opacity(pressed ? 0.05 : 0.12), radius: pressed ? 2 : 6, y: pressed ? 1 : 4)
            .animation(.spring(response: 0.18, dampingFraction: 0.6), value: pressed)
    }

    private var isSymbol: Bool { ["⌃", "⌥", "⇧", "⌘", "←", "→", "↑", "↓", "⌦"].contains(label) }
}

/// The shortcut as a row of keycaps joined by "+".
struct KeycapRow: View {
    let labels: [String]
    var pressed: [Bool] = []
    var size: CGFloat = 1
    var plusColor: Color = .secondary

    var body: some View {
        HStack(spacing: 10 * size) {
            ForEach(Array(labels.enumerated()), id: \.offset) { i, l in
                if i > 0 {
                    Text("+").font(.system(size: 18 * size, weight: .medium, design: .rounded)).foregroundStyle(plusColor)
                }
                Keycap(label: l, pressed: i < pressed.count ? pressed[i] : false, size: size)
            }
        }
    }
}
