// StorageBar+ scanner: measures free space and what is using it.
import AppKit

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser.path
let lowSpaceBytes: Int64 = 20_000_000_000          // bar turns red below this
let fullScanEvery: TimeInterval = 30 * 60
let freeSpaceEvery: TimeInterval = 60
/// Folders that hold code (Projects, node_modules, worktrees). Comes from Settings > Cleaning
/// (`cln.paths`, e.g. ["~/Projects"]); legacy `devRoots` names are still read as a fallback.
var devRoots: [String] {
    let stored = UserDefaults.standard.stringArray(forKey: "cln.paths") ?? []
    let raw: [String] = stored.isEmpty
        ? (UserDefaults.standard.stringArray(forKey: "devRoots")
            ?? ["Developer", "Projects", "code", "src", "dev", "repos", "GitHub", "work"]).map { "\(home)/\($0)" }
        : stored.map { p in
            if p == "~" { return home }
            if p.hasPrefix("~/") { return home + String(p.dropFirst(1)) }
            return p
        }
    var seen = Set<String>()
    return raw.filter { path in
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return false }
        // The disk is case-insensitive, so "code" and "Code" are the same folder: count it once.
        return seen.insert((path as NSString).resolvingSymlinksInPath.lowercased()).inserted
    }
}

// MARK: - Helpers

extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }

// ByteCountFormatter is expensive to allocate; the popover calls fmt() 20-30x per frame.
private let fmtLock = NSLock()
private let cachedFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    f.allowedUnits = [.useGB, .useMB]
    return f
}()

func fmt(_ bytes: Int64) -> String {
    if bytes < 0 { return "?" }
    fmtLock.lock()
    defer { fmtLock.unlock() }
    return cachedFormatter.string(fromByteCount: bytes)
}

func short(_ path: String) -> String { path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path }

let childEnv: [String: String] = {
    var e = ProcessInfo.processInfo.environment
    e["GIT_TERMINAL_PROMPT"] = "0"   // never hang on a credentials prompt
    e["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o ConnectTimeout=10"
    e["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:\(home)/homebrew/bin"
    return e
}()

@discardableResult
func run(_ exe: String, _ args: [String], timeout: TimeInterval = 300,
         isCancelled: (() -> Bool)? = nil, env: [String: String] = [:]) -> (out: String, code: Int32) {
    if isCancelled?() == true { return ("", -1) }

    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env.isEmpty ? childEnv : childEnv.merging(env) { _, new in new }
    p.qualityOfService = .background        // stays off the performance cores
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return ("", -1) }

    // A timer source (not asyncAfter) so the Process is released the moment the command ends.
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .background))
    timer.schedule(deadline: .now() + timeout)
    timer.setEventHandler {
        guard p.isRunning else { return }
        p.terminate()                       // SIGTERM first
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 2) {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }   // then make sure
        }
    }
    timer.resume()

    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    timer.cancel()
    return (String(decoding: data, as: UTF8.self), p.terminationStatus)
}

@discardableResult
func git(_ dir: String, _ args: String...) -> (out: String, code: Int32) {
    // --no-optional-locks กันเขียน .git/index ระหว่างสแกน ลด I/O และไม่ชนกับ IDE
    run("/usr/bin/git", ["--no-optional-locks", "-C", dir] + args)
}

func lines(_ s: String) -> [String] { s.split(separator: "\n").map(String.init) }

/// Folders macOS guards with a privacy prompt; sized one at a time so a pending prompt only blanks that one.
let guarded = Set(["Desktop", "Documents", "Downloads", "Music", "Pictures", "Movies"].map { "\(home)/\($0)" })

