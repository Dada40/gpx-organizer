import Foundation

/// Which recordings of a watch are on disk already? They are recognised by their contents, not only by the file name: a file that was renamed
/// or moved to another folder is still the same recording.
public enum RecordingMatch {
    /// A recording on the device. `start`: from the file name (local time of the watch), nil when the name tells nothing.
    public struct OnDevice {
        public let id: Int, name: String, size: Int, start: TimeInterval?
        public init(id: Int, name: String, size: Int, start: TimeInterval?) { self.id = id; self.name = name; self.size = size; self.start = start }
    }
    /// A file below the main folder. `start`: when the recording was begun (FIT: written by the device into the file, GPX: the first track point).
    public struct OnDisk {
        public let name: String, size: Int, start: TimeInterval?, isFIT: Bool, url: URL?
        public init(name: String, size: Int, start: TimeInterval?, isFIT: Bool, url: URL? = nil) { self.name = name; self.size = size; self.start = start; self.isFIT = isFIT; self.url = url }
    }
    /// How a recording was found: the file itself, or only a GPX file with the same ride.
    public enum Found { case file, gpx }
    public struct Match {
        public let found: Found, url: URL?
        public init(found: Found, url: URL?) { self.found = found; self.url = url }
    }

    /// FIT: the name of the device and the time in the file agree within a few seconds.
    static let fitTolerance = 10.0
    /// GPX: begins with the first point that has a position, often some seconds later.
    static let gpxTolerance = 120.0
    /// A file of exactly the same size is the same recording also when the time zone of the watch was another one than that of this computer.
    static let zoneTolerance = 15.0 * 3600

    public static func match(_ device: [OnDevice], with disk: [OnDisk]) -> [Int: Match] {
        var found: [Int: Match] = [:]
        let names = Dictionary(disk.filter(\.isFIT).map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let deviceNames = Set(device.map { $0.name.lowercased() })
        for d in device { if let f = names[d.name.lowercased()] { found[d.id] = Match(found: .file, url: f.url) } }
        let bySize = Dictionary(grouping: device, by: \.size)
        let timed = device.compactMap { d in d.start.map { (start: $0, id: d.id) } }.sorted { $0.start < $1.start }
        /// Every file on disk belongs to one recording at most: the one that is nearest in time.
        func nearest(_ t: TimeInterval, within tol: TimeInterval) -> Int? {
            var lo = 0, hi = timed.count
            while lo < hi { let m = (lo + hi) / 2; if timed[m].start < t { lo = m + 1 } else { hi = m } }
            let best = [lo - 1, lo].filter { timed.indices.contains($0) }.min { abs(timed[$0].start - t) < abs(timed[$1].start - t) }
            return best.flatMap { abs(timed[$0].start - t) <= tol ? timed[$0].id : nil }
        }
        for f in disk where f.isFIT && !deviceNames.contains(f.name.lowercased()) {
            let same = (bySize[f.size] ?? []).filter { d in
                guard let a = d.start, let b = f.start else { return true }
                return abs(a - b) <= zoneTolerance
            }
            func gap(_ d: OnDevice) -> Double { guard let a = d.start, let b = f.start else { return .infinity }; return abs(a - b) }
            if let d = same.min(by: { gap($0) < gap($1) }) { found[d.id] = Match(found: .file, url: f.url) }
            else if let t = f.start, let id = nearest(t, within: fitTolerance) { found[id] = Match(found: .file, url: f.url) }
        }
        for f in disk where !f.isFIT {
            if let t = f.start, let id = nearest(t, within: gpxTolerance), found[id] == nil { found[id] = Match(found: .gpx, url: f.url) }
        }
        return found
    }

    // MARK: reading the files

    /// All FIT and GPX files below a folder. Only the beginning of every file is read.
    public static func scan(_ root: URL) -> [OnDisk] {
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var files: [(url: URL, fit: Bool)] = []
        for case let u as URL in en { let e = u.pathExtension.lowercased(); if e == "fit" || e == "gpx" { files.append((u, e == "fit")) } }
        var out = [OnDisk?](repeating: nil, count: files.count)
        out.withUnsafeMutableBufferPointer { p in
            nonisolated(unsafe) let p = p
            DispatchQueue.concurrentPerform(iterations: files.count) { i in
                let (u, fit) = files[i]
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                p[i] = OnDisk(name: u.lastPathComponent, size: size, start: fit ? fitCreated(u) : gpxStart(u), isFIT: fit, url: u)          // (every place is written once)
            }
        }
        return out.compactMap { $0 }
    }

    static func head(_ u: URL, _ n: Int) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: u) else { return nil }
        defer { try? h.close() }
        return try? h.read(upToCount: n)
    }

    /// When the recording was begun, as the device wrote it into the file (message "file_id", the first one of every FIT file).
    public static func fitCreated(_ u: URL) -> TimeInterval? { head(u, 4096).flatMap(fitCreated) }

    public static func fitCreated(_ data: Data) -> TimeInterval? {
        let b = [UInt8](data)
        var t: TimeInterval?
        FITMessages.walk(b) { m in
            guard m.global == 0 else { return true }
            if let v = FITMessages.uint32(4, of: m, in: b), v >= 0x1000_0000 { t = TimeInterval(v) + 631_065_600 }             // (small numbers: seconds since the device was switched on)
            return false
        }
        return t
    }

    /// The length of a recording in metres: FIT as the device shows it, GPX along its points. nil: nothing was measured.
    public static func length(of u: URL) -> Double? {
        if u.pathExtension.lowercased() == "fit" { return (try? Data(contentsOf: u)).flatMap(FITMessages.length) }
        return GPXFile.load(u).flatMap { $0.distance > 0 ? $0.distance : nil }
    }

    public static func length(fit data: Data) -> Double? { FITMessages.length(data) }

    /// Time of the first track point of a GPX file (not the time in the head of the file, which is often the one of the export).
    public static func gpxStart(_ u: URL) -> TimeInterval? {
        for n in [32_768, 1_048_576] {
            guard let d = head(u, n) else { return nil }
            if let p = d.range(of: Data("<trkpt".utf8)), let a = d.range(of: Data("<time>".utf8), in: p.upperBound..<d.endIndex),
               let e = d.range(of: Data("</time>".utf8), in: a.upperBound..<d.endIndex) {
                return parseISOSeconds(String(decoding: d[a.upperBound..<e.lowerBound], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if d.count < n { return nil }
        }
        return nil
    }
}
