import Foundation

/// Edits single `<wpt>` elements of a GPX file as text, so everything else in the file stays exactly as it is.
public enum WptText {
    /// Ranges of the `<wpt …>…</wpt>` (or `<wpt …/>`) elements, in file order.
    public static func ranges(in t: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var from = t.startIndex
        var comment = t.range(of: "<!--")
        while let r = t.range(of: "<wpt", range: from..<t.endIndex) {
            // elements inside a comment do not count (the readers skip them, too)
            if let c = comment, c.lowerBound < r.lowerBound {
                guard let e = t.range(of: "-->", range: c.upperBound..<t.endIndex) else { break }
                comment = t.range(of: "<!--", range: e.upperBound..<t.endIndex)
                if e.upperBound > from { from = e.upperBound }
                continue
            }
            let after = t.index(r.lowerBound, offsetBy: 4)
            guard after < t.endIndex, [" ", ">", "\n", "\t", "\r", "/"].contains(t[after]) else { from = after; continue }
            guard let gt = t[r.lowerBound...].firstIndex(of: ">") else { break }
            if t[t.index(before: gt)] == "/" {
                let e = t.index(after: gt); out.append(r.lowerBound..<e); from = e
            } else if let c = t.range(of: "</wpt>", range: gt..<t.endIndex) {
                out.append(r.lowerBound..<c.upperBound); from = c.upperBound
            } else { break }
        }
        return out
    }

    /// Where a new `<wpt>` goes: before the first route/track (schema order), else before `</gpx>`.
    public static func insertionPoint(in t: String) -> String.Index? {
        var best: String.Index?
        for key in ["<rte", "<trk"] {
            var from = t.startIndex
            while let r = t.range(of: key, range: from..<t.endIndex) {
                let after = t.index(r.lowerBound, offsetBy: key.count)
                if after < t.endIndex, [" ", ">", "\n", "\t", "\r"].contains(t[after]) { if best == nil || r.lowerBound < best! { best = r.lowerBound }; break }
                from = after
            }
        }
        if var b = best {                       // start of that line, so the indentation of the track stays as it is
            while b > t.startIndex, t[t.index(before: b)] == " " || t[t.index(before: b)] == "\t" { b = t.index(before: b) }
            return b
        }
        return t.range(of: "</gpx>", options: .backwards)?.lowerBound
    }

    /// The root element must declare the `gpxorg` prefix before it is used inside a waypoint.
    public static func ensureNamespace(_ t: String) -> String {
        guard let rs = t.range(of: "<gpx"), let re = t.range(of: ">", range: rs.upperBound..<t.endIndex) else { return t }
        if t[rs.lowerBound..<re.upperBound].contains("xmlns:\(GPXIconTag.prefix)=") { return t }
        var s = t
        var at = re.lowerBound
        if s[s.index(before: at)] == "/" { at = s.index(before: at) }
        s.insert(contentsOf: " xmlns:\(GPXIconTag.prefix)=\"\(GPXIconTag.namespace)\"", at: at)
        return s
    }

    public static func wellFormed(_ t: String) -> Bool { XMLParser(data: Data(t.utf8)).parse() }

    public static func insert(_ element: String, into t: String) -> String? {
        guard let i = insertionPoint(in: t) else { return nil }
        var s = t
        s.insert(contentsOf: "  " + element + "\n", at: i)
        s = ensureNamespace(s)
        return wellFormed(s) ? s : nil
    }

    public static func replace(_ n: Int, with element: String, in t: String) -> String? {
        let r = ranges(in: t)
        guard r.indices.contains(n) else { return nil }
        var s = t; s.replaceSubrange(r[n], with: element)
        s = ensureNamespace(s)
        return wellFormed(s) ? s : nil
    }

    public static func remove(_ n: Int, in t: String) -> String? {
        let r = ranges(in: t)
        guard r.indices.contains(n) else { return nil }
        var s = t
        var range = r[n]
        // also take the line break and indentation in front of it
        var lo = range.lowerBound
        while lo > s.startIndex, s[s.index(before: lo)] == " " || s[s.index(before: lo)] == "\t" { lo = s.index(before: lo) }
        var hi = range.upperBound
        if hi < s.endIndex, s[hi].isNewline { hi = s.index(after: hi) }
        range = lo..<hi
        s.removeSubrange(range); return s
    }

    /// New position of the n-th waypoint (the other content of the element is kept).
    public static func move(_ n: Int, lat: Double, lon: Double, in t: String, checked: Bool = true) -> String? {
        let r = ranges(in: t)
        guard r.indices.contains(n) else { return nil }
        var el = String(t[r[n]])
        guard let gt = el.firstIndex(of: ">") else { return nil }
        var head = String(el[..<gt])
        let tail = String(el[gt...])
        func setAttr(_ name: String, _ v: Double) {
            let val = String(format: "%.7f", v)
            for quote in ["\"", "'"] {
                if let a = head.range(of: name + "=" + quote), let q = head[a.upperBound...].firstIndex(of: Character(quote)) {
                    head.replaceSubrange(a.upperBound..<q, with: val); return
                }
            }
            head.insert(contentsOf: " \(name)=\"\(val)\"", at: head.index(head.startIndex, offsetBy: 4))          // right after "<wpt"
        }
        setAttr("lat", lat); setAttr("lon", lon)
        el = head + tail
        var s = t; s.replaceSubrange(r[n], with: el)
        return !checked || wellFormed(s) ? s : nil
    }

