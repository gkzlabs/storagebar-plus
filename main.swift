// StorageBar+: menu bar app that shows free disk space and what is using it
// (worktrees, node_modules, caches, media, Trash, swap, biggest folders).
// Build with ./build.sh. Nothing is ever deleted without a confirmation dialog.
import AppKit
import Charts
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - History (free space over time)

struct Sample: Codable, Identifiable {
    var date: Date
    var free: Int64
    var id: Date { date }
}

let historyURL: URL = {
    let base = URL(fileURLWithPath: "\(home)/Library/Application Support")
    let dir = base.appendingPathComponent("StorageBar+")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("history.json")
    // One-time migration: reuse the history written by upstream StorageBar (its folder is still "StorageBar").
    let legacy = base.appendingPathComponent("StorageBar/history.json")
    if !fm.fileExists(atPath: url.path), fm.fileExists(atPath: legacy.path) {
        try? fm.copyItem(at: legacy, to: url)
    }
    return url
}()

// MARK: - Store

struct Category: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let color: Color
    let bytes: Int64
    let note: String
    var items: [Item] = []
    var openPath: String?
}

final class Store: ObservableObject {
    @Published var report: Report?
    @Published var free: Int64 = 0
    @Published var total: Int64 = 0
    @Published var scanning = false
    @Published var cleaning = false
    @Published var history: [Sample] = []
    /// The drive the panel and the menu bar are looking at ("/" is the boot disk).
    @Published var watchedMount: String = UserDefaults.standard.string(forKey: "watchedMount") ?? "/"
    @Published var volumeItems: [String: [Item]] = [:]
    @Published var scanningVolume = false

    var low: Bool { free < lowSpaceBytes }
    var used: Int64 { max(0, total - free) }
    var safeWorktrees: [Worktree] { report?.worktrees.filter { $0.safeToRemove } ?? [] }
    @Published var volumes: [Vol] = []          // filled asynchronously in init (never blocked on main)
    var onBootDisk: Bool { watchedMount == "/" }
    /// Called on the main thread whenever a background free-space refresh has landed.
    var onFreeChanged: (() -> Void)?
    private let ioQueue = DispatchQueue(label: "storagebar.io", qos: .background)
    var watchedName: String {
        volumes.first { $0.mount == watchedMount }?.name
            ?? (onBootDisk ? "Macintosh HD" : (watchedMount as NSString).lastPathComponent)
    }

    /// Switch the menu bar and the panel to another drive.
    func watch(_ mount: String) {
        guard mount != watchedMount else { return }
        watchedMount = mount
        UserDefaults.standard.set(mount, forKey: "watchedMount")
        refreshFree()
    }

    init() {
        // History file and mounted-volume list are read off the main thread; the UI starts instantly.
        ioQueue.async { [weak self] in
            let saved: [Sample] = (try? Data(contentsOf: historyURL))
                .flatMap { try? JSONDecoder().decode([Sample].self, from: $0) } ?? []
            let vols = localVolumes()
            DispatchQueue.main.async {
                guard let self else { return }
                self.history = saved
                self.volumes = vols
                self.refreshFree()
            }
        }
    }

    /// Free space is sampled on a background queue; results land on main and only publish when changed.
    func refreshFree() {
        let target = watchedMount
        let isBoot = onBootDisk
        ioQueue.async { [weak self] in
            var (f, t) = diskSpace(at: target)
            var fellBack = false
            if t == 0, !isBoot {                    // the watched drive was ejected
                fellBack = true
                (f, t) = diskSpace(at: "/")
            }
            DispatchQueue.main.async {
                self?.applyFree(f, t, target: target, fellBack: fellBack)
            }
        }
    }

    /// Synchronous variant for the CLI snapshot modes (they never run a run loop).
    func refreshFreeNow() {
        let target = watchedMount
        var (f, t) = diskSpace(at: target)
        if t == 0, !onBootDisk {
            (f, t) = diskSpace(at: "/")
            applyFree(f, t, target: "/", fellBack: true)
        } else {
            applyFree(f, t, target: target, fellBack: false)
        }
    }

    private func applyFree(_ f: Int64, _ t: Int64, target: String, fellBack: Bool) {
        if fellBack {
            watchedMount = "/"
            UserDefaults.standard.set("/", forKey: "watchedMount")
        } else if target != watchedMount {
            return                                  // user switched drives while this sample was in flight
        }
        // Dirty check: publishing only when values change avoids SwiftUI redraws every minute.
        if free != f { free = f }
        if total != t { total = t }
        if let i = volumes.firstIndex(where: { $0.mount == watchedMount }),
           volumes[i].free != f || volumes[i].total != t {
            volumes[i].free = f
            volumes[i].total = t
        }
        // One point every 20 minutes, two weeks kept. Only the boot disk, so the line stays comparable.
        if onBootDisk, history.last.map({ Date().timeIntervalSince($0.date) > 20 * 60 }) ?? true {
            history.append(Sample(date: Date(), free: f))
            history.removeAll { Date().timeIntervalSince($0.date) > 14 * 86_400 }
            let snapshot = history
            ioQueue.async {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: historyURL, options: .atomic)
                }
            }
        }
        onFreeChanged?()
    }

    /// Non-overlapping slices of used space (node_modules and media inside worktrees count as worktrees).
    var categories: [Category] {
        guard let r = report else { return [] }
        if !onBootDisk { return volumeCategories() }
        let wtPaths = r.worktrees.map { $0.path + "/" }
        let outside = { (items: [Item]) in items.filter { i in !wtPaths.contains { i.path.hasPrefix($0) } } }
        let wtBytes = r.worktrees.reduce(0) { $0 + $1.bytes }
        let safe = safeWorktrees
        let dirty = r.worktrees.filter { $0.dirty > 0 }.count
        let nm = outside(r.nodeModules)
        let media = outside(r.media)
        let wtItems = r.worktrees.map { w -> Item in
            let state = ["merged": "merged", "pushed": "pushed", "local": "local only"][w.state] ?? w.state
            return Item(name: w.name, path: w.path, bytes: w.bytes,
                        note: w.dirty > 0 ? "\(state) · \(w.dirty) changes" : state)
        }
        var cats = [
            Category(id: "wt", title: "Worktrees", symbol: "arrow.triangle.branch", color: .purple, bytes: wtBytes,
                     note: "\(r.worktrees.count) total · \(dirty) with changes · \(fmt(safe.reduce(0) { $0 + $1.bytes })) cleanable",
                     items: wtItems),
            Category(id: "nm", title: "node_modules", symbol: "shippingbox.fill", color: .green, bytes: totalBytes(nm),
                     note: "\(nm.count) outside worktrees", items: nm),
            Category(id: "cache", title: "Caches", symbol: "archivebox.fill", color: .orange, bytes: totalBytes(r.caches),
                     note: "Apps rebuild these when cleared", items: r.caches),
            Category(id: "media", title: "Media", symbol: "film.stack.fill", color: .pink, bytes: totalBytes(media),
                     note: "Video & audio over 10 MB · \(media.count) folders", items: media),
            Category(id: "swap", title: "Swap", symbol: "memorychip.fill", color: .yellow, bytes: r.swap,
                     note: "Memory spill-over · a restart clears it"),
        ]
        if r.trash >= 0 {
            cats.append(Category(id: "trash", title: "Trash", symbol: "trash.fill", color: Color(white: 0.55), bytes: r.trash,
                                 note: "Empty it in Finder to free this", openPath: "\(home)/.Trash"))
        }
        // Split the rest so nothing hides in one giant slice.
        let roots = r.devRootsSnapshot.map { $0.lowercased() }
        // Case-insensitive disk: children() returns "~/projects" while the root may be "~/Projects".
        let inDev = { (p: String) in let lp = p.lowercased(); return roots.contains { lp.hasPrefix($0 + "/") } }
        let inHome = { (p: String) in (p as NSString).deletingLastPathComponent == home }
        let name = { (p: String) in (p as NSString).lastPathComponent }
        let devTotal = r.folders.filter { inDev($0.path) }.reduce(0) { $0 + $1.bytes }
        // devTotal no longer includes node_modules (du -I node_modules), so it is not subtracted again.
        let projects = max(0, devTotal - wtBytes - totalBytes(media.filter { inDev($0.path) }))
        let appData = r.folders.filter { $0.path.hasPrefix("\(home)/Library/") }
        let cacheDirs: Set<String> = [".cache", ".npm", ".Trash"]
        let tools = r.folders.filter { inHome($0.path) && (name($0.path).hasPrefix(".") || name($0.path) == "homebrew")
                                       && !cacheDirs.contains(name($0.path)) }
        let homeFolders = r.folders.filter { inHome($0.path) && !name($0.path).hasPrefix(".")
                                             && !["homebrew", "Applications"].contains(name($0.path)) }
        cats += [
            Category(id: "system", title: "macOS", symbol: "apple.logo", color: .indigo, bytes: r.systemVolumes,
                     note: "The system itself, Preboot and Recovery"),
            Category(id: "apps", title: "Apps", symbol: "square.grid.2x2.fill", color: .blue, bytes: r.apps,
                     note: "/Applications and ~/Applications", openPath: "/Applications"),
            Category(id: "appdata", title: "App data", symbol: "folder.fill.badge.gearshape", color: .cyan,
                     bytes: totalBytes(appData), note: "Application Support & Containers", items: appData),
            Category(id: "tools", title: "Dev tools & AI CLIs", symbol: "terminal.fill", color: .brown,
                     bytes: totalBytes(tools), note: "Hidden folders: .claude, .codex, .gemini, .local, homebrew…",
                     items: tools),
            Category(id: "projects", title: "Projects", symbol: "chevron.left.forwardslash.chevron.right", color: .mint,
                     bytes: projects, note: "Code in Developer, minus worktrees & node_modules",
                     items: r.folders.filter { inDev($0.path) }),
            Category(id: "home", title: "Documents & home", symbol: "house.fill", color: .blue.opacity(0.6),
                     bytes: totalBytes(homeFolders), note: "Documents, Downloads, Desktop, Pictures…", items: homeFolders),
        ]
        let known = cats.reduce(0) { $0 + max(0, $1.bytes) }
        cats.append(Category(id: "other", title: "System data", symbol: "gearshape.2.fill", color: .gray,
                             bytes: max(0, used - known),
                             note: "Snapshots, logs, system caches and files apps can't read"))
        cats.sort { $0.bytes > $1.bytes }
        if r.trash < 0 {
            cats.append(Category(id: "trash", title: "Trash", symbol: "trash.fill", color: Color(white: 0.55), bytes: -1,
                                 note: "Give StorageBar+ Full Disk Access to measure", openPath: "\(home)/.Trash"))
        }
        return cats
    }

    /// The panel for a plugged-in drive: its top-level folders, sized with du -x on demand.
    private func volumeCategories() -> [Category] {
        let items = volumeItems[watchedMount]
        let known = items.map(totalBytes) ?? 0
        var cats: [Category] = [
            Category(id: "vol", title: "Biggest folders", symbol: "folder.fill", color: .teal, bytes: known,
                     note: scanningVolume ? "Measuring…" : (items == nil ? "Press ↻ to measure this drive"
                                                                        : "\(items?.count ?? 0) folders at the top level"),
                     items: items ?? []),
        ]
        if used > known {
            cats.append(Category(id: "volother", title: "Hidden & system files", symbol: "gearshape.2.fill", color: .gray,
                                 bytes: used - known, note: "Files the scan can't read: .Spotlight, .fseventsd, Trash…"))
        }
        return cats
    }
}

// MARK: - Panel

struct PanelActions {
    var rescan: () -> Void
    var clean: () -> Void
    var reclaim: () -> Void
    var settings: () -> Void
    var quit: () -> Void
    var open: (String) -> Void
    var watch: (String) -> Void
}

// MARK: - App Preferences (All 4 Tabs)

enum MenuBarMode: String, CaseIterable, Identifiable {
    case stacked, inline, bars, single
    var id: String { rawValue }
    var title: String {
        switch self {
        case .stacked: return "Stacked"
        case .inline:  return "Inline"
        case .bars:    return "Bars"
        case .single:  return "Single"
        }
    }
}

enum AlertThresholdMode: String, CaseIterable, Identifiable {
    case gb, percent
    var id: String { rawValue }
    var title: String { self == .gb ? "Fixed (GB)" : "Percentage (%)" }
}

struct DrivePref: Codable, Equatable {
    var alias: String
    var visible: Bool
    var order: Int
}

final class BarPrefs: ObservableObject {
    private let d = UserDefaults.standard
    var onChange: (() -> Void)?

    // General
    @Published var launchAtLogin: Bool { didSet { d.set(launchAtLogin, forKey: "gen.launch"); onChange?() } }
    @Published var freeRefreshMins: Int { didSet { d.set(freeRefreshMins, forKey: "gen.freeMins"); onChange?() } }
    @Published var fullScanMins: Int { didSet { d.set(fullScanMins, forKey: "gen.scanMins"); onChange?() } } // 0 = Manual

    // Menu Bar
    @Published var mode: MenuBarMode { didSet { d.set(mode.rawValue, forKey: "mb.mode"); onChange?() } }
    @Published var compactUnits: Bool { didSet { d.set(compactUnits, forKey: "mb.compact"); onChange?() } }
    @Published var colorizeLow: Bool { didSet { d.set(colorizeLow, forKey: "mb.colorLow"); onChange?() } }
    @Published var hideDisconnected: Bool { didSet { d.set(hideDisconnected, forKey: "mb.hideDisc"); onChange?() } }
    @Published var drives: [String: DrivePref] {
        didSet {
            if let data = try? JSONEncoder().encode(drives) { d.set(data, forKey: "mb.drives") }
            onChange?()
        }
    }

    // Cleaning
    @Published var onlyMergedWorktrees: Bool { didSet { d.set(onlyMergedWorktrees, forKey: "cln.merged") } }
    @Published var confirmBeforeDelete: Bool { didSet { d.set(confirmBeforeDelete, forKey: "cln.confirm") } }
    @Published var moveToTrash: Bool { didSet { d.set(moveToTrash, forKey: "cln.trash") } }
    @Published var devScanPaths: [String] { didSet { d.set(devScanPaths, forKey: "cln.paths"); onChange?() } }
    @Published var minCategoryMB: Int { didSet { d.set(minCategoryMB, forKey: "cln.minMB"); onChange?() } }

    // Alerts
    @Published var thresholdMode: AlertThresholdMode { didSet { d.set(thresholdMode.rawValue, forKey: "al.mode"); onChange?() } }
    @Published var lowSpaceGB: Int {
        didSet {
            let clamped = min(max(lowSpaceGB, 5), 500)
            if lowSpaceGB != clamped { lowSpaceGB = clamped; return }
            d.set(lowSpaceGB, forKey: "al.gb"); onChange?()
        }
    }
    @Published var lowSpacePercent: Int {
        didSet {
            let clamped = min(max(lowSpacePercent, 5), 50)
            if lowSpacePercent != clamped { lowSpacePercent = clamped; return }
            d.set(lowSpacePercent, forKey: "al.pct"); onChange?()
        }
    }
    @Published var applyToExternal: Bool { didSet { d.set(applyToExternal, forKey: "al.ext"); onChange?() } }
    @Published var sendNotification: Bool { didSet { d.set(sendNotification, forKey: "al.notif"); onChange?() } }
    @Published var notifyOncePerDay: Bool { didSet { d.set(notifyOncePerDay, forKey: "al.once"); onChange?() } }
    @Published var showThresholdLine: Bool { didSet { d.set(showThresholdLine, forKey: "al.line"); onChange?() } }
    // Reclaimable-space alert (v1.5): at most one notification per day, no auto-delete.
    static let reclaimAlertChoices = [5, 10, 20, 50]
    @Published var reclaimAlert: Bool { didSet { d.set(reclaimAlert, forKey: "al.reclaim"); onChange?() } }
    @Published var reclaimAlertGB: Int {
        didSet {
            let allowed = BarPrefs.reclaimAlertChoices
            if !allowed.contains(reclaimAlertGB) {
                reclaimAlertGB = allowed.min { abs($0 - reclaimAlertGB) < abs($1 - reclaimAlertGB) } ?? 10
                return
            }
            d.set(reclaimAlertGB, forKey: "al.reclaimGB"); onChange?()
        }
    }

