import SwiftUI
import BCCore

/// The curves of the lower graph, drawn directly. (As marks of the chart every point is an element of its own: with several thousand points
/// each redraw of the graph – at every move of the pointer, at every change of the selection – took more than half a second.)
/// The chart itself only holds the axes, the marked ranges and the tooltip.
struct ProfileCurves: View {
    struct Curve {
        let values: [Double]
        let lo: Double, hi: Double                   // the value range that fills the height 0 … 1
        let color: Color
    }
    let dist: [Double]                               // metres
    let domain: ClosedRange<Double>                  // km shown from the left to the right edge
    let yTop: Double                                 // value at the upper edge (1, more when the heart rate zone bar lies above the curves)
    let area: Curve?                                 // the first curve is filled
    let curves: [Curve]
    let colored: (curve: Int, track: ColorTrack)?    // one curve in the colors of the track on the map
    let zones: [(Int, Double, Double, Int)]

    var body: some View {
        Canvas { ctx, size in
            let span = max(1e-9, domain.upperBound - domain.lowerBound)
            func x(_ m: Double) -> Double { (m / 1000 - domain.lowerBound) / span * size.width }
            func y(_ v: Double) -> Double { size.height * (1 - v / yTop) }
            // only the points in view, and one more at each side
            guard dist.count >= 2 else { return }
            let first = max(0, (dist.firstIndex { $0 / 1000 >= domain.lowerBound } ?? dist.count - 1) - 1)
            let last = min(dist.count - 1, (dist.lastIndex { $0 / 1000 <= domain.upperBound } ?? 0) + 1)
            guard last > first else { return }

            func points(_ c: Curve) -> [CGPoint] {
                let r = max(1e-9, c.hi - c.lo)
                return (first...last).map { CGPoint(x: x(dist[$0]), y: y((c.values[$0] - c.lo) / r)) }
            }
            if let a = area, a.values.count == dist.count {
                let p = points(a)
                var path = Path()
                path.addLines(p)
                path.addLine(to: CGPoint(x: p[p.count - 1].x, y: size.height))
                path.addLine(to: CGPoint(x: p[0].x, y: size.height))
                path.closeSubpath()
                ctx.fill(path, with: .linearGradient(Gradient(colors: [a.color.opacity(0.4), a.color.opacity(0.04)]),
                                                     startPoint: CGPoint(x: 0, y: p.map(\.y).min() ?? 0), endPoint: CGPoint(x: 0, y: size.height)))
            }
            for (k, c) in curves.enumerated() where c.values.count == dist.count {
                let p = points(c)
                if let col = colored, col.curve == k {
                    var parts: [Int: Path] = [:]                 // one path per color
                    for i in first..<last {
                        parts[Int(col.track.bin[i]), default: Path()].addLines([p[i - first], p[i - first + 1]])
                    }
                    for (bin, path) in parts.sorted(by: { $0.key < $1.key }) {
                        ctx.stroke(path, with: .color(col.track.color(bin)), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    }
                } else {
                    var path = Path()
                    path.addLines(p)
                    ctx.stroke(path, with: .color(c.color), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                }
            }
            // heart rate zones: one continuous bar over the graph, in the color of the zone at each place
            for (_, a, b, z) in zones {
                ctx.fill(Path(CGRect(x: x(a), y: 0, width: max(0, x(b) - x(a)), height: y(1))), with: .color(HRZone.color(z)))
            }
        }
        .allowsHitTesting(false)
    }
}
