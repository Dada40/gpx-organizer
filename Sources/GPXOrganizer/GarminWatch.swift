import SwiftUI
import AppKit
import IOKit
#if APPSTORE
import IOKit.usb
#else
import IOUSBHost
#endif
import BCCore

// Reads the activity files (FIT) straight from a Garmin watch connected by USB.
// Newer Garmin watches do not show up as a drive but speak MTP ("Media Transfer Protocol"), which macOS cannot mount.
// This is a small MTP client on top of IOUSBHost. The watch is only READ: nothing on it is changed or deleted.

// what the watch sends is read with bounds: a short or garbled answer gives 0, it never reads beyond the data
private func byte(_ d: Data, _ o: Int) -> Int { o >= 0 && o < d.count ? Int(d[d.startIndex + o]) : 0 }
private func le16(_ d: Data, _ o: Int) -> Int { byte(d, o) | byte(d, o + 1) << 8 }
private func le32(_ d: Data, _ o: Int) -> Int { le16(d, o) | le16(d, o + 2) << 16 }
private func put16(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }
private func put32(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255), UInt8(v >> 16 & 255), UInt8(v >> 24 & 255)] }

enum MTPError: LocalizedError {
    case noDevice
    case busy(UsbHolder?)          // the program that has the device, if macOS tells it
    case cancelled
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .noDevice: return L("No Garmin device found. Connect it with a USB data cable (not a charging-only cable); on a bike computer wake the screen and choose the USB mode if it asks.\n\n") + GarminVolume.diagnostics()
        case .busy(let h?): return L("“%@” is using the device. Only one program at a time can do that: quit it and try again.", h.name)
        case .busy: return L("Another program is using the device, for example Garmin Express, Garmin BaseCamp or a program for MTP devices. Quit it and try again.")
        case .cancelled: return L("Cancelled.")
        case .failed(let m): return m
        }
    }
}

struct WatchFile: Identifiable {
    let id: Int              // MTP object handle
    let name: String
    let size: Int
    let start: Date?         // from the file name (local time)
    var url: URL? = nil      // device that shows up as a drive (Edge …): the file on that drive
}

final class MTPClient {
#if APPSTORE
    // SANDBOX VERSION: the App Sandbox only allows the old USB interface (IOUSBLib), not IOUSBHost.
    private typealias DevPtr = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface182>?>
    private typealias IntfPtr = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface190>?>
    private var dev: DevPtr?
    private var intf: IntfPtr?
    private var pipeIn: UInt8 = 0
    private var pipeOut: UInt8 = 0
#else
    private var dev: IOUSBHostDevice?
    private var intf: IOUSBHostInterface?
    private var bin: IOUSBHostPipe?
    private var bout: IOUSBHostPipe?
#endif
    private var tid = 0

    /// All work on the USB connection of the watch (reading, sending, closing) runs one after the other on this queue: a second
    /// session opened while the first is still open would never be answered by the watch.
    static let usbQueue = DispatchQueue(label: "garmin.usb", qos: .userInitiated)

    /// "Another program uses the device": the system's code is a negative number as Int32 (0xE00002C5) and a large positive one as UInt32;
    /// both spellings are accepted (converting the negative number to an unsigned type would stop the program).
    static func isExclusiveAccess(_ error: Error) -> Bool {
        let c = (error as NSError).code
        return c == Int(Int32(bitPattern: UInt32(bitPattern: kIOReturnExclusiveAccess))) || c == Int(UInt32(bitPattern: kIOReturnExclusiveAccess))
    }

    /// What the Garmin device on the USB port is at the moment.
    enum Attached { case none, starting, transfer }

