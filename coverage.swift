// StorageBar+ coverage: reconciles what the app measured against the APFS truth.
// Truth comes from `diskutil apfs list -plist` (single-dash flags) — never from `du` on a whole volume.
import Foundation

// MARK: - APFS truth

struct DiskTruth {
    struct Vol { let name: String; let role: String; let device: String; let bytes: Int64 }
    struct Container { let ref: String; let ceiling: Int64; let free: Int64; let volumes: [Vol] }
    struct Snapshot { let volume: String; let name: String; let purgeable: Bool }

    let containers: [Container]
    let snapshots: [Snapshot]

    /// The container that holds the boot Data volume.
    var boot: Container? { containers.first { $0.volumes.contains { $0.role == "Data" } } }
    func volume(role: String) -> Vol? { boot?.volumes.first { $0.role == role } }
    var used: Int64 { max(0, (boot?.ceiling ?? 0) - (boot?.free ?? 0)) }

    static func load() -> DiskTruth? {
        let out = run("/usr/sbin/diskutil", ["apfs", "list", "-plist"], timeout: 15).out
        guard let data = out.data(using: .utf8),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any],
              let raw = dict["Containers"] as? [[String: Any]] else { return nil }

        let containers = raw.map { c -> Container in
            let vols: [Vol] = (c["Volumes"] as? [[String: Any]] ?? []).map { v in
                let roles = v["Roles"] as? [String] ?? []
                return Vol(name: v["Name"] as? String ?? "?",
                           role: roles.first ?? "",
                           device: v["DeviceIdentifier"] as? String ?? "",
                           bytes: (v["CapacityInUse"] as? NSNumber)?.int64Value ?? 0)
            }
            return Container(ref: c["ContainerReference"] as? String ?? "?",
                             ceiling: (c["CapacityCeiling"] as? NSNumber)?.int64Value ?? 0,
                             free: (c["CapacityFree"] as? NSNumber)?.int64Value ?? 0,
                             volumes: vols)
        }

        // Local snapshots per mounted APFS volume (read-only; deleting them needs root and is not automated).
        var snaps: [Snapshot] = []
        for mount in ["/", "/System/Volumes/Data"] {
            let s = run("/usr/sbin/diskutil", ["apfs", "listSnapshots", "-plist", mount], timeout: 10).out
            guard let d = s.data(using: .utf8),
                  let o = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil),
                  let sd = o as? [String: Any],
                  let arr = sd["Snapshots"] as? [[String: Any]] else { continue }
            for item in arr {
                snaps.append(Snapshot(volume: mount,
                                      name: item["SnapshotName"] as? String ?? "?",
                                      purgeable: item["Purgeable"] as? Bool ?? false))
            }
        }
        return DiskTruth(containers: containers, snapshots: snaps)
    }
}

// MARK: - Rows

struct CoverageRow {
    var id: String
    var title: String
    var bytes: Int64          // -1 = can't measure (TCC / Full Disk Access)
    var source: String        // du · diskutil · sysctl · docker system df · report
    var access: String        // ok · needs Full Disk Access · n/a
    var note: String = ""
    var children: [CoverageRow] = []
}

func coverageReadable(_ path: String) -> Bool {
    (try? fm.contentsOfDirectory(atPath: path)) != nil
}

/// Bytes on disk for a directory's children. Unreadable (TCC) → -1, never 0.
func coverageDir(_ path: String, id: String, title: String, source: String = "du") -> CoverageRow {
    guard fm.fileExists(atPath: path) else {
        return CoverageRow(id: id, title: title, bytes: 0, source: source, access: "ok")
    }
    guard coverageReadable(path) else {
        return CoverageRow(id: id, title: title, bytes: -1, source: source, access: "needs Full Disk Access")
    }
    let kids = children(path)
    // A child we cannot list is TCC-protected — du would print 0 for it, which reads as "empty".
    // Mark it -1 instead so the UI says "needs Full Disk Access".
    let readable = kids.filter { coverageReadable($0) }
    let blocked = kids.filter { !coverageReadable($0) }
    let sizes = duSizes(readable)
    var rows = readable.map { p in
        CoverageRow(id: id + "." + (p as NSString).lastPathComponent,
                    title: (p as NSString).lastPathComponent,
                    bytes: sizes[p] ?? 0, source: source, access: "ok")
    }.filter { $0.bytes >= 1_000_000 }.sorted { $0.bytes > $1.bytes }
    rows += blocked.map { p in
        CoverageRow(id: id + "." + (p as NSString).lastPathComponent,
                    title: (p as NSString).lastPathComponent,
                    bytes: -1, source: source, access: "needs Full Disk Access")
    }
    let note = blocked.isEmpty ? "" : "\(blocked.count) folder(s) need Full Disk Access"
    let positive = rows.reduce(0) { $0 + max(0, $1.bytes) }
    // Everything readable inside is empty but something is locked → the size is unknown, not 0.
    let unknown = positive == 0 && !blocked.isEmpty
    return CoverageRow(id: id, title: title, bytes: unknown ? -1 : positive, source: source,
                       access: unknown ? "needs Full Disk Access" : "ok", note: note, children: rows)
}

