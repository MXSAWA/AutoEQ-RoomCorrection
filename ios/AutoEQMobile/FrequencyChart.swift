import SwiftUI

struct FrequencyChart: View {
    let curve: FrequencyCurve
    @State private var scrubHz: Double?
    private let bg = Color(red: 0.05, green: 0.09, blue: 0.16), mint = Color(red: 0.24, green: 0.90, blue: 0.72), cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
    private var activeSeries: [(name: String, vals: [Double], color: Color, dashed: Bool)] {
        [(name: "实测", vals: curve.raw, color: mint, dashed: false), (name: "目标", vals: curve.target, color: Color.yellow, dashed: true),
         (name: "预估", vals: curve.eq, color: Color(red: 0.32, green: 0.66, blue: 1), dashed: false), (name: "复测", vals: curve.verified, color: Color.orange, dashed: false)]
            .filter { s in (0..<min(curve.hz.count, s.vals.count)).contains { curve.hz[$0] > 0 && curve.hz[$0].isFinite && s.vals[$0].isFinite } }
    }
    private func dbBounds(_ list: [(name: String, vals: [Double], color: Color, dashed: Bool)]) -> (lo: Double, hi: Double) {
        let vs = list.flatMap { s in (0..<min(curve.hz.count, s.vals.count)).compactMap { curve.hz[$0] > 0 && curve.hz[$0].isFinite && s.vals[$0].isFinite ? s.vals[$0] : nil } }
        guard let lo = vs.min(), let hi = vs.max() else { return (-15, 15) }
        return (floor((lo - 3) / 5) * 5, ceil((hi + 3) / 5) * 5)
    }
    private func sample(_ vals: [Double], at f: Double) -> Double? {
        let n = min(curve.hz.count, vals.count), lf = log10(f)
        var best = -1, dist = Double.infinity
        for i in 0..<n where curve.hz[i] > 0 && curve.hz[i].isFinite && vals[i].isFinite {
            let h = curve.hz[i], v = vals[i]
            if i + 1 < n, curve.hz[i + 1] > h, curve.hz[i + 1].isFinite, vals[i + 1].isFinite, f >= h, f <= curve.hz[i + 1] {
                return v + (vals[i + 1] - v) * (lf - log10(h)) / (log10(curve.hz[i + 1]) - log10(h))
            }
            let d = abs(log10(h) - lf); if d < dist { dist = d; best = i }
        }
        return best >= 0 ? vals[best] : nil
    }
    var body: some View {
        let active = activeSeries, range = dbBounds(active), dim = Color.white.opacity(0.55)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let ticks: [(Double, String)] = [(20, "20"), (50, ""), (100, "100"), (200, ""), (500, ""), (1000, "1k"), (2000, ""), (5000, ""), (10000, "10k"), (20000, "20k")]
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("频响曲线").font(.caption.weight(.semibold)).foregroundStyle(Color.white.opacity(0.88))
                Spacer(minLength: 4)
                Text(scrubHz.map { $0 >= 1000 ? String(format: $0 >= 10000 ? "%.1f kHz" : "%.2f kHz", $0 / 1000) : String(format: "%.0f Hz", $0) } ?? "滑动查看频点")
                    .font(.caption.monospacedDigit().weight(.medium)).foregroundStyle(scrubHz == nil ? dim : mint).lineLimit(1).minimumScaleFactor(0.8)
            }
            if !active.isEmpty {
                LazyVGrid(columns: cols, alignment: .leading, spacing: 3) {
                    ForEach(Array(active.indices), id: \.self) { i in
                        let s = active[i], val = scrubHz.flatMap { sample(s.vals, at: $0) }
                        HStack(spacing: 4) {
                            HStack(spacing: 2) { Capsule().fill(s.color).frame(width: s.dashed ? 4 : 10, height: 2); if s.dashed { Capsule().fill(s.color).frame(width: 4, height: 2) } }
                            Text(s.name).foregroundStyle(Color.white.opacity(0.75)); Spacer(minLength: 2)
                            Text(val.map { String(format: "%.1f dB", $0) } ?? "--").monospacedDigit().foregroundStyle(Color.white.opacity(0.92))
                        }.font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
                    }
                }
            }
            GeometryReader { geo in
                let r = CGRect(x: 30, y: 6, width: max(1, geo.size.width - 38), height: max(1, geo.size.height - 21))
                Canvas { ctx, _ in
                    let xOf: (Double) -> CGFloat = { r.minX + r.width * CGFloat(log10($0 / 20) / 3) }
                    let yOf: (Double) -> CGFloat = { r.maxY - r.height * CGFloat(($0 - range.lo) / (range.hi - range.lo)) }
                    let seg: (CGPoint, CGPoint) -> Path = { a, b in Path { p in p.move(to: a); p.addLine(to: b) } }
                    for (f, lbl) in ticks {
                        let x = xOf(f)
                        ctx.stroke(seg(.init(x: x, y: r.minY), .init(x: x, y: r.maxY)), with: .color(.white.opacity(lbl.isEmpty ? 0.05 : 0.12)), lineWidth: 0.6)
                        if !lbl.isEmpty { ctx.draw(Text(lbl).font(.system(size: 9).monospacedDigit()).foregroundColor(dim), at: .init(x: x, y: r.maxY + 8), anchor: f == 20 ? .leading : (f == 20000 ? .trailing : .center)) }
                    }
                    for i in 0...4 {
                        let v = range.lo + (range.hi - range.lo) * Double(i) / 4, y = yOf(v)
                        ctx.stroke(seg(.init(x: r.minX, y: y), .init(x: r.maxX, y: y)), with: .color(.white.opacity(0.1)), lineWidth: 0.6)
                        ctx.draw(Text("\(Int(v.rounded()))").font(.system(size: 9).monospacedDigit()).foregroundColor(dim), at: .init(x: r.minX - 4, y: y), anchor: .trailing)
                    }
                    if active.isEmpty { ctx.draw(Text("暂无频响数据").font(.caption).foregroundColor(dim), at: .init(x: r.midX, y: r.midY)); return }
                    ctx.drawLayer { layer in
                        layer.clip(to: Path(r))
                        for s in active {
                            let path = Path { p in
                                var open = false
                                for i in 0..<min(curve.hz.count, s.vals.count) {
                                    let h = curve.hz[i], v = s.vals[i]
                                    guard h > 0, h.isFinite, v.isFinite else { open = false; continue }
                                    let pt = CGPoint(x: xOf(h), y: yOf(v)); if open { p.addLine(to: pt) } else { p.move(to: pt); open = true }
                                }
                            }
                            layer.stroke(path, with: .color(s.color), style: StrokeStyle(lineWidth: s.dashed ? 1.5 : 1.8, lineCap: .round, lineJoin: .round, dash: s.dashed ? [5, 4] : []))
                        }
                    }
                    if let f = scrubHz {
                        let cx = xOf(f)
                        ctx.stroke(seg(.init(x: cx, y: r.minY), .init(x: cx, y: r.maxY)), with: .color(mint.opacity(0.8)), lineWidth: 1)
                        for (s, v) in active.compactMap({ s in sample(s.vals, at: f).map { (s, $0) } }) {
                            let dot = Path(ellipseIn: CGRect(x: cx - 3, y: min(max(yOf(v), r.minY), r.maxY) - 3, width: 6, height: 6))
                            ctx.fill(dot, with: .color(s.color)); ctx.stroke(dot, with: .color(bg), lineWidth: 1.2)
                        }
                    }
                }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { g in
                    if !active.isEmpty { scrubHz = 20 * pow(1000, Double(min(max((g.location.x - r.minX) / r.width, 0), 1))) }
                })
            }
        }.padding(10).frame(height: 240).background(bg, in: shape).overlay(shape.stroke(mint.opacity(0.22), lineWidth: 1))
    }
}