    /// A watch first reports itself in Garmin's own mode (product 0003, a vendor-specific device that does not speak MTP). Only when no program
    /// of Garmin has talked to it for about 43 seconds after it was plugged in, it disconnects by itself and comes back as an MTP device
    /// (another product number). Until then nothing can be read, whatever is sent to it.
    static func attached() -> Attached {
        let m = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        m["IOPropertyMatch"] = ["idVendor": 0x091E]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, m as CFDictionary, &it) == KERN_SUCCESS else { return .none }
        defer { IOObjectRelease(it) }
        var found = Attached.none
        while case let svc = IOIteratorNext(it), svc != 0 {
            defer { IOObjectRelease(svc) }
            func number(_ key: String) -> Int? { IORegistryEntryCreateCFProperty(svc, key as CFString, nil, 0)?.takeRetainedValue() as? Int }
            if number("idProduct") == garminModeProduct, number("bDeviceClass") == 0xFF { if found == .none { found = .starting } } else { found = .transfer }
        }
        return found
    }
    static let garminModeProduct = 0x0003

    /// A Garmin device that is (or becomes) a drive: bike computers (Edge). It has a mass storage interface.
    static func isDrive() -> Bool {
        let m = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
        m["IOPropertyMatch"] = ["idVendor": 0x091E, "bInterfaceClass": 8]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, m as CFDictionary, &it) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(it) }
        let svc = IOIteratorNext(it)
        if svc != 0 { IOObjectRelease(svc) }
        return svc != 0
    }

    /// Is a Garmin device connected by USB?
    static func devicePresent() -> Bool { attached() != .none }

    /// A watch (no drive) is connected: then no drive has to be searched. That could take long (a network drive that does not answer) or wait
    /// for the question of macOS whether the program may read the drives, and meanwhile another program would take the watch.
    static func watchPresent() -> Bool { devicePresent() && !isDrive() }

    /// A note that somebody waits for the watch no longer (the window was closed).
    final class Cancel: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
        func set() { lock.lock(); v = true; lock.unlock() }
    }

    /// Connects to the watch. Waits while it is still in Garmin's own mode, and takes it at once when it has changed to file transfer: programs
    /// for MTP devices often start by themselves at that moment as well and keep it for themselves a little later.
    /// `waiting` is called (on the calling thread) with the seconds waited so far, and with the program that has the watch for a longer time
    /// meanwhile (as long as software of Garmin talks to it, it may stay in its own mode).
    static func connect(cancel: Cancel, waiting: (Int, UsbHolder?) -> Void) throws -> MTPClient {
        let start = Date()
        var away: Date?                        // the device is gone for a moment while it changes its mode
        var told = -1, busySince: Date?, failures = 0
        var holder: UsbHolder?, held = 0                // in the mode of Garmin: who has the watch, and for how many seconds in a row
        while true {
            if cancel.isSet { throw MTPError.cancelled }
            let sec = Int(Date().timeIntervalSince(start))
            switch attached() {
            case .none:
                if told < 0 { throw MTPError.noDevice }
                if away == nil { away = Date() }
                if Date().timeIntervalSince(away!) > 8 { throw MTPError.noDevice }
            case .starting:
                away = nil
                if sec != told {
                    told = sec
                    let h = UsbHolder.current()          // (some programs only look at it for an instant)
                    if h != nil, h == holder { held += 1 } else { holder = h; held = 0 }
                    waiting(sec, held >= 2 ? holder : nil)
                }
                if sec > 120 {
                    if held >= 2 { throw MTPError.busy(holder) }
                    throw MTPError.failed(L("The watch has not changed to file transfer. Quit other programs that may be using it (for example Garmin Express or Garmin BaseCamp), unplug it, wait a few seconds and plug it in again."))
                }
            case .transfer:
                away = nil
                let attempt = Date()
                do {
                    // a service of the system gives a device back when it is asked to; an application is not disturbed
                    let c = try MTPClient(seize: busySince != nil && UsbHolder.current()?.isApp == false)
                    do { try c.openSession(); return c } catch { c.close(); throw error }
                } catch MTPError.busy(let h) {
                    // another program looks at the device just now: it may let go of it in a moment
                    if busySince == nil { busySince = Date() }
                    if Date().timeIntervalSince(busySince!) > 3 { throw MTPError.busy(h ?? UsbHolder.current()) }
                    usleep(300_000)
                } catch {
                    // just after the change of the mode the first attempt may come too early
                    failures += 1
                    if failures > 3 || Date().timeIntervalSince(attempt) > 5 { throw error }
                    usleep(500_000)
                }
            }
            usleep(50_000)
        }
    }

