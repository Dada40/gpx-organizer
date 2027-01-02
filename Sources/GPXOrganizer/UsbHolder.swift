import AppKit
import IOKit

/// A program that uses a USB device at the moment, as macOS reports it. Nothing depends on a list of known programs: whatever software keeps a
/// watch for itself (Garmin Express, BaseCamp, programs for MTP devices …) is found and named.
struct UsbHolder: Equatable {
    let pid: pid_t
    let name: String
    /// It is (part of) an application that can be asked to quit, not a service of the system.
    let isApp: Bool
    private let bundle: URL?                // the outermost application it belongs to ("Garmin Express" for the service inside it)

    static func == (a: UsbHolder, b: UsbHolder) -> Bool { a.pid == b.pid }

    init?(pid: pid_t, shortName: String = "") {
        guard pid > 0, pid != getpid() else { return nil }
        self.pid = pid
        var buf = [CChar](repeating: 0, count: 4096)
        let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
        let parts = (path as NSString).pathComponents
        let outer = parts.firstIndex { $0.hasSuffix(".app") }.map { URL(fileURLWithPath: NSString.path(withComponents: Array(parts[0...$0])), isDirectory: true) }
        bundle = outer
        let process = NSRunningApplication(processIdentifier: pid)
        if let outer {
            let shown = FileManager.default.displayName(atPath: outer.path)
            name = shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
        } else { name = process?.localizedName ?? (path.isEmpty ? shortName : (path as NSString).lastPathComponent) }
        isApp = process != nil || Self.running(outer) != nil
    }

    private static func running(_ u: URL?) -> NSRunningApplication? {
        guard let p = u?.standardizedFileURL.path else { return nil }
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL.path == p }
    }

    /// Asks the application to quit (it may ask the user about unsaved work first). False when that was not possible.
    @discardableResult
    func quit() -> Bool {
        var asked = false
        // the application itself first: it would start its helper again
        for app in [Self.running(bundle), NSRunningApplication(processIdentifier: pid)] { if let app, !app.isTerminated { asked = app.terminate() || asked } }
        return asked
    }

    /// "pid 604, usbaudiod": this is how macOS notes a program (the name is cut after 15 letters); drivers are noted without a number.
    static func parse(_ s: String) -> UsbHolder? {
        guard s.hasPrefix("pid "), let comma = s.firstIndex(of: ","), let n = pid_t(s[s.index(s.startIndex, offsetBy: 4)..<comma]) else { return nil }
        return UsbHolder(pid: n, shortName: s[s.index(after: comma)...].trimmingCharacters(in: .whitespaces))
    }

    private static func each(_ cls: String, vendor: Int, _ body: (io_service_t) -> Bool) {
        let m = IOServiceMatching(cls) as NSMutableDictionary
        m["IOPropertyMatch"] = ["idVendor": vendor]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, m as CFDictionary, &it) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 { defer { IOObjectRelease(s) }; if !body(s) { return } }
    }
    private static func text(_ s: io_registry_entry_t, _ key: String) -> String? { IORegistryEntryCreateCFProperty(s, key as CFString, nil, 0)?.takeRetainedValue() as? String }

    /// The program that has a device of this maker (or one of its interfaces) for itself.
    static func current(vendor: Int = 0x091E) -> UsbHolder? {
        var found: UsbHolder?
        for cls in ["IOUSBHostDevice", "IOUSBHostInterface"] where found == nil {
            each(cls, vendor: vendor) { s in found = text(s, "UsbExclusiveOwner").flatMap(parse); return found == nil }
        }
        return found
    }

    /// Applications with a window that were started after `since` and reach for a device of this maker, without having it.
    static func waiting(since: Date, vendor: Int = 0x091E) -> UsbHolder? {
        var found: UsbHolder?
        each("IOUSBHostDevice", vendor: vendor) { s in
            var it: io_iterator_t = 0
            guard IORegistryEntryCreateIterator(s, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &it) == KERN_SUCCESS else { return true }
            defer { IOObjectRelease(it) }
            while case let c = IOIteratorNext(it), c != 0 {
                defer { IOObjectRelease(c) }
                guard let h = text(c, "IOUserClientCreator").flatMap(parse), let app = NSRunningApplication(processIdentifier: h.pid),
                      app.activationPolicy == .regular, (app.launchDate ?? .distantPast) > since else { continue }
                found = h; return false
            }
            return true
        }
        return found
    }
}
