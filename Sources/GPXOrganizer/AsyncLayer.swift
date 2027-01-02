import Foundation
import CoreGraphics
import BCCore

/// A bitmap layer rendered on a background queue. At most one render runs at a time; requests that arrive meanwhile
/// are coalesced so only the latest one is rendered afterwards. Must be used from the main thread.
final class AsyncLayer {
    private(set) var image: CGImage?
    private(set) var imageState: ViewState?
    private(set) var key = ""
    /// True when the finished bitmap contains nothing but background (e.g. a Garmin map without data at this place or zoom level).
    private(set) var blank = false
    private var gen = 0
    private var busy = false
    /// What to draw. It carries its own data (map, tracks …): the render queue never reads anything that the main thread may be changing.
    typealias Work = (ViewState, CGFloat, @escaping () -> Bool) -> CGImage?
    private var pending: (state: ViewState, scale: CGFloat, key: String, work: Work)?
    private var running: (state: ViewState, key: String)?            // nil as soon as its result is not wanted any more
    private let queue: DispatchQueue
    private let onDone: () -> Void
    /// Told to the render queue: stop, the result is not needed any more.
    private final class Flag { private let lock = NSLock(); private var v = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
        func set() { lock.lock(); v = true; lock.unlock() } }
    private var stop = Flag()

    init(label: String, onDone: @escaping () -> Void) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.onDone = onDone
    }

    func clear() { gen += 1; stop.set(); running = nil; image = nil; imageState = nil; key = ""; pending = nil; blank = false }

    /// True if the current bitmap shows the same scale and fully covers `state`, or one that does is being made already.
    func covers(_ state: ViewState, key k: String) -> Bool {
        if image != nil, k == key, Self.covers(imageState, state) { return true }
        if let p = pending { return p.key == k && Self.covers(p.state, state) }
        if let r = running { return r.key == k && Self.covers(r.state, state) }
        return false
    }

    private static func covers(_ have: ViewState?, _ state: ViewState) -> Bool {
        guard let s = have, s.worldSize == state.worldSize else { return false }
        let hw = Double(s.width) / 2 / s.worldSize, hh = Double(s.height) / 2 / s.worldSize
        let vw = Double(state.width) / 2 / state.worldSize, vh = Double(state.height) / 2 / state.worldSize
        return abs(state.mx - s.mx) + vw <= hw && abs(state.my - s.my) + vh <= hh
    }

    func request(_ state: ViewState, scale: CGFloat, key k: String, work: @escaping Work) {
        gen += 1; stop.set(); running = nil
        pending = (state, scale, k, work)
        if !busy { start() }
    }

    private func start() {
        guard let (st, sc, k, work) = pending else { return }
        pending = nil; busy = true
        let g = gen
        let flag = Flag(); stop = flag
        running = (st, k)
        queue.async { [weak self] in
            let img = work(st, sc, { flag.isSet })
            let empty = img.map(AsyncLayer.isBlank) ?? false
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if self.gen == g { self.running = nil }
                if let img, self.gen == g { self.image = img; self.imageState = st; self.key = k; self.blank = empty; self.onDone() }
                if self.pending != nil { self.start() }
            }
        }
    }

    /// Looks at a small averaged copy of the bitmap: blank if every pixel is (almost) the map background or transparent.
    static func isBlank(_ img: CGImage) -> Bool {
        let w = 48, h = 36
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let bg = MapStyle.background.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components ?? [1, 1, 1, 1]
        let drawn: Bool = buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return false }
        let r = UInt8(max(0, min(255, bg[0] * 255))), g = UInt8(max(0, min(255, bg[1] * 255))), b = UInt8(max(0, min(255, bg[2] * 255)))
        for i in stride(from: 0, to: buf.count, by: 4) {
            if buf[i + 3] < 8 { continue }                               // transparent: nothing drawn
            let a = Int(buf[i + 3])
            let pr = Int(buf[i]) * 255 / max(1, a), pg = Int(buf[i + 1]) * 255 / max(1, a), pb = Int(buf[i + 2]) * 255 / max(1, a)
            if abs(pr - Int(r)) > 2 || abs(pg - Int(g)) > 2 || abs(pb - Int(b)) > 2 { return false }
        }
        return true
    }
}