/// Reference `/usr/bin/du -skx` walk (batched, 150 paths per call). Kept for A/B checks
/// (`STORAGEBAR_DU=1`, `--fastwalk --compare`) and for TCC-guarded folders: a pending privacy
/// prompt then only stalls that one `du`, which has a 20 s timeout.
func duSizesSys(_ paths: [String], ignore: [String] = []) -> [String: Int64] {
    var result: [String: Int64] = [:]
    let ignoreArgs = ignore.flatMap { ["-I", $0] }
    let normal = paths.filter { !guarded.contains($0) }
    var chunks = stride(from: 0, to: normal.count, by: 150).map { Array(normal[$0..<min($0 + 150, normal.count)]) }
    chunks += paths.filter { guarded.contains($0) }.map { [$0] }
    for chunk in chunks {
        let timeout: TimeInterval = chunk.count == 1 && guarded.contains(chunk[0]) ? 20 : 300
        for line in lines(run("/usr/bin/du", ["-skx"] + ignoreArgs + chunk, timeout: timeout).out) {
            let parts = line.split(separator: "\t", maxSplits: 1)
            if parts.count == 2, let kb = Int64(parts[0]) { result[String(parts[1])] = kb * 1024 }
        }
    }
    return result
}

/// Sizes on disk for many paths at once. Default: `fastwalkSizes` (getattrlistbulk, parallel).
/// `ignore` skips subtrees by name (the old `du -I node_modules`).
/// `STORAGEBAR_DU=1` forces the reference du walk.
func duSizes(_ paths: [String], ignore: [String] = []) -> [String: Int64] {
    let normal = paths.filter { !guarded.contains($0) }
    let guardedPaths = paths.filter { guarded.contains($0) }
    var result: [String: Int64] = [:]
    if !normal.isEmpty {
        if ProcessInfo.processInfo.environment["STORAGEBAR_DU"] != nil {
            result.merge(duSizesSys(normal, ignore: ignore)) { $1 }
        } else {
            result.merge(fastwalkSizes(normal, ignore: ignore)) { $1 }
        }
    }
    if !guardedPaths.isEmpty {
        result.merge(duSizesSys(guardedPaths, ignore: ignore)) { $1 }
    }
    return result
}

/// Sub-folders on the same disk. Mounts such as ~/OrbStack (NFS) are skipped: they hang when the app is closed.
/// One resourceValues syscall per entry (isDirectory + volumeIdentifier together).
func children(_ dir: String) -> [String] {
    let dirURL = URL(fileURLWithPath: dir)
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .volumeIdentifierKey]
    guard let parentVol = try? dirURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
          let urls = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: Array(keys))
    else { return [] }

    var result: [String] = []
    result.reserveCapacity(urls.count)
    for url in urls {
        autoreleasepool {
            guard url.lastPathComponent != ".DS_Store",
                  let vals = try? url.resourceValues(forKeys: keys),
                  vals.isDirectory == true,
                  let childVol = vals.volumeIdentifier,
                  childVol.isEqual(parentVol) else { return }
            result.append(url.path)
        }
    }
    return result
}

// MARK: - Model

struct Item { var name: String; var path: String; var bytes: Int64; var note = "" }

struct Worktree {
    var path: String, repo: String, bytes: Int64, dirty: Int, state: String   // merged | pushed | local
    var name: String { (repo as NSString).lastPathComponent + " / " + (path as NSString).lastPathComponent }
    var safeToRemove: Bool { state != "local" && dirty == 0 }
}

struct Report {
    var worktrees: [Worktree] = []
    var nodeModules: [Item] = []
    var caches: [Item] = []
    var media: [Item] = []
    var folders: [Item] = []
    var volumes: [Vol] = []
    var trash: Int64 = -1
    var swap: Int64 = 0
    var apps: Int64 = 0
    var systemVolumes: Int64 = 0          // cached df -k result (never run from SwiftUI body)
    var devRootsSnapshot: [String] = []   // devRoots resolved once per scan
    var at = Date()
}

func totalBytes(_ items: [Item]) -> Int64 { items.reduce(0) { $0 + $1.bytes } }