    init() {
        self.launchAtLogin = d.bool(forKey: "gen.launch")
        self.freeRefreshMins = d.object(forKey: "gen.freeMins") as? Int ?? 5
        self.fullScanMins = d.object(forKey: "gen.scanMins") as? Int ?? 60

        self.mode = MenuBarMode(rawValue: d.string(forKey: "mb.mode") ?? "") ?? .stacked
        self.compactUnits = d.object(forKey: "mb.compact") as? Bool ?? true
        self.colorizeLow = d.object(forKey: "mb.colorLow") as? Bool ?? true
        self.hideDisconnected = d.object(forKey: "mb.hideDisc") as? Bool ?? true
        if let data = d.data(forKey: "mb.drives"),
           let decoded = try? JSONDecoder().decode([String: DrivePref].self, from: data) {
            self.drives = decoded
        } else {
            self.drives = [:]
        }

        self.onlyMergedWorktrees = d.object(forKey: "cln.merged") as? Bool ?? true
        self.confirmBeforeDelete = d.object(forKey: "cln.confirm") as? Bool ?? true
        self.moveToTrash = d.object(forKey: "cln.trash") as? Bool ?? true
        self.devScanPaths = d.stringArray(forKey: "cln.paths") ?? BarPrefs.defaultScanPaths()
        self.minCategoryMB = d.object(forKey: "cln.minMB") as? Int ?? 0

        self.thresholdMode = AlertThresholdMode(rawValue: d.string(forKey: "al.mode") ?? "") ?? .gb
        self.lowSpaceGB = d.object(forKey: "al.gb") as? Int ?? 20
        self.lowSpacePercent = d.object(forKey: "al.pct") as? Int ?? 15
        self.applyToExternal = d.object(forKey: "al.ext") as? Bool ?? true
        self.sendNotification = d.object(forKey: "al.notif") as? Bool ?? true
        self.notifyOncePerDay = d.object(forKey: "al.once") as? Bool ?? true
        self.showThresholdLine = d.object(forKey: "al.line") as? Bool ?? true
        self.reclaimAlert = d.object(forKey: "al.reclaim") as? Bool ?? false
        self.reclaimAlertGB = d.object(forKey: "al.reclaimGB") as? Int ?? 10
    }

    /// First run: seed from the legacy `devRoots` names that actually exist on this Mac.
    private static func defaultScanPaths() -> [String] {
        let names = UserDefaults.standard.stringArray(forKey: "devRoots")
            ?? ["Developer", "Projects", "code", "src", "dev", "repos", "GitHub", "work"]
        var seen = Set<String>()
        var out: [String] = []
        for n in names {
            let p = home + "/" + n
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            let key = (p as NSString).resolvingSymlinksInPath.lowercased()
            if seen.insert(key).inserted { out.append("~/" + n) }
        }
        return out.isEmpty ? ["~/Developer"] : out
    }

    func resetToDefaults() {
        launchAtLogin = false; freeRefreshMins = 5; fullScanMins = 60
        mode = .stacked; compactUnits = true; colorizeLow = true; hideDisconnected = true; drives = [:]
        onlyMergedWorktrees = true; confirmBeforeDelete = true; moveToTrash = true
        devScanPaths = BarPrefs.defaultScanPaths(); minCategoryMB = 0
        thresholdMode = .gb; lowSpaceGB = 20; lowSpacePercent = 15
        applyToExternal = true; sendNotification = true; notifyOncePerDay = true; showThresholdLine = true
        reclaimAlert = false; reclaimAlertGB = 10
    }

    func isLowSpace(_ v: Vol) -> Bool {
        if !v.isInternal && !applyToExternal { return false }
        guard v.total > 0 else { return false }
        switch thresholdMode {
        case .gb:      return v.free < Int64(lowSpaceGB) * 1_000_000_000
        case .percent: return (Double(v.free) / Double(v.total) * 100.0) < Double(lowSpacePercent)
        }
    }

    /// Convenience for the drive the panel is showing (not always present in `volumes` yet).
    func isLow(free: Int64, total: Int64, isInternal: Bool) -> Bool {
        isLowSpace(Vol(name: "", mount: "", total: total, free: free, isInternal: isInternal))
    }

    /// Where the dashed low-space line sits on the 7-day chart, in bytes.
    func thresholdBytes(total: Int64) -> Int64 {
        switch thresholdMode {
        case .gb:      return Int64(lowSpaceGB) * 1_000_000_000
        case .percent: return Int64(Double(total) * Double(lowSpacePercent) / 100)
        }
    }

    func autoAlias(for name: String) -> String {
        if name.localizedCaseInsensitiveContains("Macintosh") { return "HD" }
        let letters = name.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return letters.isEmpty ? "DK" : String(letters.prefix(2)).uppercased()
    }

    func pref(for v: Vol, fallbackIndex: Int) -> DrivePref {
        drives[v.mount] ?? DrivePref(alias: autoAlias(for: v.name), visible: true, order: fallbackIndex)
    }

    func orderedVolumes(from volumes: [Vol]) -> [Vol] {
        volumes.enumerated()
            .sorted { pref(for: $0.element, fallbackIndex: $0.offset).order < pref(for: $1.element, fallbackIndex: $1.offset).order }
            .map(\.element)
    }

    func visibleVolumes(from volumes: [Vol]) -> [Vol] {
        orderedVolumes(from: volumes).enumerated().compactMap { idx, v in
            pref(for: v, fallbackIndex: idx).visible ? v : nil
        }
    }

    func update(mount: String, fallback: DrivePref, _ mutate: (inout DrivePref) -> Void) {
        var copy = drives[mount] ?? fallback
        mutate(&copy)
        drives[mount] = copy
    }

    func move(volumes: [Vol], from index: Int, to destination: Int) {
        var ordered = orderedVolumes(from: volumes)
        guard ordered.indices.contains(index), ordered.indices.contains(destination) else { return }
        let item = ordered.remove(at: index)
        ordered.insert(item, at: destination)
        for (i, v) in ordered.enumerated() {
            var p = pref(for: v, fallbackIndex: i)
            p.order = i
            drives[v.mount] = p
        }
    }
}

// MARK: - Panel (Redesigned Multi-Disk)

struct PanelView: View {
    @ObservedObject var store: Store
    @ObservedObject var prefs: BarPrefs
    let actions: PanelActions

    @State private var expanded: String?
    @State private var showHistory = false
    @State private var showSystem = false

    // Category ids come from Store.categories: wt, nm, cache, trash are the quick wins.
    private let quickCleanIDs: Set<String> = ["cache", "nm", "wt", "trash"]
    private let systemIDs: Set<String> = ["system", "swap", "tools", "other"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !store.volumes.isEmpty {
                DrivesGridSection(store: store, watch: actions.watch)
            }

            Divider().opacity(0.4)
            selectedSummary

            if store.report == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("First scan… about a minute and a half")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            } else if store.onBootDisk {
                bootDiskSections
            } else {
                externalDiskSections
            }

            Divider().opacity(0.4)
            footer
        }
        .padding(16)
        .frame(width: 360)
    }

    /// True when the drive the panel is showing counts as low space (per Settings > Alerts).
    private var watchedLow: Bool {
        let watched = store.volumes.first { $0.mount == store.watchedMount }
        let internalDrive = watched?.isInternal ?? store.onBootDisk
        return prefs.isLow(free: store.free, total: store.total, isInternal: internalDrive)
    }

    // MARK: - Selected Drive Summary + Inline Sparkline + 48px Donut
    private var selectedSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(store.total > 0 ? fmt(store.free) : "—")
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(watchedLow ? Color.orange : Color.primary)
                            .contentTransition(.numericText())
                        Text(store.total > 0 ? "free of \(fmt(store.total))" : "capacity unavailable")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }

                    if store.onBootDisk {
                        Button {
                            withAnimation(.snappy(duration: 0.22)) { showHistory.toggle() }
                        } label: {
                            HStack(spacing: 6) {
                                MiniSparkline(history: store.history)
                                    .frame(width: 46, height: 14)
                                Text(delta7dText + (showHistory ? " ▴" : " ▾"))
                                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(delta7d == 0 ? Color.secondary : (delta7d > 0 ? Color.green : Color.red))
                            }
                        }
                        .buttonStyle(.plain)
                    } else if store.scanningVolume {
                        Text("Scanning folders…")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.cyan)
                    }
                }
                Spacer()
                CompactDonut(free: store.free, total: store.total,
                             tint: watchedLow ? .orange : (store.onBootDisk ? .accentColor : .cyan))
                    .frame(width: 48, height: 48)
            }

            if showHistory && store.onBootDisk {
                HistoryChart(history: store.history,
                             showThresholdLine: prefs.showThresholdLine,
                             thresholdBytes: prefs.thresholdBytes(total: store.total))
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Boot Disk Sections (Quick Clean + Largest + Collapsed System)
    private var bootDiskSections: some View {
        let minBytes = Int64(prefs.minCategoryMB) * 1_000_000
        let nonZero = store.categories.filter { ($0.bytes > 0 && $0.bytes >= minBytes) || $0.id == "trash" }
        let quick = nonZero.filter { quickCleanIDs.contains($0.id) }
        let system = nonZero.filter { systemIDs.contains($0.id) }
        let largest = nonZero.filter { !quickCleanIDs.contains($0.id) && !systemIDs.contains($0.id) }

        return VStack(alignment: .leading, spacing: 14) {
            if !quick.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("CLEANABLE")
                        .font(.system(size: 10.5, weight: .semibold)).tracking(0.6)
                        .foregroundStyle(.tertiary)
                    ForEach(quick) { cat in
                        QuickCleanRow(category: cat, expanded: $expanded, open: actions.open, clean: actions.clean)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("LARGEST ITEMS")
                    .font(.system(size: 10.5, weight: .semibold)).tracking(0.6)
                    .foregroundStyle(.tertiary)
                ForEach(largest.prefix(3)) { cat in
                    CompactCategoryRow(category: cat, expanded: $expanded, open: actions.open)
                }

                if !system.isEmpty {
                    let sysBytes = system.reduce(0) { $0 + $1.bytes }
                    Button {
                        withAnimation(.snappy(duration: 0.22)) { showSystem.toggle() }
                    } label: {
                        HStack {
                            Text("\(showSystem ? "▾" : "▸") System & Dev")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(fmt(sysBytes))
                                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)

                    if showSystem {
                        ForEach(system) { cat in
                            CompactCategoryRow(category: cat, expanded: $expanded, open: actions.open)
                        }
                        .transition(.opacity)
                    }
                }
            }
        }
    }

    // MARK: - External Disk Sections (Shimmer Scanning State)
    private var externalDiskSections: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(store.categories) { cat in
                let isMeasuring = store.scanningVolume && cat.id == store.categories.first?.id
                let isOpen = expanded == cat.id
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        guard !cat.items.isEmpty else { return }
                        withAnimation(.snappy(duration: 0.22)) { expanded = isOpen ? nil : cat.id }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: cat.symbol)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isMeasuring ? Color.cyan : Color.secondary)
                                .frame(width: 22, height: 22)
                                .background((isMeasuring ? Color.cyan.opacity(0.18) : Color.primary.opacity(0.07)),
                                            in: RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(cat.title).font(.system(size: 12.5, weight: .medium))
                                    Spacer()
                                    Text((isMeasuring ? "~" : "") + fmt(cat.bytes))
                                        .font(.system(size: 12, weight: .medium, design: .rounded))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                    if !cat.items.isEmpty {
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.tertiary)
                                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                                    }
                                }
                                Text(isMeasuring ? "Measuring…" : cat.note)
                                    .font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                                if isMeasuring {
                                    ShimmerBar(color: .cyan).frame(height: 3).padding(.top, 2)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if isOpen {
                        ExpandedItems(category: cat, open: actions.open)
                    }
                }
            }
        }
    }

    // MARK: - Footer (Dynamic Smart Clean CTA)
    private var footer: some View {
        let safeBytes = store.safeWorktrees.reduce(0) { $0 + $1.bytes }
        return HStack(spacing: 6) {
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                Text(statusText).font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            Spacer()
            if store.onBootDisk, let est = reclaimEstimate, est > 0, safeBytes == 0 {
                Button(action: actions.reclaim) {
                    Label("Reclaim…", systemImage: "wand.and.stars")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.report == nil)
                .help("About \(fmt(est)) reclaimable — open the Reclaim sheet")
            }
            if store.onBootDisk && safeBytes > 0 {
                Button(action: actions.clean) {
                    Label(store.cleaning ? "Checking…" : "Free up \(fmt(safeBytes))",
                          systemImage: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentColor)
                .controlSize(.small)
                .disabled(store.cleaning || store.report == nil)
            }
            IconButton(symbol: "arrow.clockwise", help: "Rescan now", busy: store.scanning, action: actions.rescan)
            IconButton(symbol: "gearshape", help: "Settings", action: actions.settings)
            IconButton(symbol: "power", help: "Quit StorageBar+", action: actions.quit)
        }
    }

    /// Rough total shown on the popover button — only numbers the last scan already has
    /// (node_modules, caches, Trash). Docker is measured when the Reclaim sheet opens.
    private var reclaimEstimate: Int64? {
        guard let r = store.report else { return nil }
        let nm = r.nodeModules.reduce(0) { $0 + $1.bytes }
        let caches = r.caches.reduce(0) { $0 + $1.bytes }
        return nm + caches + max(0, r.trash)
    }

    private var delta7d: Int64 {
        let recent = store.history.filter { Date().timeIntervalSince($0.date) < 7 * 86_400 }
        guard let first = recent.first, let last = recent.last, recent.count > 1 else { return 0 }
        return last.free - first.free
    }

    private var delta7dText: String {
        if delta7d == 0 { return "no change (7d)" }
        return "\(delta7d > 0 ? "+" : "−")\(fmt(abs(delta7d))) (7d)"
    }

    private var statusText: String {
        if store.scanning { return "Scanning…" }
        guard let at = store.report?.at else { return "Not scanned" }
        if Date().timeIntervalSince(at) < 60 { return "Just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: at, relativeTo: Date())
    }
}

// MARK: - 2x2 Drive Mini-Card Grid

struct DrivesGridSection: View {
    @ObservedObject var store: Store
    let watch: (String) -> Void

    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        let totalFree = store.volumes.reduce(0) { $0 + $1.free }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ALL DRIVES (\(store.volumes.count))")
                    .font(.system(size: 10.5, weight: .semibold)).tracking(0.6)
                    .foregroundStyle(.tertiary)
                Spacer()
                Text("\(fmt(totalFree)) free")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit().foregroundStyle(.tertiary)
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(store.volumes) { v in
                    let selected = v.mount == store.watchedMount
                    let isScanning = selected && store.scanningVolume
                    let isLow = v.total > 0 && (Double(v.free) / Double(v.total) < 0.15)
                    let tint: Color = isLow ? .orange : (v.isInternal ? .accentColor : .cyan)

                    Button { watch(v.mount) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Group {
                                    if isScanning {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: v.isInternal ? "internaldrive" : "externaldrive")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(selected || isLow ? tint : .secondary)
                                    }
                                }
                                .frame(width: 16, height: 16)

                                Text(v.name)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1).truncationMode(.tail)
                            }

                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text(v.total > 0 ? fmt(v.free) : "—")
                                    .font(.system(size: 15, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(isLow ? Color.orange : Color.primary)
                                Text("free")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                            }

                            if isScanning {
                                ShimmerBar(color: .cyan).frame(height: 3)
                            } else {
                                GeometryReader { g in
                                    Capsule().fill(Color.primary.opacity(0.1))
                                        .overlay(alignment: .leading) {
                                            Capsule().fill(tint)
                                                .frame(width: v.total > 0 ? max(3, g.size.width * CGFloat(v.used) / CGFloat(v.total)) : 0)
                                        }
                                }
                                .frame(height: 3)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(selected ? Color.accentColor : Color.primary.opacity(0.06),
                                        lineWidth: selected ? 1.5 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(v.mount)
                }
            }
        }
    }
}

