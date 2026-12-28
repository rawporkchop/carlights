import SwiftUI

/// Top-down car (front to the right). Doors swing open, locks sit beside each
/// door, and the car floats on a glow of the current LED colour.
struct CarView: View {
    let status: CarStatus?
    let glow: Color?

    var body: some View {
        GeometryReader { geo in
            let bw = min(geo.size.width - 64, 320)
            let bh = bw * 0.42
            let body = CGRect(x: (geo.size.width - bw) / 2, y: geo.size.height * 0.42 - bh / 2, width: bw, height: bh)
            ZStack {
                if let glow {
                    Ellipse()
                        .fill(glow.opacity(0.85))
                        .frame(width: body.width * 1.05, height: body.height * 1.5)
                        .position(x: body.midX, y: body.midY)
                        .blur(radius: 28)
                }
                CarBody()
                    .fill(Color.black.opacity(0.55))
                    .frame(width: body.width, height: body.height)
                    .position(x: body.midX, y: body.midY)
                CarBody()
                    .stroke(Color.white.opacity(0.75), lineWidth: 1.5)
                    .frame(width: body.width, height: body.height)
                    .position(x: body.midX, y: body.midY)
                CarDetails()
                    .stroke(Color.white.opacity(0.35), lineWidth: 1)
                    .frame(width: body.width, height: body.height)
                    .position(x: body.midX, y: body.midY)

                // Driver side is the car's left: the top edge when the front faces right.
                door(.driver, in: body, top: true, from: 0.47, to: 0.68)
                door(.rearLeft, in: body, top: true, from: 0.27, to: 0.47)
                door(.passenger, in: body, top: false, from: 0.47, to: 0.68)
                door(.rearRight, in: body, top: false, from: 0.27, to: 0.47)

                badges
                    .position(x: geo.size.width / 2, y: body.maxY + 44)
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.7), value: status)
    }

    private enum DoorSlot: Int { case driver = 0, passenger = 1, rearLeft = 2, rearRight = 3 }

    @ViewBuilder
    private func door(_ slot: DoorSlot, in body: CGRect, top: Bool, from: CGFloat, to: CGFloat) -> some View {
        let open = status?.doorOpen[slot.rawValue] == true
        let unlocked = status?.unlocked[slot.rawValue]
        let length = body.width * (to - from) - 4
        let hingeX = body.minX + body.width * to - 2
        let edgeY = top ? body.minY + 1 : body.maxY - 1
        let angle: Double = open ? (top ? 58 : -58) : 0
        let tint: Color = open ? (glow ?? .orange) : .white

        Capsule()
            .fill(tint.opacity(open ? 1 : 0.8))
            .frame(width: length, height: open ? 5 : 3)
            .shadow(color: open ? tint.opacity(0.8) : .clear, radius: 6)
            .rotationEffect(.degrees(angle), anchor: .trailing)
            .position(x: hingeX - length / 2, y: edgeY)

        if let unlocked {
            Image(systemName: unlocked ? "lock.open.fill" : "lock.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(unlocked ? Color.white.opacity(0.55) : Color.white.opacity(0.9))
                .position(x: hingeX - length / 2, y: top ? body.minY - 16 : body.maxY + 16)
                .opacity(open ? 0 : 1)
        }
    }

    @ViewBuilder
    private var badges: some View {
        if let status {
            HStack(spacing: 8) {
                if let power = status.powerLabel {
                    Label(power, systemImage: "bolt.fill")
                }
                if status.armed {
                    Image(systemName: "shield.lefthalf.filled")
                }
                if !status.canAlive {
                    Image(systemName: "moon.zzz.fill")
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
        }
    }
}

/// Body outline from above: blunt rear (left), rounded nose (right).
private struct CarBody: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let rear = r.height * 0.22, nose = r.height * 0.5
        p.move(to: CGPoint(x: r.minX + rear, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - nose, y: r.minY))
        p.addCurve(to: CGPoint(x: r.maxX, y: r.midY),
                   control1: CGPoint(x: r.maxX - nose * 0.3, y: r.minY),
                   control2: CGPoint(x: r.maxX, y: r.minY + r.height * 0.18))
        p.addCurve(to: CGPoint(x: r.maxX - nose, y: r.maxY),
                   control1: CGPoint(x: r.maxX, y: r.maxY - r.height * 0.18),
                   control2: CGPoint(x: r.maxX - nose * 0.3, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + rear, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - rear), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + rear))
        p.addQuadCurve(to: CGPoint(x: r.minX + rear, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.closeSubpath()
        return p
    }
}

/// Cabin, windscreen, rear window, bonnet and boot lines, mirrors.
private struct CarDetails: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + r.width * x, y: r.minY + r.height * y) }
        // Glasshouse
        p.move(to: pt(0.30, 0.20))
        p.addLine(to: pt(0.64, 0.17))
        p.addQuadCurve(to: pt(0.64, 0.83), control: pt(0.80, 0.50))
        p.addLine(to: pt(0.30, 0.80))
        p.addQuadCurve(to: pt(0.30, 0.20), control: pt(0.20, 0.50))
        // Roof
        p.move(to: pt(0.37, 0.27))
        p.addLine(to: pt(0.60, 0.26))
        p.addQuadCurve(to: pt(0.60, 0.74), control: pt(0.64, 0.50))
        p.addLine(to: pt(0.37, 0.73))
        p.addQuadCurve(to: pt(0.37, 0.27), control: pt(0.34, 0.50))
        // Bonnet creases
        p.move(to: pt(0.76, 0.30)); p.addQuadCurve(to: pt(0.93, 0.36), control: pt(0.86, 0.30))
        p.move(to: pt(0.76, 0.70)); p.addQuadCurve(to: pt(0.93, 0.64), control: pt(0.86, 0.70))
        // Boot lid
        p.move(to: pt(0.10, 0.22)); p.addQuadCurve(to: pt(0.10, 0.78), control: pt(0.06, 0.50))
        // Mirrors
        p.addEllipse(in: CGRect(x: r.minX + r.width * 0.67, y: r.minY - r.height * 0.07,
                                width: r.width * 0.035, height: r.height * 0.08))
        p.addEllipse(in: CGRect(x: r.minX + r.width * 0.67, y: r.maxY - r.height * 0.01,
                                width: r.width * 0.035, height: r.height * 0.08))
        return p
    }
}