func diskSpace(at mount: String = home) -> (free: Int64, total: Int64) {
    let v = try? URL(fileURLWithPath: mount).resourceValues(
        forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
                  .volumeTotalCapacityKey])
    // exFAT / FAT32 (SD cards, disk images) return 0 for the "important usage" key even though the
    // volume has plenty of free space — fall back to the plain available capacity.
    let important = v?.volumeAvailableCapacityForImportantUsage ?? 0
    let avail = Int64(v?.volumeAvailableCapacity ?? 0)
    let free = important > 0 ? Int64(important) : avail
    return (free, Int64(v?.volumeTotalCapacity ?? 0))
}

// MARK: - Drives

struct Vol: Identifiable {
    var name: String, mount: String, total: Int64, free: Int64, isInternal: Bool
    var id: String { mount }
    var used: Int64 { max(0, total - free) }
}

/// Local writable volumes: the boot disk plus anything plugged in. System helpers
/// (Preboot, VM, Update) are read-only or hidden and never listed.
func localVolumes() -> [Vol] {
    let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey,
                                  .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
                                  .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsLocalKey,
                                  .volumeIsReadOnlyKey, .volumeIsBrowsableKey]
    let urls = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
    let found = urls.compactMap { url -> Vol? in
        guard let v = try? url.resourceValues(forKeys: Set(keys)),
              v.volumeIsLocal == true, v.volumeIsReadOnly != true, v.volumeIsBrowsable != false,
              let total = v.volumeTotalCapacity, total > 0 else { return nil }
        // Same fallback as diskSpace(): exFAT/FAT32 report 0 for important-usage capacity.
        let important = v.volumeAvailableCapacityForImportantUsage ?? 0
        let avail = Int64(v.volumeAvailableCapacity ?? 0)
        return Vol(name: v.volumeName ?? (url.path as NSString).lastPathComponent,
                   mount: url.path, total: Int64(total),
                   free: important > 0 ? Int64(important) : avail,
                   // Disk images / card readers leave isInternal nil: treat removable as external.
                   isInternal: v.volumeIsInternal ?? !(v.volumeIsRemovable ?? false))
    }
    // The boot volume is also reachable as /System/Volumes/Data: count each disk once, boot first.
    var seen = Set<String>()
    return found.sorted { a, b in
        if (a.mount == "/") != (b.mount == "/") { return a.mount == "/" }
        return a.name < b.name
    }.filter { seen.insert("\($0.name)|\($0.total)").inserted }
}

/// Top-level folders of a volume, sized with du -x so the walk never leaves that disk.
func folderSizes(on mount: String) -> [Item] {
    let paths = children(mount)
    let sizes = duSizes(paths)
    return paths.map { Item(name: (($0 as NSString).lastPathComponent), path: $0, bytes: sizes[$0] ?? 0) }
        .filter { $0.bytes > 0 }
        .sorted { $0.bytes > $1.bytes }
}


/// Space used by macOS's own volumes (system, Preboot, Recovery, Update), read from df.
func systemVolumesUsed() -> Int64 {
    let mounts: Set<String> = ["/", "/System/Volumes/Preboot", "/System/Volumes/Update", "/Volumes/Recovery"]
    return lines(run("/bin/df", ["-k"]).out).reduce(0) { sum, line in
        let cols = line.split(separator: " ", omittingEmptySubsequences: true)
        guard cols.count >= 9, let mount = cols.last, mounts.contains(String(mount)), let kb = Int64(cols[2]) else { return sum }
        return sum + kb * 1024
    }
}

// MARK: - Scanning

private struct RepoRefs {
    let mainRef: String
    let mainSHA: String
    let remoteSHAs: Set<String>
}

