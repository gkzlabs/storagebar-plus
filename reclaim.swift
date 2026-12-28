// StorageBar+ reclaim: allow-listed disk reclamation (docker, dev caches, temp, trash, node_modules).
// Every command is a fixed template in this file; paths come only from fixed roots. Nothing runs sudo.
import Foundation

// MARK: - Models

enum ReclaimTier: String { case safe, careful }

struct ReclaimOutcome {
    enum Kind: String { case freed, movedToTrash, skipped, failed }
    var kind: Kind
    var bytes: Int64            // bytes this item reclaimed (0 for skipped/failed)
    var note: String = ""
    var command: String = ""    // the exact command(s) executed, for the ledger
}

struct ReclaimItem: Identifiable {
    let id: String
    let group: String
    let title: String
    let detail: String
    let tier: ReclaimTier
    /// Bytes available (or -1 when the source can't be measured, e.g. no Full Disk Access).
    let measure: () -> Int64
    /// Runs the action. `dryRun == true` never touches anything.
    let run: (_ dryRun: Bool) -> ReclaimOutcome
}

// MARK: - Size parsing

/// Docker prints sizes like "46.79MB", "1.03kB", "4.783kB", "0B" (SI units).
func parseDockerSize(_ s: String) -> Int64 {
    var num = "", unit = ""
    for ch in s.trimmingCharacters(in: .whitespacesAndNewlines) {
        if ch.isNumber || ch == "." { num.append(ch) } else if ch.isLetter { unit.append(ch) }
    }
    guard let v = Double(num) else { return 0 }
    let mult: Double
    switch unit.lowercased() {
    case "b": mult = 1
    case "kb": mult = 1_000
    case "mb": mult = 1_000_000
    case "gb": mult = 1_000_000_000
    case "tb": mult = 1_000_000_000_000
    case "kib": mult = 1_024
    case "mib": mult = 1_048_576
    case "gib": mult = 1_073_741_824
    default: mult = 1
    }
    return Int64(v * mult)
}

/// Sizes reported by `du -skx` are only computed for paths that exist.
func reclaimPathBytes(_ paths: [String]) -> Int64 {
    let existing = paths.filter { fm.fileExists(atPath: $0) }
    guard !existing.isEmpty else { return 0 }
    return duSizes(existing).values.reduce(0, +)
}

/// Deletes existing paths with FileManager (the app's own process, so its Full Disk Access counts).
func reclaimRemovePaths(_ paths: [String]) -> ReclaimOutcome {
    let before = reclaimPathBytes(paths)
    var failed: [String] = []
    var removed: [String] = []
    for p in paths where fm.fileExists(atPath: p) {
        do { try fm.removeItem(atPath: p); removed.append(short(p)) } catch { failed.append(short(p)) }
    }
    if removed.isEmpty && failed.isEmpty {
        return ReclaimOutcome(kind: .skipped, bytes: 0, note: "Nothing to delete")
    }
    let after = reclaimPathBytes(paths)
    let freed = max(0, before - after)
    if freed > 0 {
        return ReclaimOutcome(kind: .freed, bytes: freed,
                              note: failed.isEmpty ? "" : "Could not delete: " + failed.joined(separator: ", "))
    }
    return ReclaimOutcome(kind: .failed, bytes: 0,
                          note: "Could not delete: " + (failed.isEmpty ? paths.map { short($0) } : failed).joined(separator: ", "))
}

// MARK: - Docker probe (also reused by the coverage report)

struct DockerProbe {
    enum State { case daemonOff, ready(version: String) }

    let binary: String?
    let socket: String?

    init() {
        binary = Self.findBinary()
        socket = Self.findSocket()
    }

