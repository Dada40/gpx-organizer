import Foundation

/// "Smooth Movement": a low-pass filter along a track, for films. The figure in a film drives about 2 km per second, so every wiggle that is
/// shorter than a few hundred metres is a jerk.
///
/// The filter works on the way, not on the time or the number of points: each place of the track becomes the mean of its surroundings,
/// with a bell curve as weight (`length` metres hold 95 % of it). So it does not matter how densely the points lie, nothing is delayed
/// and nothing overshoots. The start and the end stay where they are.
///
/// It is applied in three weaker passes, and the way is measured anew after each of them: the tangle that a GPS device records during a
/// break is many metres "long", but after the first pass it is only a dot and does not hold the figure up any more.
/// (The heights are not touched: 3D view and films take them from the terrain, and the ascent stays right.)
struct SmoothPath {
    /// The smoothed line, evenly sampled along the way.
    private(set) var lat: [Double], lon: [Double]
    private(set) var cum: [Double]                       // metres from the start
    /// Where the points of the track ended up (metres along the smoothed line).
    private(set) var at: [Double]

    var length: Double { cum.last ?? 0 }

    /// nil when the track is too short to be smoothed.
    init?(lat la: [Double], lon lo: [Double], length wanted: Double) {
        let n = la.count
        guard n >= 3 else { return nil }
        lat = la; lon = lo
        for i in 1..<n {                                 // across the date line: no jump
            while lon[i] - lon[i - 1] > 180 { lon[i] -= 360 }
            while lon[i] - lon[i - 1] < -180 { lon[i] += 360 }
        }
        cum = Self.measure(lat, lon)
        at = cum
        let total = cum[n - 1]
        // the shape of a short track remains: at most a tenth of the way is averaged
        let sigma = min(wanted, total / 10) / 4 / 3.0.squareRoot()
        guard sigma >= 0.5 else { return nil }
        for _ in 0..<3 { pass(sigma) }
    }

    private static func measure(_ la: [Double], _ lo: [Double]) -> [Double] {
        var c = [Double](repeating: 0, count: la.count)
        for i in 1..<la.count { c[i] = c[i - 1] + haversine(la[i - 1], lo[i - 1], la[i], lo[i]) }
        return c
    }

    private mutating func pass(_ sigma: Double) {
        let total = length
        guard total > 0 else { return }
        let m = min(600_000, max(20, Int((total / (sigma / 6)).rounded(.up))))         // number of steps
        let h = total / Double(m)
        let r = max(1, min(m, Int((3 * sigma / h).rounded(.up))))
        var w = (0...r).map { exp(-pow(Double($0) * h / sigma, 2) / 2) }
        let sum = w[0] + 2 * w[1...].reduce(0, +)
        for i in w.indices { w[i] /= sum }

        func filtered(_ v: [Double]) -> [Double] {
            var x = [Double](repeating: 0, count: m + 1)
            var j = 0
            for i in 0...m {
                let s = Double(i) * h
                while j < cum.count - 2, cum[j + 1] < s { j += 1 }
                let span = cum[j + 1] - cum[j]
                x[i] = v[j] + (v[j + 1] - v[j]) * (span > 0 ? min(1, max(0, (s - cum[j]) / span)) : 0)
            }
            // before the start and behind the end the line goes on as its own reflection in that point: the point itself does not move
            let first = x[0], last = x[m]
            var y = x
            x.withUnsafeBufferPointer { x in
                w.withUnsafeBufferPointer { w in
                    for i in 1..<m {
                        var a = x[i] * w[0]
                        for k in 1...r {
                            let p = i - k >= 0 ? x[i - k] : 2 * first - x[min(m, k - i)]
                            let q = i + k <= m ? x[i + k] : 2 * last - x[max(0, 2 * m - i - k)]
                            a += (p + q) * w[k]
                        }
                        y[i] = a
                    }
                }
            }
            return y
        }
        let la = filtered(lat), lo = filtered(lon)
        let c = Self.measure(la, lo)
        at = at.map { s in
            let t = min(Double(m), max(0, s / h)), i = min(m - 1, Int(t))
            return c[i] + (c[i + 1] - c[i]) * (t - Double(i))
        }
        lat = la; lon = lo; cum = c
    }

    /// The place `s` metres along the smoothed line.
    func place(_ s: Double) -> (lat: Double, lon: Double) {
        let s = min(length, max(0, s))
        var lower = 0, upper = cum.count - 1
        while upper - lower > 1 { let mid = (lower + upper) / 2; if cum[mid] <= s { lower = mid } else { upper = mid } }
        let span = cum[upper] - cum[lower], t = span > 0 ? (s - cum[lower]) / span : 0
        func mix(_ v: [Double]) -> Double { v[lower] + (v[upper] - v[lower]) * t }
        return (mix(lat), mix(lon))
    }
}