#if APPSTORE
    private static func uuid(_ b: [UInt8]) -> CFUUID {
        CFUUIDCreateWithBytes(nil, b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
    }
    private static let plugInID = uuid([0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4, 0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F])
    private static let deviceType = uuid([0x9d, 0xc7, 0xb7, 0x80, 0x9e, 0xc0, 0x11, 0xD4, 0xa5, 0x4f, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61])
    private static let interfaceType = uuid([0x2d, 0x97, 0x86, 0xc6, 0x9e, 0xf3, 0x11, 0xD4, 0xad, 0x51, 0x00, 0x0a, 0x27, 0x05, 0x28, 0x61])
    private static let deviceIID = uuid([0x15, 0x2f, 0xc4, 0x96, 0x48, 0x91, 0x11, 0xD5, 0x9d, 0x52, 0x00, 0x0a, 0x27, 0x80, 0x1e, 0x86])      // IOUSBDeviceInterface182
    private static let interfaceIID = uuid([0x8f, 0xdb, 0x84, 0x55, 0x74, 0xa6, 0x11, 0xD6, 0x97, 0xb1, 0x00, 0x30, 0x65, 0xd3, 0x60, 0x8e])   // IOUSBInterfaceInterface190

    /// The COM-style interface of a USB service (device or interface) from the old IOUSBLib.
    private static func queryInterface(_ svc: io_service_t, type: CFUUID, iid: CFUUID) throws -> UnsafeMutableRawPointer {
        var plug: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let kr = IOCreatePlugInInterfaceForService(svc, type, plugInID, &plug, &score)
        guard kr == KERN_SUCCESS, let plug, let vt = plug.pointee else {
            if kr == kIOReturnExclusiveAccess { throw MTPError.busy(UsbHolder.current()) }
            throw MTPError.failed(L("The watch could not be opened: %@", "IOCreatePlugInInterfaceForService \(String(kr, radix: 16))"))
        }
        var raw: LPVOID?
        _ = vt.pointee.QueryInterface(plug, CFUUIDGetUUIDBytes(iid), &raw)
        IODestroyPlugInInterface(plug)
        guard let raw else { throw MTPError.failed(L("The watch could not be opened: %@", "QueryInterface")) }
        return raw
    }

    init(seize: Bool = false) throws {
        let m = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        m["IOPropertyMatch"] = ["idVendor": 0x091E]                 // Garmin
        var it: io_iterator_t = 0
        IOServiceGetMatchingServices(kIOMainPortDefault, m as CFDictionary, &it)
        let svc = IOIteratorNext(it)
        IOObjectRelease(it)
        guard svc != 0 else { throw MTPError.noDevice }
        defer { IOObjectRelease(svc) }
        let d = try Self.queryInterface(svc, type: Self.deviceType, iid: Self.deviceIID).assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface182>?.self)
        dev = d
        var kr = d.pointee!.pointee.USBDeviceOpenSeize(d)
        if kr != KERN_SUCCESS { kr = d.pointee!.pointee.USBDeviceOpen(d) }
        guard kr == KERN_SUCCESS else {
            close()
            if kr == kIOReturnExclusiveAccess { throw MTPError.busy(UsbHolder.current()) }
            throw MTPError.failed(L("The watch could not be opened: %@", "USBDeviceOpen \(String(UInt32(bitPattern: kr), radix: 16))"))
        }
        kr = d.pointee!.pointee.SetConfiguration(d, 1)
        guard kr == KERN_SUCCESS else {
            close()
            throw MTPError.failed(L("The watch could not be opened: %@", "SetConfiguration \(String(UInt32(bitPattern: kr), radix: 16))"))
        }
        // the interface appears a moment after the configuration: the first one with a bulk pipe in each direction
        var req = IOUSBFindInterfaceRequest(bInterfaceClass: 0xFFFF, bInterfaceSubClass: 0xFFFF, bInterfaceProtocol: 0xFFFF, bAlternateSetting: 0xFFFF)
        var found = false
        for _ in 0..<20 where !found {
            var it2: io_iterator_t = 0
            guard d.pointee!.pointee.CreateInterfaceIterator(d, &req, &it2) == KERN_SUCCESS else { usleep(150_000); continue }
            while case let isvc = IOIteratorNext(it2), isvc != 0 {
                defer { IOObjectRelease(isvc) }
                guard let raw = try? Self.queryInterface(isvc, type: Self.interfaceType, iid: Self.interfaceIID) else { continue }
                let i = raw.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBInterfaceInterface190>?.self)
                var ok = i.pointee!.pointee.USBInterfaceOpenSeize(i)
                if ok != KERN_SUCCESS { ok = i.pointee!.pointee.USBInterfaceOpen(i) }
                guard ok == KERN_SUCCESS else { _ = i.pointee!.pointee.Release(i); continue }
                var n: UInt8 = 0
                _ = i.pointee!.pointee.GetNumEndpoints(i, &n)
                var pin: UInt8 = 0, pout: UInt8 = 0
                if n > 0 {
                    for pipe in 1...n {
                        var dir: UInt8 = 0, num: UInt8 = 0, type: UInt8 = 0, interval: UInt8 = 0
                        var maxPacket: UInt16 = 0
                        if i.pointee!.pointee.GetPipeProperties(i, pipe, &dir, &num, &type, &maxPacket, &interval) == KERN_SUCCESS, type == 2 {   // bulk
                            if dir == 1 { pin = pipe } else if dir == 0 { pout = pipe }
                        }
                    }
                }
                if pin != 0 && pout != 0 { intf = i; pipeIn = pin; pipeOut = pout; found = true; break }
                _ = i.pointee!.pointee.USBInterfaceClose(i); _ = i.pointee!.pointee.Release(i)
            }
            IOObjectRelease(it2)
            if !found { usleep(150_000) }
        }
        guard found else { close(); throw MTPError.failed(L("The watch does not offer a file transfer interface.")) }
    }

    func close() {
        if intf != nil { _ = try? transact(0x1003, [1]) }           // CloseSession
        if let i = intf { _ = i.pointee!.pointee.USBInterfaceClose(i); _ = i.pointee!.pointee.Release(i) }
        if let d = dev { _ = d.pointee!.pointee.USBDeviceClose(d); _ = d.pointee!.pointee.Release(d) }
        intf = nil; dev = nil; pipeIn = 0; pipeOut = 0
    }

    private func write(_ bytes: [UInt8]) throws {
        guard let intf, pipeOut != 0 else { throw MTPError.failed(L("The watch is not connected.")) }
        var data = bytes
        func send() -> IOReturn { data.withUnsafeMutableBytes { intf.pointee!.pointee.WritePipeTO(intf, pipeOut, $0.baseAddress, UInt32(bytes.count), 15_000, 15_000) } }
        var kr = send()
        if kr != KERN_SUCCESS {                                      // a stalled pipe is cleared and the transfer tried once more
            _ = intf.pointee!.pointee.ClearPipeStallBothEnds(intf, pipeOut)
            kr = send()
            if kr != KERN_SUCCESS {
                throw MTPError.failed(L("Sending to the device failed: %@ (%@ %@, %@ bytes).", "WritePipe", "IOKit", "\(String(UInt32(bitPattern: kr), radix: 16))", "\(bytes.count)"))
            }
        }
    }

    private func read(_ size: Int) throws -> Data {
        guard let intf, pipeIn != 0 else { throw MTPError.failed(L("The watch is not connected.")) }
        var buf = [UInt8](repeating: 0, count: size)
        var n = UInt32(size)
        let kr = buf.withUnsafeMutableBytes { intf.pointee!.pointee.ReadPipeTO(intf, pipeIn, $0.baseAddress, &n, 20_000, 20_000) }
        guard kr == KERN_SUCCESS else {
            _ = intf.pointee!.pointee.ClearPipeStallBothEnds(intf, pipeIn)
            throw MTPError.failed(L("Sending to the device failed: %@ (%@ %@, %@ bytes).", "ReadPipe", "IOKit", "\(String(UInt32(bitPattern: kr), radix: 16))", "\(size)"))
        }
        return Data(buf[0..<Int(n)])
    }