    static func findBinary() -> String? {
        let candidates = ["/opt/homebrew/bin/docker", "/usr/local/bin/docker",
                          "\(home)/.orbstack/bin/docker", "\(home)/.docker/bin/docker"]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Never spawns docker unless a socket exists: a stopped OrbStack/Docker Desktop must stay off.
    static func findSocket() -> String? {
        let env = ProcessInfo.processInfo.environment["DOCKER_HOST"]?.trimmed ?? ""
        if env.hasPrefix("unix://") {
            let p = String(env.dropFirst("unix://".count))
            return fm.fileExists(atPath: p) ? p : nil
        }
        if !env.isEmpty { return env }          // tcp://… — the ping decides
        for p in ["\(home)/.orbstack/run/docker.sock", "/var/run/docker.sock"]
            where fm.fileExists(atPath: p) { return p }
        return nil
    }

    var daemonHost: String? { socket.map { $0.contains("://") ? $0 : "unix://\($0)" } }

    /// Ping with a short timeout. daemonOff means hidden from the UI, not an error.
    func state() -> State {
        guard let bin = binary, let host = daemonHost else { return .daemonOff }
        let r = run(bin, ["version", "--format", "{{.Server.Version}}"], timeout: 3, env: ["DOCKER_HOST": host])
        let v = r.out.trimmed
        return r.code == 0 && !v.isEmpty ? .ready(version: v) : .daemonOff
    }

    func exec(_ args: [String], timeout: TimeInterval = 15) -> (out: String, code: Int32) {
        guard let bin = binary, let host = daemonHost else { return ("", -1) }
        return run(bin, args, timeout: timeout, env: ["DOCKER_HOST": host])
    }

    /// type → (reclaimable, size) from `docker system df`.
    func df() -> [String: (reclaimable: Int64, size: Int64)] {
        var out: [String: (Int64, Int64)] = [:]
        for line in lines(exec(["system", "df", "--format", "{{.Type}}|{{.Reclaimable}}|{{.Size}}"], timeout: 10).out) {
            let cols = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard cols.count == 3 else { continue }
            let reclaim = cols[1].split(separator: " ").first.map { parseDockerSize(String($0)) } ?? 0
            out[cols[0]] = (reclaim, parseDockerSize(cols[2]))
        }
        return out
    }

    func reclaimable(_ type: String) -> Int64 { df()[type]?.reclaimable ?? 0 }

    func danglingImageBytes() -> Int64 {
        lines(exec(["images", "-f", "dangling=true", "--format", "{{.Size}}"], timeout: 10).out)
            .reduce(0) { $0 + parseDockerSize($1) }
    }

    /// Sizes straight out of `docker system df -v` volume rows (only for the names asked for).
    func volumeSizes(_ names: [String]) -> [String: Int64] {
        var map: [String: Int64] = [:]
        let wanted = Set(names)
        for line in lines(exec(["system", "df", "-v"], timeout: 20).out) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 3, wanted.contains(parts[0]) else { continue }
            if let last = parts.last, last.contains(where: { "bBkKmMgGtT".contains($0) }) {
                map[parts[0]] = parseDockerSize(last)
            }
        }
        return map
    }

    /// True when any container (running or exited) references the volume. Re-checked live before rm.
    func volumeInUse(_ name: String) -> Bool {
        !exec(["ps", "-a", "--filter", "volume=\(name)", "-q"], timeout: 10).out.trimmed.isEmpty
    }

    func volumes() -> [String] {
        lines(exec(["volume", "ls", "-q"], timeout: 10).out).filter { !$0.isEmpty }
    }
}

func isHex64(_ s: String) -> Bool { s.count == 64 && s.allSatisfy { "0123456789abcdef".contains($0) } }
func isRunnerCacheVolume(_ s: String) -> Bool { s.hasPrefix("runner-") && s.contains("-cache-") }

/// Denylist for volume deletion: real project data, never reclaimable.
func isProtectedVolume(_ s: String) -> Bool {
    let l = s.lowercased()
    return l.hasSuffix("_pgdata") || l.hasSuffix("_redisdata") || l.contains("pgdata") || l.contains("redis")
        || l.hasPrefix("reranker_models") || l.contains("postgres") || l.contains("_data")
}

/// Parse the byte total a `docker … prune` run reports ("Total reclaimed space: 27.6GB" / "Total:\t3.798GB").
func parseDockerTotal(_ out: String) -> Int64 {
    for line in lines(out).reversed().map({ $0.trimmed }) where line.lowercased().hasPrefix("total") {
        if let r = line.range(of: ":") { return parseDockerSize(String(line[r.upperBound...])) }
        return parseDockerSize(line)
    }
    return 0
}

// MARK: - Item builders

