import Foundation

/// A route made with Garmin BaseCamp (or on a Garmin device) consists of a few route points, and between them it keeps the calculated way
/// in an extension (`<gpxx:rpt>` inside `<rtept>`). That way is the real line of the route: the route points alone, joined by straight
/// lines, would run across country.
enum RouteShape {
    struct Stop {
        var lat: Double, lon: Double
        var ele: Double?
        var shape: [(lat: Double, lon: Double)] = []          // the way from here to the next route point
    }
    typealias Place = (lat: Double, lon: Double, ele: Double?)

    /// A route point that lies this near to the way (metres) belongs to it and makes no corner of its own (it often lies beside the road).
    static let near = 60.0

    /// Is this the name of an element that holds a point of the way ("gpxx:rpt", with any prefix)?
    static func isShapePoint(_ element: String) -> Bool { element == "rpt" || element.hasSuffix(":rpt") }

    /// The whole way; nil when the file only has the route points. Heights are known at the route points only and lie evenly between them.
    static func line(_ stops: [Stop]) -> [Place]? {
        guard stops.contains(where: { !$0.shape.isEmpty }) else { return nil }
        var out: [Place] = []
        func add(_ lat: Double, _ lon: Double, _ ele: Double?) {
            guard abs(lat) <= 90, abs(lon) <= 180 else { return }
            if let l = out.last, l.lat == lat, l.lon == lon { if l.ele == nil { out[out.count - 1].ele = ele }; return }
            out.append((lat, lon, ele))
        }
        func far(_ a: Place, _ b: (lat: Double, lon: Double)) -> Bool { !(haversine(a.lat, a.lon, b.lat, b.lon) <= near) }
        for s in stops {
            let here: Place = (s.lat, s.lon, s.ele)
            if let first = s.shape.first {
                let apart = far(here, first)
                if apart { add(s.lat, s.lon, s.ele) }
                for (i, p) in s.shape.enumerated() { add(p.lat, p.lon, i == 0 && !apart ? s.ele : nil) }
            } else if let l = out.last, !far(l, (s.lat, s.lon)) {
                if l.ele == nil { out[out.count - 1].ele = s.ele }
            } else { add(s.lat, s.lon, s.ele) }
        }
        guard out.count >= 2 else { return nil }
        fillHeights(&out)
        return out
    }

    private static func fillHeights(_ p: inout [Place]) {
        let known = p.indices.filter { p[$0].ele != nil }
        guard let first = known.first, let last = known.last else { return }
        for i in 0..<first { p[i].ele = p[first].ele }
        for i in (last + 1)..<max(last + 1, p.count) { p[i].ele = p[last].ele }
        for (a, b) in zip(known, known.dropFirst()) where b - a > 1 {
            var way = [0.0]
            for i in (a + 1)...b { way.append(way[way.count - 1] + haversine(p[i - 1].lat, p[i - 1].lon, p[i].lat, p[i].lon)) }
            let h0 = p[a].ele!, h1 = p[b].ele!, total = way[way.count - 1]
            for i in (a + 1)..<b { p[i].ele = total > 0 ? h0 + (h1 - h0) * way[i - a] / total : h0 }
        }
    }
}