/// ดึง main ref + remote branch tips ทั้งหมดของ repo ใน 1 git call
private func loadRepoRefs(_ repo: String) -> RepoRefs {
    let out = git(repo, "for-each-ref",
                  "--format=%(refname:short)\t%(objectname)\t%(symref:short)",
                  "refs/remotes/", "refs/heads/main", "refs/heads/master").out

    var byName: [String: String] = [:]
    var originHeadTarget: String?
    var remoteSHAs = Set<String>()

    for line in lines(out) {
        let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard cols.count >= 2 else { continue }
        let name = cols[0], sha = cols[1]
        let sym = cols.count >= 3 ? cols[2] : ""

        if name == "origin/HEAD", !sym.isEmpty {
            originHeadTarget = sym
        } else {
            byName[name] = sha
            if name.contains("/") { remoteSHAs.insert(sha) }
        }
    }

    let candidates = [originHeadTarget, "origin/main", "origin/master", "main", "master"].compactMap { $0 }
    for c in candidates {
        if let sha = byName[c] {
            return RepoRefs(mainRef: c, mainSHA: sha, remoteSHAs: remoteSHAs)
        }
    }
    return RepoRefs(mainRef: "HEAD", mainSHA: "", remoteSHAs: remoteSHAs)
}

func scanWorktrees(roots: [String]) -> [Worktree] {
    guard !roots.isEmpty else { return [] }
    let gitDirs = lines(run("/usr/bin/find", ["-x"] + roots + [
        "-maxdepth", "4", "-name", ".git", "-type", "d", "-not", "-path", "*/node_modules/*"
    ]).out)

    var found: [(path: String, repo: String, head: String)] = []

    for g in gitDirs {
        // 1. Fast-path: ถ้าไม่มี .git/worktrees หรือข้างในว่าง ข้ามได้เลย (0 git calls)
        let wtDir = "\(g)/worktrees"
        guard let entries = try? fm.contentsOfDirectory(atPath: wtDir), !entries.isEmpty else { continue }

        let repo = String(g.dropLast(5))
        let out = git(repo, "worktree", "list", "--porcelain").out

        // 2. Parse ทั้ง path และ HEAD SHA ในรอบเดียว (ไม่ต้องยิง rev-parse HEAD)
        var curPath: String?
        var curHead = ""
        var isFirst = true // ตัวแรกคือ main checkout

        func flush() {
            defer { curPath = nil; curHead = ""; isFirst = false }
            guard !isFirst, let p = curPath, fm.fileExists(atPath: p) else { return }
            found.append((path: p, repo: repo, head: curHead))
        }

        for line in lines(out) {
            if line.hasPrefix("worktree ") {
                if curPath != nil { flush() }
                curPath = String(line.dropFirst(9))
            } else if line.hasPrefix("HEAD ") {
                curHead = String(line.dropFirst(5)).trimmed
            }
        }
        if curPath != nil { flush() }
    }

    guard !found.isEmpty else { return [] }

    let sizes = duSizes(found.map { $0.path })
    var repoRefsCache: [String: RepoRefs] = [:]

    return found.map { wt in
        let refs = repoRefsCache[wt.repo] ?? {
            let r = loadRepoRefs(wt.repo)
            repoRefsCache[wt.repo] = r
            return r
        }()

        let dirty = lines(git(wt.path, "status", "--porcelain").out).count
        var state = "local"

        if !wt.head.isEmpty {
            if wt.head == refs.mainSHA {
                state = "merged" // ตรงกับ main เป๊ะ → ไม่ต้องยิง merge-base
            } else if git(wt.repo, "merge-base", "--is-ancestor", wt.head, refs.mainRef).code == 0 {
                state = "merged"
            } else if refs.remoteSHAs.contains(wt.head) {
                state = "pushed" // ตรงกับ tip ของ remote branch → ไม่ต้องยิง branch -r --contains
            } else if !git(wt.repo, "branch", "-r", "--contains", wt.head).out.trimmed.isEmpty {
                state = "pushed"
            }
        }

        return Worktree(path: wt.path, repo: wt.repo, bytes: sizes[wt.path] ?? 0, dirty: dirty, state: state)
    }.sorted { $0.bytes > $1.bytes }
}