private func dockerItems(_ probe: DockerProbe) -> [ReclaimItem] {
    var items: [ReclaimItem] = []
    let labels = { (args: [String]) in "docker " + args.joined(separator: " ") }

    items.append(ReclaimItem(id: "dk.dangling", group: "Docker", title: "Dangling images",
                             detail: "Image layers no tag points at. Safe: nothing can run them.",
                             tier: .safe, measure: { probe.danglingImageBytes() },
                             run: { dry in
                                 let cmd = labels(["image", "prune", "-f"])
                                 if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                 let r = probe.exec(["image", "prune", "-f"], timeout: 300)
                                 let b = parseDockerTotal(r.out)
                                 return ReclaimOutcome(kind: r.code == 0 ? (b > 0 ? .freed : .skipped) : .failed,
                                                       bytes: b, note: r.code == 0 ? "" : "docker exited \(r.code)", command: cmd)
                             }))

    items.append(ReclaimItem(id: "dk.buildcache", group: "Docker", title: "Build cache",
                             detail: "Layer cache from docker build. The next build is slower, not broken.",
                             tier: .safe, measure: { probe.reclaimable("Build Cache") },
                             run: { dry in
                                 let cmd = labels(["builder", "prune", "-a", "-f"])
                                 if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                 let r = probe.exec(["builder", "prune", "-a", "-f"], timeout: 300)
                                 let b = parseDockerTotal(r.out)
                                 return ReclaimOutcome(kind: r.code == 0 ? (b > 0 ? .freed : .skipped) : .failed,
                                                       bytes: b, note: r.code == 0 ? "" : "docker exited \(r.code)", command: cmd)
                             }))

    items.append(ReclaimItem(id: "dk.images_unused", group: "Docker", title: "Unused images",
                             detail: "Tagged images no container uses. They must be rebuilt (or re-pulled); run before pruning containers.",
                             tier: .careful,
                             measure: { max(0, probe.reclaimable("Images") - probe.danglingImageBytes()) },
                             run: { dry in
                                 let cmd = labels(["image", "prune", "-a", "-f"])
                                 if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                 let r = probe.exec(["image", "prune", "-a", "-f"], timeout: 300)
                                 let b = parseDockerTotal(r.out)
                                 return ReclaimOutcome(kind: r.code == 0 ? (b > 0 ? .freed : .skipped) : .failed,
                                                       bytes: b, note: r.code == 0 ? "" : "docker exited \(r.code)", command: cmd)
                             }))

    items.append(ReclaimItem(id: "dk.containers", group: "Docker", title: "Stopped containers",
                             detail: "Exited containers only. Their images become unused afterwards — run this AFTER 'Unused images'.",
                             tier: .careful, measure: { probe.reclaimable("Containers") },
                             run: { dry in
                                 let cmd = labels(["container", "prune", "-f"])
                                 if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                 let r = probe.exec(["container", "prune", "-f"], timeout: 300)
                                 let b = parseDockerTotal(r.out)
                                 return ReclaimOutcome(kind: r.code == 0 ? (b > 0 ? .freed : .skipped) : .failed,
                                                       bytes: b, note: r.code == 0 ? "" : "docker exited \(r.code)", command: cmd)
                             }))

    // CI cache volumes (gitlab-runner docker executor) — shown only when they exist on this machine.
    let allVols = probe.volumes()
    let runnerVols = allVols.filter { isRunnerCacheVolume($0) && !isProtectedVolume($0) }
    if !runnerVols.isEmpty {
        items.append(ReclaimItem(id: "dk.vol_runner", group: "Docker", title: "Runner cache volumes",
                                 detail: "\(runnerVols.count) gitlab-runner cache volume(s). The runner recreates them; the next job re-downloads deps.",
                                 tier: .careful,
                                 measure: {
                                     let live = probe.volumes().filter { isRunnerCacheVolume($0) && !isProtectedVolume($0) }
                                     let sz = probe.volumeSizes(live)
                                     return live.filter { !probe.volumeInUse($0) }.reduce(0) { $0 + (sz[$1] ?? 0) }
                                 },
                                 run: { dry in
                                     let live = probe.volumes().filter { isRunnerCacheVolume($0) && !isProtectedVolume($0) }
                                     let sizes = probe.volumeSizes(live)
                                     let targets = live.filter { !probe.volumeInUse($0) }
                                     let cmd = labels(["volume", "rm"] + targets)
                                     if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                     guard !targets.isEmpty else { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "in use", command: cmd) }
                                     let b = targets.reduce(0) { $0 + (sizes[$1] ?? 0) }
                                     let r = probe.exec(["volume", "rm"] + targets, timeout: 300)
                                     return ReclaimOutcome(kind: r.code == 0 ? .freed : .failed, bytes: r.code == 0 ? b : 0,
                                                           note: r.code == 0 ? "" : "docker exited \(r.code)", command: cmd)
                                 }))
    }

    // Anonymous orphan volumes (64-char hex ids that no container references).
    let hexVols = allVols.filter { isHex64($0) }
    if !hexVols.isEmpty {
        items.append(ReclaimItem(id: "dk.vol_hex", group: "Docker", title: "Orphan volumes",
                                 detail: "\(hexVols.count) anonymous volume(s) no container references. Checked live before deleting.",
                                 tier: .careful,
                                 measure: {
                                     let live = probe.volumes().filter { isHex64($0) }
                                     let sz = probe.volumeSizes(live)
                                     return live.filter { !probe.volumeInUse($0) }.reduce(0) { $0 + (sz[$1] ?? 0) }
                                 },
                                 run: { dry in
                                     let live = probe.volumes().filter { isHex64($0) }
                                     let sizes = probe.volumeSizes(live)
                                     let targets = live.filter { !probe.volumeInUse($0) }
                                     let cmd = labels(["volume", "rm"] + targets)
                                     if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                     guard !targets.isEmpty else { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "in use", command: cmd) }
                                     let b = targets.reduce(0) { $0 + (sizes[$1] ?? 0) }
                                     let r = probe.exec(["volume", "rm"] + targets, timeout: 300)
                                     return ReclaimOutcome(kind: r.code == 0 ? .freed : .failed, bytes: r.code == 0 ? b : 0,
                                                           note: r.code == 0 ? "" : "docker exited \(r.code)", command: cmd)
                                 }))
    }

    return items
}

