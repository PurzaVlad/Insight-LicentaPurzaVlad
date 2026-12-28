import SwiftUI

// Liquid Glass belongs to the layer that floats above content: bars, buttons, floating panels.
// Lists, cards and documents stay solid. Before iOS 26 everything keeps its previous look.

extension View {
    /// The main action on a screen.
    @ViewBuilder
    func primaryActionStyle() -> some View {
        if #available(iOS 26.0, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    func secondaryActionStyle() -> some View {
        if #available(iOS 26.0, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
    }

    /// A panel floating above content. `fallback` is what older systems show behind it.
    @ViewBuilder
    func floatingPanel(
        cornerRadius: CGFloat,
        interactive: Bool = false,
        fallback: some ShapeStyle = .regularMaterial
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            background(fallback, in: shape)
        }
    }

    /// A round control floating above content. A tint marks it as switched on.
    @ViewBuilder
    func floatingCircle(tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.tint(tint).interactive(), in: Circle())
        } else {
            background(tint ?? Color(.secondarySystemGroupedBackground), in: Circle())
        }
    }

    /// Controls that stay at the bottom while content scrolls under them, blurred so both stay readable.
    @ViewBuilder
    func bottomBar(@ViewBuilder content: () -> some View) -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: .bottom)
                .safeAreaBar(edge: .bottom, content: content)
        } else {
            safeAreaInset(edge: .bottom) {
                content().background {
                    LinearGradient(
                        stops: [
                            .init(color: Color(.systemGroupedBackground).opacity(0), location: 0),
                            .init(color: Color(.systemGroupedBackground).opacity(0.95), location: 0.25)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea()
                }
            }
        }
    }

    /// iOS 26 gives bars and partial sheets their own glass, which a custom background would replace.
    @ViewBuilder
    func legacySheetMaterial() -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            presentationBackground(.regularMaterial)
        }
    }

    @ViewBuilder
    func legacyTransparentTabBar() -> some View {
        if #available(iOS 26.0, *) {
            tabBarMinimizeBehavior(.onScrollDown)
        } else {
            toolbarBackground(.hidden, for: .tabBar)
        }
    }

    @ViewBuilder
    func legacyPreviewBars() -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            toolbarBackground(.hidden, for: .navigationBar)
                .toolbarBackground(.visible, for: .bottomBar)
        }
    }
}

/// Lets neighbouring glass shapes render together, as glass can't sample other glass.
struct GlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}
