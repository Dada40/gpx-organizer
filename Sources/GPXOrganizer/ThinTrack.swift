import SwiftUI
import AppKit
import BCCore

/// "Thin Out Track": points on straight stretches are removed, corners and turn-offs stay. The sheet shows the result for the chosen
/// deviation before anything is written. With "Smooth movement" the track also goes through a low-pass filter, for films without hectic turns.
@MainActor
final class ThinTrackDraft: ObservableObject, Identifiable {
    struct Item: Identifiable {
        enum State { case reading, ready, nothing, done, failed(String) }
        let id: String
        nonisolated var name: String { URL(fileURLWithPath: id).deletingPathExtension().lastPathComponent }
        var state: State = .reading
        var before = 0, after = 0                      // points
        var lengthBefore = 0.0, lengthAfter = 0.0      // metres
        var sensors = false
        var shift: Double?                             // smoothed: how far the line moved at most (metres)
    }
    static let choices: [Double] = [1, 2, 3, 5, 10]    // metres
    static let lengths: [Double] = [100, 200, 500, 1000, 2000, 5000]          // metres of the track that are averaged
    let id = UUID()
    @Published var items: [Item]
    @Published var tolerance: Double { didSet { UserDefaults.standard.set(tolerance, forKey: "thinTolerance"); if tolerance != oldValue { calculate() } } }
    /// Off every time the sheet opens: it moves the track.
    @Published var smooth = false { didSet { if smooth != oldValue { calculate() } } }
    @Published var length: Double { didSet { UserDefaults.standard.set(length, forKey: "smoothLength"); if length != oldValue { calculate() } } }
    /// The smoothed track becomes a file of its own, as it does not lie on the road any more.
    @Published var newFile: Bool { didSet { UserDefaults.standard.set(!newFile, forKey: "smoothReplaces") } }
    @Published var calculating = false
    @Published var running = false
    @Published var finished = false
    private var thinners: [String: TrackThinner] = [:]
    private var results: [String: TrackThinner.Result] = [:]
    private var pass = 0

    init(ids: [String]) {
        items = ids.map { Item(id: $0) }
        let t = UserDefaults.standard.double(forKey: "thinTolerance")
        tolerance = Self.choices.contains(t) ? t : 3
        let l = UserDefaults.standard.double(forKey: "smoothLength")
        length = Self.lengths.contains(l) ? l : 1000
        newFile = !UserDefaults.standard.bool(forKey: "smoothReplaces")
    }

    var canRun: Bool { !calculating && !running && !finished && items.contains { if case .ready = $0.state { return true } else { return false } } }

    /// Works out what would remain of every file (the files are read once; another deviation only needs a new calculation).
    func calculate() {
        pass += 1
        let mine = pass, tol = tolerance, len = smooth ? length : nil, paths = items.map(\.id), known = thinners
        calculating = true
        Task { [weak self] in
            for path in paths {
                let (th, r) = await Task.detached(priority: .userInitiated) { () -> (TrackThinner?, TrackThinner.Result?) in
                    let th = known[path] ?? (try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)).flatMap { TrackThinner(text: $0) }
                    return (th, th?.thin(tolerance: tol, smoothing: len))
                }.value
                // (another deviation was chosen in the meantime: this calculation is out of date)
                guard let self, self.pass == mine, let i = self.items.firstIndex(where: { $0.id == path }) else { return }
                guard let th, let r else { self.items[i].state = .failed(L("No track points")); continue }
                self.thinners[path] = th; self.results[path] = r
                self.items[i].before = th.count; self.items[i].after = r.count
                self.items[i].lengthBefore = th.length; self.items[i].lengthAfter = r.length
                self.items[i].sensors = th.hasSensorData
                self.items[i].shift = r.isSmoothed ? r.shift : nil
                self.items[i].state = Self.changes(th, r) ? .ready : .nothing
            }
            self?.calculating = false
        }
    }

    private static func changes(_ th: TrackThinner, _ r: TrackThinner.Result) -> Bool { r.isSmoothed || r.count < th.count }

    /// The thinned out file, ready to be written.
    fileprivate func job(_ path: String) -> (thinner: TrackThinner, result: TrackThinner.Result)? {
        guard let th = thinners[path], let r = results[path], Self.changes(th, r) else { return nil }
        return (th, r)
    }
}