private func packageItems() -> [ReclaimItem] {
    var items: [ReclaimItem] = []
    let p = { (parts: [String]) in parts.map { "\(home)/\($0)" } }

    let npm = p([".npm/_cacache", ".npm/_npx", ".npm/_logs"])
    items.append(ReclaimItem(id: "npm.basic", group: "Package caches", title: "npm cache",
                             detail: "Download cache, npx packages and logs. The next install re-downloads.",
                             tier: .safe, measure: { reclaimPathBytes(npm) },
                             run: { dry in
                                 let cmd = "rm -rf " + npm.map { short($0) }.joined(separator: " ")
                                 if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                 var o = reclaimRemovePaths(npm); o.command = cmd; return o
                             }))

    for (id, rel, title, detail) in [
        ("uv.cache", ".cache/uv", "uv cache", "Python package cache from uv. Re-downloaded on demand."),
        ("pip.cache", "Library/Caches/pip", "pip cache", "Wheel cache. Re-downloaded on demand."),
        ("brew.cache", "Library/Caches/Homebrew", "Homebrew cache", "Downloaded bottles and formula metadata."),
        ("go.cache", "Library/Caches/go-build", "Go build cache", "Compiled package cache."),
        ("bun.cache", ".bun/install/cache", "Bun cache", "Package download cache."),
        ("browsers.playwright", "Library/Caches/ms-playwright", "Playwright browsers", "Browser builds. The next Playwright run re-downloads them."),
        ("browsers.puppeteer", ".cache/puppeteer", "Puppeteer browsers", "Chrome downloads. The next Puppeteer run re-downloads them."),
        ("browsers.electron", "Library/Caches/electron", "Electron builds", "Electron binary cache."),
    ] {
        let path = "\(home)/\(rel)"
        guard fm.fileExists(atPath: path) else { continue }
        items.append(ReclaimItem(id: id, group: "Package caches", title: title, detail: detail,
                                 tier: .safe, measure: { reclaimPathBytes([path]) },
                                 run: { dry in
                                     let cmd = "rm -rf " + short(path)
                                     if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                     var o = reclaimRemovePaths([path]); o.command = cmd; return o
                                 }))
    }

    // pnpm store: pruning keeps hardlinks alive; the next install re-downloads missing packages.
    let pnpmStore = "\(home)/Library/pnpm"
    if fm.fileExists(atPath: pnpmStore) {
        items.append(ReclaimItem(id: "npm.pnpm_store", group: "Package caches", title: "pnpm store",
                                 detail: "Shared package store (hardlinked into node_modules). Prune only drops unreferenced packages.",
                                 tier: .careful, measure: { reclaimPathBytes([pnpmStore]) },
                                 run: { dry in
                                     let cmd = "pnpm store prune"
                                     if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                     guard let pnpm = findExecutable(["\(home)/.volta/bin/pnpm", "/opt/homebrew/bin/pnpm", "\(home)/Library/pnpm/pnpm"]) else {
                                         return ReclaimOutcome(kind: .failed, bytes: 0, note: "pnpm not found", command: cmd)
                                     }
                                     let before = reclaimPathBytes([pnpmStore])
                                     let r = run(pnpm, ["store", "prune"], timeout: 300)
                                     let after = reclaimPathBytes([pnpmStore])
                                     return ReclaimOutcome(kind: r.code == 0 ? (before > after ? .freed : .skipped) : .failed,
                                                           bytes: max(0, before - after), note: r.code == 0 ? "" : "pnpm exited \(r.code)", command: cmd)
                                 }))
    }
    return items
}

