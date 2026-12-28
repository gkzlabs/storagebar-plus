// StorageBar+ fastwalk: parallel directory sizer on top of getattrlistbulk(2).
// Same numbers as `du -skx` (allocated blocks, hardlinks counted once, other file systems skipped)
// but a fraction of the wall time: no fork/exec per batch, 128 KB attribute buffers, N workers.
//
// Single-pass mode (v1.5): one walk of the dev roots also *captures* subtrees by directory name
// (`node_modules`) and measures named buckets (`devPaths`) at the same time, so scanFolders and
// scanNodeModules no longer traverse the same tree twice.
import Foundation
import Darwin

private let kFastwalkBuffer = 128 * 1024

final class Fastwalker {
    struct Result {
        var bytes: [Int]               // per root
        var bucketBytes: [Int64]       // per `buckets` path, in order
        var captured: [String: Int64]  // full path → subtree bytes for dirs named like `capture`
        var entries: Int
        var dirs: Int
        var errors: Int
        var skippedMounts: Int
    }

    private struct Job {
        let path: String
        let root: Int
        let dev: Int32
        let acc: [Int]          // accumulators this subtree belongs to (buckets + capture)
        let inCapture: Bool
    }

    private struct Child {
        let path: String
        let acc: [Int]
        let inCapture: Bool
    }

    private struct ScanOut {
        var bytes: Int64 = 0
        var acc: [Int: Int64] = [:]
        var entries = 0
        var dirs = 0
        var mounts = 0
        var children: [Child] = []
    }

    private let cond = NSCondition()
    private var stack: [Job] = []
    private var active = 0
    private var totals: [Int: Int64] = [:]
    private var accValues: [Int64] = []
    private var entries = 0, dirs = 0, errors = 0, skippedMounts = 0
    private var seenNormal: [Int32: Set<UInt64>] = [:]
    private var seenCapture: [Int32: Set<UInt64>] = [:]
    private var ignore: Set<String> = []
    private var captureNames: Set<String> = []
    private var bucketIndex: [String: Int] = [:]
    private var bucketCount = 0
    private var capturedPaths: [String] = []
    private let workers: Int
    private let qos: DispatchQoS.QoSClass

    init(workers: Int? = nil, qos: DispatchQoS.QoSClass = .userInitiated) {
        let cpu = ProcessInfo.processInfo.activeProcessorCount
        // More workers = less wall time on big trees (a burst of a few seconds, still background QoS
        // when called from the scan lanes). 4 left ~1 s on the table on a 10-core M4.
        self.workers = workers ?? max(2, min(10, cpu))
        self.qos = qos
    }

