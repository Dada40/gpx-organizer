import Foundation

/// Which tours of Komoot are on disk already? By the number of the tour, which the program notes in every file it downloads (renaming, moving,
/// editing and combining files does not change it), otherwise by the time. (Start point and length alone say too little: many different routes
/// begin at home and are equally long.)
public enum KomootMatch {
    public struct Tour {
        public let id: String, planned: Bool, date: TimeInterval?, distance: Double            // metres
        public init(id: String, planned: Bool, date: TimeInterval?, distance: Double) { self.id = id; self.planned = planned; self.date = date; self.distance = distance }
    }
    public struct File {
        public var url: URL, isFIT = false
        public var tours: [String] = []             // numbers of Komoot tours
        public var start: TimeInterval?             // first track point with a time
        public var length: Double?                  // metres (only FIT)
        public init(url: URL) { self.url = url }
    }

    private static let number = try! NSRegularExpression(pattern: "komoot-tour:\\s*(\\d+)|komoot\\.[a-z.]+/(?:[a-z]{2}(?:-[a-z]{2})?/)?tour/(\\d+)", options: [.caseInsensitive])

    /// The numbers of the Komoot tours in a text: the note "komoot-tour:123", or a link to a tour (also with a language: komoot.com/de-de/tour/123).
    public static func numbers(in s: String) -> [String] {
        guard s.range(of: "komoot", options: .caseInsensitive) != nil else { return [] }
        let ns = s as NSString
        var out: [String] = []
        for m in number.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
            let id = ns.substring(with: r)
            if !out.contains(id) { out.append(id) }
        }
        return out
    }
    /// The note as it is written into a file.
    public static func note(_ id: String) -> String { "<!-- komoot-tour:\(id) -->" }

    // MARK: reading the files

    /// All GPX and FIT files below a folder. Of a GPX file only the beginning is read.
    public static func scan(_ root: URL) -> [File] {
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        var urls: [URL] = []
        for case let u as URL in en where ["gpx", "fit"].contains(u.pathExtension.lowercased()) { urls.append(u) }
        var out = urls.map { File(url: $0) }
        out.withUnsafeMutableBufferPointer { p in
            nonisolated(unsafe) let p = p
            DispatchQueue.concurrentPerform(iterations: urls.count) { i in p[i] = read(urls[i]) }               // (every place is written once)
        }
        return out
    }

    public static func read(_ u: URL) -> File {
        var f = File(url: u)
        if u.pathExtension.lowercased() == "fit" {
            f.isFIT = true
            if let s = ForeignTracks.fitSummary(u) { f.start = s.start; f.length = s.length }
            return f
        }
        for n in [32_768, 1_048_576] {
            guard let d = RecordingMatch.head(u, n) else { return f }
            let first = [Data("<trkpt".utf8), Data("<rtept".utf8)].compactMap { d.range(of: $0)?.lowerBound }.min()
            if first == nil, d.count == n, n < 1_048_576 { continue }                 // the head of the file is longer
            f.tours = numbers(in: String(decoding: d[..<(first ?? d.endIndex)], as: UTF8.self))
            f.start = RecordingMatch.gpxStart(u)
            return f
        }
        return f
    }

    // MARK: comparing

    /// The numbers of the tours that are on disk.
    public static func present(_ tours: [Tour], in files: [File]) -> Set<String> {
        let known = Set(files.flatMap(\.tours))
        var found = Set(tours.map(\.id)).intersection(known)
        func sorted(_ f: [File]) -> [TimeInterval] { f.compactMap(\.start).sorted() }
        let all = sorted(files), unnamed = sorted(files.filter { $0.tours.isEmpty })
        func near(_ t: TimeInterval, _ list: [TimeInterval]) -> Bool {
            var lo = 0, hi = list.count
            while lo < hi { let m = (lo + hi) / 2; if list[m] < t { lo = m + 1 } else { hi = m } }
            return [lo - 1, lo].contains { list.indices.contains($0) && abs(list[$0] - t) <= 600 }
        }
        // the same start (within ten minutes). Several routes are often planned one right after the other: a file that is known to be another tour
        // says nothing about a planned one.
        for t in tours where !found.contains(t.id) {
            if let d = t.date, near(d, t.planned ? unnamed : all) { found.insert(t.id) }
        }
        // a recording of the watch with about the same length on the same day (the time that Komoot gives may be off): it belongs to the tour that is
        // nearest in time only, so that the way there does not count for the way back
        let rides = tours.filter { !$0.planned && $0.date != nil && $0.distance > 300 }
        for f in files where f.isFIT {
            guard let s = f.start, let l = f.length else { continue }
            let same = rides.filter { abs($0.date! - s) <= 12 * 3600 && abs(l - $0.distance) <= $0.distance * 0.04 + 150 }
            if let t = same.min(by: { abs($0.date! - s) < abs($1.date! - s) }) { found.insert(t.id) }
        }
        return found
    }
}
