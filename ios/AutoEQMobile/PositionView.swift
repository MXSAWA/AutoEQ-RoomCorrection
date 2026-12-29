import SwiftUI

struct PositionView: View {
    let point: Int
    let channel: String
    let completed: Int

    private let mint = StudioTheme.accent
    private let navy = Color(red: 0.025, green: 0.055, blue: 0.115)
    private let card = Color(red: 0.055, green: 0.105, blue: 0.205)

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let lx = w * 0.20, mx = w * 0.5, rx = w * 0.80
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(LinearGradient(colors: [card, navy], startPoint: .top, endPoint: .bottom))
                    .overlay {
                        RadialGradient(colors: [mint.opacity(0.11), .clear],
                                       center: UnitPoint(x: 0.5, y: 0.72),
                                       startRadius: 4, endRadius: 120)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(
                                LinearGradient(colors: [mint.opacity(0.32), .white.opacity(0.08)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                lineWidth: 0.9
                            )
                    }
                guide(CGPoint(x: lx, y: 98), CGPoint(x: rx, y: 98), active: false)
                guide(CGPoint(x: lx, y: 40), CGPoint(x: mx, y: 98), active: channel == "左声道")
                guide(CGPoint(x: rx, y: 40), CGPoint(x: mx, y: 98), active: channel == "右声道")
                speaker("左声道", active: channel == "左声道").position(x: lx, y: 24)
                speaker("右声道", active: channel == "右声道").position(x: rx, y: 24)
                spot(1, "左侧位").position(x: lx, y: 108)
                spot(0, "主听音位").position(x: mx, y: 108)
                spot(2, "右侧位").position(x: rx, y: 108)
            }
        }
        .frame(maxWidth: .infinity).frame(height: 152)
    }

    private func guide(_ a: CGPoint, _ b: CGPoint, active: Bool) -> some View {
        Path { p in p.move(to: a); p.addLine(to: b) }
            .stroke(active ? mint.opacity(0.85) : Color.white.opacity(0.18),
                    style: StrokeStyle(lineWidth: active ? 1.6 : 1.0, lineCap: .round, dash: [4, 4]))
    }

    private func speaker(_ title: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "hifispeaker.fill").font(.system(size: 12, weight: .semibold))
            Text(title).font(.system(size: 11, weight: active ? .semibold : .medium))
        }
        .foregroundStyle(active ? mint : Color.white.opacity(0.60))
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(active ? mint.opacity(0.18) : Color.white.opacity(0.06), in: Capsule())
        .overlay { Capsule().stroke(active ? mint.opacity(0.8) : Color.white.opacity(0.14), lineWidth: 0.8) }
        .shadow(color: active ? mint.opacity(0.35) : .clear, radius: 6)
    }

    private func spot(_ id: Int, _ title: String) -> some View {
        let active = point == id, done = id < completed
        return VStack(spacing: 5) {
            ZStack(alignment: .topTrailing) {
                Circle().fill(navy).frame(width: 36, height: 36)
                    .overlay { Circle().fill(active ? mint.opacity(0.22) : (done ? mint.opacity(0.12) : Color.white.opacity(0.05))) }
                    .overlay { Circle().stroke(active ? mint : (done ? mint.opacity(0.6) : Color.white.opacity(0.22)), lineWidth: active ? 1.6 : 0.9) }
                    .overlay {
                        Image(systemName: active ? "iphone" : (done ? "checkmark.circle.fill" : "circle.fill"))
                            .font(.system(size: active || done ? 16 : 6, weight: .semibold))
                            .foregroundStyle(active || done ? mint : Color.white.opacity(0.35))
                    }
                    .shadow(color: active ? mint.opacity(0.45) : .clear, radius: 8)
                if active && done {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(mint)
                        .background(navy, in: Circle())
                        .offset(x: 3, y: -3)
                }
            }
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? mint : (done ? Color.white.opacity(0.88) : Color.white.opacity(0.50)))
        }
    }
}
