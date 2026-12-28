import SwiftUI

/// Adapted from LIMIT/DAW's ShimmerSweepOverlay.
///
/// A translucent glass panel with a soft diagonal band of light sweeping
/// across it, laid over placeholder content that isn't ready yet. The panel
/// stays translucent, so the outline underneath still shows through. With
/// Reduce Motion it's a static, softly lit panel instead.
struct ShimmerSweepOverlay: View {
    var cornerRadius: CGFloat = 24

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Where the band is: -1 just off the leading edge, 1 just off the trailing one.
    @State private var sweep: CGFloat = -1
    @State private var loopTask: Task<Void, Never>?

    private static let sweepDuration = 1.4
    /// Rest between sweeps, so it reads as a pulse rather than a strobe.
    private static let pause = Duration.seconds(0.6)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        shape
            .fill(.ultraThinMaterial.opacity(0.55))
            .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            .overlay {
                GeometryReader { geo in
                    if reduceMotion {
                        glow(in: geo.size)
                    } else {
                        band(in: geo.size)
                    }
                }
            }
            .clipShape(shape)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear(perform: startLoop)
            .onDisappear {
                loopTask?.cancel()
                loopTask = nil
            }
    }

    /// Static, softly illuminated placeholder: no motion.
    private func glow(in size: CGSize) -> some View {
        RadialGradient(colors: [Color.white.opacity(0.18), .clear], center: .center, startRadius: 0,
                       endRadius: max(size.width, size.height) * 0.6)
    }

    private func band(in size: CGSize) -> some View {
        let bandWidth = size.width * 0.4
        let bandHeight = (size.width * size.width + size.height * size.height).squareRoot() * 1.4
        let angle = Angle.degrees(20)
        // Half the rotated band's horizontal extent, plus the blur, so it
        // starts and ends fully outside the panel
        let cosine = CGFloat(cos(angle.radians))
        let sine = CGFloat(sin(angle.radians))
        let halfExtent: CGFloat = (bandWidth * cosine + bandHeight * sine) / 2 + 24
        let x: CGFloat = size.width / 2 + sweep * (size.width / 2 + halfExtent)

        return LinearGradient(colors: [.clear, Color.white.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
            .frame(width: bandWidth, height: bandHeight)
            .rotationEffect(angle)
            .blur(radius: 12)
            .position(x: x, y: size.height / 2)
    }

    private func startLoop() {
        guard !reduceMotion, loopTask == nil else { return }
        loopTask = Task { @MainActor in
            while !Task.isCancelled {
                var reset = Transaction()
                reset.disablesAnimations = true
                withTransaction(reset) { sweep = -1 }
                withAnimation(.easeInOut(duration: Self.sweepDuration)) { sweep = 1 }
                try? await Task.sleep(for: .seconds(Self.sweepDuration) + Self.pause)
            }
        }
    }
}

extension EnvironmentValues {
    /// Set on the skeleton while the board's scenes download: cards shimmer.
    @Entry var showsLoadingShimmer = false
}