func scanNodeModules(roots: [String]) -> [Item] {
    let paths = lines(run("/usr/bin/find", ["-x"] + roots + ["-name", "node_modules", "-type", "d", "-prune"]).out)
    let sizes = duSizes(paths)
    return paths.map { Item(name: short(String($0.dropLast("/node_modules".count))), path: $0, bytes: sizes[$0] ?? 0) }
        .sorted { $0.bytes > $1.bytes }
}

func scanCaches() -> [Item] {
    let extra = [".npm", ".cache", "Library/pnpm", ".bun/install/cache", ".gradle/caches", ".cocoapods"]
        .map { "\(home)/\($0)" }.filter { fm.fileExists(atPath: $0) }
    let paths = children("\(home)/Library/Caches") + extra
    let sizes = duSizes(paths)
    return paths.map { Item(name: short($0).replacingOccurrences(of: "~/Library/Caches/", with: ""),
                            path: $0, bytes: sizes[$0] ?? 0) }
        .filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
}

func scanMedia() -> [Item] {
    // Spotlight answers in under a second; walking the whole home folder with find took 10+ minutes.
    let query = "kMDItemContentTypeTree == 'public.audiovisual-content' && kMDItemFSSize > 10000000"
    // iCloud Drive sits under Library but holds the user's own media, so it is not skipped.
    let iCloud = "\(home)/Library/Mobile Documents/"
    let skip = ["\(home)/Library/", "\(home)/.Trash/"]
    let files = lines(run("/usr/bin/mdfind", ["-onlyin", home, query]).out)
        .filter { path in path.hasPrefix(iCloud) || !skip.contains { path.hasPrefix($0) } }
    var byFolder: [String: (bytes: Int64, count: Int)] = [:]
    for file in files {
        autoreleasepool {
            let size = ((try? fm.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.int64Value ?? 0
            let dir = (file as NSString).deletingLastPathComponent
            byFolder[dir, default: (0, 0)].bytes += size
            byFolder[dir, default: (0, 0)].count += 1
        }
    }
    return byFolder.map { Item(name: short($0.key), path: $0.key, bytes: $0.value.bytes,
                               note: "\($0.value.count) file\($0.value.count == 1 ? "" : "s")") }
        .sorted { $0.bytes > $1.bytes }
}

func scanTrash() -> Int64 {
    let t = "\(home)/.Trash"
    guard (try? fm.contentsOfDirectory(atPath: t)) != nil else { return -1 }   // needs Full Disk Access
    let out = run("/usr/bin/du", ["-skx", t], timeout: 20).out
    guard let kb = out.split(separator: "\t", maxSplits: 1).first.flatMap({ Int64($0) }) else { return -1 }
    return kb * 1024
}

func scanSwap() -> Int64 {
    let out = run("/usr/sbin/sysctl", ["-n", "vm.swapusage"]).out           // "... used = 7686.81M ..."
    guard let part = out.components(separatedBy: "used = ").dropFirst().first,
          let mb = Double(part.prefix { $0 != "M" }) else { return 0 }
    return Int64(mb * 1_048_576)
}

/// One pass over the dev roots measures the dev folders *and* captures every `node_modules`
/// subtree (v1.5 single-pass fastwalk). With `STORAGEBAR_DU=1` it falls back to the old
/// du walk + a separate `find`-based node_modules scan.
func scanFoldersAndNodeModules(roots: [String], profile: Bool = false) -> (folders: [Item], nodeModules: [Item]) {
    // .cache/.npm are already measured by scanCaches(); walking them again here was pure waste.
    // Compare lowercased: the disk is case-insensitive, so children(home) can return "~/projects"
    // while the configured root is "~/Projects" — a case-sensitive skip would du the whole root twice.
    let skip = Set((["Library", ".Trash", "Applications", ".cache", ".npm"].map { "\(home)/\($0)" } + roots)
        .map { $0.lowercased() })
    let homePaths = children(home).filter { !skip.contains($0.lowercased()) }
    let homeGuarded = homePaths.filter { guarded.contains($0) }
    let homeNormal  = homePaths.filter { !guarded.contains($0) }

    var devPaths: [String] = []
    for root in roots {
        devPaths += children(root).flatMap {
            let sub = children($0)
            return sub.isEmpty ? [$0] : sub
        }
    }
    // node_modules is measured by scanNodeModules(); du skips it here so it must not be listed either.
    devPaths.removeAll { ($0 as NSString).lastPathComponent.lowercased() == "node_modules" }

    let appSupport = children("\(home)/Library/Application Support")
    let containers = children("\(home)/Library/Containers")

    func timedDU(_ label: String, _ paths: [String], ignore: [String] = []) -> [String: Int64] {
        let t0 = CFAbsoluteTimeGetCurrent()
        let res = duSizes(paths, ignore: ignore)
        if profile || ProcessInfo.processInfo.environment["STORAGEBAR_TIMING"] != nil {
            let dt = CFAbsoluteTimeGetCurrent() - t0
            let padded = label.padding(toLength: 16, withPad: " ", startingAt: 0)
            print("  [scanFolders] \(padded) \(String(format: "%6.2fs", dt))  (\(paths.count) paths)")
        }
        return res
    }

    var sizes: [String: Int64] = [:]
    var nmItems: [Item] = []
    let useSysDu = ProcessInfo.processInfo.environment["STORAGEBAR_DU"] != nil
    if profile {
        var slow: [(path: String, sec: Double, bytes: Int64)] = []
        let profT0 = CFAbsoluteTimeGetCurrent()
        for p in homeNormal {
            let t0 = CFAbsoluteTimeGetCurrent()
            let sz = duSizes([p])[p] ?? 0
            let dt = CFAbsoluteTimeGetCurrent() - t0
            sizes[p] = sz
            if dt >= 1.0 { slow.append((short(p), dt, sz)) }
        }
        print("  [scanFolders] home-normal      \(String(format: "%6.2fs", CFAbsoluteTimeGetCurrent() - profT0))  all \(homeNormal.count) paths (\(String(format: "%6.2fs", slow.reduce(0) { $0 + $1.sec })) in >=1s)")
        for s in slow.sorted(by: { $0.sec > $1.sec }) {
            print("    \(s.path.padding(toLength: 28, withPad: " ", startingAt: 0)) \(String(format: "%6.2fs", s.sec))  (\(fmt(s.bytes)))")
        }
    } else {
        sizes.merge(timedDU("home-normal", homeNormal)) { $1 }
    }
    sizes.merge(timedDU("home-guarded", homeGuarded)) { $1 }
    if useSysDu {
        sizes.merge(timedDU("devRoots", devPaths, ignore: ["node_modules"])) { $1 }
        nmItems = scanNodeModules(roots: roots)
    } else {
        let t0 = CFAbsoluteTimeGetCurrent()
        let res = fastwalkDevSinglePass(roots: roots, buckets: devPaths)
        sizes.merge(res.folders) { $1 }
        nmItems = res.nodeModules.map {
            Item(name: short(String($0.key.dropLast("/node_modules".count))), path: $0.key, bytes: Int64($0.value))
        }.sorted { $0.bytes > $1.bytes }
        if profile || ProcessInfo.processInfo.environment["STORAGEBAR_TIMING"] != nil {
            let dt = CFAbsoluteTimeGetCurrent() - t0
            print("  [scanFolders] \(("devRoots+NM").padding(toLength: 16, withPad: " ", startingAt: 0)) \(String(format: "%6.2fs", dt))  (single pass, \(devPaths.count) buckets, \(nmItems.count) node_modules)")
        }
    }
    sizes.merge(timedDU("App Support", appSupport)) { $1 }
    sizes.merge(timedDU("Containers", containers)) { $1 }

    let allPaths = homeNormal + homeGuarded + devPaths + appSupport + containers
    return (allPaths.map { Item(name: short($0), path: $0, bytes: sizes[$0] ?? 0) }
        .sorted { $0.bytes > $1.bytes }, nmItems)
}

func scanAll(profile: Bool = false) -> Report {
    let lock = NSLock()
    var timings: [(name: String, sec: Double)] = []
    let totalStart = CFAbsoluteTimeGetCurrent()

    func step<T>(_ name: String, _ work: () -> T) -> T {
        guard profile else { return work() }
        let t0 = CFAbsoluteTimeGetCurrent()
        let result = work()
        let dt = CFAbsoluteTimeGetCurrent() - t0
        lock.lock()
        timings.append((name, dt))
        lock.unlock()
        return result
    }

    var r = Report()
    let roots = step("devRoots") { devRoots }
    r.devRootsSnapshot = roots

    r.volumes       = step("localVolumes")      { localVolumes() }
    r.systemVolumes = step("systemVolumesUsed") { systemVolumesUsed() }
    r.trash         = step("scanTrash")         { scanTrash() }
    r.swap          = step("scanSwap")          { scanSwap() }

    // Two lanes keep peak CPU/IO moderate (quiet background scan) while cutting wall time:
    // lane 1 = the long folder walk, lane 2 = worktrees/node_modules/apps/caches/media in series.
    let group = DispatchGroup()
    let lane1 = DispatchQueue(label: "storagebar.scan.lane1", qos: .background)
    let lane2 = DispatchQueue(label: "storagebar.scan.lane2", qos: .background)

    var foldersRes: [Item] = []
    var wtRes: [Worktree] = []
    var nmRes: [Item] = []
    var appsRes: Int64 = 0
    var cachesRes: [Item] = []
    var mediaRes: [Item] = []

    group.enter()
    lane1.async {
        let res = step("scanFolders") { scanFoldersAndNodeModules(roots: roots, profile: profile) }
        foldersRes = res.folders
        nmRes = res.nodeModules
        group.leave()
    }

    group.enter()
    lane2.async {
        wtRes     = step("scanWorktrees")   { scanWorktrees(roots: roots) }
        appsRes   = step("scanApps") {
            duSizes(["/System/Volumes/Data/Applications", "\(home)/Applications"]).values.reduce(0, +)
        }
        cachesRes = step("scanCaches")      { scanCaches() }
        mediaRes  = step("scanMedia")       { scanMedia() }
        group.leave()
    }

    group.wait()

    r.folders     = foldersRes
    r.worktrees   = wtRes
    r.nodeModules = nmRes
    r.apps        = appsRes
    r.caches      = cachesRes
    r.media       = mediaRes
    r.at = Date()

    if profile {
        let total = max(0.0001, CFAbsoluteTimeGetCurrent() - totalStart)
        let sorted = timings.sorted { $0.sec > $1.sec }
        print("\n=== scanAll() Profile (sorted by slowest) ===")
        for t in sorted {
            let pct = (t.sec / total) * 100
            let bar = String(repeating: "█", count: max(1, Int((pct / 5).rounded())))
            let name = t.name.padding(toLength: 18, withPad: " ", startingAt: 0)
            print(String(format: "%@ %7.2fs  (%5.1f%%)  %@", name, t.sec, pct, bar))
        }
        print(String(format: "%@ %7.2fs  (100.0%%)", "TOTAL".padding(toLength: 18, withPad: " ", startingAt: 0), total))
    }

    return r
}

func busyPaths() -> [String] {
    lines(run("/usr/sbin/lsof", ["-d", "cwd", "-F", "n"]).out).filter { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
}