#else
    init(seize: Bool = false) throws {
        let m = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        m["IOPropertyMatch"] = ["idVendor": 0x091E]                 // Garmin
        var it: io_iterator_t = 0
        IOServiceGetMatchingServices(kIOMainPortDefault, m as CFDictionary, &it)
        let svc = IOIteratorNext(it)
        IOObjectRelease(it)
        guard svc != 0 else { throw MTPError.noDevice }
        do {
            let d = try IOUSBHostDevice(__ioService: svc, options: seize ? [.deviceSeize] : [], queue: nil, interestHandler: nil)
            dev = d
            try d.__configure(withValue: 1, matchInterfaces: true)
        } catch {
            dev?.destroy(); dev = nil
            if Self.isExclusiveAccess(error) { throw MTPError.busy(UsbHolder.current()) }
            throw MTPError.failed(L("The watch could not be opened: %@", "\(error.localizedDescription)"))
        }
        // the interface appears a moment after the configuration
        var isvc: io_service_t = 0
        for _ in 0..<20 {
            let im = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
            im["IOPropertyMatch"] = ["idVendor": 0x091E]
            var it2: io_iterator_t = 0
            IOServiceGetMatchingServices(kIOMainPortDefault, im as CFDictionary, &it2)
            isvc = IOIteratorNext(it2)
            IOObjectRelease(it2)
            if isvc != 0 { break }
            usleep(150_000)
        }
        guard isvc != 0 else { dev?.destroy(); dev = nil; throw MTPError.failed(L("The watch does not offer a file transfer interface.")) }
        do {
            let i = try IOUSBHostInterface(__ioService: isvc, options: seize ? [.deviceSeize] : [], queue: nil, interestHandler: nil)
            intf = i
            bin = try i.copyPipe(withAddress: 0x81)
            bout = try i.copyPipe(withAddress: 0x03)
        } catch {
            intf?.destroy(); dev?.destroy(); intf = nil; dev = nil
            if Self.isExclusiveAccess(error) { throw MTPError.busy(UsbHolder.current()) }
            throw MTPError.failed(L("The transfer interface of the watch could not be opened: %@", "\(error.localizedDescription)"))
        }
    }

    func close() {
        _ = try? transact(0x1003, [1])           // CloseSession
        intf?.destroy(); dev?.destroy()
        intf = nil; dev = nil; bin = nil; bout = nil
    }

    private func write(_ bytes: [UInt8]) throws {
        guard let bout else { throw MTPError.failed(L("The watch is not connected.")) }
        let d = NSMutableData(bytes: bytes, length: bytes.count)
        var n = 0
        do { try bout.__sendIORequest(with: d, bytesTransferred: &n, completionTimeout: 15) }
        catch {
            // a stalled pipe (the device refused the last transfer) is cleared and the transfer tried once more
            try? bout.clearStall()
            n = 0
            do { try bout.__sendIORequest(with: d, bytesTransferred: &n, completionTimeout: 15) }
            catch let e2 as NSError {
                throw MTPError.failed(L("Sending to the device failed: %@ (%@ %@, %@ bytes).", "\(e2.localizedDescription)", "\(e2.domain)", "\(e2.code)", "\(bytes.count)"))
            }
        }
    }

    private func read(_ size: Int) throws -> Data {
        guard let bin else { throw MTPError.failed(L("The watch is not connected.")) }
        let d = NSMutableData(length: size)!
        var n = 0
        try bin.__sendIORequest(with: d, bytesTransferred: &n, completionTimeout: 20)
        return Data(bytes: d.bytes, count: n)
    }