func findExecutable(_ candidates: [String]) -> String? {
    candidates.first { fm.isExecutableFile(atPath: $0) }
}

/// Files under `dir` older than `seconds` (mtime), with their logical size.
func reclaimOldFiles(_ dir: String, olderThan seconds: TimeInterval) -> (bytes: Int64, paths: [String]) {
    let cutoff = Date().addingTimeInterval(-seconds)
    var bytes: Int64 = 0
    var paths: [String] = []
    guard let en = fm.enumerator(at: URL(fileURLWithPath: dir),
                                 includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]) else {
        return (0, [])
    }
    for case let url as URL in en {
        autoreleasepool {
            guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                  v.isRegularFile == true, let d = v.contentModificationDate, d < cutoff else { return }
            bytes += Int64(v.fileSize ?? 0)
            paths.append(url.path)
        }
    }
    return (bytes, paths)
}

private func systemItems() -> [ReclaimItem] {
    var items: [ReclaimItem] = []
    let tmp = NSTemporaryDirectory()
    // Only well-known tool caches inside $TMPDIR; each entry older than 24h only.
    let known = ["node-compile-cache", "opencode", "openbot-confined-cache"]
    let tmpDirs = known.map { "\(tmp)/\($0)" }.filter { fm.fileExists(atPath: $0) }
    if !tmpDirs.isEmpty {
        items.append(ReclaimItem(id: "tmp.caches", group: "System & temp", title: "Temp caches",
                                 detail: "Tool caches in $TMPDIR older than 24h (files in use today are kept).",
                                 tier: .careful,
                                 measure: {
                                     tmpDirs.reduce(0) { $0 + reclaimOldFiles($1, olderThan: 86_400).bytes }
                                 },
                                 run: { dry in
                                     let cmd = "rm selected files in " + short(tmp)
                                     if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                     let before = tmpDirs.reduce(0) { $0 + reclaimOldFiles($1, olderThan: 86_400).bytes }
                                     var failed = 0, count = 0
                                     for dir in tmpDirs {
                                         for f in reclaimOldFiles(dir, olderThan: 86_400).paths {
                                             do { try fm.removeItem(atPath: f); count += 1 } catch { failed += 1 }
                                         }
                                     }
                                     let after = tmpDirs.reduce(0) { $0 + reclaimOldFiles($1, olderThan: 86_400).bytes }
                                     let freed = max(0, before - after)
                                     return ReclaimOutcome(kind: freed > 0 ? .freed : (failed == 0 ? .skipped : .failed), bytes: freed,
                                                           note: "removed \(count) file(s)" + (failed == 0 ? "" : ", \(failed) failed"), command: cmd)
                                 }))
    }

    let trash = "\(home)/.Trash"
    if fm.fileExists(atPath: trash) {
        items.append(ReclaimItem(id: "trash", group: "Trash", title: "Empty Trash",
                                 detail: "Deletes what is inside ~/.Trash. Files are gone afterwards — no Finder round-trip.",
                                 tier: .careful, measure: { scanTrash() },
                                 run: { dry in
                                     let cmd = "rm items in ~/.Trash"
                                     if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                                     guard let entries = try? fm.contentsOfDirectory(atPath: trash) else {
                                         return ReclaimOutcome(kind: .failed, bytes: 0, note: "Needs Full Disk Access", command: cmd)
                                     }
                                     let before = scanTrash()
                                     var failed: [String] = []
                                     for name in entries where name != ".DS_Store" {
                                         do { try fm.removeItem(atPath: trash + "/" + name) } catch { failed.append(name) }
                                     }
                                     let after = scanTrash()
                                     let freed = before >= 0 && after >= 0 ? max(0, before - after) : 0
                                     return ReclaimOutcome(kind: freed > 0 ? .freed : .skipped, bytes: freed,
                                                           note: failed.isEmpty ? "" : "Kept: " + failed.joined(separator: ", "), command: cmd)
                                 }))
    }
    return items
}