// MARK: - Supporting Compact Components

struct CompactDonut: View {
    let free: Int64
    let total: Int64
    let tint: Color

    var body: some View {
        let ratio = total > 0 ? CGFloat(total - free) / CGFloat(total) : 0
        let pct = Int((ratio * 100).rounded())
        ZStack {
            Circle().stroke(Color.primary.opacity(0.1), lineWidth: 5)
            Circle()
                .trim(from: 0, to: min(max(ratio, 0), 1))
                .stroke(tint, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(total > 0 ? "\(pct)%" : "—")
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
    }
}

struct MiniSparkline: View {
    let history: [Sample]
    var body: some View {
        let recent = history.filter { Date().timeIntervalSince($0.date) < 7 * 86_400 }
        Chart(recent) { s in
            LineMark(x: .value("T", s.date), y: .value("F", Double(s.free)))
                .foregroundStyle(Color.accentColor)
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .interpolationMethod(.monotone)
        }
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
    }
}

struct ShimmerBar: View {
    let color: Color
    @State private var phase: CGFloat = -0.6
    var body: some View {
        GeometryReader { g in
            Capsule().fill(color.opacity(0.14))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(LinearGradient(colors: [.clear, color.opacity(0.75), .clear],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: g.size.width * 0.45)
                        .offset(x: phase * g.size.width)
                }
                .clipped()
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: false)) {
                phase = 1.2
            }
        }
    }
}

/// The folders inside an expanded category (bounded list; clicking opens Finder).
struct ExpandedItems: View {
    let category: Category
    let open: (String) -> Void

    var body: some View {
        if !category.items.isEmpty {
            VStack(spacing: 0) {
                ForEach(category.items.prefix(8), id: \.path) { item in
                    ItemRow(item: item, color: category.color, open: open)
                }
                if category.items.count > 8 {
                    Text("+ \(category.items.count - 8) more")
                        .font(.caption).foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                }
            }
            .padding(.leading, 30)
            .padding(.bottom, 4)
        }
    }
}

struct QuickCleanRow: View {
    let category: Category
    @Binding var expanded: String?
    let open: (String) -> Void
    let clean: () -> Void

    var body: some View {
        let needsAccess = category.id == "trash" && category.bytes < 0
        let isOpen = expanded == category.id
        let canExpand = !category.items.isEmpty
        let canOpen = category.openPath != nil

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                // The whole row toggles: expands when there are items, otherwise opens the folder.
                Button {
                    if canExpand {
                        withAnimation(.snappy(duration: 0.22)) {
                            expanded = isOpen ? nil : category.id
                        }
                    } else if let p = category.openPath, !needsAccess {
                        open(p)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: needsAccess ? "exclamationmark.triangle.fill" : category.symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(needsAccess ? Color.orange : category.color)
                            .frame(width: 22, height: 22)
                            .background((needsAccess ? Color.orange : category.color).opacity(0.16),
                                        in: RoundedRectangle(cornerRadius: 6))

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(category.title).font(.system(size: 12.5, weight: .medium))
                                if !needsAccess {
                                    Text(fmt(category.bytes))
                                        .font(.system(size: 12, weight: .medium, design: .rounded))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                            if !needsAccess && !category.note.isEmpty {
                                Text(category.note).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(needsAccess || (!canExpand && !canOpen))

                if needsAccess {
                    // Trash without Full Disk Access: keep the one orange pill, pointing at Privacy settings.
                    Button("Grant Access ↗") {
                        open("x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(Color.orange.opacity(0.15), in: Capsule())
                } else if canExpand {
                    Button {
                        withAnimation(.snappy(duration: 0.22)) { expanded = isOpen ? nil : category.id }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isOpen ? 0 : -90))
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isOpen ? "Collapse" : "Show folders")
                } else if canOpen {
                    Button { open(category.openPath ?? "") } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open in Finder")
                } else {
                    Spacer().frame(width: 20)
                }
            }
            .padding(.vertical, 4)

            if isOpen {
                ExpandedItems(category: category, open: open)
                    .transition(.opacity)
            }
        }
    }
}

struct CompactCategoryRow: View {
    let category: Category
    @Binding var expanded: String?
    let open: (String) -> Void

    var body: some View {
        let canExpand = !category.items.isEmpty
        let isOpen = expanded == category.id
        let canOpen = category.openPath != nil
        VStack(spacing: 0) {
            Button {
                if canExpand {
                    withAnimation(.snappy(duration: 0.22)) { expanded = isOpen ? nil : category.id }
                } else if let p = category.openPath { open(p) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: category.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(category.color)
                        .frame(width: 22, height: 22)
                        .background(category.color.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                    Text(category.title).font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Text(fmt(category.bytes))
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: canExpand ? "chevron.right" : "arrow.up.forward")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(canExpand && isOpen ? 90 : 0))
                        .opacity(canExpand || canOpen ? 1 : 0)
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                ExpandedItems(category: category, open: open)
                    .transition(.opacity)
            }
        }
    }
}

struct ItemRow: View {
    let item: Item
    let color: Color
    let open: (String) -> Void
    @State private var hover = false

    var body: some View {
        Button { open(item.path) } label: {
            HStack(spacing: 8) {
                Circle().fill(color.opacity(0.8)).frame(width: 6, height: 6)
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.name)
                        .font(.system(size: 12))
                        .lineLimit(1).truncationMode(.middle)
                    if !item.note.isEmpty {
                        Text(item.note).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Text(fmt(item.bytes)).font(.system(size: 12, design: .rounded)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(hover ? Color.primary.opacity(0.06) : .clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Open \(short(item.path)) in Finder")
    }
}

struct HistoryChart: View {
    let history: [Sample]
    var showThresholdLine: Bool = true
    var thresholdBytes: Int64 = lowSpaceBytes

    var body: some View {
        let recent = history.filter { Date().timeIntervalSince($0.date) < 7 * 86_400 }
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Free space · last 7 days").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let first = recent.first, let last = recent.last, recent.count > 1 {
                    let delta = last.free - first.free
                    Text("\(delta >= 0 ? "+" : "−")\(fmt(abs(delta)))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(delta >= 0 ? Color.green : Color.red)
                }
            }
            if recent.count < 3 {
                Text("Recording free space every 20 minutes. The trend appears in about an hour.")
                    .font(.caption).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else {
                Chart {
                    ForEach(recent) { s in
                        AreaMark(x: .value("Time", s.date), y: .value("Free", gb(s.free)))
                            .foregroundStyle(LinearGradient(colors: [.accentColor.opacity(0.35), .accentColor.opacity(0.02)],
                                                            startPoint: .top, endPoint: .bottom))
                            .interpolationMethod(.monotone)
                        LineMark(x: .value("Time", s.date), y: .value("Free", gb(s.free)))
                            .foregroundStyle(Color.accentColor)
                            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                            .interpolationMethod(.monotone)
                    }
                    if showThresholdLine {
                        RuleMark(y: .value("Low", gb(thresholdBytes)))
                            .foregroundStyle(Color.red.opacity(0.6))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                        AxisGridLine()
                        AxisValueLabel { Text("\(Int(v.as(Double.self) ?? 0)) GB") }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisValueLabel(format: .dateTime.weekday(.abbreviated))
                    }
                }
                .frame(height: 84)
            }
        }
    }

    private func gb(_ b: Int64) -> Double { Double(b) / 1_000_000_000 }
}

struct IconButton: View {
    let symbol: String
    let help: String
    var busy = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if busy { ProgressView().controlSize(.mini) } else { Image(systemName: symbol) }
            }
            .font(.system(size: 12, weight: .medium))
            .frame(width: 24, height: 24)
            .background(hover ? Color.primary.opacity(0.1) : .clear, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .onHover { hover = $0 }
        .help(help)
    }
}

// MARK: - Settings Window View

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, menuBar, cleaning, alerts, coverage, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general:  return "General"
        case .menuBar:  return "Menu Bar"
        case .cleaning: return "Cleaning"
        case .alerts:   return "Alerts"
        case .coverage: return "Coverage"
        case .about:    return "About"
        }
    }
    var symbol: String {
        switch self {
        case .general:  return "gearshape"
        case .menuBar:  return "menubar.rectangle"
        case .cleaning: return "sparkles"
        case .alerts:   return "bell"
        case .coverage: return "chart.pie"
        case .about:    return "info.circle"
        }
    }
}

func hasFullDiskAccess() -> Bool {
    FileManager.default.isReadableFile(atPath: NSHomeDirectory() + "/.Trash")
}

// MARK: - Settings design system (v1.5)

/// Uppercase grey section header — the same `.caption.weight(.semibold)` + secondary on all 6 tabs.
struct SectionHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(0.6)
            .foregroundStyle(.secondary)
    }
}

/// Standard grouped card: corner radius 10pt, subtle fill + hairline stroke.
struct CardBox<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        VStack(spacing: 0) { content }
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08)))
    }
}

/// Standard action row: title (+ optional subtitle) on the left, the control(s) on the right.
struct ActionRow<Accessory: View>: View {
    let title: String
    let subtitle: String?
    let subtitleColor: Color?
    private let accessory: Accessory

