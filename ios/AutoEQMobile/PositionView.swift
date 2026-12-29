import SwiftUI

struct PositionView: View {
    enum Mode: Equatable {
        /// 蓝牙音箱单输出：一只居中音箱 + 主听位及左右移动手机测点（各 15–20 cm，可选）
        case singleSpeaker
        /// 电脑联测分声道：左/右声道音箱 + 三个听音测点
        case stereoChannels
    }

    let point: Int
    let channel: String
    let completed: Int
    var mode: Mode = .stereoChannels
    var speakerLabel: String = "蓝牙音箱"
    var speakerActive: Bool = false

    private let accent = StudioTheme.accent
    private let well = StudioTheme.plotWell

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let w = geo.size.width
                let lx = w * 0.18
                let mx = w * 0.50
                let rx = w * 0.82
                let speakerY: CGFloat = 24
                let spotY: CGFloat = 104

                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(well)
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(StudioTheme.divider, lineWidth: 1)
                        }

                    // 测点横向参考线（左右测点与主听位对齐）
                    guide(CGPoint(x: lx, y: spotY - 8), CGPoint(x: rx, y: spotY - 8), active: false)

                    if mode == .singleSpeaker {
                        // 单输出居中音箱到主听位及左右可选测点
                        guide(CGPoint(x: mx, y: speakerY + 14), CGPoint(x: mx, y: spotY - 24), active: speakerActive || point == 0)
                        guide(CGPoint(x: mx, y: speakerY + 14), CGPoint(x: lx, y: spotY - 24), active: point == 1)
                        guide(CGPoint(x: mx, y: speakerY + 14), CGPoint(x: rx, y: spotY - 24), active: point == 2)

                        speaker(speakerLabel, active: speakerActive)
                            .position(x: mx, y: speakerY)

                        distanceTag("15–20 cm")
                            .position(x: (lx + mx) * 0.5, y: spotY - 22)
                        distanceTag("15–20 cm")
                            .position(x: (mx + rx) * 0.5, y: spotY - 22)

                        spot(1, "左侧测点", subtitle: "移手机·可选").position(x: lx, y: spotY + 4)
                        spot(0, "主听位", subtitle: "可单点").position(x: mx, y: spotY + 4)
                        spot(2, "右侧测点", subtitle: "移手机·可选").position(x: rx, y: spotY + 4)
                    } else {
                        // 电脑联测：左右分声道音箱
                        guide(CGPoint(x: lx, y: speakerY + 14), CGPoint(x: mx, y: spotY - 20), active: channel == "左声道")
                        guide(CGPoint(x: rx, y: speakerY + 14), CGPoint(x: mx, y: spotY - 20), active: channel == "右声道")

                        speaker("左声道", active: channel == "左声道").position(x: lx, y: speakerY)
                        speaker("右声道", active: channel == "右声道").position(x: rx, y: speakerY)

                        spot(1, "左侧位", subtitle: nil).position(x: lx, y: spotY)
                        spot(0, "主听位", subtitle: nil).position(x: mx, y: spotY)
                        spot(2, "右侧位", subtitle: nil).position(x: rx, y: spotY)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: mode == .singleSpeaker ? 156 : 146)

            if mode == .singleSpeaker {
                Text("主听位可单点完成；左/右测点为面向音箱将手机左/右各移动 15–20 cm（可选）。")
                    .font(.caption2)
                    .foregroundStyle(StudioTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func guide(_ a: CGPoint, _ b: CGPoint, active: Bool) -> some View {
        Path { p in p.move(to: a); p.addLine(to: b) }
            .stroke(
                active ? accent.opacity(0.85) : StudioTheme.border.opacity(0.65),
                style: StrokeStyle(lineWidth: active ? 1.5 : 1.0, lineCap: .round, dash: [4, 4])
            )
    }

    private func distanceTag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(StudioTheme.muted)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(well.opacity(0.92), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func speaker(_ title: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "hifispeaker.fill")
                .font(.system(size: 11, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .medium))
                .lineLimit(1)
        }
        .foregroundStyle(active ? accent : StudioTheme.muted)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(active ? StudioTheme.activeFill : StudioTheme.button, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(active ? accent.opacity(0.8) : StudioTheme.border, lineWidth: 1)
        }
    }

    private func spot(_ id: Int, _ title: String, subtitle: String?) -> some View {
        let active = point == id
        let done = id < completed
        return VStack(spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Circle()
                    .fill(well)
                    .frame(width: 34, height: 34)
                    .overlay {
                        Circle().fill(active ? StudioTheme.activeFill : (done ? accent.opacity(0.14) : StudioTheme.field))
                    }
                    .overlay {
                        Circle().stroke(
                            active ? accent : (done ? accent.opacity(0.65) : StudioTheme.border),
                            lineWidth: active ? 1.6 : 1.0
                        )
                    }
                    .overlay {
                        Image(systemName: active ? "iphone" : (done ? "checkmark.circle.fill" : "circle.fill"))
                            .font(.system(size: active || done ? 15 : 5, weight: .semibold))
                            .foregroundStyle(active || done ? accent : StudioTheme.muted.opacity(0.6))
                    }
                if active && done {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(accent)
                        .background(well, in: Circle())
                        .offset(x: 3, y: -3)
                }
            }
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? accent : (done ? Color.white.opacity(0.90) : StudioTheme.muted))
                .lineLimit(1)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 9.5, weight: .regular))
                    .foregroundStyle(StudioTheme.muted.opacity(0.85))
                    .lineLimit(1)
            }
        }
    }
}