/// node_modules entries come from the last scan's Report (never re-scan here — that takes 25–30 s).
private func nodeModuleItems(_ items: [Item]) -> [ReclaimItem] {
    items.map { item in
        ReclaimItem(id: "nm.\(item.path)", group: "node_modules", title: short(item.path),
                    detail: "Deletes this node_modules folder; npm install restores it.",
                    tier: .careful, measure: { item.bytes },
                    run: { dry in
                        let path = item.path
                        let cmd = "rm -rf " + short(path)
                        if dry { return ReclaimOutcome(kind: .skipped, bytes: 0, note: "dry run", command: cmd) }
                        guard (path as NSString).lastPathComponent == "node_modules",
                              path.hasPrefix(home + "/"), fm.fileExists(atPath: path) else {
                            return ReclaimOutcome(kind: .skipped, bytes: 0, note: "gone", command: cmd)
                        }
                        // Fresh size right before deleting: the cached scan may be minutes old.
                        let fresh = duSizes([path])[path] ?? 0
                        let r = run("/bin/rm", ["-rf", path], timeout: 300)
                        if r.code == 0 && !fm.fileExists(atPath: path) {
                            return ReclaimOutcome(kind: .freed, bytes: fresh, command: cmd)
                        }
                        return ReclaimOutcome(kind: .failed, bytes: 0, note: "rm exited \(r.code)", command: cmd)
                    })
    }
}

/// Every reclaim item available on this machine. Items whose source is absent are not listed.
func reclaimItems(report: Report? = nil) -> [ReclaimItem] {
    var items: [ReclaimItem] = []
    let probe = DockerProbe()
    if case .ready = probe.state() { items += dockerItems(probe) }
    items += packageItems()
    items += systemItems()
    if let r = report { items += nodeModuleItems(r.nodeModules) }
    return items
}

/// Cheap reclaimable estimate from the last scan: node_modules + caches + Trash (no extra disk walk).
func reclaimableBytes(_ r: Report) -> Int64 {
    totalBytes(r.nodeModules) + totalBytes(r.caches) + max(0, r.trash)
}

/// Pure decision for the reclaimable-space alert: threshold reached AND not already notified today.
func reclaimAlertDue(reclaimable: Int64, thresholdGB: Int, lastNotified: Date?, now: Date = Date(),
                     calendar: Calendar = .current) -> Bool {
    guard thresholdGB > 0, reclaimable >= Int64(thresholdGB) * 1_000_000_000 else { return false }
    if let last = lastNotified, calendar.isDate(last, inSameDayAs: now) { return false }
    return true
}

/// One item by id, for CLI use. `nm.<path>` ids work without a scan.
func reclaimItem(id: String) -> ReclaimItem? {
    if id.hasPrefix("nm.") {
        let path = String(id.dropFirst(3))
        guard fm.fileExists(atPath: path) else { return nil }
        return nodeModuleItems([Item(name: short(path), path: path, bytes: 0)]).first
    }
    return reclaimItems().first { $0.id == id }
}

// MARK: - Ledger

struct ReclaimLogEntry: Codable {
    var runID: String
    var id: String
    var title: String
    var at: Date
    var status: String
    var bytes: Int64
    var note: String
    var command: String
    var dfBefore: Int64
    var df30s: Int64?
    var df90s: Int64?
}

var reclaimLogURL: URL {
    let dir = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/StorageBar+", isDirectory: true)
    return dir.appendingPathComponent("reclaim-log.json")
}

func loadReclaimLog() -> [ReclaimLogEntry] {
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    return (try? Data(contentsOf: reclaimLogURL)).flatMap { try? dec.decode([ReclaimLogEntry].self, from: $0) } ?? []
}

func saveReclaimLog(_ entries: [ReclaimLogEntry]) {
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    let trimmed = Array(entries.suffix(200))
    guard let data = try? enc.encode(trimmed) else { return }
    try? fm.createDirectory(at: reclaimLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: reclaimLogURL, options: .atomic)
}

func appendReclaimLog(_ entry: ReclaimLogEntry) {
    var all = loadReclaimLog()
    all.append(entry)
    saveReclaimLog(all)
}

/// Patch an existing entry by runID (the +30s/+90s df readings land after the sheet has closed).
func patchReclaimLog(runID: String, after30: Int64? = nil, after90: Int64? = nil) {
    var all = loadReclaimLog()
    var touched = false
    for i in all.indices where all[i].runID == runID {
        if let v = after30 { all[i].df30s = v }
        if let v = after90 { all[i].df90s = v }
        touched = true
    }
    if touched { saveReclaimLog(all) }
}
