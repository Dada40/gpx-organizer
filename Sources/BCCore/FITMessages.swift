import Foundation

/// The messages of a Garmin FIT file, one after the other (without the meaning of their fields).
enum FITMessages {
    struct Message {
        let global: Int                                 // kind of message: 0 file_id, 18 session, 20 record …
        let fields: [(num: Int, size: Int)]
        let big: Bool
        let start: Int                                  // place of the first field
    }

    /// Calls `visit` for every data message until it returns false or the data end (also in the middle of a file that is not complete).
    static func walk(_ b: [UInt8], _ visit: (Message) -> Bool) {
        guard b.count > 14, b[0] >= 12, b[0] <= 16, b[8] == 0x2E, b[9] == 0x46, b[10] == 0x49, b[11] == 0x54 else { return }           // ".FIT"
        let size = Int(b[4]) | Int(b[5]) << 8 | Int(b[6]) << 16 | Int(b[7]) << 24
        let end = size > 0 ? min(b.count, Int(b[0]) + size) : b.count                // (0: the recording was not finished properly)
        var defs: [(big: Bool, global: Int, fields: [(num: Int, size: Int)], total: Int)?] = Array(repeating: nil, count: 16)
        var p = Int(b[0])
        while p < end {
            let h = b[p]; p += 1
            if h & 0xC0 == 0x40 {                                       // definition
                guard p + 5 <= end else { return }
                let big = b[p + 1] == 1, n = Int(b[p + 4])
                let global = big ? Int(b[p + 2]) << 8 | Int(b[p + 3]) : Int(b[p + 3]) << 8 | Int(b[p + 2])
                p += 5
                guard p + 3 * n <= end else { return }
                let fields = (0..<n).map { (num: Int(b[p + $0 * 3]), size: Int(b[p + $0 * 3 + 1])) }
                p += 3 * n
                var total = fields.reduce(0) { $0 + $1.size }
                if h & 0x20 != 0 {                                      // developer fields: only their sizes matter
                    guard p < end else { return }
                    let m = Int(b[p]); p += 1
                    guard p + 3 * m <= end else { return }
                    for i in 0..<m { total += Int(b[p + i * 3 + 1]) }
                    p += 3 * m
                }
                defs[Int(h & 0x0F)] = (big, global, fields, total)
                continue
            }
            guard let d = defs[Int(h & 0x80 != 0 ? h >> 5 & 0x03 : h & 0x0F)], p + d.total <= end else { return }
            if !visit(Message(global: d.global, fields: d.fields, big: d.big, start: p)) { return }
            p += d.total
        }
    }

    /// The value of a field with four bytes; nil when the message does not have it or the device left it empty.
    static func uint32(_ num: Int, of m: Message, in b: [UInt8]) -> UInt32? {
        var o = m.start
        for f in m.fields {
            if f.num == num, f.size == 4 {
                let v = (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(b[o + (m.big ? $1 : 3 - $1)]) }
                return v == 0xFFFF_FFFF ? nil : v
            }
            o += f.size
        }
        return nil
    }

    /// The length of an activity in metres as the device shows it; nil when it did not measure any (for example on an indoor trainer).
    static func length(_ data: Data) -> Double? {
        let b = [UInt8](data)
        var sum = 0.0, last = 0.0
        walk(b) { m in
            if m.global == 18, let v = uint32(9, of: m, in: b) { sum += Double(v) / 100 }              // one session for each sport
            else if m.global == 20, let v = uint32(5, of: m, in: b) { last = max(last, Double(v) / 100) }   // no session: the recording was broken off
            return true
        }
        let d = sum > 0 ? sum : last
        return d > 0 ? d : nil
    }
}