extension AppModel {
    func startThinning(_ ids: [String]) {
        let gpx = ids.filter { $0.lowercased().hasSuffix(".gpx") }
        guard !gpx.isEmpty else {
            let a = NSAlert(); a.messageText = L("Only GPX files can be thinned out."); a.runModal(); return
        }
        if let e = openForEditing(gpx) {
            let a = NSAlert(); a.messageText = L("“%@” is currently being edited.", "\(URL(fileURLWithPath: e).lastPathComponent)")
            a.informativeText = L("Finish editing first (Esc)."); a.runModal(); return
        }
        let d = ThinTrackDraft(ids: gpx)
        thinDraft = d
        d.calculate()
    }

    func runThinning(_ d: ThinTrackDraft) {
        guard d.canRun else { return }
        d.running = true
        Task {
            var changed = false
            var made: [String] = []
            for idx in d.items.indices {
                guard case .ready = d.items[idx].state, let job = d.job(d.items[idx].id) else { continue }
                let path = d.items[idx].id, url = URL(fileURLWithPath: path)
                let target = d.smooth && d.newFile ? Self.freeName(url, adding: L("smoothed")) : nil
                let (text, problem) = await Task.detached(priority: .userInitiated) { () -> (String, String?) in
                    // the file may have been changed since the sheet was opened
                    guard let now = try? String(contentsOf: url, encoding: .utf8), now == job.thinner.original else { return ("", L("The file has changed in the meantime")) }
                    var t = job.thinner.text(job.result)
                    if let target { t = GPXIconTag.renameInside(t, to: target.deletingPathExtension().lastPathComponent) ?? t }
                    return (t, WptText.wellFormed(t) ? nil : L("The result would not be valid XML; the file was left unchanged"))
                }.value
                if let problem { d.items[idx].state = .failed(problem); continue }
                if let target {
                    do { try Data(text.utf8).write(to: target, options: .withoutOverwriting) } catch { d.items[idx].state = .failed(error.localizedDescription); continue }
                    d.items[idx].state = .done
                    made.append(target.path)
                    changed = true
                    continue
                }
                guard trashCopyOfOriginal(url) else { d.items[idx].state = .failed(L("The original could not be moved to the Trash; the file was left unchanged")); continue }
                do { try text.writeKeepingMetadata(to: url) } catch { d.items[idx].state = .failed(error.localizedDescription); continue }
                d.items[idx].state = .done
                cache.removeValue(forKey: path); failed.remove(path)
                changed = true
            }
            d.running = false; d.finished = true
            guard changed else { return }
            if made.count == 1 { pendingSelect = made[0] }                // the new file is shown at once
            reloadTree()
            if showProfile { updateProfile() }
        }
    }

    /// "Ride.gpx" → "Ride smoothed.gpx", "Ride smoothed 2.gpx" … in the same folder.
    private static func freeName(_ url: URL, adding word: String) -> URL {
        let dir = url.deletingLastPathComponent(), base = url.deletingPathExtension().lastPathComponent + " " + word
        var n = 1
        while true {
            let u = dir.appendingPathComponent(base + (n > 1 ? " \(n)" : "") + "." + url.pathExtension)
            if !FileManager.default.fileExists(atPath: u.path) { return u }
            n += 1
        }
    }
}