#endif

    /// One MTP transaction: (response code, data payload).
    func transact(_ code: Int, _ params: [Int] = []) throws -> (code: Int, data: Data) {
        tid += 1
        var cmd = put32(12 + params.count * 4) + put16(1) + put16(code) + put32(tid)
        for p in params { cmd += put32(p) }
        try write(cmd)
        var payload = Data()
        func next() throws -> Data { var b = Data(); while b.isEmpty { b = try read(256 * 1024) }; return b }     // a zero-length packet may come first
        var buf = try next()
        var stale = 0
        while true {
            guard buf.count >= 12 else { throw MTPError.failed(L("Unexpected answer from the watch (%@ bytes).", "\(buf.count)")) }
            let len = le32(buf, 0), type = le16(buf, 4), rc = le16(buf, 6)
            // an answer to an earlier request (left over from a transfer that was interrupted) is dropped
            if le32(buf, 8) != tid, stale < 8 { stale += 1; buf = try next(); continue }
            if type == 2 {
                payload.append(buf.subdata(in: (buf.startIndex + 12)..<(buf.startIndex + max(12, min(buf.count, len == 0xFFFF_FFFF ? buf.count : len)))))
                var total = buf.count
                while len != 0xFFFF_FFFF, total < len {
                    let more = try read(256 * 1024)
                    if more.isEmpty { continue }
                    payload.append(more.prefix(len - total))
                    total += more.count
                }
                buf = try next()
                continue
            }
            guard type == 3 else { throw MTPError.failed(L("Unexpected message type %@ from the watch.", "\(type)")) }
            return (rc, payload)
        }
    }

    func openSession() throws {
        var r = try transact(0x1002, [1])
        if r.code != 0x2001 && r.code != 0x201E {
            // a session left open by an interrupted transfer: close it and ask again once
            _ = try? transact(0x1003, [1])
            r = try transact(0x1002, [1])
        }
        if r.code != 0x2001 && r.code != 0x201E { throw MTPError.failed(L("The watch refused the session (code %@).", "\(String(r.code, radix: 16))")) }   // OK or SessionAlreadyOpen
    }

    func storageIDs() throws -> [Int] {
        let d = try transact(0x1004).data
        guard d.count >= 4 else { return [] }
        return (0..<min(le32(d, 0), (d.count - 4) / 4)).map { le32(d, 4 + $0 * 4) }
    }

    struct Entry { let handle: Int; let name: String; let isFolder: Bool; let size: Int }

    private func ptpString(_ d: Data, _ o: inout Int) -> String {
        guard o < d.count else { return "" }
        let n = Int(d[d.startIndex + o]); o += 1
        var u: [UInt16] = []
        for i in 0..<n where o + i * 2 + 1 < d.count { u.append(UInt16(d[d.startIndex + o + i * 2]) | UInt16(d[d.startIndex + o + i * 2 + 1]) << 8) }
        o += n * 2
        if u.last == 0 { u.removeLast() }
        return String(decoding: u, as: UTF16.self)
    }

    /// Objects directly inside a folder (parent 0xFFFFFFFF = the root of the storage).
    func children(storage: Int, parent: Int, progress: ((Int, Int) -> Void)? = nil) throws -> [Entry] {
        let kids = try transact(0x1007, [storage, 0, parent]).data
        guard kids.count >= 4 else { return [] }
        let c = min(le32(kids, 0), (kids.count - 4) / 4)
        var out: [Entry] = []
        for i in 0..<c {
            let h = le32(kids, 4 + i * 4)
            let r = try transact(0x1008, [h])
            guard r.code == 0x2001, r.data.count > 53 else { continue }
            var off = 52
            let name = ptpString(r.data, &off)
            out.append(Entry(handle: h, name: name, isFolder: le16(r.data, 4) == 0x3001, size: le32(r.data, 8)))
            if i % 20 == 0 { progress?(i, c) }
        }
        return out
    }

    func download(_ handle: Int) throws -> Data {
        let r = try transact(0x1009, [handle])
        guard r.code == 0x2001 else { throw MTPError.failed(L("The watch could not deliver the file (code %@).", "\(String(r.code, radix: 16))")) }
        return r.data
    }

    /// Sends a new file into a folder of the device (never replaces or deletes anything).
    func upload(name: String, data: Data, storage: Int, parent: Int) throws {
        // 1. SendObjectInfo: the description of the new object
        var info: [UInt8] = []
        info += put32(storage) + put16(0x3000) + put16(0) + put32(data.count)       // storage, format (undefined), protection, size
        info += put16(0) + put32(0) + put32(0) + put32(0)                            // thumbnail: none
        info += put32(0) + put32(0) + put32(0)                                       // image size / depth: none
        info += put32(parent) + put16(0) + put32(0) + put32(0)                       // parent, association, sequence
        let u = Array(name.utf16) + [0]
        info.append(UInt8(u.count))
        for c in u { info += put16(Int(c)) }
        info += [0, 0, 0]                                                            // capture date, modification date, keywords: empty strings
        let r = try transactSend(0x100C, [storage, parent], Data(info))
        guard r == 0x2001 else { throw MTPError.failed(L("The device did not accept “%@” (code %@).", "\(name)", "\(String(r, radix: 16))") ) }
        // 2. SendObject: the contents
        let r2 = try transactSend(0x100D, [], data)
        guard r2 == 0x2001 else { throw MTPError.failed(L("The device did not take the contents of “%@” (code %@).", "\(name)", "\(String(r2, radix: 16))") ) }
    }

    /// One MTP transaction with a data phase to the device; returns the response code.
    private func transactSend(_ code: Int, _ params: [Int], _ payload: Data) throws -> Int {
        tid += 1
        var cmd = put32(12 + params.count * 4) + put16(1) + put16(code) + put32(tid)
        for p in params { cmd += put32(p) }
        try write(cmd)
        // the header of the data container goes out on its own, then the contents: Garmin devices do not answer when both come in one transfer
        try write(put32(12 + payload.count) + put16(2) + put16(code) + put32(tid))
        var off = 0
        while off < payload.count {
            let n = min(64 * 1024, payload.count - off)
            try write([UInt8](payload.subdata(in: (payload.startIndex + off)..<(payload.startIndex + off + n))))
            off += n
        }
        if payload.count > 0, payload.count % 512 == 0 { try write([]) }       // a transfer that ends exactly on a packet boundary needs an empty packet
        let b = try readResponse()
        return b
    }

    private func readResponse() throws -> Int {
        var buf = Data()
        while buf.isEmpty { buf = try read(256 * 1024) }
        guard buf.count >= 12 else { throw MTPError.failed(L("Unexpected answer from the device.")) }
        // (a response to a send has no data phase)
        return le16(buf, 6)
    }

    /// Finds the folder GARMIN/Activity on one of the storages: (storage, handle of Activity).
    /// Finds GARMIN/NewFiles (where the device picks up new courses): (storage, handle).
    func findNewFilesFolder() throws -> (Int, Int)? {
        for sid in try storageIDs() {
            guard let g = try children(storage: sid, parent: 0xFFFF_FFFF).first(where: { $0.isFolder && $0.name.uppercased() == "GARMIN" }) else { continue }
            if let a = try children(storage: sid, parent: g.handle).first(where: { $0.isFolder && $0.name.lowercased() == "newfiles" }) { return (sid, a.handle) }
        }
        return nil
    }

    /// What the device shows at its top level (for the message when the expected folders are missing).
    func describeRoot() -> String {
        var out: [String] = []
        for sid in (try? storageIDs()) ?? [] {
            let top = (try? children(storage: sid, parent: 0xFFFF_FFFF)) ?? []
            out.append("Storage \(sid): " + (top.isEmpty ? "(empty)" : top.map { $0.name }.joined(separator: ", ")))
            if let g = top.first(where: { $0.isFolder && $0.name.uppercased() == "GARMIN" }) {
                out.append("GARMIN: " + ((try? children(storage: sid, parent: g.handle)) ?? []).map { $0.name }.joined(separator: ", "))
            }
        }
        return out.joined(separator: "\n")
    }

    func findActivityFolder() throws -> (Int, Int)? {
        for sid in try storageIDs() {
            guard let g = try children(storage: sid, parent: 0xFFFF_FFFF).first(where: { $0.isFolder && $0.name.uppercased() == "GARMIN" }) else { continue }
            if let a = try children(storage: sid, parent: g.handle).first(where: { $0.isFolder && ["activity", "activities"].contains($0.name.lowercased()) }) { return (sid, a.handle) }
        }
        return nil
    }
}

