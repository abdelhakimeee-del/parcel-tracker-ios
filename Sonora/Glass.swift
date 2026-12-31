import SwiftUI

// Liquid Glass styling for Sonora.
// Native glassEffect on iOS 26+ SDK/runtime, material fallback on iOS 17-25.

struct LiquidGlassModifier<S: Shape>: ViewModifier {
    var shape: S
    var tint: Color? = nil
    var interactive: Bool = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if let tint {
                content.glassEffect(interactive ? .regular.tint(tint).interactive() : .regular.tint(tint), in: shape)
            } else {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.38),
                                    Color.white.opacity(0.10),
                                    Color.clear,
                                    Color.white.opacity(0.14)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        if let tint {
                            shape.fill(tint.opacity(0.22))
                        }
                        // Specular top highlight (refraction-like sheen)
                        shape.fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.45), Color.clear],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                        .blendMode(.overlay)
                    }
                }
                .overlay {
                    shape.stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.75),
                                Color.white.opacity(0.18),
                                Color.white.opacity(0.45)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                }
                .shadow(color: Color.black.opacity(0.16), radius: 18, x: 0, y: 8)
                .shadow(color: Color.white.opacity(0.12), radius: 2, x: 0, y: -1)
        }
    }
}

extension View {
    func liquidGlass(cornerRadius: CGFloat = 20, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(LiquidGlassModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            tint: tint, interactive: interactive))
    }
    func liquidGlassCapsule(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(LiquidGlassModifier(shape: Capsule(), tint: tint, interactive: interactive))
    }
    func liquidGlassCircle(tint: Color? = nil, interactive: Bool = true) -> some View {
        modifier(LiquidGlassModifier(shape: Circle(), tint: tint, interactive: interactive))
    }
    /// Translucent glass sheet background (iOS 17+ material).
    func glassSheet() -> some View {
        presentationBackground(.ultraThinMaterial)
            .presentationCornerRadius(28)
    }
}
