import SuperetteEngine
import SwiftUI

/// Photos-style curves: one for all channels (RGB) and one per channel. Click on the curve to
/// add a point, drag points, double-click a point to remove it (the two ends stay).
struct CurveEditor: View {
    let curves: [String: [[Double]]]
    let set: ([String: [[Double]]]) -> Void
    @State private var channel = "rgb"
    @State private var dragging: Int?

    static let channels: [(key: String, title: String, color: Color)] = [
        ("rgb", "RGB", .primary), ("r", "Red", .red), ("g", "Green", .green), ("b", "Blue", .blue),
    ]

    var points: [[Double]] { (curves[channel] ?? ToneCurve.identity).sorted { $0[0] < $1[0] } }
    var color: Color { Self.channels.first { $0.key == channel }?.color ?? .primary }

    func store(_ p: [[Double]]) {
        var c = curves
        c[channel] = ToneCurve.isIdentity(p) && p.count == 2 ? nil : p.map { $0.map { ($0 * 1000).rounded() / 1000 } }
        set(c)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Channel", selection: $channel) {
                ForEach(Self.channels, id: \.key) { ch in
                    Text(ch.title + (curves[ch.key] == nil ? "" : " •")).tag(ch.key)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            GeometryReader { geo in
                let size = CGSize(width: geo.size.width - 12, height: geo.size.height - 12)  // room for the end points
                let pos = { (p: [Double]) in CGPoint(x: p[0] * size.width, y: (1 - p[1]) * size.height) }
                ZStack {
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06))
                    // quarter grid and the straight line
                    Path { path in
                        for i in 1 ..< 4 {
                            let f = CGFloat(i) / 4
                            path.move(to: CGPoint(x: f * size.width, y: 0)); path.addLine(to: CGPoint(x: f * size.width, y: size.height))
                            path.move(to: CGPoint(x: 0, y: f * size.height)); path.addLine(to: CGPoint(x: size.width, y: f * size.height))
                        }
                    }
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: size.height)); path.addLine(to: CGPoint(x: size.width, y: 0))
                    }
                    .stroke(Color.primary.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    // the other channels' curves, faint
                    ForEach(Self.channels.filter { $0.key != channel && curves[$0.key] != nil }, id: \.key) { ch in
                        curvePath(curves[ch.key]!, size).stroke(ch.color.opacity(0.35), lineWidth: 1)
                    }
                    curvePath(points, size).stroke(color, lineWidth: 1.5)
                    ForEach(points.indices, id: \.self) { i in
                        Circle().fill(Color.panel).overlay(Circle().stroke(color, lineWidth: 1.5))
                            .frame(width: 10, height: 10)
                            .position(pos(points[i]))
                            .onTapGesture(count: 2) {
                                var p = points
                                guard i > 0, i < p.count - 1 else { return }
                                p.remove(at: i)
                                store(p)
                            }
                    }
                }
                .frame(width: size.width, height: size.height)
                .padding(6)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        var p = points
                        let x = min(max((g.location.x - 6) / size.width, 0), 1)
                        let y = min(max(1 - (g.location.y - 6) / size.height, 0), 1)
                        if dragging == nil {
                            // a point near the press, else a new one on the curve there
                            let start = CGPoint(x: g.startLocation.x - 6, y: g.startLocation.y - 6)
                            if let near = p.indices.min(by: { hypot(pos(p[$0]).x - start.x, pos(p[$0]).y - start.y) < hypot(pos(p[$1]).x - start.x, pos(p[$1]).y - start.y) }),
                               hypot(pos(p[near]).x - start.x, pos(p[near]).y - start.y) < 12 {
                                dragging = near
                            } else {
                                let sx = min(max(start.x / size.width, 0), 1)
                                let i = p.firstIndex { $0[0] > sx } ?? p.count
                                guard i > 0, i < p.count else { return }
                                p.insert([sx, ToneCurve.apply(p, sx)], at: i)
                                dragging = i
                            }
                        }
                        guard let i = dragging, p.indices.contains(i) else { return }
                        // a point stays between its neighbours
                        let lo = i > 0 ? p[i - 1][0] + 0.01 : 0
                        let hi = i < p.count - 1 ? p[i + 1][0] - 0.01 : 1
                        p[i] = [min(max(x, lo), hi), y]
                        store(p)
                    }
                    .onEnded { _ in dragging = nil })
            }
            .aspectRatio(1, contentMode: .fit)
            HStack {
                Text("Click the curve to add a point; double-click a point to remove it.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if curves[channel] != nil {
                    Button("Reset") { store(ToneCurve.identity) }.buttonStyle(.link).font(.caption)
                }
            }
        }
    }

    func curvePath(_ pts: [[Double]], _ size: CGSize) -> Path {
        Path { path in
            for i in 0 ... 64 {
                let x = Double(i) / 64
                let y = min(max(ToneCurve.apply(pts, x), 0), 1)
                let pt = CGPoint(x: x * size.width, y: (1 - y) * size.height)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
        }
    }
}