/// The result of the search for a drive, made in the background.
private final class DriveSearch: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false, value: (volume: GarminVolume, files: [WatchFile])?
    func finish(_ v: (volume: GarminVolume, files: [WatchFile])?) { lock.lock(); value = v; done = true; lock.unlock() }
    var isDone: Bool { lock.lock(); defer { lock.unlock() }; return done }
    var result: (volume: GarminVolume, files: [WatchFile])? { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: Session (all USB work runs on one background queue)

@MainActor
final class WatchSession: ObservableObject {
    enum Phase: Equatable { case idle, working(String), ready, failed(String), busy }
    @Published var phase: Phase = .idle
    @Published var files: [WatchFile] = []
    @Published var volume: GarminVolume?            // device that shows up as a drive (Edge …)
    @Published var holder: UsbHolder?               // the program that has the watch
    private(set) var started = Date()
    private(set) var missing = false                // no device was found: it connects by itself as soon as one is plugged in
    private let queue = MTPClient.usbQueue
    private var client: MTPClient?                 // (only on the USB queue)
    private var storage = 0
    private var cancel = MTPClient.Cancel()
    private(set) var closed = false                 // the window is gone: nothing is connected any more

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { do { cont.resume(returning: try work()) } catch { cont.resume(throwing: error) } }
        }
    }

    nonisolated static func startDate(_ name: String) -> Date? {
        // "2026-11-13-07-01-09.fit": local time of the watch
        let n = name.split(whereSeparator: { "-.".contains($0) }).compactMap { Int($0) }
        guard n.count >= 6 else { return nil }
        var c = DateComponents(); c.year = n[0]; c.month = n[1]; c.day = n[2]; c.hour = n[3]; c.minute = n[4]; c.second = n[5]
        return Calendar.current.date(from: c)
    }

    func connect() async {
        kept = [:]; keptSize = 0                     // (the numbers of the files may be others now)
        phase = .working(L("Looking for the device …")); missing = false; holder = nil; started = Date()
        // a device that shows up as a drive (Edge bike computers): read the files straight from it
        // (off the main thread: a drive can be slow, and a network drive that is gone may not answer for a long time)
        #if APPSTORE
        if !MTPClient.watchPresent() { GarminVolume.ensureAccess() }
        #endif
        // (a watch that is plugged in meanwhile ends the waiting: macOS may be asking whether the program may read the drives)
        let found = DriveSearch()
        DispatchQueue.global(qos: .userInitiated).async {
            found.finish(MTPClient.watchPresent() ? nil : GarminVolume.find().first(where: { $0.activityFolder != nil }).map { ($0, $0.activities()) })
        }
        while !found.isDone, !MTPClient.watchPresent() { try? await Task.sleep(nanoseconds: 50_000_000); if closed || Task.isCancelled { return } }
        if closed { return }
        if let drive = found.result {
            volume = drive.volume
            files = drive.files
            phase = .ready
            return
        }
        volume = nil
        cancel.set()                                // (an earlier attempt that still waits)
        let mine = MTPClient.Cancel()
        cancel = mine
        do {
            let (list, sid): ([WatchFile], Int) = try await run { [self] in
                client?.close(); client = nil
                let c = try MTPClient.connect(cancel: mine) { sec, other in
                    DispatchQueue.main.async {
                        guard !mine.isSet else { return }
                        if self.holder != other { self.holder = other }
                        self.phase = .working(L("The watch is changing to file transfer. This takes about 45 seconds after plugging it in … (%@ s)", "\(sec)"))
                    }
                }
                client = c
                DispatchQueue.main.async { if !mine.isSet { self.phase = .working(L("Reading the list of activities …")) } }
                guard let (sid, act) = try c.findActivityFolder() else { throw MTPError.failed(L("The folder GARMIN/Activity (or Activities) was not found on the device.\n\n") + c.describeRoot()) }
                let entries = try c.children(storage: sid, parent: act)
                let files = entries.filter { !$0.isFolder && $0.name.lowercased().hasSuffix(".fit") }
                    .map { WatchFile(id: $0.handle, name: $0.name, size: $0.size, start: Self.startDate($0.name)) }
                    .sorted { $0.name > $1.name }
                return (files, sid)
            }
            storage = sid
            holder = nil
            files = list
            phase = .ready
        } catch MTPError.cancelled {
        } catch MTPError.busy(let h) {
            guard !mine.isSet else { return }
            holder = h
            phase = .busy
        } catch {
            guard !mine.isSet else { return }
            if case MTPError.noDevice = error { missing = true }
            phase = .failed(error.localizedDescription)
        }
    }

    private var kept: [Int: Data] = [:], keptSize = 0               // files that were read for their length: not fetched again when they are downloaded

    func fetch(_ f: WatchFile, keep: Bool = false) async throws -> Data {
        if let u = f.url { return try await Task.detached { try Data(contentsOf: u) }.value }
        if let d = kept[f.id] { if !keep { kept[f.id] = nil; keptSize -= d.count }; return d }
        let d = try await run { [self] in
            guard let c = client else { throw MTPError.failed(L("The watch is not connected.")) }
            return try c.download(f.id)
        }
        if keep, keptSize + d.count < 100_000_000 { kept[f.id] = d; keptSize += d.count }
        return d
    }

    func close() {
        closed = true
        kept = [:]
        cancel.set()
        queue.async { [self] in client?.close(); client = nil }          // on the USB queue: after a connection still being made
    }
}

// MARK: Sheet