    init(_ title: String, subtitle: String? = nil, subtitleColor: Color? = nil,
         @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleColor = subtitleColor
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(subtitleColor ?? Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 8)
            accessory
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsView: View {
    @ObservedObject var store: Store
    @ObservedObject var prefs: BarPrefs
    let onOpenReclaim: (() -> Void)?
    @State private var tab: SettingsTab
    @State private var previewWidth: CGFloat = 92
    @State private var confirmReset = false
    @StateObject private var coverage: CoverageModel

    init(store: Store, prefs: BarPrefs, initialTab: SettingsTab = .menuBar,
         onOpenReclaim: (() -> Void)? = nil, coverageModel: CoverageModel? = nil) {
        self.store = store
        self.prefs = prefs
        self.onOpenReclaim = onOpenReclaim
        _tab = State(initialValue: initialTab)
        _coverage = StateObject(wrappedValue: coverageModel ?? CoverageModel())
    }

    var body: some View {
        VStack(spacing: 0) {
            // Unified Toolbar Tabs
            HStack(spacing: 6) {
                ForEach(SettingsTab.allCases) { t in
                    Button { tab = t } label: {
                        VStack(spacing: 3) {
                            Image(systemName: t.symbol)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(tab == t ? Color.accentColor : Color.secondary)
                            Text(t.title)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(tab == t ? Color.primary : Color.secondary)
                        }
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .background(tab == t ? Color.primary.opacity(0.1) : .clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.04))

            Divider().opacity(0.5)

            ScrollView {
                Group {
                    switch tab {
                    case .general:  generalTab
                    case .menuBar:  menuBarTab
                    case .cleaning: cleaningTab
                    case .alerts:   alertsTab
                    case .coverage: CoverageTabView(store: store, model: coverage, onOpenReclaim: onOpenReclaim)
                    case .about:    AboutView(store: store)
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 480, height: 540)
    }

    // MARK: - Tab 1: General
    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("STARTUP & SCANNING")
                insetBox {
                    toggleRow("Launch StorageBar+ at login", isOn: $prefs.launchAtLogin)
                    Divider().opacity(0.4)
                    pickerRow("Free space refresh") {
                        Picker("", selection: $prefs.freeRefreshMins) {
                            Text("1 min").tag(1)
                            Text("5 min").tag(5)
                            Text("15 min").tag(15)
                        }.labelsHidden().frame(width: 110)
                    }
                    Divider().opacity(0.4)
                    pickerRow("Full disk scan") {
                        Picker("", selection: $prefs.fullScanMins) {
                            Text("30 min").tag(30)
                            Text("1 hour").tag(60)
                            Text("Manual only").tag(0)
                        }.labelsHidden().frame(width: 110)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("PERMISSIONS & SYSTEM")
                insetBox {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Full Disk Access").font(.system(size: 12.5))
                            Text(hasFullDiskAccess() ? "Granted — can measure Trash, Shared and Container VM sizes" : "Required for Trash, Shared, and Container VM sizes")
                                .font(.system(size: 11))
                                .foregroundStyle(hasFullDiskAccess() ? Color.green : Color.orange)
                        }
                        Spacer()
                        Button("Open Privacy ↗") {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                                NSWorkspace.shared.open(u)
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)

                    Divider().opacity(0.4)

                    HStack {
                        Text("macOS Storage Settings").font(.system(size: 12.5))
                        Spacer()
                        Button("Open Settings ↗") {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
                                NSWorkspace.shared.open(u)
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("RESET")
                insetBox {
                    HStack {
                        Text("Restore all settings to defaults").font(.system(size: 12.5))
                        Spacer()
                        Button(confirmReset ? "Click again to confirm" : "Reset to Defaults") {
                            if confirmReset {
                                prefs.resetToDefaults()
                                confirmReset = false
                            } else {
                                confirmReset = true
                            }
                        }
                        .controlSize(.small)
                        .tint(confirmReset ? .red : .secondary)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                }
            }
        }
    }

    // MARK: - Tab 2: Menu Bar (With AliasField & Validation)
    private var menuBarTab: some View {
        let ordered = prefs.orderedVolumes(from: store.volumes)
        let activeAliases = prefs.visibleVolumes(from: store.volumes).enumerated()
            .map { prefs.pref(for: $0.element, fallbackIndex: $0.offset).alias }

        return VStack(alignment: .leading, spacing: 18) {
            // Live Preview
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionHeader("PREVIEW")
                    Spacer()
                    Text("Width: \(Int(previewWidth))px")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(previewWidth > 160 ? Color.orange : Color.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                }

                HStack {
                    HStack(spacing: 10) {
                        Image(systemName: "apple.logo").font(.system(size: 12))
                        Text("Finder").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 10) {
                        livePreviewWidget
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.accentColor.opacity(0.45), lineWidth: 1))
                            .background(GeometryReader { g in
                                Color.clear.onAppear { previewWidth = g.size.width }
                                    .onChange(of: g.size.width) { _, w in previewWidth = w }
                            })
                        Image(systemName: "wifi").font(.system(size: 11))
                        Text("11:24").font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                    }
                }
                .padding(.horizontal, 12).frame(height: 36)
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.primary.opacity(0.08)))
            }

            // Display Mode
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("DISPLAY MODE")
                HStack(spacing: 8) {
                    ForEach(MenuBarMode.allCases) { m in
                        let active = prefs.mode == m
                        Button { prefs.mode = m } label: {
                            VStack(spacing: 7) {
                                modeMiniPreview(m)
                                    .frame(maxWidth: .infinity, minHeight: 34)
                                    .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 6))
                                Text(m.title)
                                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? Color.primary : Color.secondary)
                            }
                            .padding(8)
                            .background(active ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                                        in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke(active ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: active ? 1.5 : 1))
                        }
                        .buttonStyle(.plain)
                    }
                }

                insetBox {
                    toggleRow("Compact units (73G instead of 73.4 GB)", isOn: $prefs.compactUnits)
                    Divider().opacity(0.4)
                    toggleRow("Colorize text when low space", isOn: $prefs.colorizeLow)
                }
            }

            // Drives & Aliases
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionHeader("DRIVES & ALIASES")
                    Spacer()
                    Text("Max 3 chars · A-Z, 0-9").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                }

                insetBox {
                    ForEach(Array(ordered.enumerated()), id: \.element.id) { idx, v in
                        let p = prefs.pref(for: v, fallbackIndex: idx)
                        let isLow = prefs.isLowSpace(v)
                        let isDup = p.visible && activeAliases.filter { $0 == p.alias && !$0.isEmpty }.count > 1
                        if idx > 0 { Divider().opacity(0.4) }
                        HStack(spacing: 10) {
                            Toggle("", isOn: Binding(
                                get: { p.visible },
                                set: { val in prefs.update(mount: v.mount, fallback: p) { $0.visible = val } }
                            )).labelsHidden().toggleStyle(.checkbox)

                            Image(systemName: v.isInternal ? "internaldrive" : "externaldrive")
                                .font(.system(size: 12))
                                .foregroundStyle(isLow ? Color.orange : Color.secondary)
                                .frame(width: 16)

                            Text(v.name).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
                            Spacer()

                            HStack(spacing: 2) {
                                Button { prefs.move(volumes: store.volumes, from: idx, to: idx - 1) } label: {
                                    Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold))
                                }.buttonStyle(.plain).disabled(idx == 0).opacity(idx == 0 ? 0.25 : 0.7)
                                Button { prefs.move(volumes: store.volumes, from: idx, to: idx + 1) } label: {
                                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                                }.buttonStyle(.plain).disabled(idx == ordered.count - 1).opacity(idx == ordered.count - 1 ? 0.25 : 0.7)
                            }

                            AliasField(
                                placeholder: prefs.autoAlias(for: v.name),
                                isDuplicate: isDup,
                                text: Binding(
                                    get: { p.alias },
                                    set: { val in prefs.update(mount: v.mount, fallback: p) { $0.alias = val } }
                                )
                            )
                        }
                        .padding(.horizontal, 12).padding(.vertical, 7)
                    }
                }

                insetBox {
                    toggleRow("Hide disconnected drives from Menu Bar", isOn: $prefs.hideDisconnected)
                }
            }
        }
    }

    // MARK: - Tab 3: Cleaning
    private var cleaningTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("GIT WORKTREES SAFETY")
                insetBox {
                    toggleRow("Only clean merged or pushed worktrees", isOn: $prefs.onlyMergedWorktrees)
                    Divider().opacity(0.4)
                    toggleRow("Always ask for confirmation before deleting", isOn: $prefs.confirmBeforeDelete)
                    Divider().opacity(0.4)
                    toggleRow("Move to Trash instead of permanent delete", isOn: $prefs.moveToTrash)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionHeader("DEVELOPER SCAN FOLDERS")
                    Spacer()
                    Button("+ Add Folder") { pickScanFolder() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                insetBox {
                    ForEach(Array(prefs.devScanPaths.enumerated()), id: \.element) { idx, path in
                        if idx > 0 { Divider().opacity(0.4) }
                        HStack {
                            Image(systemName: "folder").font(.system(size: 12)).foregroundStyle(.secondary)
                            Text(path).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button {
                                prefs.devScanPaths.removeAll { $0 == path }
                            } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .disabled(prefs.devScanPaths.count <= 1)
                            .opacity(prefs.devScanPaths.count <= 1 ? 0.3 : 0.8)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("DISPLAY FILTER")
                insetBox {
                    pickerRow("Hide categories smaller than") {
                        Picker("", selection: $prefs.minCategoryMB) {
                            Text("None (show all)").tag(0)
                            Text("100 MB").tag(100)
                            Text("500 MB").tag(500)
                        }.labelsHidden().frame(width: 130)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("RECLAIM")
                insetBox {
                    ActionRow("Reclaimable space", subtitle: "node_modules, caches, Trash and Docker data") {
                        Button("Open Reclaim…") { onOpenReclaim?() }
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: Alerts
    private var alertsTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("LOW SPACE THRESHOLD")
                insetBox {
                    pickerRow("Trigger condition") {
                        Picker("", selection: $prefs.thresholdMode) {
                            ForEach(AlertThresholdMode.allCases) { m in Text(m.title).tag(m) }
                        }.labelsHidden().frame(width: 130)
                    }
                    Divider().opacity(0.4)
                    HStack {
                        Text(prefs.thresholdMode == .gb ? "Warn when free space is under" : "Warn when free space is under")
                            .font(.system(size: 12.5))
                        Spacer()
                        if prefs.thresholdMode == .gb {
                            Stepper("\(prefs.lowSpaceGB) GB", value: $prefs.lowSpaceGB, in: 5...500, step: 5)
                                .font(.system(size: 12.5, weight: .medium, design: .rounded)).monospacedDigit()
                        } else {
                            Stepper("\(prefs.lowSpacePercent)%", value: $prefs.lowSpacePercent, in: 5...50, step: 5)
                                .font(.system(size: 12.5, weight: .medium, design: .rounded)).monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    Divider().opacity(0.4)
                    toggleRow("Apply low-space warning to external drives", isOn: $prefs.applyToExternal)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("NOTIFICATIONS & CHART")
                insetBox {
                    toggleRow("Send macOS notification when low", isOn: $prefs.sendNotification)
                    Divider().opacity(0.4)
                    toggleRow("Notify at most once per day", isOn: $prefs.notifyOncePerDay)
                        .disabled(!prefs.sendNotification)
                        .opacity(prefs.sendNotification ? 1 : 0.45)
                    Divider().opacity(0.4)
                    toggleRow("Show threshold line on 7-day trend chart", isOn: $prefs.showThresholdLine)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHeader("RECLAIMABLE SPACE")
                insetBox {
                    toggleRow("Notify when reclaimable space is high", isOn: $prefs.reclaimAlert)
                    if prefs.reclaimAlert {
                        Divider().opacity(0.4)
                        pickerRow("Notify when reclaimable exceeds") {
                            Picker("", selection: $prefs.reclaimAlertGB) {
                                ForEach(BarPrefs.reclaimAlertChoices, id: \.self) { g in Text("\(g) GB").tag(g) }
                            }.labelsHidden().frame(width: 100)
                        }
                        Divider().opacity(0.4)
                        Text("At most once a day. StorageBar+ never deletes anything by itself — the notification opens Reclaim and you choose.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    // MARK: - Helpers
    private func pickScanFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            let home = NSHomeDirectory()
            let display = url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
            if !prefs.devScanPaths.contains(display) {
                prefs.devScanPaths.append(display)
            }
        }
    }

    @ViewBuilder
    private var livePreviewWidget: some View {
        let vols = Array(prefs.visibleVolumes(from: store.volumes).prefix(4))
        switch prefs.mode {
        case .stacked:
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    if vols.indices.contains(0) { previewPair(vols[0], idx: 0) }
                    if vols.indices.contains(2) { previewPair(vols[2], idx: 2) }
                }
                if vols.count > 1 {
                    HStack(spacing: 8) {
                        previewPair(vols[1], idx: 1)
                        if vols.indices.contains(3) { previewPair(vols[3], idx: 3) }
                    }
                }
            }
            .font(.system(size: 9, weight: .medium, design: .monospaced))
        case .inline:
            Text(vols.map { compactSize($0.free, compact: prefs.compactUnits) }.joined(separator: " · "))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
        case .bars:
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(vols) { v in
                    let usedRatio = v.total > 0 ? CGFloat(v.used) / CGFloat(v.total) : 0.2
                    RoundedRectangle(cornerRadius: 1)
                        .fill(prefs.colorizeLow && prefs.isLowSpace(v) ? Color.orange : (v.isInternal ? Color.accentColor : Color.cyan))
                        .frame(width: 3, height: max(3, 14 * usedRatio))
                }
            }
        case .single:
            Text(fmt(store.free))
                .font(.system(size: 11.5, weight: .medium, design: .rounded)).monospacedDigit()
        }
    }

    private func previewPair(_ v: Vol, idx: Int) -> some View {
        let alias = prefs.pref(for: v, fallbackIndex: idx).alias
        let isLow = prefs.colorizeLow && prefs.isLowSpace(v)
        return HStack(spacing: 3) {
            Text(alias).foregroundStyle(.secondary)
            Text(compactSize(v.free, compact: prefs.compactUnits))
                .foregroundStyle(isLow ? Color.orange : Color.primary)
        }
    }

    @ViewBuilder
    private func modeMiniPreview(_ m: MenuBarMode) -> some View {
        switch m {
        case .stacked: Text("HD 73G\nWD 799G").font(.system(size: 8.5, design: .monospaced)).multilineTextAlignment(.center)
        case .inline:  Text("73G · 799G").font(.system(size: 9, design: .monospaced))
        case .bars:
            HStack(alignment: .bottom, spacing: 3) {
                RoundedRectangle(cornerRadius: 1).fill(Color.accentColor).frame(width: 3, height: 11)
                RoundedRectangle(cornerRadius: 1).fill(Color.cyan).frame(width: 3, height: 6)
                RoundedRectangle(cornerRadius: 1).fill(Color.orange).frame(width: 3, height: 14)
                RoundedRectangle(cornerRadius: 1).fill(Color.green).frame(width: 3, height: 8)
            }
        case .single:  Text("73.41 GB").font(.system(size: 10, weight: .medium))
        }
    }

    private func sectionHeader(_ text: String) -> some View { SectionHeader(text) }

    private func insetBox<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        CardBox { content() }
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.system(size: 12.5))
            Spacer()
            Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func pickerRow<Content: View>(_ title: String, @ViewBuilder picker: () -> Content) -> some View {
        HStack {
            Text(title).font(.system(size: 12.5))
            Spacer()
            picker()
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }
}


// MARK: - About (5th Settings tab)

enum UpdateState {
    case idle, checking
    case done(UpdateInfo)
    case failed(String)
}

struct AboutView: View {
    @ObservedObject var store: Store
    @State private var copied = false
    @State private var copiedBrew = false
    @State private var updateState: UpdateState = .idle

    private var isChecking: Bool {
        if case .checking = updateState { return true }
        return false
    }

    private func runUpdateCheck() {
        updateState = .checking
        checkForUpdates { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let info): updateState = .done(info)
                case .failure(let error): updateState = .failed(error.localizedDescription)
                }
            }
        }
    }

    private let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    private let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "dev"
    private let bundleID = Bundle.main.bundleIdentifier ?? "info.gkz.storagebarplus"

    private var diagnosticsText: String {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let fda = hasFullDiskAccess() ? "granted" : "missing"
        return [
            "App: StorageBar+ (\(appVersion) / \(buildNumber))",
            "Bundle ID: \(bundleID)",
            "macOS: \(os) (arm64)",
            "Watched Mount: \(store.watchedMount)",
            "Full Disk Access: \(fda)",
            "History: ~/Library/Application Support/StorageBar+/history.json",
            "Repo: https://github.com/gkzlabs/storagebar-plus"
        ].joined(separator: "\n")
    }

    /// Left side of the UPDATES row — one short status line.
    private var updateStatus: String {
        switch updateState {
        case .idle: return "Not checked yet — you have v\(appVersion)"
        case .checking: return "Checking…"
        case .done(let info): return info.hasUpdate ? "v\(info.latest) available" : "Up to date (v\(info.current))"
        case .failed(let message): return message
        }
    }

    private var updateStatusColor: Color {
        switch updateState {
        case .done(let info) where info.hasUpdate: return .orange
        case .failed: return .orange
        default: return .secondary
        }
    }

    private var availableUpdate: UpdateInfo? {
        if case .done(let info) = updateState, info.hasUpdate { return info }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 48, height: 48)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("StorageBar+")
                        .font(.headline)
                    Text("Version \(appVersion) (\(buildNumber)) · Apple Silicon")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(bundleID)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("STORAGE & PRIVACY")
                CardBox {
                    ActionRow("History", subtitle: "~/Library/Application Support/StorageBar+/") { EmptyView() }
                    Divider().opacity(0.4)
                    ActionRow("Full Disk Access",
                              subtitle: hasFullDiskAccess() ? "Granted" : "Not granted",
                              subtitleColor: hasFullDiskAccess() ? .green : .orange) { EmptyView() }
                    Divider().opacity(0.4)
                    Text("Local-only. No analytics or telemetry — the network is used only when you press Check for Updates.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("UPDATES")
                CardBox {
                    ActionRow("Updates", subtitle: updateStatus, subtitleColor: updateStatusColor) {
                        if let info = availableUpdate {
                            HStack(spacing: 6) {
                                Button("Open Release ↗") { NSWorkspace.shared.open(info.releaseURL) }
                                    .controlSize(.small)
                                if info.isBrewInstall {
                                    Button(copiedBrew ? "Copied ✓" : "Copy brew upgrade") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(info.brewCommand, forType: .string)
                                        copiedBrew = true
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedBrew = false }
                                    }
                                    .controlSize(.small)
                                    .help(info.brewCommand)
                                }
                            }
                        } else {
                            HStack(spacing: 6) {
                                if isChecking { ProgressView().controlSize(.mini) }
                                Button(isChecking ? "Checking…" : "Check for Updates") { runUpdateCheck() }
                                    .controlSize(.small)
                                    .disabled(isChecking)
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("DIAGNOSTICS")
                CardBox {
                    ActionRow("Diagnostics", subtitle: "System info, scan stats & version") {
                        Button(copied ? "Copied ✓" : "Copy Diagnostics") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(diagnosticsText, forType: .string)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        }
                        .controlSize(.small)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionHeader("ATTRIBUTION")
                CardBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Link("gkzlabs/storagebar-plus (Fork)",
                             destination: URL(string: "https://github.com/gkzlabs/storagebar-plus")!)
                        Link("abdulfatiraziz/storagebar (Upstream, MIT)",
                             destination: URL(string: "https://github.com/abdulfatiraziz/storagebar")!)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Validated Alias Field

struct AliasField: View {
    let placeholder: String
    let isDuplicate: Bool
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .focused($focused)
            .textFieldStyle(.plain)
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .multilineTextAlignment(.center)
            .frame(width: 44, height: 24)
            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(borderColor, lineWidth: isDuplicate || focused ? 1.5 : 1)
            )
            .help(isDuplicate ? "Duplicate alias on Menu Bar" : "Max 3 letters/numbers (A-Z, 0-9)")
            .onChange(of: text) { _, newValue in
                let sanitized = String(
                    newValue.uppercased()
                        .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
                        .prefix(3)
                )
                if sanitized != newValue { text = sanitized }
            }
            .onChange(of: focused) { _, isFocused in
                if !isFocused && text.isEmpty { text = placeholder }
            }
            .onSubmit {
                if text.isEmpty { text = placeholder }
                focused = false
            }
    }

    private var borderColor: Color {
        if isDuplicate { return .orange }
        if focused { return .accentColor }
        return Color.primary.opacity(0.14)
    }
}

func compactSize(_ bytes: Int64, compact: Bool) -> String {
    let gb = Double(bytes) / 1_000_000_000
    if gb >= 1000 { return String(format: "%.1fT", gb / 1000) }
    return compact ? String(format: "%.0fG", gb) : String(format: "%.1f GB", gb)
}

// MARK: - App

/// Rasterizes a menu bar image at 2x into a plain bitmap (drawn in y-up coordinates, like an image file).
/// A lazy `NSImage(size:flipped:drawingHandler:)` gets an unflipped context in the real status bar but a
/// flipped one in off-screen snapshots, which swapped Stacked lines and flipped Bars to the top edge.
func makeStatusImage(width: CGFloat, height: CGFloat, appearance: NSAppearance?,
                     draw: (_ size: NSSize) -> Void) -> NSImage {
    let scale: CGFloat = 2
    let pxW = max(1, Int((width * scale).rounded(.up)))
    let pxH = max(1, Int((height * scale).rounded(.up)))
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let size = NSSize(width: width, height: height)
    if let appearance {
        // Dynamic colors (labelColor, systemBlue, systemCyan) must be resolved in the menu bar's
        // appearance; in a plain bitmap context they default to the light theme and go dark/unreadable
        // on a black menu bar.
        appearance.performAsCurrentDrawingAppearance { draw(size) }
    } else {
        draw(size)
    }
    NSGraphicsContext.restoreGraphicsState()
    let img = NSImage(size: NSSize(width: width, height: height))
    img.addRepresentation(rep)
    return img
}

// MARK: - Reclaim (sheet window + model)

final class ReclaimModel: ObservableObject {
    @Published var items: [ReclaimItem] = []
    @Published var sizes: [String: Int64] = [:]
    @Published var measuring = true
    @Published var selected: Set<String> = []
    @Published var running: String?
    @Published var results: [String: ReclaimOutcome] = [:]
    @Published var busy = false
    @Published var summary: String?

    static let groupOrder = ["Docker", "Package caches", "System & temp", "Trash", "node_modules"]

    /// Measures every item off the main thread (docker probes + du). node_modules sizes are reused from the Report.
    func load(report: Report?) {
        let loaded = reclaimItems(report: report)
        items = loaded
        measuring = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var s: [String: Int64] = [:]
            for it in loaded { s[it.id] = it.measure() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.sizes = s
                self.measuring = false
                self.selected = Set(loaded.filter { $0.tier == .safe && (s[$0.id] ?? 0) >= 1_000_000 }.map { $0.id })
            }
        }
    }

    /// Synchronous variant for the CLI snapshot mode (no run loop).
    func loadSync(report: Report?) {
        let loaded = reclaimItems(report: report)
        items = loaded
        var s: [String: Int64] = [:]
        for it in loaded { s[it.id] = it.measure() }
        sizes = s
        measuring = false
        selected = Set(loaded.filter { $0.tier == .safe && (s[$0.id] ?? 0) >= 1_000_000 }.map { $0.id })
    }

    var selectedBytes: Int64 { selected.reduce(0) { $0 + max(0, sizes[$1] ?? 0) } }

    /// Rows worth showing: at least 1 MB available, or unreadable (<0, e.g. Trash without Full Disk Access).
    func rows(_ group: String, tier: ReclaimTier) -> [ReclaimItem] {
        items.filter {
            guard $0.group == group, $0.tier == tier else { return false }
            let s = sizes[$0.id] ?? 0
            return s < 0 || s >= 1_000_000
        }
    }

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    /// Runs the selected items one by one on a background queue; results land on main.
    func runSelected() {
        guard !busy else { return }
        let todo = items.filter { selected.contains($0.id) && (sizes[$0.id] ?? 0) > 0 }
        guard !todo.isEmpty else { return }
        busy = true
        results = [:]
        summary = nil
        let runID = UUID().uuidString
        let dfBefore = diskSpace().free
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var freed: Int64 = 0
            var moved: Int64 = 0
            var entries: [ReclaimLogEntry] = []
            for it in todo {
                DispatchQueue.main.async { self?.running = it.id }
                let out = it.run(false)
                entries.append(ReclaimLogEntry(runID: runID, id: it.id, title: it.title, at: Date(),
                                               status: out.kind.rawValue, bytes: out.bytes, note: out.note,
                                               command: out.command, dfBefore: dfBefore, df30s: nil, df90s: nil))
                DispatchQueue.main.async {
                    self?.results[it.id] = out
                    self?.sizes[it.id] = 0
                    self?.selected.remove(it.id)
                }
                if out.kind == .freed { freed += out.bytes }
                if out.kind == .movedToTrash { moved += out.bytes }
            }
            for e in entries { appendReclaimLog(e) }
            let dfNow = diskSpace().free
            DispatchQueue.main.async {
                guard let self else { return }
                self.running = nil
                self.busy = false
                var parts: [String] = []
                if freed > 0 { parts.append("Reclaimed \(fmt(freed))") }
                if moved > 0 { parts.append("Moved to Trash \(fmt(moved)) — empty Trash to free it") }
                if parts.isEmpty { parts.append("Nothing was freed") }
                parts.append("Disk free now \(fmt(dfNow)) (syncing…)")
                self.summary = parts.joined(separator: "\n")
            }
            // df can lag a docker prune (OrbStack trims asynchronously): verify at +30s and +90s.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
                patchReclaimLog(runID: runID, after30: diskSpace().free)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 60) {
                    patchReclaimLog(runID: runID, after90: diskSpace().free)
                }
            }
        }
    }
}

struct ReclaimRowView: View {
    @ObservedObject var model: ReclaimModel
    let item: ReclaimItem

    var body: some View {
        let size = model.sizes[item.id] ?? 0
        let result = model.results[item.id]
        let usable = size > 0
        HStack(alignment: .top, spacing: 8) {
            Button { model.toggle(item.id) } label: {
                Image(systemName: model.selected.contains(item.id) ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13))
                    .foregroundStyle(item.tier == .careful ? Color.orange : Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(!usable || model.busy)
            .opacity(usable ? 1 : 0.35)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 6)
                    if model.running == item.id {
                        ProgressView().controlSize(.small)
                    } else if let r = result {
                        Text(outcomeText(r))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(r.kind == .failed ? Color.red : Color.secondary)
                    } else if size < 0 {
                        Text("needs Full Disk Access")
                            .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color.orange)
                    } else {
                        Text(fmt(size))
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Text(item.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                if let r = result, !r.note.isEmpty {
                    Text(r.note).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if usable && !model.busy { model.toggle(item.id) } }
    }

    private func outcomeText(_ o: ReclaimOutcome) -> String {
        switch o.kind {
        case .freed: return "freed \(fmt(o.bytes))"
        case .movedToTrash: return "moved \(fmt(o.bytes))"
        case .skipped: return "skipped"
        case .failed: return "failed"
        }
    }
}

struct ReclaimSheet: View {
    @ObservedObject var store: Store
    @ObservedObject var model: ReclaimModel
    let open: (String) -> Void
    let close: () -> Void
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Reclaim").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("Disk free \(fmt(store.free))")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).monospacedDigit()
            }
            if let s = model.summary {
                Text(s).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.measuring {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Measuring what can be reclaimed…").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            } else if model.items.isEmpty {
                Text("Nothing to reclaim on this Mac.").font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) { sections }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 10)
                }
                .frame(minHeight: 260, maxHeight: 420)
            }

            Divider()
            HStack(spacing: 8) {
                Text(model.busy ? "Working…" : "Selected \(fmt(model.selectedBytes))")
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                Spacer()
                Button("Close") { close() }.disabled(model.busy)
                Button(model.busy ? "Reclaiming…" : "Reclaim \(fmt(model.selectedBytes))") { confirm = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy || model.measuring || model.selectedBytes <= 0)
            }
        }
        .padding(16)
        .frame(width: 470)
        .alert("Reclaim \(fmt(model.selectedBytes))?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Reclaim", role: .destructive) { model.runSelected() }
        } message: {
            Text(confirmText)
        }
    }

    @ViewBuilder private var sections: some View {
        ForEach(ReclaimModel.groupOrder, id: \.self) { group in
            let safe = model.rows(group, tier: .safe)
            let care = model.rows(group, tier: .careful)
            if !safe.isEmpty || !care.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.uppercased())
                        .font(.system(size: 10.5, weight: .semibold)).tracking(0.6)
                        .foregroundStyle(.tertiary)
                    ForEach(safe, id: \.id) { item in ReclaimRowView(model: model, item: item) }
                    if !care.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Needs care — tick to include")
                                .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.orange)
                            ForEach(care, id: \.id) { item in ReclaimRowView(model: model, item: item) }
                        }
                        .padding(8)
                        .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    private var confirmText: String {
        let picked = model.items.filter { model.selected.contains($0.id) }
        let care = picked.filter { $0.tier == .careful }
        var msg = "These items are deleted permanently — they are not moved to the Trash."
        if !care.isEmpty {
            msg += "\n\nNeeds care:\n" + care.map { "• \($0.title)" }.joined(separator: "\n")
        }
        return msg
    }
}

// MARK: - Coverage tab (v1.3)

final class CoverageModel: ObservableObject {
    @Published var report: CoverageReport?
    @Published var measuring = false
    @Published var explaining = false
    @Published var explainRows: [CoverageRow]?
    private var loadedAt: Date?

    /// Uses the scan the Store already has (never triggers a full scan from Settings).
    func load(report: Report?, force: Bool = false) {
        guard let report else { return }
        if !force, let at = loadedAt, at == report.at, self.report != nil { return }
        loadedAt = report.at
        measuring = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let cr = coverageReport(report: report)
            DispatchQueue.main.async {
                self?.report = cr
                self?.measuring = false
            }
        }
    }

    /// Synchronous variant for the CLI snapshot mode (no run loop).
    func loadSync(scan: Report) {
        loadedAt = scan.at
        report = coverageReport(report: scan)
    }

    func explain() {
        guard !explaining else { return }
        explaining = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let rows = explainUnexplained()
            DispatchQueue.main.async {
                self?.explainRows = rows
                self?.explaining = false
            }
        }
    }
}