struct ThinTrackSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var d: ThinTrackDraft
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Thin Out Track").font(.headline)
            Text(d.smooth ? L("The whole track is run through a low-pass filter, then superfluous points are removed. Wiggles and sharp corners become soft curves. Start, finish, times and heights are kept.")
                          : L("Superfluous points on straight stretches are removed. Corners, turn-offs, hills and the riding time are kept; the remaining points are not moved. Before a file is changed, its original goes to the Trash."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(d.smooth ? L("Largest deviation from the smoothed track:") : L("Largest deviation from the old track:")).lineLimit(1).fixedSize()
                Picker("", selection: $d.tolerance) {
                    ForEach(ThinTrackDraft.choices, id: \.self) { Text(String(format: "%.0f m", $0)).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(d.running || d.finished)
                if d.calculating { ProgressView().controlSize(.small) }
            }
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Smooth movement (for films)", isOn: $d.smooth)
                    .help("No hectic turns when the track is exported as a video")
                if d.smooth {
                    HStack {
                        Text("Average over:").lineLimit(1).fixedSize()
                        Picker("", selection: $d.length) {
                            ForEach(ThinTrackDraft.lengths, id: \.self) { Text($0 < 1000 ? String(format: "%.0f m", $0) : String(format: "%.0f km", $0 / 1000)).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    Text("The more, the calmer, but the further the line leaves the road. A good value is half of what the figure drives in one second of the film: 1 km for the suggested route duration, less for a slower film.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Toggle("Save as a new file, the original stays as it is", isOn: $d.newFile)
                    if !d.newFile {
                        Text("The smoothed track replaces the recording. The original goes to the Trash.")
                            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .disabled(d.running || d.finished)
            List(d.items) { it in
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text(it.name).lineLimit(1); Spacer(); status(it) }
                    if it.before > 0 { Text(summary(it)).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                }
            }
            .frame(height: d.items.count > 1 ? 220 : 70)
            if d.items.contains(where: \.sensors) {
                Text("Heart rate, cadence and power are kept only at the remaining points, so their curves get coarser.")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(d.finished ? L("Done") : L("Cancel")) { model.thinDraft = nil; dismiss() }.keyboardShortcut(.cancelAction).disabled(d.running)
                if !d.finished {
                    Button(d.smooth ? L("Smooth") : L("Thin Out")) { model.runThinning(d) }.keyboardShortcut(.defaultAction).disabled(!d.canRun)
                }
            }
        }
        .padding(16)
        .frame(width: 600)
    }

    /// "16,945 → 2,922 points (−83 %) · 323.07 → 322.76 km"
    private func summary(_ it: ThinTrackDraft.Item) -> String {
        let share = Int((100 * Double(it.before - it.after) / Double(max(1, it.before))).rounded())
        return (share >= 0 ? L("%@ → %@ points (−%@ %%)", it.before.formatted(), it.after.formatted(), "\(share)") : L("%@ → %@ points", it.before.formatted(), it.after.formatted()))
            + String(format: " · %.2f → %.2f km", it.lengthBefore / 1000, it.lengthAfter / 1000)
            + (it.shift.map { " · " + L("moved by up to %@ m", "\(Int($0.rounded()))") } ?? "")
    }

    @ViewBuilder private func status(_ it: ThinTrackDraft.Item) -> some View {
        switch it.state {
        case .reading: Text("working …").foregroundStyle(.secondary).font(.caption)
        case .ready: EmptyView()
        case .nothing: Text("nothing to remove").foregroundStyle(.secondary).font(.caption)
        case .done: Label("done", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
        case .failed(let m): Text(m).foregroundStyle(.red).font(.caption).lineLimit(2)
        }
    }
}

extension GPXFile {
    /// The same ride in another file, e.g. the recording next to its smoothed copy: in a film only one of the two lines is drawn.
    func isSameRide(as o: GPXFile) -> Bool {
        func ends(_ f: GPXFile) -> [Double]? {
            guard let a = f.segments.first(where: { $0.count >= 2 }), let b = f.segments.last(where: { $0.count >= 2 }) else { return nil }
            return [a[0], a[1], b[b.count - 2], b[b.count - 1]]
        }
        guard let p = ends(self), let q = ends(o), zip(p, q).allSatisfy({ abs($0 - $1) < 5e-7 }) else { return false }      // 20 m at the equator
        if let s = startTime, let t = o.startTime { return abs(s - t) < 2 }
        // planned routes without times: two different ones may well have the same start and finish
        let name = id.lowercased(), other = ((o.id as NSString).deletingPathExtension + " " + L("smoothed")).lowercased()
        return name.hasPrefix(other)
    }
}

struct ThinHook: ViewModifier {
    @EnvironmentObject var model: AppModel
    func body(content: Content) -> some View {
        content.sheet(item: $model.thinDraft) { ThinTrackSheet(d: $0).environmentObject(model) }
    }
}

extension AppModel {
    /// At least one of the files is a GPX file with a track (not a marker file).
    func canThin(_ ids: [String]) -> Bool {
        ids.contains { id in id.lowercased().hasSuffix(".gpx") && tracks.first { $0.id == id }?.isWaypointFile != true }
    }
}
