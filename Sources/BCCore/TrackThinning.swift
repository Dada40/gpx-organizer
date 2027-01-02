import Foundation

/// "Thin Out Track": removes the track points that are not needed to draw the track, i.e. points that lie (almost) on a straight line
/// between their neighbours. The points that stay are original points, so corners and turn-offs remain exactly where they are.
///
/// Method: Douglas-Peucker per segment. A point stays when the straight line without it would be off by more than
/// - `tolerance` metres sideways, or
/// - `maxHeightError` metres in height (a hill on a straight road does not disappear).
/// Besides, no leg gets longer than `maxLegSeconds`: longer legs count as a pause in the riding time.
///
/// With `smoothing` the track is first run through a low-pass filter (see `SmoothPath`). Then the points that stay do move, and where the
/// old points were too far apart for a soft curve new ones are added. No corner of the new line is sharper than about `maxTurn`.
public struct TrackThinner {
    public static let maxHeightError = 10.0
    public static let maxLegSeconds = 120.0
    static let maxTurn = 5.0 * Double.pi / 180           // between the smoothed line and a leg that replaces it

    private struct Point {
        let range: Range<String.Index>
        let openEnd: String.Index                        // just after the '>' of the opening tag
        let lat: Double, lon: Double
        let ele: Double?, time: Double?
        let pinned: Bool                 // has a name, symbol or description of its own: always stays
    }

    /// The text the thinner was made from.
    public let original: String
    private let segments: [[Point]]
    public let count: Int
    public let length: Double            // metres
    /// Points with heart rate, cadence or power: only the values at the remaining points are kept.
    public let hasSensorData: Bool