struct CoverageTabView: View {
    @ObservedObject var store: Store
    @ObservedObject var model: CoverageModel
    let onOpenReclaim: (() -> Void)?
    @State private var technical: Bool
    @State private var showDetails = false
    @State private var hoveredRow: String?

    init(store: Store, model: CoverageModel, onOpenReclaim: (() -> Void)? = nil, initialTechnical: Bool = false) {
        self.store = store
        self.model = model
        self.onOpenReclaim = onOpenReclaim
        _technical = State(initialValue: initialTechnical)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let cr = model.report {
                summary(cr)
                areasSection(cr)
                if let rows = model.explainRows { explainSection(rows) }
                footer(cr)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reconciling with the APFS volumes…").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            }
        }
        .onAppear { model.load(report: store.report) }
        .onChange(of: store.report?.at) { _, _ in model.load(report: store.report) }
    }

    // MARK: Human names, symbols, colours (plain-language table)

    private struct AreaStyle {
        let name: String
        let symbol: String
        let tint: Color
        let path: String
        let reclaimable: Bool
    }

    private func style(_ r: CoverageRow) -> AreaStyle {
        switch r.id {
        case "wt":             return .init(name: "Worktrees", symbol: "arrow.triangle.branch", tint: .green, path: "git worktrees", reclaimable: false)
        case "nm":             return .init(name: "node_modules", symbol: "shippingbox.fill", tint: .orange, path: "~/…/node_modules", reclaimable: true)
        case "cache":          return .init(name: "Caches", symbol: "archivebox.fill", tint: .purple, path: "~/Library/Caches", reclaimable: true)
        case "media":          return .init(name: "Media", symbol: "photo.on.rectangle", tint: .pink, path: "~/Movies, Music, Pictures", reclaimable: false)
        case "trash":          return .init(name: "Trash", symbol: "trash.fill", tint: .red, path: "~/.Trash", reclaimable: true)
        case "apps":           return .init(name: "Apps", symbol: "square.grid.2x2.fill", tint: .blue, path: "/Applications", reclaimable: false)
        case "appdata":        return .init(name: "App Data", symbol: "folder.fill", tint: .blue, path: "~/Library/Application Support", reclaimable: false)
        case "tools":          return .init(name: "Dev Tools & Dot Folders", symbol: "terminal.fill", tint: .teal, path: "~ (dot folders)", reclaimable: false)
        case "projects":       return .init(name: "Projects", symbol: "chevron.left.forwardslash.chevron.right", tint: .green, path: "~/Projects", reclaimable: false)
        case "home":           return .init(name: "Documents & Home", symbol: "house.fill", tint: .blue, path: home, reclaimable: false)
        case "var.library":    return .init(name: "Shared Library", symbol: "folder.fill", tint: .gray, path: "/Library", reclaimable: false)
        case "var.homebrew":   return .init(name: "Homebrew Packages", symbol: "shippingbox.fill", tint: .brown, path: "/opt/homebrew", reclaimable: true)
        case "var.private":    return .init(name: "System Temp & Logs", symbol: "doc.text.fill", tint: .gray, path: "/private/var", reclaimable: false)
        case "var.datasystem": return .init(name: "macOS System Files", symbol: "gearshape.2.fill", tint: .gray, path: "/System/Volumes/Data/System", reclaimable: false)
        case "var.shared":     return .init(name: "Shared Users", symbol: "person.2.fill", tint: .indigo, path: "/Users/Shared", reclaimable: false)
        case "homelib":        return .init(name: "App Support & Settings", symbol: "slider.horizontal.3", tint: .blue, path: "~/Library", reclaimable: false)
        case "docker":         return .init(name: "Docker & Container VM", symbol: "cube.fill", tint: .blue, path: "~/Library/Group Containers (OrbStack)", reclaimable: false)
        default:               return .init(name: r.title, symbol: "folder", tint: .secondary, path: r.title, reclaimable: false)
        }
    }

    private static let revealIDs: Set<String> = [
        "cache", "trash", "apps", "appdata", "var.library", "var.homebrew", "var.private",
        "var.datasystem", "var.shared", "homelib", "projects", "home"
    ]

    // MARK: Summary card