    /// Position of the n-th waypoint, to make sure that a place in the file still means the same waypoint.
    public static func position(_ n: Int, in t: String) -> (lat: Double, lon: Double)? {
        let r = ranges(in: t)
        guard r.indices.contains(n), let gt = t[r[n]].firstIndex(of: ">") else { return nil }
        let head = t[r[n].lowerBound...gt]
        guard let lat = TrackPointText.attr(head, "lat"), let lon = TrackPointText.attr(head, "lon") else { return nil }
        return (lat, lon)
    }

    /// The order of the child elements in a GPX waypoint.
    private static let order = ["ele", "time", "magvar", "geoidheight", "name", "cmt", "desc", "src", "link", "sym", "type", "fix", "sat",
                                "hdop", "vdop", "pdop", "ageofdgpsdata", "dgpsid", "extensions"]

    /// The direct children of an element: tag and range of the whole child. nil when the text cannot be followed.
    static func children(of el: String) -> [(tag: String, range: Range<String.Index>)]? {
        guard let open = el.firstIndex(of: ">") else { return nil }
        if el[el.index(before: open)] == "/" { return [] }
        var out: [(String, Range<String.Index>)] = []
        var p = el.index(after: open), depth = 0
        var start = p, name = ""
        while let lt = el[p...].firstIndex(of: "<") {
            let rest = el[lt...]
            func skip(to end: String) -> Bool { guard let r = el.range(of: end, range: lt..<el.endIndex) else { return false }; p = r.upperBound; return true }
            if rest.hasPrefix("<!--") { if skip(to: "-->") { continue } else { return nil } }
            if rest.hasPrefix("<![CDATA[") { if skip(to: "]]>") { continue } else { return nil } }
            guard let gt = rest.firstIndex(of: ">") else { return nil }
            let after = el.index(after: gt)
            if rest.hasPrefix("</") {
                if depth == 0 { return out }                       // the end of the element itself
                depth -= 1
                if depth == 0 { out.append((name, start..<after)) }
            } else {
                let tag = String(rest.dropFirst().prefix { !$0.isWhitespace && $0 != ">" && $0 != "/" })
                let closed = el[el.index(before: gt)] == "/"
                if depth == 0 { name = tag; start = lt; if closed { out.append((tag, lt..<after)) } }
                if !closed { depth += 1 }
            }
            p = after
        }
        return nil
    }

    /// Text of a direct child ("ele", "time" …), nil when there is none.
    public static func childText(_ tag: String, of el: String) -> String? {
        guard let c = children(of: el)?.first(where: { $0.tag == tag }) else { return nil }
        let s = el[c.range]
        guard let a = s.firstIndex(of: ">"), let b = s.range(of: "</", options: .backwards), a < b.lowerBound else { return nil }
        return GPXFile.unescape(String(s[s.index(after: a)..<b.lowerBound])).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The `<wpt>` element with the values of `w`; everything else in it (comment, links, address and category of Garmin …) stays.
    public static func updated(_ element: String, with w: GPXWaypoint) -> String? {
        var el = element
        // a self-closed element gets an end tag, so that children can be put into it
        if let gt = el.firstIndex(of: ">"), el[el.index(before: gt)] == "/" { el.replaceSubrange(el.index(before: gt)...gt, with: "></wpt>") }
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") }
        func set(_ tag: String, _ value: String?) -> Bool {
            guard let kids = children(of: el) else { return false }
            let text = value.map { "<\(tag)>\($0)</\(tag)>" } ?? ""
            if let old = kids.first(where: { $0.tag == tag }) { el.replaceSubrange(old.range, with: text); return true }
            if text.isEmpty { return true }
            let mine = order.firstIndex(of: tag) ?? order.count
            let at = kids.first { (order.firstIndex(of: $0.tag) ?? order.count) > mine }?.range.lowerBound ?? el.range(of: "</", options: .backwards)?.lowerBound
            guard let at else { return false }
            el.insert(contentsOf: text, at: at)
            return true
        }
        guard set("ele", w.point.ele.map { String(format: "%.2f", $0) }), set("time", w.point.time.map(esc)),
              set("name", w.name.isEmpty ? nil : esc(w.name)), set("desc", w.desc.isEmpty ? nil : esc(w.desc)), set("sym", w.sym.isEmpty ? nil : esc(w.sym)) else { return nil }
        // the program's own marker attributes inside <extensions>
        guard let kids = children(of: el) else { return nil }
        let own = w.extensionsXML().replacingOccurrences(of: "<extensions>", with: "").replacingOccurrences(of: "</extensions>", with: "")
        if let ext = kids.first(where: { $0.tag == "extensions" }) {
            let old = String(el[ext.range])
            guard let parts = children(of: old) else { return nil }
            var inner = old
            for c in parts.reversed() where ["micon", "mcolor", "msize"].contains(where: { c.tag == "\(GPXIconTag.prefix):\($0)" }) { inner.removeSubrange(c.range) }
            if own.isEmpty, children(of: inner)?.isEmpty == true { inner = "" }
            else if !own.isEmpty {
                if inner.hasSuffix("/>") { inner = "<extensions>\(own)</extensions>" }
                else if let e = inner.range(of: "</", options: .backwards) { inner.insert(contentsOf: own, at: e.lowerBound) }
            }
            el.replaceSubrange(ext.range, with: inner)
        } else if !own.isEmpty, !set("extensions", own) { return nil }
        return move(0, lat: w.point.lat, lon: w.point.lon, in: el, checked: false)
    }
}