struct GarminImportSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = WatchSession()
    @StateObject private var state = ImportState()

    final class ImportState: ObservableObject {
        @Published var onDisk: [Int: RecordingMatch.Match] = [:]         // by the number of the file on the watch
        @Published var compared = false                                  // the files on disk were looked through
        @Published var lengths: [Int: Double] = [:]                      // metres, 0: the device did not measure any
        @Published var measuring = false                                 // the lengths are still being read
        @Published var chosen: Set<Int> = []
        @Published var year = 0
        @Published var onlyMissing = false
        @Published var status = ""
        @Published var busy = false
        @Published var other: UsbHolder?         // a program that was started in the meantime and reaches for the watch as well
    }

    private var target: URL { model.rootURL.appendingPathComponent("Garmin", isDirectory: true) }
    private func yearOf(_ f: WatchFile) -> Int? { f.start.map { Calendar.current.component(.year, from: $0) } }
    private var years: [Int] { Array(Set(session.files.compactMap(yearOf))).sorted(by: >) }
    private var inYear: [WatchFile] { state.year == 0 ? session.files : session.files.filter { yearOf($0) == state.year } }
    private var chosenShown: [WatchFile] { shown.filter { state.chosen.contains($0.id) } }
    private var shown: [WatchFile] { state.onlyMissing ? inYear.filter { state.onDisk[$0.id] == nil } : inYear }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.volume.map { L("Import from %@", "\($0.title)") } ?? L("Import from Garmin Device")).font(.title3.bold())
            switch session.phase {
            case .idle, .working:
                HStack { ProgressView().controlSize(.small); Text(workingText) }
                Text("The device is only read; nothing on it is changed or deleted.").font(.caption).foregroundStyle(.secondary)
                if let h = session.holder {
                    Text(L("“%@” is using the watch at the moment. As long as it does, the watch may not change to file transfer.", h.name)).font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if h.isApp { Button(L("Quit “%@”", h.name)) { h.quit() } }
                }
            case .busy:
                Text(session.holder.map { L("“%@” is using the watch.", $0.name) } ?? L("Another program is using the watch.")).font(.headline)
                Text(session.holder?.isApp == false ? L("Only one program at a time can use the watch. This one runs in the background: if it does not let go of the watch, unplug it and plug it in again.")
                     : L("Only one program at a time can use the watch. Quit the other one: the connection is then made by itself.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let h = session.holder, h.isApp { Button(L("Quit “%@”", h.name)) { h.quit() } }
                Button("Try Again") { retry(after: 0) }
            case .failed(let msg):
                Text(msg).foregroundStyle(.red)
                Button("Try Again") { retry(after: 0) }
            case .ready:
                if state.compared { list }
                else { HStack { ProgressView().controlSize(.small); Text(L("Comparing with the files in your folders …")) }; Spacer() }
            }
            if session.phase != .ready { HStack { Spacer(); Button("Close") { close() }.keyboardShortcut(.cancelAction) } }
        }
        .padding(18)
        .frame(width: 640, height: session.phase == .ready ? 560 : 240)
        .task { await start() }
        .task {                                       // (ends with the window)
            while !Task.isCancelled {
                let o = session.phase == .ready && session.volume == nil ? UsbHolder.waiting(since: session.started.addingTimeInterval(-5)) : nil
                if o != state.other { state.other = o }
                // the other program has let go of the watch (it was quit)
                if session.phase == .busy, session.holder != nil, MTPClient.attached() != .none, UsbHolder.current() == nil { Task { await start() } }
                // no device was found: as soon as one is plugged in the connection is made, without a click
                if case .failed = session.phase, session.missing {
                    let there = await Task.detached { MTPClient.watchPresent() || (MTPClient.isDrive() && !GarminVolume.find().isEmpty) }.value
                    if there, !Task.isCancelled, case .failed = session.phase { Task { await start() } }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .onDisappear { session.close() }              // the dialog was closed or changed to "send": the watch is released
    }

    private var workingText: String { if case .working(let t) = session.phase { return t }; return L("Looking for the device …") }

    private func close() { session.close(); dismiss() }

    private func retry(after: Double) {
        Task { try? await Task.sleep(nanoseconds: UInt64(after * 1e9)); await start() }
    }

    @ViewBuilder private var list: some View {
        HStack {
            Picker("Year", selection: $state.year) {
                Text("All years").tag(0)
                ForEach(years, id: \.self) { Text(String($0)).tag($0) }
            }.pickerStyle(.menu).fixedSize()
            Spacer()
            Toggle("Only missing", isOn: $state.onlyMissing).toggleStyle(.checkbox)
        }
        Text(L("%@ activities on the device, %@ not yet in your folders", "\(inYear.count)", "\(inYear.filter { state.onDisk[$0.id] == nil }.count)"))
            .font(.callout).foregroundStyle(.secondary)
        List {
            ForEach(shown) { f in
                let found = state.onDisk[f.id]?.found, here = found != nil
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(get: { state.chosen.contains(f.id) }, set: { if $0 { state.chosen.insert(f.id) } else { state.chosen.remove(f.id) } }))
                        .labelsHidden().toggleStyle(.checkbox)
                    Text(f.start.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? f.name).lineLimit(1).frame(width: 144, alignment: .leading)
                    Text(f.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text(state.lengths[f.id].map { $0 > 0 ? String(format: "%.1f km", $0 / 1000) : "–" } ?? (state.measuring ? "…" : "")).monospacedDigit().frame(width: 68, alignment: .trailing)
                        .help(state.lengths[f.id] == 0 ? L("No distance was recorded") : "")
                    Text(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)).font(.caption).foregroundStyle(.secondary).frame(width: 58, alignment: .trailing)
                    Text(found == .gpx ? L("as GPX") : here ? L("on disk") : L("missing")).font(.caption.bold()).foregroundStyle(here ? Color.secondary : Color.orange).lineLimit(1).frame(width: 82, alignment: .trailing)
                        .help(found == .gpx ? L("This ride is in your folders as a GPX file, but not as the original file of the watch. To get that as well, tick it.") : "")
                }
                .listRowBackground(here ? nil : Color.orange.opacity(0.12))
            }
        }
        .border(Color.secondary.opacity(0.3))
        HStack {
            Button(state.year == 0 ? L("Select Missing") : L("Select Missing from ") + String(state.year)) { state.chosen = Set(inYear.filter { state.onDisk[$0.id] == nil }.map(\.id)) }
            Button("Select None") { state.chosen = [] }
            Spacer()
            Text(L("Into: %@/Garmin", "\(model.rootURL.lastPathComponent)")).font(.caption).foregroundStyle(.secondary)
        }
        if !state.status.isEmpty { Text(state.status).font(.caption).foregroundStyle(.secondary) }
        if let o = state.other {
            HStack {
                Text(L("“%@” is open as well. It is not needed here and cannot use the watch at the moment.", o.name)).font(.caption).foregroundStyle(.secondary)
                Button(L("Quit “%@”", o.name)) { o.quit() }.controlSize(.small)
            }
        }
        HStack {
            Spacer()
            Button("Close") { close() }.keyboardShortcut(.cancelAction)
            Button((chosenShown.count == 1 ? L("Download 1 Activity") : L("Download %@ Activities", "\(chosenShown.count)"))) { Task { await download() } }
                .keyboardShortcut(.defaultAction).disabled(chosenShown.isEmpty || state.busy)
        }
    }

    private func start() async {
        let root = model.rootURL
        state.compared = false
        async let disk = Task.detached(priority: .userInitiated) { RecordingMatch.scan(root) }.value
        await session.connect()
        let local = await disk
        let files = session.files
        state.onDisk = await Task.detached(priority: .userInitiated) {
            // the begin of a recording: from the file itself when it lies on a drive, otherwise from its name
            RecordingMatch.match(files.map { f in .init(id: f.id, name: f.name, size: f.size, start: f.url.flatMap(RecordingMatch.fitCreated) ?? WatchSession.startDate(f.name)?.timeIntervalSince1970) }, with: local)
        }.value
        state.compared = true
        state.chosen = Set(session.files.filter { state.onDisk[$0.id] == nil }.map(\.id))
        if session.phase == .ready { await readLengths() }
    }

    /// The length is written in the recordings themselves. Those that are on disk are read there, the others one after the other from the device,
    /// the ones that the list shows first. (A download goes first; what was read for the length need not be fetched again then.)
    private func readLengths() async {
        let begun = session.started
        state.lengths = [:]; state.measuring = true
        defer { if session.started == begun { state.measuring = false } }
        func current() -> Bool { session.started == begun && session.phase == .ready && !session.closed && !Task.isCancelled }
        let local = session.files.compactMap { f in state.onDisk[f.id]?.url.map { (f.id, $0) } }
        let known = await Task.detached(priority: .userInitiated) { () -> [Int: Double] in
            var out = [Double?](repeating: nil, count: local.count)
            out.withUnsafeMutableBufferPointer { p in
                nonisolated(unsafe) let p = p
                DispatchQueue.concurrentPerform(iterations: local.count) { i in p[i] = RecordingMatch.length(of: local[i].1) ?? 0 }          // (every place is written once)
            }
            return Dictionary(zip(local.map(\.0), out.map { $0 ?? 0 }), uniquingKeysWith: { a, _ in a })
        }.value
        guard current() else { return }
        state.lengths = known
        var tried = Set<Int>(), failures = 0
        while current(), failures < 3 {
            if state.busy { try? await Task.sleep(nanoseconds: 300_000_000); continue }
            func open(_ f: WatchFile) -> Bool { state.lengths[f.id] == nil && !tried.contains(f.id) }
            guard let f = shown.first(where: open) ?? session.files.first(where: open) else { return }
            tried.insert(f.id)
            do {
                let data = try await session.fetch(f, keep: true)
                let m = await Task.detached { RecordingMatch.length(fit: data) ?? 0 }.value
                guard current() else { return }
                state.lengths[f.id] = m
                failures = 0
            } catch { failures += 1 }
        }
    }

    private func download() async {
        state.busy = true
        defer { state.busy = false }
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let todo = chosenShown            // only what the list shows right now (year and filter)
        var done = 0, failed = 0
        for f in todo {
            state.status = L("Downloading %@ of %@: %@", "\(done + failed + 1)", "\(todo.count)", "\(f.name)")
            do {
                let data = try await session.fetch(f)
                // the name comes from the watch: it must stay a plain file name inside the target folder
                var safe = f.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
                while safe.hasPrefix(".") { safe.removeFirst() }
                if safe.isEmpty { safe = "Activity \(f.id).fit" }
                var url = target.appendingPathComponent(safe)
                var n = 2
                while FileManager.default.fileExists(atPath: url.path) { url = target.appendingPathComponent((safe as NSString).deletingPathExtension + " \(n).fit"); n += 1 }
                try data.write(to: url, options: .atomic)
                if let d = f.start { try? FileManager.default.setAttributes([.modificationDate: d, .creationDate: d], ofItemAtPath: url.path) }
                state.onDisk[f.id] = .init(found: .file, url: url); state.chosen.remove(f.id)
                done += 1
            } catch { failed += 1; if failed >= 3 && done == 0 { break } }
        }
        state.status = L("%@ downloaded into “%@”", "\(done)", "\(target.lastPathComponent)") + (failed > 0 ? L(", %@ failed.", "\(failed)") : ".")
        model.reloadTree()
    }
}

/// Sheet and menu notification for the Garmin watch import.
struct GarminHook: ViewModifier {
    @EnvironmentObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $model.showGarminImport) { GarminDialog().environmentObject(model) }
            .onReceive(model.menuEvents(.garminImport)) { _ in model.garminSendMode = false; model.showGarminImport = true }
            .onReceive(model.menuEvents(.garminSend)) { _ in model.sendToGarmin() }
    }
}

extension Notification.Name { static let garminImport = Notification.Name("garminImport") }