    private func summary(_ cr: CoverageReport) -> some View {
        let pct = cr.dataBytes > 0 ? Int((Double(cr.unexplained) / Double(cr.dataBytes)) * 100) : 0
        let warn = pct > 5
        let detailsVisible = technical || showDetails
        let notes = cr.notes.filter { note in
            let l = note.lowercased()
            return !l.contains("purgeable") && !l.contains("need full disk access")
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ACCOUNTED FOR")
                        .font(.caption.weight(.semibold)).tracking(0.6)
                        .foregroundStyle(Color.blue)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(fmt(cr.dataCovered)).font(.system(size: 22, weight: .bold, design: .rounded))
                            .monospacedDigit().fixedSize()
                        Text("of \(fmt(cr.dataBytes))")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .lineLimit(1).fixedSize()
                    }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("HIDDEN & SYSTEM")
                        .font(.caption.weight(.semibold)).tracking(0.6)
                        .foregroundStyle(warn ? Color.orange : Color.secondary)
                    Text("\(fmt(cr.unexplained)) · \(pct)%")
                        .font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(warn ? Color.orange : Color.secondary)
                }
                .fixedSize()
            }
            GeometryReader { geo in
                let w = geo.size.width
                let covered = cr.dataBytes > 0 ? max(0, min(1, Double(cr.dataCovered) / Double(cr.dataBytes))) : 0
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(warn ? Color.orange.opacity(0.75) : Color.primary.opacity(0.08))
                    RoundedRectangle(cornerRadius: 3).fill(Color.accentColor.opacity(0.85))
                        .frame(width: w * CGFloat(covered))
                }
            }
            .frame(height: 6)
            if cr.purgeable > 0 {
                Text("Includes \(fmt(cr.purgeable)) purgeable (macOS frees automatically)")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            if detailsVisible {
                Text("Container \(cr.containerRef) · used \(fmt(cr.containerUsed)) · free \(fmt(cr.containerFree))")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            ForEach(notes, id: \.self) { note in
                Text(note).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { showDetails.toggle() } label: {
                HStack(spacing: 3) {
                    Text("Details")
                    Image(systemName: detailsVisible ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(technical)
            .help(technical ? "Always open in Technical mode" : "Container usage (APFS)")
        }
        .padding(12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.07)))
    }

    // MARK: Area rows

    private func areasSection(_ cr: CoverageReport) -> some View {
        let rows = cr.dataAreas.filter { $0.bytes != 0 }.sorted { max(0, $0.bytes) > max(0, $1.bytes) }
        let locked = cr.dataAreas.filter { $0.bytes < 0 }
        return VStack(alignment: .leading, spacing: 8) {
            SectionHeader("ON THE DATA VOLUME")
            if !locked.isEmpty { permissionBanner(locked) }
            CardBox {
                ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                    if idx > 0 { Divider().padding(.leading, 32).opacity(0.35) }
                    areaRow(row)
                }
            }
        }
    }

    /// The single place that asks for Full Disk Access (replaces the per-row buttons).
    private func permissionBanner(_ locked: [CoverageRow]) -> some View {
        let names = locked.map { style($0).name }
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 16))
                .foregroundStyle(Color.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(locked.count) areas are hidden by macOS privacy")
                    .font(.system(size: 12, weight: .medium))
                Text(names.joined(separator: ", "))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button("Allow Access") { openFullDiskAccess() }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.orange.opacity(0.3)))
    }

    private func areaRow(_ r: CoverageRow) -> some View {
        let st = style(r)
        let denied = r.bytes < 0
        let hovered = hoveredRow == r.id
        let dockerBytes = r.id == "docker" ? r.children.reduce(0) { $0 + max(0, $1.bytes) } : 0
        let help = "\(st.path) · measured via \(r.source)" + (r.note.isEmpty ? "" : " · \(r.note)")
        return HStack(spacing: 8) {
            Image(systemName: st.symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(denied ? Color.secondary : st.tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(st.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(denied ? Color.secondary : Color.primary)
                if technical {
                    Text(st.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                if dockerBytes > 0 {
                    Text("Docker ~\(fmt(dockerBytes)) · needs FDA for VM disk")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if hovered && !denied {
                HStack(spacing: 6) {
                    if st.reclaimable {
                        Button { onOpenReclaim?() } label: {
                            Label("Reclaim", systemImage: "arrow.clockwise.circle")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.mini)
                        .help("Open Reclaim — review before anything is deleted")
                    }
                    if Self.revealIDs.contains(r.id) {
                        Button { reveal(r) } label: {
                            Image(systemName: "folder").font(.system(size: 11))
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.mini)
                        .help("Reveal in Finder")
                    }
                }
            }
            if denied {
                HStack(spacing: 3) {
                    Image(systemName: "lock.fill").font(.system(size: 9, weight: .semibold))
                    Text("Locked").font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: Capsule())
            } else {
                Text(fmt(r.bytes)).font(.system(size: 12, weight: .medium, design: .rounded))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            if technical {
                Text(r.source == "docker system df" ? "docker df" : r.source)
                    .font(.system(size: 9.5)).foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .trailing).lineLimit(1)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(hovered ? Color.primary.opacity(0.035) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredRow = r.id }
            else if hoveredRow == r.id { hoveredRow = nil }
        }
        .help(help)
    }

    private func reveal(_ r: CoverageRow) {
        var path = style(r).path
        if path.hasPrefix("~/") { path = home + String(path.dropFirst(1)) }
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    // MARK: Explain ("Inspect")

    private func explainSection(_ rows: [CoverageRow]) -> some View {
        let flat = flattenExplain(rows)
        return VStack(alignment: .leading, spacing: 6) {
            SectionHeader("WHERE THE REST IS")
            CardBox {
                ForEach(Array(flat.prefix(14).enumerated()), id: \.offset) { idx, item in
                    HStack(spacing: 8) {
                        Text(item.row.title).font(.system(size: 11.5, weight: item.depth == 0 ? .medium : .regular))
                            .foregroundStyle(item.depth == 0 ? Color.primary : Color.secondary)
                            .lineLimit(1).truncationMode(.middle)
                            .padding(.leading, CGFloat(item.depth) * 14)
                        Spacer(minLength: 6)
                        if item.row.bytes < 0 {
                            Text("needs Full Disk Access").font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.orange)
                        } else {
                            Text(fmt(item.row.bytes)).font(.system(size: 11.5, design: .rounded))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    if idx < min(flat.count, 14) - 1 { Divider().opacity(0.3) }
                }
            }
            if flat.count > 14 {
                Text("+ \(flat.count - 14) more — run `StorageBar --explain` in Terminal for the full list")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
        }
    }

    private func flattenExplain(_ rows: [CoverageRow], _ depth: Int = 0) -> [(row: CoverageRow, depth: Int)] {
        var out: [(row: CoverageRow, depth: Int)] = []
        for r in rows {
            out.append((r, depth))
            if depth < 1 { out += flattenExplain(r.children, depth + 1) }
        }
        return out
    }

    // MARK: Footer

    private func footer(_ cr: CoverageReport) -> some View {
        HStack(spacing: 8) {
            Button {
                model.explain()
            } label: {
                HStack(spacing: 5) {
                    if model.explaining { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "magnifyingglass") }
                    Text(model.explainRows == nil ? "Inspect \(fmt(cr.unexplained))" : "Refresh Inspect")
                }
                .font(.system(size: 11.5, weight: .semibold))
            }
            .disabled(model.explaining || model.measuring)
            Spacer()
            HStack(spacing: 6) {
                Text("Technical").font(.system(size: 11.5)).foregroundStyle(.secondary)
                Toggle("", isOn: $technical).labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
            .help("Show full paths and where each number was measured")
        }
    }

    private func openFullDiskAccess() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(u)
        }
    }
}

extension StorageBarApp: UNUserNotificationCenterDelegate {
    /// Show banners while the app is active too (the default presentation option is silent).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Tapping the reclaimable-space alert opens Reclaim — nothing is deleted automatically.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.identifier.hasPrefix("reclaim") {
            DispatchQueue.main.async { [weak self] in self?.openReclaim() }
        }
        completionHandler()
    }
}

final class StorageBarApp: NSObject, NSApplicationDelegate {
    let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    let store = Store()
    let prefs = BarPrefs()
    var settingsWindow: NSWindow?
    var reclaimWindow: NSWindow?
    var reclaimModel: ReclaimModel?
    let queue = DispatchQueue(label: "storagebar.clean", qos: .utility)
    let fullScanQueue = DispatchQueue(label: "storagebar.scan.full", qos: .background)
    let volumeScanQueue = DispatchQueue(label: "storagebar.scan.volume", qos: .background)
    var volumeScanGen = 0
    private var mountDebounce: DispatchWorkItem?
    var freeTimer: Timer?
    var scanTimer: Timer?
    var currentFreeMins = -1
    var currentScanMins = -1
    var notifAuthorized: Bool?

    func applicationDidFinishLaunching(_ n: Notification) {
        status.button?.image = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "Storage")
        status.button?.imagePosition = .imageLeading
        status.button?.target = self
        status.button?.action = #selector(togglePanel)
        // Notification taps: the reclaimable-space alert opens the Reclaim sheet (see the delegate extension).
        UNUserNotificationCenter.current().delegate = self

        // Drives can come and go while the app runs (and sleep/wake can drop them silently).
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(onVolumeMount(_:)),
                       name: NSWorkspace.didMountNotification, object: nil)
        nc.addObserver(self, selector: #selector(onVolumeUnmount(_:)),
                       name: NSWorkspace.didUnmountNotification, object: nil)
        nc.addObserver(self, selector: #selector(onVolumeMount(_:)),
                       name: NSWorkspace.didRenameVolumeNotification, object: nil)
        nc.addObserver(self, selector: #selector(onWake),
                       name: NSWorkspace.didWakeNotification, object: nil)
        // Bars/Stacked are rasterized in the menu bar's appearance: redraw when the theme flips.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(onAppearanceChange),
            name: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil)

        let actions = PanelActions(
            rescan: { [weak self] in self?.rescan() },
            clean: { [weak self] in self?.clean() },
            reclaim: { [weak self] in
                self?.popover.performClose(nil)
                self?.openReclaim()
            },
            settings: { [weak self] in
                self?.popover.performClose(nil)
                self?.openSettings()
            },
            quit: { NSApp.terminate(nil) },
            open: { [weak self] path in
                self?.popover.performClose(nil)
                if path.hasPrefix("x-apple."), let u = URL(string: path) {
                    NSWorkspace.shared.open(u)          // System Settings deep links
                } else {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
            },
            watch: { [weak self] mount in self?.watch(mount) })
        let host = NSHostingController(rootView: PanelView(store: store, prefs: prefs, actions: actions))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true

        prefs.onChange = { [weak self] in self?.prefsChanged() }
        store.onFreeChanged = { [weak self] in self?.updateBar() }
        applyLoginItem()

        updateBar()
        rescan()
        if !store.onBootDisk { scanVolume(store.watchedMount) }
        restartTimers()
    }

    @objc func togglePanel() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = status.button {
            updateBar()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    @objc private func onAppearanceChange(_ n: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.updateBar()
            // The status bar's vibrant appearance can flip a beat after the distributed notification.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.updateBar() }
        }
    }

    /// Open (or focus) the app's own Settings window.
    func openSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(store: store, prefs: prefs,
                                                                  onOpenReclaim: { [weak self] in self?.openReclaim() }))
            let w = NSWindow(contentViewController: host)
            w.title = "StorageBar+ Settings"
            w.styleMask = [.titled, .closable]
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            settingsWindow = w
        }
        if let w = settingsWindow {
            // Center on the screen that currently holds the pointer. NSWindow.center() before the
            // app is activated can drop a fixed-size window at the top edge on multi-display setups.
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            if let vf = screen?.visibleFrame {
                let sz = w.frame.size
                w.setFrameOrigin(NSPoint(x: (vf.midX - sz.width / 2).rounded(),
                                         y: (vf.midY - sz.height / 2).rounded()))
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Open (or focus) the Reclaim window. Sizes are measured fresh when it opens.
    func openReclaim() {
        if reclaimWindow == nil {
            let model = ReclaimModel()
            let host = NSHostingController(rootView: ReclaimSheet(
                store: store, model: model,
                open: { path in NSWorkspace.shared.open(URL(fileURLWithPath: path)) },
                close: { [weak self] in self?.reclaimWindow?.orderOut(nil) }))
            let w = NSWindow(contentViewController: host)
            w.title = "StorageBar+ Reclaim"
            w.styleMask = [.titled, .closable]
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            reclaimWindow = w
            reclaimModel = model
        }
        reclaimModel?.load(report: store.report)
        if let w = reclaimWindow {
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            if let vf = screen?.visibleFrame {
                let sz = w.frame.size
                w.setFrameOrigin(NSPoint(x: (vf.midX - sz.width / 2).rounded(),
                                         y: (vf.midY - sz.height / 2).rounded()))
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        reclaimWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Settings side effects

    /// Anything in Settings changed: refresh the bar, timers, login item.
    func prefsChanged() {
        updateBar()
        restartTimers()
        applyLoginItem()
        if (prefs.sendNotification || prefs.reclaimAlert) && notifAuthorized == nil { requestNotificationsIfNeeded() }
    }

    /// Launch at login via SMAppService (macOS 13+; the app is signed ad-hoc, so failures are logged, not fatal).
    func applyLoginItem() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let service = SMAppService.mainApp
        let want = prefs.launchAtLogin
        guard want != (service.status == .enabled) else { return }
        do {
            if want { try service.register() } else { try service.unregister() }
            // One login mechanism only: the LaunchAgent written by install.sh would open a second copy.
            removeLegacyLaunchAgent()
        } catch {
            NSLog("StorageBar+: login item \(want ? "register" : "unregister") failed: \(error.localizedDescription)")
        }
    }

    /// Drop the old `install.sh` LaunchAgent once SMAppService manages login items.
    func removeLegacyLaunchAgent() {
        let label = "com.abdulfatiraziz.storagebar"
        let plist = "\(home)/Library/LaunchAgents/\(label).plist"
        guard fm.fileExists(atPath: plist) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(getuid())/\(label)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        try? fm.removeItem(atPath: plist)
    }

    /// (Re)build the free-space and full-scan timers from the General tab values. `fullScanMins == 0` = manual only.
    /// `force` recreates both even if the intervals are unchanged (used after wake from sleep).
    func restartTimers(force: Bool = false) {
        if force || prefs.freeRefreshMins != currentFreeMins {
            currentFreeMins = prefs.freeRefreshMins
            freeTimer?.invalidate()
            freeTimer = Timer.scheduledTimer(withTimeInterval: max(60, Double(prefs.freeRefreshMins) * 60), repeats: true) { [weak self] _ in
                self?.store.refreshFree()
            }
        }
        if force || prefs.fullScanMins != currentScanMins {
            currentScanMins = prefs.fullScanMins
            scanTimer?.invalidate()
            scanTimer = nil
            if prefs.fullScanMins > 0 {
                scanTimer = Timer.scheduledTimer(withTimeInterval: Double(prefs.fullScanMins) * 60, repeats: true) { [weak self] _ in
                    self?.rescan()
                }
            }
        }
    }

    // MARK: - Low space notification

    func requestNotificationsIfNeeded() {
        guard Bundle.main.bundleURL.pathExtension == "app", notifAuthorized == nil else { return }
        notifAuthorized = false
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { self.notifAuthorized = granted }
        }
    }

    func checkLowSpace() {
        guard prefs.sendNotification else { return }
        let vols = store.volumes.filter { prefs.applyToExternal || $0.isInternal }
        guard let low = vols.first(where: { prefs.isLowSpace($0) }) else { return }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }   // CLI test modes: skip
        let d = UserDefaults.standard
        if prefs.notifyOncePerDay, let last = d.object(forKey: "al.lastNotified") as? Date,
           Calendar.current.isDateInToday(last) { return }
        requestNotificationsIfNeeded()
        guard notifAuthorized == true else { return }
        let content = UNMutableNotificationContent()
        content.title = "StorageBar+ — low disk space"
        content.body = "\(low.name) has \(fmt(low.free)) free"
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "low-\(low.mount)", content: content, trigger: nil))
        d.set(Date(), forKey: "al.lastNotified")
    }

    /// Reclaimable-space alert (v1.5): threshold from Alerts › RECLAIMABLE SPACE, at most one notification
    /// per day, never deletes anything. A tap opens the Reclaim sheet (delegate above).
    func checkReclaimable() {
        guard prefs.reclaimAlert, let report = store.report else { return }
        let reclaimable = reclaimableBytes(report)
        let d = UserDefaults.standard
        let due = reclaimAlertDue(reclaimable: reclaimable, thresholdGB: prefs.reclaimAlertGB,
                                  lastNotified: d.object(forKey: "al.lastReclaimNotified") as? Date,
                                  now: Date())
        guard due else { return }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }   // CLI test modes: skip
        requestNotificationsIfNeeded()
        guard notifAuthorized == true else { return }
        let content = UNMutableNotificationContent()
        content.title = "StorageBar+ — reclaimable space is high"
        content.body = "\(fmt(reclaimable)) can be reclaimed (threshold \(prefs.reclaimAlertGB) GB). Open Reclaim to review."
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "reclaim-alert", content: content, trigger: nil))
        d.set(Date(), forKey: "al.lastReclaimNotified")
    }

    // MARK: - Mount / unmount / wake

    @objc private func onVolumeMount(_ n: Notification) {
        // Debounce 0.5 s: an SSD with several partitions can post mount notifications in a burst.
        scheduleVolumesRefresh(delay: 0.5)
    }

    @objc private func onVolumeUnmount(_ n: Notification) {
        if let path = (n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path {
            // 1. Return the RAM of the ejected drive's folder cache immediately.
            store.volumeItems.removeValue(forKey: path)

            // 2. If the panel/menu bar was watching (or scanning) that drive, drop stale results
            //    and fall back to the boot disk.
            if store.watchedMount == path {
                volumeScanGen &+= 1
                store.scanningVolume = false
                store.watch("/")            // refreshFree() -> onFreeChanged -> updateBar()
            }
        }
        NSLog("StorageBar+: drive unmounted %@", (n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path ?? "?")
        scheduleVolumesRefresh(delay: 0.1)
    }

    @objc private func onWake() {
        scheduleVolumesRefresh(delay: 0.5)
        restartTimers(force: true)
    }

    private func scheduleVolumesRefresh(delay: TimeInterval) {
        mountDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Enumerate mounted volumes off the main thread (qos: .background).
            self.volumeScanQueue.async { [weak self] in
                let freshVolumes = localVolumes()
                let mountedPaths = Set(freshVolumes.map(\.mount))

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.store.volumes = freshVolumes

                    // Evict caches of drives that vanished (e.g. ejected during sleep: no notification arrived).
                    let stale = self.store.volumeItems.keys.filter { !mountedPaths.contains($0) }
                    for cachedMount in stale { self.store.volumeItems.removeValue(forKey: cachedMount) }

                    // Watched drive gone without a didUnmountNotification (sleep/eject): back to "/".
                    if !self.store.onBootDisk, !mountedPaths.contains(self.store.watchedMount) {
                        self.volumeScanGen &+= 1
                        self.store.scanningVolume = false
                        self.store.watch("/")
                    }

                    NSLog("StorageBar+: drives refreshed (%d mounted)", freshVolumes.count)
                    self.updateBar()
                    self.store.refreshFree()
                }
            }
        }
        mountDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Bundled menu bar template icon (MenuBarIcon.png + @2x in Resources). nil for CLI builds outside the bundle.
    private func menuBarIcon() -> NSImage? {
        // Prefer the @2x bitmap: loading only the 18 px 1x file and letting the button upscale it to 2x
        // makes the outline and inner segments blur into a blob.
        var img = NSImage(named: "MenuBarIcon")
        if img == nil {
            for name in ["MenuBarIcon@2x", "MenuBarIcon"] {
                if let u = Bundle.main.url(forResource: name, withExtension: "png"),
                   let loaded = NSImage(contentsOf: u) {
                    img = loaded
                    break
                }
            }
        }
        guard let img else { return nil }
        img.isTemplate = true
        img.size = NSSize(width: 18, height: 18)
        return img
    }

    /// Non-template copy of the bundled menu bar glyph for drawing into a raster (nil outside the app bundle).
    private func bundledMenuBarGlyph() -> NSImage? {
        for name in ["MenuBarIcon@2x", "MenuBarIcon"] {
            if let u = Bundle.main.url(forResource: name, withExtension: "png"), let img = NSImage(contentsOf: u) {
                img.size = NSSize(width: 18, height: 18)
                return img
            }
        }
        return nil
    }

    /// Appearance used to resolve colors in the raster bar images.
    /// Follow the menu bar itself (status button `effectiveAppearance`): `vibrantLight` → light chrome
    /// (black text, matches the other menu bar items) and `vibrantDark` → dark chrome (white text).
    /// Note the menu bar's appearance can differ from the app/system appearance (e.g. dark mode with a
    /// light-tinted menu bar), so NSApp.effectiveAppearance is the wrong source here.
    private func menuBarDrawingAppearance() -> NSAppearance {
        let source = status.button?.effectiveAppearance ?? NSApp.effectiveAppearance
        let dark = source.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSAppearance(named: dark ? .darkAqua : .aqua) ?? source
    }

    /// Concrete text/icon color for the current menu bar theme (white on dark, black on light, orange when low).
    private func barTextColor(_ appearance: NSAppearance, low: Bool) -> NSColor {
        if low { return NSColor(srgbRed: 1.0, green: 0.57, blue: 0.18, alpha: 1) }
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? .white : .black
    }

    // MARK: - Menu bar

    func updateBar() {
        checkLowSpace()
        checkReclaimable()
        let barAppearance = menuBarDrawingAppearance()
        let vols = Array(prefs.visibleVolumes(from: store.volumes).prefix(4))
        let watched = store.volumes.first { $0.mount == store.watchedMount }
        let watchedLow = watched.map { prefs.isLowSpace($0) }
            ?? prefs.isLow(free: store.free, total: store.total, isInternal: store.onBootDisk)

        switch prefs.mode {
        case .single:
            // Rasterized like Stacked/Bars: the status bar button's attributedTitle/template tint resolve
            // against its own vibrantLight appearance and come out black on a dark menu bar.
            status.button?.attributedTitle = NSAttributedString(string: "")
            status.button?.contentTintColor = nil
            status.button?.imagePosition = .imageOnly
            let low = watchedLow && prefs.colorizeLow
            let tc = barTextColor(barAppearance, low: low)
            let font = NSFont.menuBarFont(ofSize: 0)
            let text = " " + (store.total > 0 ? fmt(store.free) : "—")
            let tw = ceil((text as NSString).size(withAttributes: [.font: font]).width)
            let iconW: CGFloat = 18
            let glyph = bundledMenuBarGlyph()
            let img = makeStatusImage(width: iconW + tw + 2, height: 22, appearance: barAppearance) { size in
                let iconRect = NSRect(x: 0, y: 2, width: iconW, height: iconW)
                if let glyph {
                    glyph.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                } else if let sf = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "Storage") {
                    sf.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
                }
                tc.setFill()
                iconRect.fill(using: .sourceAtop)       // tint the glyph with the theme text color

                let str = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: tc])
                let bh = ceil(str.boundingRect(with: NSSize(width: tw + 4, height: 22),
                                               options: [.usesLineFragmentOrigin]).height)
                str.draw(with: NSRect(x: iconW, y: (22 - bh) / 2, width: tw + 2, height: bh + 1),
                         options: [.usesLineFragmentOrigin])
            }
            status.button?.image = img

        case .inline:
            status.button?.image = nil
            status.button?.contentTintColor = nil
            let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
            let text = vols.map { compactSize($0.free, compact: prefs.compactUnits) }.joined(separator: " · ")
            let tc = barTextColor(barAppearance, low: false)
            status.button?.attributedTitle = NSAttributedString(string: text.isEmpty ? fmt(store.free) : text,
                                                               attributes: [.font: font, .foregroundColor: tc])

        case .bars:
            status.button?.attributedTitle = NSAttributedString(string: "")
            status.button?.contentTintColor = nil
            status.button?.imagePosition = .imageOnly
            let barW: CGFloat = 3, gap: CGFloat = 3, maxH: CGFloat = 14
            let totalW = max(12, CGFloat(vols.count) * (barW + gap) - gap)
            let colorLow = prefs.colorizeLow
            let lowFlags = vols.map { prefs.isLowSpace($0) }
            let img = makeStatusImage(width: totalW, height: maxH, appearance: barAppearance) { _ in
                for (i, v) in vols.enumerated() {
                    let ratio = v.total > 0 ? CGFloat(v.used) / CGFloat(v.total) : 0.2
                    let isLow = colorLow && i < lowFlags.count && lowFlags[i]
                    let color: NSColor = isLow ? .systemOrange : (v.isInternal ? .systemBlue : .systemCyan)
                    color.setFill()
                    let h = max(3, maxH * ratio)
                    // y-up raster: y = 0 is the bottom edge, so every bar grows upward from the baseline.
                    NSBezierPath(roundedRect: NSRect(x: CGFloat(i) * (barW + gap), y: 0, width: barW, height: h),
                                 xRadius: 1, yRadius: 1).fill()
                }
            }
            status.button?.image = img

        case .stacked:
            status.button?.contentTintColor = nil
            guard !vols.isEmpty else {
                status.button?.image = nil
                status.button?.imagePosition = .imageLeading
                status.button?.attributedTitle = NSAttributedString(
                    string: " " + (store.total > 0 ? fmt(store.free) : "—"),
                    attributes: [.font: NSFont.menuBarFont(ofSize: 0)])
                return
            }
            // Two-line labels are drawn into an image: an attributed title taller than
            // one line gets its bottom row clipped by NSStatusBarButton's 22 pt height.
            struct BarPair { let alias: String; let text: String; let low: Bool }
            let colorLow = prefs.colorizeLow
            let compact = prefs.compactUnits
            func pair(_ v: Vol, _ idx: Int) -> BarPair {
                let isLow = colorLow && prefs.isLowSpace(v)
                return BarPair(alias: prefs.pref(for: v, fallbackIndex: idx).alias,
                               text: compactSize(v.free, compact: compact), low: isLow)
            }
            var top: [BarPair] = []
            var bottom: [BarPair] = []
            if vols.indices.contains(0) { top.append(pair(vols[0], 0)) }
            if vols.indices.contains(2) { top.append(pair(vols[2], 2)) }
            if vols.count > 1 {
                bottom.append(pair(vols[1], 1))
                if vols.indices.contains(3) { bottom.append(pair(vols[3], 3)) }
            }
            let measureFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .medium)
            func lineWidth(_ pairs: [BarPair]) -> CGFloat {
                pairs.enumerated().reduce(0) { acc, e in
                    let w = (e.element.alias + " " + e.element.text as NSString)
                        .size(withAttributes: [.font: measureFont]).width
                    return acc + w + (e.offset > 0 ? 10 : 0)
                }
            }
            let W = ceil(max(lineWidth(top), lineWidth(bottom))) + 3
            let img = makeStatusImage(width: W, height: 22, appearance: barAppearance) { size in
                let font = NSFont.monospacedSystemFont(ofSize: 9, weight: .medium)
                func line(_ pairs: [BarPair]) -> NSAttributedString {
                    let out = NSMutableAttributedString()
                    for (i, p) in pairs.enumerated() {
                        if i > 0 {
                            out.append(NSAttributedString(string: "  ", attributes: [.font: font]))
                        }
                        out.append(NSAttributedString(string: p.alias + " ", attributes: [
                            .font: font, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.72)]))
                        out.append(NSAttributedString(string: p.text, attributes: [
                            .font: font, .foregroundColor: p.low ? NSColor.systemOrange : NSColor.labelColor]))
                    }
                    return out
                }
                // y-up raster: the first line sits in the top half (y 11..22), the second in the bottom half.
                line(top).draw(with: NSRect(x: 1, y: 11, width: size.width - 2, height: 11), options: [.usesLineFragmentOrigin])
                line(bottom).draw(with: NSRect(x: 1, y: 0, width: size.width - 2, height: 11), options: [.usesLineFragmentOrigin])
            }
            status.button?.attributedTitle = NSAttributedString(string: "")
            status.button?.imagePosition = .imageOnly
            status.button?.image = img
        }
    }

    func rescan() {
        if store.scanning { return }
        store.scanning = true
        fullScanQueue.async {
            let r = scanAll()
            DispatchQueue.main.async {
                withAnimation(.smooth) {
                    self.store.report = r
                    self.store.volumes = r.volumes
                    self.store.scanning = false
                }
                self.updateBar()
            }
        }
    }

    /// Point the menu bar at another drive, then size its top-level folders.
    func watch(_ mount: String) {
        store.watch(mount)
        if store.onBootDisk {
            volumeScanGen += 1            // drop any in-flight external scan result
            store.scanningVolume = false
        } else {
            scanVolume(mount)
        }
        updateBar()
    }

    /// External drives are measured on their own queue (never stuck behind the 90 s full scan).
    /// A generation token discards results when the user has already switched to another drive.
    func scanVolume(_ mount: String) {
        guard mount != "/" else {
            store.scanningVolume = false
            return
        }
        volumeScanGen += 1
        let gen = volumeScanGen
        store.scanningVolume = true
        volumeScanQueue.async { [weak self] in
            let items = folderSizes(on: mount)
            DispatchQueue.main.async {
                guard let self, self.volumeScanGen == gen else { return }
                self.store.volumeItems[mount] = items
                self.store.scanningVolume = false
                // Evict cached folders of drives that are no longer mounted.
                let activeMounts = Set(self.store.volumes.map(\.mount))
                self.store.volumeItems = self.store.volumeItems.filter { activeMounts.contains($0.key) }
            }
        }
    }

    // MARK: - Cleaning (follows the Cleaning tab)

    func clean() {
        guard !store.cleaning, let r = store.report else { return }
        store.cleaning = true
        let onlyMerged = prefs.onlyMergedWorktrees
        queue.async {
            // Refresh remote branches so "merged/pushed" is current, then re-check everything.
            for repo in Set(r.worktrees.map { $0.repo }) { git(repo, "fetch", "--all", "--prune", "-q") }
            let busy = busyPaths()
            let candidates = scanWorktrees(roots: r.devRootsSnapshot.isEmpty ? devRoots : r.devRootsSnapshot).filter { w in
                // Safe = no uncommitted changes; onlyMergedWorktrees off also allows local-only commits.
                let eligible = onlyMerged ? w.safeToRemove : (w.dirty == 0)
                return eligible && !busy.contains { $0 == w.path || $0.hasPrefix(w.path + "/") }
            }
            DispatchQueue.main.async { self.confirm(candidates) }
        }
    }

    func confirm(_ candidates: [Worktree]) {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        guard !candidates.isEmpty else {
            let a = NSAlert()
            a.messageText = "Nothing to clean"
            a.informativeText = "Every worktree either has uncommitted changes, has commits that aren't merged or pushed, or is open in an app."
            a.runModal()
            store.cleaning = false
            return
        }
        let moveToTrash = prefs.moveToTrash
        let bytes = candidates.reduce(0) { $0 + $1.bytes }
        var list = candidates.prefix(20).map { "• \($0.name)  (\(fmt($0.bytes)), \($0.state))" }
        if candidates.count > 20 { list.append("…and \(candidates.count - 20) more") }
        if prefs.confirmBeforeDelete {
            let a = NSAlert()
            a.messageText = moveToTrash
                ? "Move \(candidates.count) worktree\(candidates.count == 1 ? "" : "s") to Trash and free \(fmt(bytes))?"
                : "Remove \(candidates.count) worktree\(candidates.count == 1 ? "" : "s") and free \(fmt(bytes))?"
            a.informativeText = "Each one has no uncommitted changes, "
                + (prefs.onlyMergedWorktrees ? "its commits are already merged or pushed, " : "")
                + "and no app or terminal is using it. Branches and commits are kept.\n\n" + list.joined(separator: "\n")
            a.addButton(withTitle: moveToTrash ? "Move to Trash \(candidates.count)" : "Remove \(candidates.count)")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else {
                store.cleaning = false
                return
            }
        }
        removeWorktrees(candidates, moveToTrash: moveToTrash)
    }

    func removeWorktrees(_ candidates: [Worktree], moveToTrash: Bool) {
        let showDone = prefs.confirmBeforeDelete
        queue.async {
            var failed: [Worktree] = []
            if moveToTrash {
                for w in candidates {
                    do {
                        try fm.trashItem(at: URL(fileURLWithPath: w.path), resultingItemURL: nil)
                        git(w.repo, "worktree", "prune")
                    } catch { failed.append(w) }
                }
            } else {
                // Plain `git worktree remove` (no --force): git itself refuses anything with changes.
                failed = candidates.filter { git($0.repo, "worktree", "remove", $0.path).code != 0 }
            }
            DispatchQueue.main.async {
                self.store.cleaning = false
                let moved = candidates.count - failed.count
                if showDone {
                    let done = NSAlert()
                    done.messageText = (moveToTrash ? "Moved \(moved)" : "Removed \(moved)")
                        + " worktree\(moved == 1 ? "" : "s")"
                    if !failed.isEmpty {
                        done.informativeText = "Kept these:\n" + failed.map { "• \($0.name)" }.joined(separator: "\n")
                    }
                    done.runModal()
                }
                self.rescan()
            }
        }
    }
}