func coverageFile(_ path: String, id: String, title: String, source: String = "du") -> CoverageRow {
    guard fm.fileExists(atPath: path) else { return CoverageRow(id: id, title: title, bytes: 0, source: source, access: "ok") }
    guard coverageReadable(path) else {
        return CoverageRow(id: id, title: title, bytes: -1, source: source, access: "needs Full Disk Access")
    }
    let sizes = duSizes([path])
    return CoverageRow(id: id, title: title, bytes: sizes[path] ?? 0, source: source, access: "ok")
}

// MARK: - Coverage report

struct CoverageReport {
    var truth: DiskTruth?
    var containerRef: String = ""
    var containerUsed: Int64 = 0
    var containerFree: Int64 = 0
    var purgeable: Int64 = 0
    var volumes: [CoverageRow] = []
    var dataAreas: [CoverageRow] = []
    var dataBytes: Int64 = 0        // Data volume CapacityInUse (truth)
    var dataCovered: Int64 = 0      // Σ measured areas
    var unexplained: Int64 = 0
    var notes: [String] = []
}

/// Free space the OS reports without counting purgeable; the gap to `diskSpace().free` is purgeable.
func volumeFreeAvail(at mount: String = "/") -> Int64 {
    let v = try? URL(fileURLWithPath: mount).resourceValues(forKeys: [.volumeAvailableCapacityKey])
    return Int64(v?.volumeAvailableCapacity ?? 0)
}

/// Same slices as Store.categories (boot disk) so the numbers reconcile with what the popover shows.
private func reportDataAreas(_ r: Report) -> [CoverageRow] {
    var rows: [CoverageRow] = []
    let wtPaths = r.worktrees.map { $0.path + "/" }
    let outside = { (items: [Item]) in items.filter { i in !wtPaths.contains { i.path.hasPrefix($0) } } }
    let wtBytes = r.worktrees.reduce(0) { $0 + $1.bytes }
    let nm = outside(r.nodeModules)
    let media = outside(r.media)

    // APFS is case-insensitive: children() returns the on-disk case ("~/projects") while the
    // configured root may be "~/Projects" — compare lowercased on both sides or everything lands in "other".
    let roots = r.devRootsSnapshot.map { $0.lowercased() }
    let inDev = { (p: String) in let lp = p.lowercased(); return roots.contains { lp.hasPrefix($0 + "/") } }
    let inHome = { (p: String) in (p as NSString).deletingLastPathComponent == home }
    let name = { (p: String) in (p as NSString).lastPathComponent }
    let devTotal = r.folders.filter { inDev($0.path) }.reduce(0) { $0 + $1.bytes }
    let projects = max(0, devTotal - wtBytes - totalBytes(media.filter { inDev($0.path) }))
    let appData = r.folders.filter { $0.path.hasPrefix("\(home)/Library/") }
    let cacheDirs: Set<String> = [".cache", ".npm", ".Trash"]
    let tools = r.folders.filter { inHome($0.path)
        && (name($0.path).hasPrefix(".") || name($0.path) == "homebrew") && !cacheDirs.contains(name($0.path)) }
    let homeFolders = r.folders.filter { inHome($0.path) && !name($0.path).hasPrefix(".")
        && !["homebrew", "Applications"].contains(name($0.path)) }

    let mk = { (id: String, title: String, bytes: Int64, source: String, access: String) in
        CoverageRow(id: id, title: title, bytes: bytes, source: source, access: access)
    }

    rows.append(mk("wt", "Worktrees", wtBytes, "report", "ok"))
    rows.append(mk("nm", "node_modules", totalBytes(nm), "report", "ok"))
    rows.append(mk("cache", "Caches", totalBytes(r.caches), "report", "ok"))
    rows.append(mk("media", "Media", totalBytes(media), "report", "ok"))
    rows.append(mk("trash", "Trash", r.trash, "du", r.trash < 0 ? "needs Full Disk Access" : "ok"))
    rows.append(mk("apps", "Apps", r.apps, "du", "ok"))
    rows.append(mk("appdata", "App data (Application Support, Containers)", totalBytes(appData), "du", "ok"))
    rows.append(mk("tools", "Dev tools & dot folders", totalBytes(tools), "du", "ok"))
    rows.append(mk("projects", "Projects", projects, "du", "ok"))
    rows.append(mk("home", "Documents & home", totalBytes(homeFolders), "du", "ok"))
    return rows
}