    private func makeAttrlist() -> attrlist {
        var a = attrlist()
        a.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        a.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_FILEID)
        a.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        a.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        return a
    }

    /// One walk for many roots.
    /// - `ignore`: directory names not descended into (their own blocks are still counted).
    /// - `buckets`: absolute paths whose subtrees are measured separately → `bucketBytes`.
    /// - `capture`: directory names whose subtrees are recorded by full path → `captured`
    ///   (including the directory's own blocks). A capture name nested inside a capture is counted
    ///   in the outer capture only — the same set `find -name node_modules -prune` reports.
    /// Hardlinks are deduplicated once per (batch, capture group) like du; mount points are not crossed.
    func run(roots: [String], ignore: [String] = [], buckets: [String] = [],
             capture: Set<String> = []) -> Result {
        self.ignore = Set(ignore)
        self.captureNames = capture
        totals = [:]; entries = 0; dirs = 0; errors = 0; skippedMounts = 0
        accValues = Array(repeating: 0, count: buckets.count)
        bucketCount = buckets.count
        bucketIndex = [:]
        // The disk is case-insensitive (children() may report ~/projects for the ~/Projects root),
        // so bucket keys are matched case-insensitively.
        for (i, b) in buckets.enumerated() { bucketIndex[b.lowercased()] = i }
        capturedPaths = []
        seenNormal = [:]; seenCapture = [:]
        stack = []
        for (i, r) in roots.enumerated() {
            var st = stat()
            if lstat(r, &st) != 0 { errors += 1; totals[i] = 0; continue }
            stack.append(Job(path: r, root: i, dev: st.st_dev, acc: [], inCapture: false))
            totals[i] = 0
        }
        guard !stack.isEmpty else { return finish(roots: roots) }
        active = 0
        let group = DispatchGroup()
        for _ in 0..<workers {
            group.enter()
            DispatchQueue.global(qos: qos).async {
                self.worker()
                group.leave()
            }
        }
        group.wait()
        return finish(roots: roots)
    }

    private func finish(roots: [String]) -> Result {
        var captured: [String: Int64] = [:]
        for (i, p) in capturedPaths.enumerated() {
            let idx = bucketCount + i
            captured[p] = idx < accValues.count ? accValues[idx] : 0
        }
        let bucketBytes = (0..<bucketCount).map { $0 < accValues.count ? accValues[$0] : 0 }
        return Result(bytes: (0..<roots.count).map { Int(totals[$0] ?? 0) },
                      bucketBytes: bucketBytes, captured: captured,
                      entries: entries, dirs: dirs, errors: errors, skippedMounts: skippedMounts)
    }

    private func scanDir(_ dir: String, _ dev: Int32, _ acc: [Int], _ inCapture: Bool,
                         _ buf: UnsafeMutableRawPointer, _ al: inout attrlist) -> ScanOut {
        var out = ScanOut()
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 { return out }
        defer { close(fd) }
        while true {
            let n = getattrlistbulk(fd, &al, buf, kFastwalkBuffer, 0)
            if n == 0 { break }
            if n < 0 { break }
            var ptr = UnsafeRawPointer(buf)
            for _ in 0..<n {
                let e = ptr
                let length = Int(UInt32(littleEndian: e.loadUnaligned(as: UInt32.self)))
                let retCommon = UInt32(littleEndian: e.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
                let retDir = UInt32(littleEndian: e.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
                let retFile = UInt32(littleEndian: e.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
                var off = 24                                   // 4-byte length + attribute_set_t (5 x UInt32)
                let nameRef = e.loadUnaligned(fromByteOffset: off, as: attrreference_t.self)
                let namePtr = e.advanced(by: off + Int(nameRef.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
                off += MemoryLayout<attrreference_t>.size
                var isDir = false
                if retCommon & UInt32(ATTR_CMN_OBJTYPE) != 0 {
                    isDir = UInt32(littleEndian: e.loadUnaligned(fromByteOffset: off, as: UInt32.self)) == UInt32(VDIR.rawValue)
                    off += 4
                }
                var fileID: UInt64 = 0
                if retCommon & UInt32(ATTR_CMN_FILEID) != 0 {
                    fileID = UInt64(littleEndian: e.loadUnaligned(fromByteOffset: off, as: UInt64.self))
                    off += 8
                }
                var isMount = false
                if retDir & UInt32(ATTR_DIR_MOUNTSTATUS) != 0 {
                    let mnt = UInt32(littleEndian: e.loadUnaligned(fromByteOffset: off, as: UInt32.self))
                    isMount = mnt & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0
                    off += 4
                }

                var childAcc = acc
                var childCapture = inCapture
                if isDir {
                    let name = String(cString: namePtr)
                    if isMount {
                        out.mounts += 1
                    } else if name != "." && name != ".." && !ignore.contains(name) {
                        let childPath = dir + "/" + name
                        if let bi = bucketIndex[childPath.lowercased()] { childAcc.append(bi) }
                        if !inCapture && captureNames.contains(name) {
                            cond.lock()
                            capturedPaths.append(childPath)
                            let ci = bucketCount + capturedPaths.count - 1
                            accValues.append(0)
                            cond.unlock()
                            childAcc.append(ci)
                            childCapture = true
                        }
                        out.children.append(Child(path: childPath, acc: childAcc, inCapture: childCapture))
                    }
                }

                if retFile & UInt32(ATTR_FILE_ALLOCSIZE) != 0 {
                    let alloc = Int64(bitPattern: UInt64(littleEndian: e.loadUnaligned(fromByteOffset: off, as: UInt64.self)))
                    off += 8
                    if isDir {
                        out.bytes += alloc
                        for idx in childAcc { out.acc[idx, default: 0] += alloc }
                    } else {
                        // Hardlinks: count each inode once per (batch, capture group), like du does.
                        cond.lock()
                        let fresh: Bool
                        if inCapture {
                            fresh = seenCapture[dev, default: []].insert(fileID).inserted
                        } else {
                            fresh = seenNormal[dev, default: []].insert(fileID).inserted
                        }
                        cond.unlock()
                        if fresh {
                            out.bytes += alloc
                            for idx in acc { out.acc[idx, default: 0] += alloc }
                        }
                    }
                }
                out.entries += 1
                if isDir { out.dirs += 1 }
                ptr = e.advanced(by: length)
            }
        }
        return out
    }

    private func worker() {
        let buf = UnsafeMutableRawPointer.allocate(byteCount: kFastwalkBuffer, alignment: 8)
        defer { buf.deallocate() }
        var al = makeAttrlist()
        while true {
            cond.lock()
            while stack.isEmpty && active > 0 { cond.wait() }
            if stack.isEmpty && active == 0 { cond.unlock(); break }
            let job = stack.removeLast()
            active += 1
            cond.unlock()

            let out = scanDir(job.path, job.dev, job.acc, job.inCapture, buf, &al)

            cond.lock()
            totals[job.root, default: 0] += out.bytes
            for (idx, b) in out.acc {
                if idx < accValues.count { accValues[idx] += b }
            }
            entries += out.entries
            dirs += out.dirs
            skippedMounts += out.mounts
            active -= 1
            for c in out.children {
                stack.append(Job(path: c.path, root: job.root, dev: job.dev, acc: c.acc, inCapture: c.inCapture))
            }
            if stack.isEmpty && active == 0 { cond.broadcast() } else { cond.signal() }
            cond.unlock()
        }
    }
}

/// POSIX realpath (resolves /tmp → /private/tmp, like the URLs children() returns).
func realPath(_ p: String) -> String {
    guard let rp = realpath(p, nil) else { return p }
    defer { free(rp) }
    return String(cString: rp)
}

/// realpath() of the parent, original spelling of the last component (keeps `Projects` casing).
func resolveAncestors(_ p: String) -> String {
    var path = p
    while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
    let ns = path as NSString
    let parent = ns.deletingLastPathComponent
    let base = ns.lastPathComponent
    if base.isEmpty { return realPath(path) }
    if parent.isEmpty || parent == "/" { return "/" + base }
    return (realPath(parent) as NSString).appendingPathComponent(base)
}

/// du -skx compatible sizes for a batch of paths (files or directories).
/// STORAGEBAR_DU=1 is the escape hatch that runs the old /usr/bin/du walk instead.
func fastwalkSizes(_ paths: [String], ignore: [String] = []) -> [String: Int64] {
    var out: [String: Int64] = [:]
    var dirs: [String] = []
    for p in paths {
        var st = stat()
        guard lstat(p, &st) == 0 else { continue }
        let mode = st.st_mode & S_IFMT
        if mode == S_IFDIR {
            dirs.append(p)
        } else if mode == S_IFREG || mode == S_IFLNK {
            out[p] = Int64(st.st_blocks) * 512       // blocks of 512 bytes, like du
        }
    }
    guard !dirs.isEmpty else { return out }
    let res = Fastwalker().run(roots: dirs, ignore: ignore)
    for (i, d) in dirs.enumerated() { out[d] = Int64(res.bytes[i]) }
    return out
}

/// Single pass over the dev roots: folder sizes for `buckets` (du -I node_modules equivalent:
/// captured subtrees are subtracted again) plus the captured `node_modules` subtrees.
func fastwalkDevSinglePass(roots: [String], buckets: [String],
                           capture: [String] = ["node_modules"]) -> (folders: [String: Int64], nodeModules: [String: Int64]) {
    guard !roots.isEmpty else { return ([:], [:]) }
    // Resolve symlinked *ancestors* (/tmp → /private/tmp, like children()' paths) but keep the
    // spelling of the last component: file systems are case-insensitive, and the report should keep
    // showing the path the way the user configured it (~/Projects, not ~/projects).
    let walkedRoots = roots.map { resolveAncestors($0) }
    let res = Fastwalker().run(roots: walkedRoots, buckets: buckets, capture: Set(capture))
    var folders: [String: Int64] = [:]
    let capturedLower = res.captured.map { ($0.key.lowercased(), $0.value) }
    for (i, b) in buckets.enumerated() {
        var bytes = res.bucketBytes[i]
        let prefix = (b.hasSuffix("/") ? b : b + "/").lowercased()
        for (p, sz) in capturedLower where p.hasPrefix(prefix) { bytes -= sz }
        folders[b] = max(0, bytes)
    }
    return (folders, res.captured)
}