// `StorageBar+ --store-test` exercises the async Store init/refresh path and prints the state.
if CommandLine.arguments.contains("--store-test") {
    _ = NSApplication.shared
    let st = Store()
    var fired = 0
    st.onFreeChanged = { fired += 1 }
    RunLoop.current.run(until: Date().addingTimeInterval(2.0))
    print("free=\(fmt(st.free)) total=\(fmt(st.total)) volumes=\(st.volumes.count) watched=\(st.watchedMount) history=\(st.history.count) onFreeChanged=\(fired)")
    exit(0)
}

// `StorageBar+ --bench` runs one full scan with per-step timings.
if CommandLine.arguments.contains("--bench") {
    let r = scanAll(profile: true)
    print("Summary: node_modules=\(r.nodeModules.count), caches=\(r.caches.count), folders=\(r.folders.count), worktrees=\(r.worktrees.count)")
    exit(0)
}

// `StorageBar+ --worktrees` lists the worktrees the scanner sees and their state.
if CommandLine.arguments.contains("--worktrees") {
    let list = scanWorktrees(roots: devRoots)
    print("\(list.count) worktrees")
    for w in list { print("  \(w.state)  dirty=\(w.dirty)  \(fmt(w.bytes))  \(w.path)") }
    exit(0)
}

