import SwiftUI

struct PositionView: View {
    let point: Int
    let channel: String
    let completed: Int

    private let mint = Color(red: 0.22, green: 0.90, blue: 0.73), navy = Color(red: 0.05, green: 0.09, blue: 0.17), card = Color(red: 0.09, green: 0.15, blue: 0.27)

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let lx = w * 0.22, mx = w * 0.5, rx = w * 0.78
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [card, navy], startPoint: .top, endPoint: .bottom))
                    .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(mint.opacity(0.22), lineWidth: 1) }
                guide(CGPoint(x: lx, y: 96), CGPoint(x: rx, y: 96), active: false)
                guide(CGPoint(x: lx, y: 38), CGPoint(x: mx, y: 96), active: channel == "左声道")
                guide(CGPoint(x: rx, y: 38), CGPoint(x: mx, y: 96), active: channel == "右声道")
                speaker("左声道", active: channel == "左声道").position(x: lx, y: 24)
                speaker("右声道", active: channel == "右声道").position(x: rx, y: 24)
                spot(1, "左侧位").position(x: lx, y: 105)
                spot(0, "主听音位").position(x: mx, y: 105)
                spot(2, "右侧位").position(x: rx, y: 105)
            }
        }
        .frame(maxWidth: .infinity).frame(height: 145)
    }

    private func guide(_ a: CGPoint, _ b: CGPoint, active: Bool) -> some View {
        Path { p in p.move(to: a); p.addLine(to: b) }
            .stroke(active ? mint.opacity(0.85) : Color.white.opacity(0.2), style: StrokeStyle(lineWidth: active ? 1.6 : 1.1, lineCap: .round, dash: [4, 4]))
    }

    private func speaker(_ title: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "hifispeaker.fill").font(.system(size: 13, weight: .semibold))
            Text(title).font(.system(size: 11, weight: active ? .semibold : .medium))
        }
        .foregroundStyle(active ? mint : Color.white.opacity(0.55))
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(active ? mint.opacity(0.18) : Color.white.opacity(0.06), in: Capsule())
        .overlay { Capsule().stroke(active ? mint.opacity(0.8) : Color.white.opacity(0.14), lineWidth: 1) }
        .shadow(color: active ? mint.opacity(0.35) : .clear, radius: 6)
    }

    private func spot(_ id: Int, _ title: String) -> some View {
        let active = point == id, done = id < completed
        return VStack(spacing: 5) {
            ZStack(alignment: .topTrailing) {
                Circle().fill(navy).frame(width: 34, height: 34)
                    .overlay { Circle().fill(active ? mint.opacity(0.22) : (done ? mint.opacity(0.12) : Color.white.opacity(0.05))) }
                    .overlay { Circle().stroke(active ? mint : (done ? mint.opacity(0.6) : Color.white.opacity(0.24)), lineWidth: active ? 1.6 : 1) }
                    .overlay { Image(systemName: active ? "iphone" : (done ? "checkmark.circle.fill" : "circle.fill")).font(.system(size: active || done ? 16 : 6, weight: .semibold)).foregroundStyle(active || done ? mint : Color.white.opacity(0.35)) }
                    .shadow(color: active ? mint.opacity(0.45) : .clear, radius: 7)
                if active && done {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(mint).background(navy, in: Circle()).offset(x: 3, y: -3)
                }
            }
            Text(title).font(.system(size: 11, weight: active ? .semibold : .regular)).foregroundStyle(active ? mint : (done ? Color.white.opacity(0.85) : Color.white.opacity(0.48)))
        }
    }
}