/// Walks the areas the popover never measured: /Library, /opt/homebrew, /private/var, Data/System, ~/Library extras.
private func unattributedAreas() -> [CoverageRow] {
    var rows: [CoverageRow] = []
    rows.append(coverageDir("/Library", id: "var.library", title: "/Library"))
    rows.append(coverageDir("/opt/homebrew", id: "var.homebrew", title: "/opt/homebrew"))

    let varRow = coverageDir("/private/var", id: "var.private", title: "/private/var")
    rows.append(varRow)
    rows.append(coverageFile("/System/Volumes/Data/System", id: "var.datasystem", title: "/System/Volumes/Data/System"))
    rows.append(coverageDir("/Users/Shared", id: "var.shared", title: "/Users/Shared"))

    // ~/Library subfolders the scan does not cover (Caches, App Support, Containers are already counted elsewhere).
    let lib = "\(home)/Library"
    let measured: Set<String> = ["Caches", "Application Support", "Containers", "pnpm"]
    if coverageReadable(lib), let kids = try? fm.contentsOfDirectory(atPath: lib) {
        var extra: [CoverageRow] = []
        for kid in kids.sorted() where !measured.contains(kid) && !kid.hasPrefix(".") {
            let p = lib + "/" + kid
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            extra.append(coverageDir(p, id: "homelib." + kid, title: "~/Library/" + kid))
        }
        rows.append(CoverageRow(id: "homelib", title: "~/Library (other)",
                                bytes: extra.reduce(0) { $0 + max(0, $1.bytes) },
                                source: "du", access: "ok", children: extra))
    } else {
        rows.append(CoverageRow(id: "homelib", title: "~/Library (other)", bytes: -1, source: "du",
                                access: "needs Full Disk Access"))
    }
    return rows
}

/// How docker splits its own disk (a sub-breakdown of the VM disk file — never added to the Data sum).
private func dockerChildren() -> [CoverageRow] {
    let probe = DockerProbe()
    guard case .ready = probe.state() else { return [] }
    let df = probe.df()
    let entries: [(String, String)] = [("Images", "Docker images"), ("Local Volumes", "Docker volumes"),
                                       ("Build Cache", "Docker build cache"), ("Containers", "Docker containers")]
    var out: [CoverageRow] = []
    for (key, title) in entries {
        guard let v = df[key], v.size > 0 else { continue }
        out.append(CoverageRow(id: "docker." + key.lowercased().replacingOccurrences(of: " ", with: ""),
                               title: title, bytes: v.size, source: "docker system df", access: "ok",
                               note: v.reclaimable > 0 ? "\(fmt(v.reclaimable)) reclaimable" : ""))
    }
    return out
}