// `StorageBar+ --roots` prints the folders the scanner walks; `--login-status` prints the SMAppService state.
if CommandLine.arguments.contains("--roots") {
    for r in devRoots { print(r) }
    exit(0)
}
if CommandLine.arguments.contains("--login-status") {
    let st: String
    switch SMAppService.mainApp.status {
    case .enabled: st = "enabled"
    case .notRegistered: st = "notRegistered"
    case .notFound: st = "notFound"
    case .requiresApproval: st = "requiresApproval"
    @unknown default: st = "unknown"
    }
    print("launchAtLogin pref=\(BarPrefs().launchAtLogin) SMAppService=\(st)")
    exit(0)
}

// `StorageBar+ --volumes` lists the mounted drives; `--folders <mount>` sizes the top level of one.
if CommandLine.arguments.contains("--volumes") {
    for v in localVolumes() {
        print("\(v.isInternal ? "internal" : "external")  \(v.name)  \(v.mount)  used \(fmt(v.used)) of \(fmt(v.total))  free \(fmt(v.free))")
    }
    exit(0)
}

if let i = CommandLine.arguments.firstIndex(of: "--folders"), i + 1 < CommandLine.arguments.count {
    let mount = CommandLine.arguments[i + 1]
    let items = folderSizes(on: mount)
    print("\(mount): \(items.count) folders, \(fmt(totalBytes(items)))")
    items.prefix(12).forEach { print("   \(fmt($0.bytes))  \($0.path)") }
    exit(0)
}

// `StorageBar+ --report` prints one scan to the terminal and exits (handy for checking numbers).
if CommandLine.arguments.contains("--report") {
    let (free, size) = diskSpace()
    let r = scanAll()
    print("Free \(fmt(free)) of \(fmt(size))")
    print("Worktrees \(fmt(r.worktrees.reduce(0) { $0 + $1.bytes })) (\(r.worktrees.count), \(r.worktrees.filter { $0.safeToRemove }.count) safe to clean)")
    for (label, items) in [("node_modules", r.nodeModules), ("Caches", r.caches), ("Media", r.media), ("Biggest folders", r.folders)] {
        print("\(label) \(fmt(totalBytes(items))) (\(items.count))")
        items.prefix(5).forEach { print("   \(fmt($0.bytes))  \($0.name) \($0.note)") }
    }
    print("Trash \(fmt(r.trash))\nSwap \(fmt(r.swap))")
    exit(0)
}

// `StorageBar+ --snapshot out.png [dark] [open-id]` renders the panel to an image (for checking the design).
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    let args = CommandLine.arguments
    let store = Store()
    store.report = scanAll()
    if let w = args.firstIndex(of: "--watch"), w + 1 < args.count {
        store.watchedMount = args[w + 1]
        if !store.onBootDisk { store.volumeItems[args[w + 1]] = folderSizes(on: args[w + 1]) }
    }
    store.refreshFreeNow()
    let prefs = BarPrefs()
    let dark = args.contains("dark")
    let actions = PanelActions(rescan: {}, clean: {}, reclaim: {}, settings: {}, quit: {}, open: { _ in }, watch: { _ in })
    let view = PanelView(store: store, prefs: prefs, actions: actions)
        .background(dark ? Color(white: 0.16) : Color(white: 0.97))
        .environment(\.colorScheme, dark ? .dark : .light)
    MainActor.assumeIsolated {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        if let img = renderer.nsImage, let tiff = img.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: args[i + 1]))
        }
    }
    exit(0)
}

// `StorageBar+ --snapshot-settings out.png [tab] [dark]` renders the Settings window to an image (design check).
// Uses a real (off-screen) hosting view + cacheDisplay so AppKit controls (Toggle, TextField) render for real.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), i + 1 < CommandLine.arguments.count {
    let args = CommandLine.arguments
    let store = Store()
    var r = Report()
    r.volumes = localVolumes()
    store.report = r
    store.refreshFreeNow()
    let prefs = BarPrefs()
    let dark = args.contains("dark")
    let tabArg = args.count > i + 2 ? args[i + 2] : "menuBar"
    let initialTab = SettingsTab(rawValue: tabArg) ?? .menuBar
    // The Coverage tab needs a real scan (positions, sizes); load it synchronously so the snapshot is stable.
    var coverageModel: CoverageModel?
    if initialTab == .coverage {
        let report = scanAll()
        store.report = report
        let m = CoverageModel()
        m.loadSync(scan: report)
        coverageModel = m
    }
    let root = SettingsView(store: store, prefs: prefs, initialTab: initialTab, coverageModel: coverageModel)
        .background(dark ? Color(white: 0.16) : Color(white: 0.97))
        .environment(\.colorScheme, dark ? .dark : .light)
    _ = NSApplication.shared
    let host = NSHostingView(rootView: root)
    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    host.frame = NSRect(x: 0, y: 0, width: 480, height: 540)
    let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    win.contentView = host
    win.setFrameOrigin(NSPoint(x: -3000, y: -3000))   // off-screen: never flashes on the user's display
    win.orderFront(nil)
    host.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    host.layoutSubtreeIfNeeded()
    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
    }
    win.orderOut(nil)
    exit(0)
}

// `StorageBar+ --snapshot-bar out.png [stacked|inline|bars|single]` renders the real menu bar button (design check).
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-bar"), i + 1 < CommandLine.arguments.count {
    let args = CommandLine.arguments
    let mode = args.count > i + 2 ? args[i + 2] : "stacked"
    UserDefaults.standard.set(mode, forKey: "mb.mode")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    if args.contains("dark") { app.appearance = NSAppearance(named: .darkAqua) }
    if args.contains("light") { app.appearance = NSAppearance(named: .aqua) }
    let a = StorageBarApp()
    if args.contains("dark") { a.status.button?.appearance = NSAppearance(named: .vibrantDark) }
    if args.contains("light") { a.status.button?.appearance = NSAppearance(named: .vibrantLight) }
    a.store.volumes = localVolumes()
    a.store.refreshFreeNow()
    a.updateBar()
    RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    if let btn = a.status.button {
        print("mode \(mode): button \(btn.frame.size) fitting \(btn.fittingSize) image \(String(describing: btn.image?.size))")
        print("title: \(btn.attributedTitle.string.replacingOccurrences(of: "\n", with: "\\n"))")
        // Render through the view (cacheDisplay) so the flipped status-bar view context is honoured
        // exactly like the real menu bar; drawing the cell into an unflipped bitmap context mirrored
        // lazy NSImage drawing handlers.
        btn.layoutSubtreeIfNeeded()
        let sz = btn.bounds.size
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((sz.width * 2).rounded()),
                                      pixelsHigh: Int((sz.height * 2).rounded()), bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            rep.size = sz
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = ctx
                NSColor(white: 0.22, alpha: 1).setFill()
                NSRect(origin: .zero, size: sz).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
            btn.cacheDisplay(in: btn.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
        }
    }
    exit(0)
}

// `StorageBar+ --reclaim-list [--scan]` — one line per reclaim item: id|tier|bytes|state
if CommandLine.arguments.contains("--reclaim-list") {
    let args = CommandLine.arguments
    let items = reclaimItems(report: args.contains("--scan") ? scanAll() : nil)
    for it in items {
        let b = it.measure()
        let state = b < 0 ? "unavailable" : (b == 0 ? "empty" : "available")
        print("\(it.id)|\(it.tier.rawValue)|\(b)|\(state)")
    }
    exit(0)
}

// `StorageBar+ --reclaim-dry-run [id ...]` — measures only; prints the command each item would run.
if CommandLine.arguments.contains("--reclaim-dry-run") {
    let args = CommandLine.arguments
    let ids = args.drop { $0 != "--reclaim-dry-run" }.dropFirst().filter { !$0.hasPrefix("--") }
    let items = reclaimItems().filter { ids.isEmpty || ids.contains($0.id) }
    for it in items {
        let b = it.measure()
        let o = it.run(true)
        print("\(it.id)|\(it.tier.rawValue)|\(b)|\(o.command)")
    }
    exit(0)
}

// `StorageBar+ --reclaim-run <id> --yes` — runs one item and records it in the ledger.
if let i = CommandLine.arguments.firstIndex(of: "--reclaim-run"), i + 1 < CommandLine.arguments.count {
    let args = CommandLine.arguments
    guard args.contains("--yes") else { print("refusing to run without --yes"); exit(2) }
    guard let item = reclaimItem(id: args[i + 1]) else { print("unknown id \(args[i + 1])"); exit(2) }
    let runID = UUID().uuidString
    let (dfBefore, _) = diskSpace()
    let out = item.run(false)
    let (dfAfter, _) = diskSpace()
    appendReclaimLog(ReclaimLogEntry(runID: runID, id: item.id, title: item.title, at: Date(),
                                     status: out.kind.rawValue, bytes: out.bytes, note: out.note,
                                     command: out.command, dfBefore: dfBefore, df30s: nil, df90s: nil))
    print("\(item.id)|\(out.kind.rawValue)|\(out.bytes)|dfBefore=\(dfBefore)|dfAfter=\(dfAfter)|\(out.note)")
    exit(0)
}

// `StorageBar+ --snapshot-reclaim out.png [dark]` renders the Reclaim sheet to an image (design check).
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-reclaim"), i + 1 < CommandLine.arguments.count {
    let args = CommandLine.arguments
    let store = Store()
    let report = scanAll()
    store.report = report
    store.refreshFreeNow()
    let model = ReclaimModel()
    model.loadSync(report: report)
    let dark = args.contains("dark")
    let root = ReclaimSheet(store: store, model: model, open: { _ in }, close: {})
        .background(dark ? Color(white: 0.16) : Color(white: 0.97))
        .environment(\.colorScheme, dark ? .dark : .light)
    _ = NSApplication.shared
    let host = NSHostingView(rootView: root)
    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    host.frame = NSRect(x: 0, y: 0, width: 470, height: 620)
    let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    win.contentView = host
    win.setFrameOrigin(NSPoint(x: -3000, y: -3000))
    win.orderFront(nil)
    host.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    host.layoutSubtreeIfNeeded()
    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
    }
    win.orderOut(nil)
    exit(0)
}

// `StorageBar+ --coverage` — reconcile measured categories against the APFS truth (diskutil plist).
if CommandLine.arguments.contains("--coverage") {
    let r = scanAll()
    print(coverageText(coverageReport(report: r)))
    exit(0)
}

// `StorageBar+ --explain` — fresh top-level walk of where unexplained space can hide.
if CommandLine.arguments.contains("--explain") {
    print(explainText(explainUnexplained()))
    exit(0)
}

// `StorageBar+ --snapshot-coverage out.png [dark]` renders the Settings › Coverage tab (design check).
if let i = CommandLine.arguments.firstIndex(of: "--snapshot-coverage"), i + 1 < CommandLine.arguments.count {
    let args = CommandLine.arguments
    let store = Store()
    let report = scanAll()
    store.report = report
    store.refreshFreeNow()
    let model = CoverageModel()
    model.loadSync(scan: report)
    let dark = args.contains("dark")
    let technical = args.contains("technical")
    let root = CoverageTabView(store: store, model: model, initialTechnical: technical)
        .padding(18)
        .frame(width: 480, alignment: .topLeading)
        .background(dark ? Color(white: 0.16) : Color(white: 0.97))
        .environment(\.colorScheme, dark ? .dark : .light)
    _ = NSApplication.shared
    let host = NSHostingView(rootView: root)
    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    host.frame = NSRect(x: 0, y: 0, width: 480, height: 620)
    let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    win.contentView = host
    win.setFrameOrigin(NSPoint(x: -3000, y: -3000))
    win.orderFront(nil)
    host.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    host.layoutSubtreeIfNeeded()
    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1]))
    }
    win.orderOut(nil)
    exit(0)
}

// `StorageBar+ --single-pass <devRoot>…` — dev-folder buckets + captured node_modules as TSV
// (`F\tbytes\tpath` / `N\tbytes\tpath`). Used by the CI smoke test to compare against `du -skx`.
if let idx = CommandLine.arguments.firstIndex(of: "--single-pass") {
    let roots = Array(CommandLine.arguments.dropFirst(idx + 1))
    var buckets: [String] = []
    for root in roots {
        for p in children(root) {
            let sub = children(p)
            if sub.isEmpty { buckets.append(p) } else { buckets += sub }
        }
    }
    buckets.removeAll { ($0 as NSString).lastPathComponent.lowercased() == "node_modules" }
    let res = fastwalkDevSinglePass(roots: roots, buckets: buckets)
    for (p, b) in res.folders.sorted(by: { $0.key < $1.key }) { print("F\t\(b)\t\(p)") }
    for (p, b) in res.nodeModules.sorted(by: { $0.key < $1.key }) { print("N\t\(b)\t\(p)") }
    exit(0)
}

// `StorageBar+ --check-update` — GitHub Releases check; prints `current|latest|up-to-date[|brew]`.
if CommandLine.arguments.contains("--check-update") {
    switch checkForUpdatesSync() {
    case .success(let info):
        print(updateCLILine(info))
        exit(0)
    case .failure(let error):
        print("error|\(error.localizedDescription)")
        exit(1)
    }
}

// `StorageBar+ --fastwalk <path...> [--compare]` — getattrlistbulk sizer; `--compare` also runs du.
if CommandLine.arguments.contains("--fastwalk") {
    let args = CommandLine.arguments
    let compare = args.contains("--compare")
    let paths = args.drop { $0 != "--fastwalk" }.dropFirst().filter { !$0.hasPrefix("--") }
    for p in paths {
        let t0 = Date()
        let b = fastwalkSizes([p])[p] ?? 0
        let dt = Date().timeIntervalSince(t0)
        var line = String(format: "fastwalk %12lld  %6.2fs  %@", b, dt, p)
        if compare {
            let t1 = Date()
            let d = duSizesSys([p])[p] ?? 0
            let dt2 = Date().timeIntervalSince(t1)
            let diff = d > 0 ? Double(b - d) / Double(d) * 100 : 0
            line += String(format: "\n     du %12lld  %6.2fs  diff=%+.2f%%", d, dt2, diff)
        }
        print(line)
    }
    exit(0)
}

// `StorageBar+ --reclaim-alert-test <reclaimableGB> <thresholdGB> <none|today|yesterday>` — the
// reclaimable-alert decision (threshold + once-per-day) without posting any notification.
if let i = CommandLine.arguments.firstIndex(of: "--reclaim-alert-test"), i + 3 < CommandLine.arguments.count {
    let reclaimableGB = Int64(CommandLine.arguments[i + 1]) ?? 0
    let thresholdGB = Int(CommandLine.arguments[i + 2]) ?? 10
    let lastArg = CommandLine.arguments[i + 3]
    let now = Date()
    let cal = Calendar.current
    var last: Date?
    if lastArg == "today" { last = now }
    else if lastArg == "yesterday" { last = cal.date(byAdding: .day, value: -1, to: now) }
    let fire = reclaimAlertDue(reclaimable: reclaimableGB * 1_000_000_000, thresholdGB: thresholdGB,
                               lastNotified: last, now: now, calendar: cal)
    print("reclaimable=\(reclaimableGB)GB threshold=\(thresholdGB)GB last=\(lastArg) -> \(fire ? "fire" : "skip")")
    exit(0)
}

let app = NSApplication.shared
let delegate = StorageBarApp()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