    /// nil when the text has no track points. (Route points, `<rtept>`, are chosen places and are not thinned out.)
    public init?(text t: String) {
        original = t
        var segs: [[Point]] = []
        var cur: [Point] = []
        var sensors = false
        for p in TrackPointText.points(in: t) where p.tag == "trkpt" {
            // anything but white space between two points (</trkseg>, </trk> …) starts a new segment
            if let l = cur.last, t[l.range.upperBound..<p.range.lowerBound].contains(where: { !$0.isWhitespace }) { segs.append(cur); cur = [] }
            let inner = t[p.openEnd..<p.range.upperBound]
            func has(_ s: String) -> Bool { inner.range(of: s) != nil }
            var time: Double?
            if let a = inner.range(of: "<time>"), let b = inner.range(of: "</time>", range: a.upperBound..<inner.endIndex) {
                time = isoSeconds(inner[a.upperBound..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if !sensors, has("<extensions>") { sensors = has("hr>") || has("cad>") || has("power>") || has("PowerInWatts>") }
            cur.append(Point(range: p.range, openEnd: p.openEnd, lat: p.lat, lon: p.lon, ele: p.ele, time: time,
                             pinned: has("<name>") || has("<sym>") || has("<desc>") || has("<cmt>")))
        }
        if !cur.isEmpty { segs.append(cur) }
        guard !segs.isEmpty else { return nil }
        segments = segs; hasSensorData = sensors
        count = segs.reduce(0) { $0 + $1.count }
        length = segs.reduce(0) { $0 + Self.length($1[...]) }
    }

    public struct Result {
        fileprivate let keep: [[Bool]]
        fileprivate var moved: [[Moved]]?                 // smoothed: the points of the new track
        public let count: Int
        public let length: Double
        /// The largest distance between a point of the old track and the smoothed line (metres).
        public var shift = 0.0
        public var isSmoothed: Bool { moved != nil }
    }

    /// A point of the smoothed track.
    fileprivate struct Moved {
        let source: Int?                                  // the point of the old track (nil: added)
        let lat: Double, lon: Double
        let ele: Double?, time: Double?
        let direction: Double                             // of the smoothed line (radians)
    }

    /// `smoothing`: metres of the track that are averaged (nil: the points stay where they are).
    public func thin(tolerance: Double, smoothing: Double? = nil) -> Result {
        if let s = smoothing, let r = smoothed(tolerance: max(0.1, tolerance), length: s) { return r }
        let keep = segments.map { Self.keep($0, tolerance: max(0.1, tolerance)) }
        var n = 0, len = 0.0
        for (s, k) in zip(segments, keep) {
            let left = zip(s, k).filter(\.1).map(\.0)
            n += left.count; len += Self.length(left[...])
        }
        return Result(keep: keep, count: n, length: len)
    }

    /// The file without the superfluous points; everything else in it stays as it is.
    public func text(_ r: Result) -> String {
        if let m = r.moved { return text(moved: m) }
        var out = ""
        out.reserveCapacity(original.utf8.count)
        var from = original.startIndex
        for (s, k) in zip(segments, r.keep) {
            for i in s.indices where !k[i] {                       // (the first point of a segment always stays)
                let a = s[i - 1].range.upperBound                 // the line break and indent before the point go with it
                if a > from { out += original[from..<a] }
                from = s[i].range.upperBound
            }
        }
        out += original[from...]
        return out
    }

    // MARK: smoothing

    private func smoothed(tolerance: Double, length: Double) -> Result? {
        // Segments that go on (almost) where the last one ended are one way: devices start a new segment after every break.
        var chains: [Range<Int>] = []
        for i in segments.indices {
            if let c = chains.last, let a = segments[i - 1].last, let b = segments[i].first,
               haversine(a.lat, a.lon, b.lat, b.lon) <= max(50, length / 2) { chains[chains.count - 1] = c.lowerBound..<(i + 1) }
            else { chains.append(i..<(i + 1)) }
        }
        var out: [[Moved]] = []
        var shift = 0.0, any = false
        for chain in chains {
            let all = segments[chain].flatMap { $0 }
            guard let path = SmoothPath(lat: all.map(\.lat), lon: all.map(\.lon), length: length) else {
                // too short: stays as it is
                for k in chain { out.append(segments[k].enumerated().map { Moved(source: $0.offset, lat: $0.element.lat, lon: $0.element.lon, ele: $0.element.ele, time: $0.element.time, direction: 0) }) }
                continue
            }
            any = true
            let gap = max(5, length / 25)                                  // old points further apart than this get new ones between them
            func direction(_ s: Double) -> Double {
                let a = path.place(s - gap), b = path.place(s + gap)
                return atan2((b.lon - a.lon) * cos(a.lat * .pi / 180), b.lat - a.lat)
            }
            func point(_ s: Double, _ source: Int?, _ time: Double?, _ ele: Double?) -> Moved {
                let p = path.place(s)
                let lon = p.lon > 180 ? p.lon - 360 : (p.lon < -180 ? p.lon + 360 : p.lon)
                return Moved(source: source, lat: p.lat, lon: lon, ele: ele, time: time, direction: direction(s))
            }
            var first = 0
            for k in chain {
                let seg = segments[k]
                var all: [Moved] = []
                for i in seg.indices {
                    let s = path.at[first + i]
                    if i > 0 {
                        let s0 = path.at[first + i - 1], extra = min(10_000, Int((s - s0) / gap))
                        if extra > 0 {
                            for e in 1...extra {
                                let f = Double(e) / Double(extra + 1)
                                func between(_ a: Double?, _ b: Double?) -> Double? { a.flatMap { a in b.map { a + ($0 - a) * f } } }
                                all.append(point(s0 + (s - s0) * f, nil, between(seg[i - 1].time, seg[i].time), between(seg[i - 1].ele, seg[i].ele)))
                            }
                        }
                    }
                    let p = point(s, i, seg[i].time, seg[i].ele)
                    shift = max(shift, haversine(p.lat, p.lon, seg[i].lat, seg[i].lon))
                    all.append(p)
                }
                first += seg.count
                let keep = Self.keep(all.map { Point(range: seg[0].range, openEnd: seg[0].openEnd, lat: $0.lat, lon: $0.lon, ele: $0.ele, time: $0.time,
                                                     pinned: $0.source.map { seg[$0].pinned } ?? false) }, tolerance: tolerance, directions: all.map(\.direction))
                out.append(zip(all, keep).filter(\.1).map(\.0))
            }
        }
        guard any else { return nil }
        var len = 0.0
        for s in out { for (a, b) in zip(s, s.dropFirst()) { len += haversine(a.lat, a.lon, b.lat, b.lon) } }
        return Result(keep: [], moved: out, count: out.reduce(0) { $0 + $1.count }, length: len, shift: shift)
    }

    private func text(moved: [[Moved]]) -> String {
        var out = ""
        out.reserveCapacity(original.utf8.count)
        var from = original.startIndex
        let whole = ISO8601DateFormatter(), parts = ISO8601DateFormatter()
        parts.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func iso(_ t: Double) -> String {
            let ms = (t * 1000).rounded() / 1000
            return (ms == ms.rounded() ? whole : parts).string(from: Date(timeIntervalSince1970: ms))
        }
        for (s, m) in zip(segments, moved) {
            out += original[from..<s[0].range.lowerBound]
            // the line break and indent between two points
            let between = s.count > 1 ? String(original[s[0].range.upperBound..<s[1].range.lowerBound]) : "\n"
            for (i, p) in m.enumerated() {
                if i > 0 { out += between }
                let lat = String(format: "%.6f", p.lat), lon = String(format: "%.6f", p.lon)
                if let k = p.source {
                    let o = s[k]
                    out += Self.setting(["lat": lat, "lon": lon], in: original[o.range.lowerBound..<o.openEnd])
                    out += original[o.openEnd..<o.range.upperBound]
                } else {
                    out += "<trkpt lat=\"\(lat)\" lon=\"\(lon)\">"
                    if let h = p.ele { out += String(format: "<ele>%.1f</ele>", h) }
                    if let t = p.time { out += "<time>\(iso(t))</time>" }
                    out += "</trkpt>"
                }
            }
            from = s[s.count - 1].range.upperBound
        }
        out += original[from...]
        return out
    }

    /// The opening tag with other values of the given attributes.
    private static func setting(_ values: [String: String], in tag: Substring) -> String {
        var t = String(tag)
        for (name, v) in values {
            for quote in ["\"", "'"] {
                guard let a = t.range(of: name + "=" + quote), let q = t[a.upperBound...].firstIndex(of: Character(quote)) else { continue }
                t.replaceSubrange(a.upperBound..<q, with: v)
                break
            }
        }
        return t
    }

    private static func length(_ p: ArraySlice<Point>) -> Double {
        var d = 0.0
        for (a, b) in zip(p, p.dropFirst()) { d += haversine(a.lat, a.lon, b.lat, b.lon) }
        return d
    }

    private static func keep(_ p: [Point], tolerance: Double, directions: [Double]? = nil) -> [Bool] {
        let n = p.count
        var keep = p.map(\.pinned)
        guard n > 2 else { return [Bool](repeating: true, count: n) }
        keep[0] = true; keep[n - 1] = true
        // flat metres; the scale of the longitude follows the latitude of the leg that is looked at
        let m = 6_371_000 * Double.pi / 180
        var dist = [Double](repeating: 0, count: n)
        for i in 1..<n { dist[i] = dist[i - 1] + haversine(p[i - 1].lat, p[i - 1].lon, p[i].lat, p[i].lon) }

        var stack: [(Int, Int)] = []
        let fixed = keep.indices.filter { keep[$0] }
        for (a, b) in zip(fixed, fixed.dropFirst()) { stack.append((a, b)) }
        while let (a, b) = stack.popLast() {
            guard b - a >= 2 else { continue }
            let mx = m * cos((p[a].lat + p[b].lat) / 2 * .pi / 180)
            let dx = (p[b].lon - p[a].lon) * mx, dy = (p[b].lat - p[a].lat) * m
            let l2 = dx * dx + dy * dy, len = dist[b] - dist[a]
            let leg = atan2(dx, dy)
            var worst = 1.0, at = -1
            for i in (a + 1)..<b {
                let px = (p[i].lon - p[a].lon) * mx, py = (p[i].lat - p[a].lat) * m
                let u = l2 > 0 ? max(0, min(1, (px * dx + py * dy) / l2)) : 0
                var e = hypot(px - u * dx, py - u * dy) / tolerance
                if let h = p[i].ele, let h0 = p[a].ele, let h1 = p[b].ele {
                    let f = len > 0 ? (dist[i] - dist[a]) / len : 0
                    e = max(e, abs(h - (h0 + (h1 - h0) * f)) / maxHeightError)
                }
                if let d = directions, l2 > 1 { e = max(e, abs((d[i] - leg).remainder(dividingBy: 2 * .pi)) / maxTurn) }
                if e > worst { worst = e; at = i }
            }
            if at < 0, l2 > 1, let d = directions, max(abs((d[a] - leg).remainder(dividingBy: 2 * .pi)), abs((d[b] - leg).remainder(dividingBy: 2 * .pi))) > maxTurn { at = (a + b) / 2 }
            if at < 0, let t0 = p[a].time, let t1 = p[b].time, t1 - t0 > maxLegSeconds { at = (a + b) / 2 }
            guard at > 0 else { continue }
            keep[at] = true
            stack.append((a, at)); stack.append((at, b))
        }
        return keep
    }
}