func coverageReport(report: Report, truth: DiskTruth? = DiskTruth.load()) -> CoverageReport {
    var cr = CoverageReport(truth: truth)
    guard let t = truth, let boot = t.boot else {
        cr.notes.append("diskutil apfs list -plist unavailable — cannot reconcile")
        return cr
    }
    cr.containerRef = boot.ref
    cr.containerUsed = t.used
    cr.containerFree = boot.free
    let freeAvail = volumeFreeAvail(at: "/")
    let freeImportant = diskSpace(at: "/").free
    cr.purgeable = max(0, freeImportant - freeAvail)

    // Volumes straight from APFS.
    let snapshotNote = t.snapshots.isEmpty ? "" : "\(t.snapshots.count) snapshot(s)"
    for v in boot.volumes.sorted(by: { $0.bytes > $1.bytes }) {
        var row = CoverageRow(id: "vol." + v.role.lowercased(), title: v.name + (v.role.isEmpty ? "" : " (\(v.role))"),
                              bytes: v.bytes, source: "diskutil", access: "ok",
                              note: v.role == "System" ? snapshotNote : "")
        if v.role == "VM", report.swap > 0 {
            // Swap lives inside the VM volume (sub-breakdown, never summed again).
            row.children = [CoverageRow(id: "vm.swap", title: "Swap", bytes: report.swap, source: "sysctl", access: "ok")]
        }
        cr.volumes.append(row)
    }

    // Data volume contents: measured areas + the ones the popover never looked at.
    cr.dataBytes = t.volume(role: "Data")?.bytes ?? 0
    cr.dataAreas = reportDataAreas(report) + unattributedAreas()
    // Docker's own numbers are a breakdown of its disk file (inside ~/Library/Group Containers,
    // which needs Full Disk Access). Kept as its own -1 row so it is never summed into the total.
    let docker = dockerChildren()
    if !docker.isEmpty {
        cr.dataAreas.append(CoverageRow(id: "docker", title: "Container disk (Docker/OrbStack)",
                                        bytes: -1, source: "docker system df", access: "needs Full Disk Access",
                                        note: "breakdown of the container disk file — not added to the sum",
                                        children: docker))
    }
    cr.dataCovered = cr.dataAreas.reduce(0) { $0 + max(0, $1.bytes) }
    let diff = cr.dataBytes - cr.dataCovered
    if diff >= 0 {
        cr.unexplained = diff
    } else {
        cr.unexplained = 0
        cr.notes.append("Σ areas is \(fmt(-diff)) larger than the Data volume — APFS clones/hardlinks make du count shared blocks twice")
    }
    let blocked = cr.dataAreas.filter { $0.bytes < 0 }
    if !blocked.isEmpty {
        cr.notes.append("\(blocked.count) area(s) need Full Disk Access: " + blocked.map { $0.title }.joined(separator: ", "))
    }
    if cr.purgeable > 0 {
        cr.notes.append("purgeable \(fmt(cr.purgeable)): macOS frees this itself under pressure")
    }
    return cr
}

// MARK: - Explain (drill into what is left)

/// Fresh top-level walk of every place `unexplained` space can hide. Read-only, TCC-aware.
func explainUnexplained() -> [CoverageRow] {
    var rows = unattributedAreas()
    // A few extra roots outside the home folder that never appear in a popover scan.
    rows.append(coverageDir("/private/tmp", id: "explain.tmp", title: "/private/tmp"))
    rows.append(coverageDir("/var/db", id: "explain.vardb", title: "/var/db"))
    rows.append(coverageDir("/var/log", id: "explain.varlog", title: "/var/log"))
    return rows.sorted { max(0, $0.bytes) > max(0, $1.bytes) }
}

// MARK: - Text output (CLI + diagnostics)

private func pad(_ s: String, _ n: Int) -> String {
    if s.count >= n { return String(s.prefix(max(0, n - 2))) + "  " }
    return s + String(repeating: " ", count: n - s.count)
}

private func bytesOrAccess(_ r: CoverageRow) -> String {
    r.bytes < 0 ? r.access : fmt(r.bytes)
}

private func coverageLines(_ rows: [CoverageRow], indent: String = "  ") -> [String] {
    var out: [String] = []
    for r in rows {
        out.append(indent + pad(r.title, 36) + pad(bytesOrAccess(r), 24) + pad(r.source, 18)
                   + (r.access == "ok" ? "" : "[" + r.access + "]") + (r.note.isEmpty ? "" : "  " + r.note))
        out += coverageLines(r.children, indent: indent + "    ")
    }
    return out
}

func coverageText(_ cr: CoverageReport) -> String {
    var out: [String] = []
    out.append("CONTAINER \(cr.containerRef)  used \(fmt(cr.containerUsed))  free \(fmt(cr.containerFree))  purgeable \(fmt(cr.purgeable))")
    out.append("VOLUMES (diskutil apfs list)")
    out += coverageLines(cr.volumes)
    out.append("DATA AREAS — \(fmt(cr.dataBytes)) on the Data volume")
    for r in cr.dataAreas.sorted(by: { max(0, $0.bytes) > max(0, $1.bytes) }) {
        out.append("  " + pad(r.id, 22) + pad(bytesOrAccess(r), 24) + pad(r.source, 14) + r.access)
    }
    let pct = cr.dataBytes > 0 ? Int((Double(cr.unexplained) / Double(cr.dataBytes)) * 100) : 0
    out.append("COVERED \(fmt(cr.dataCovered)) · UNEXPLAINED \(fmt(cr.unexplained)) (\(pct)%)")
    for n in cr.notes { out.append("note: " + n) }
    return out.joined(separator: "\n")
}

func explainText(_ rows: [CoverageRow]) -> String {
    coverageLines(rows).joined(separator: "\n")
}
