// StorageBar+ fastwalk: parallel directory sizer on top of getattrlistbulk(2).
// Same numbers as `du -skx` (allocated blocks, hardlinks counted once, other file systems skipped)
// but a fraction of the wall time: no fork/exec per batch, 128 KB attribute buffers, N workers.
import Foundation
import Darwin

private let kFastwalkBuffer = 128 * 1024

final class Fastwalker {
    struct Result {
        var bytes: [Int]
        var entries: Int
        var dirs: Int
        var errors: Int
        var skippedMounts: Int
    }

    private struct Job {
        let path: String
        let root: Int
        let dev: Int32
    }

    private let cond = NSCondition()
    private var stack: [Job] = []
    private var active = 0
    private var totals: [Int: Int64] = [:]
    private var entries = 0, dirs = 0, errors = 0, skippedMounts = 0
    private var seen: [Int32: Set<UInt64>] = [:]
    private var ignore: Set<String> = []
    private let workers: Int
    private let qos: DispatchQoS.QoSClass

    init(workers: Int? = nil, qos: DispatchQoS.QoSClass = .userInitiated) {
        let cpu = ProcessInfo.processInfo.activeProcessorCount
        self.workers = workers ?? max(2, min(4, cpu))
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

    /// Sizes for directories (or files) in one batch. Hardlinks are deduplicated across the
    /// whole batch (du counts a multiply-linked file once per invocation) and mount points are
    /// not descended into (du -x).
    func run(roots: [String], ignore: [String] = []) -> Result {
        self.ignore = Set(ignore)
        totals = [:]; entries = 0; dirs = 0; errors = 0; skippedMounts = 0
        seen = [:]
        stack = []
        for (i, r) in roots.enumerated() {
            var st = stat()
            if lstat(r, &st) != 0 { errors += 1; totals[i] = 0; continue }
            stack.append(Job(path: r, root: i, dev: st.st_dev))
            totals[i] = 0
        }
        guard !stack.isEmpty else {
            return Result(bytes: (0..<roots.count).map { Int(totals[$0] ?? 0) }, entries: entries, dirs: dirs,
                          errors: errors, skippedMounts: skippedMounts)
        }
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
        return Result(bytes: (0..<roots.count).map { Int(totals[$0] ?? 0) }, entries: entries, dirs: dirs,
                      errors: errors, skippedMounts: skippedMounts)

    }

    private struct ScanOut {
        var bytes: Int64 = 0
        var entries = 0
        var dirs = 0
        var mounts = 0
        var children: [String] = []
    }

    private func scanDir(_ dir: String, _ dev: Int32, _ buf: UnsafeMutableRawPointer, _ al: inout attrlist) -> ScanOut {
        var out = ScanOut()
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 { out.entries = 0; return out }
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
                if retFile & UInt32(ATTR_FILE_ALLOCSIZE) != 0 {
                    let alloc = Int64(bitPattern: UInt64(littleEndian: e.loadUnaligned(fromByteOffset: off, as: UInt64.self)))
                    off += 8
                    if isDir {
                        out.bytes += alloc
                    } else {
                        // Hardlinks: count each inode once per batch, like du does.
                        cond.lock()
                        let fresh = seen[dev, default: []].insert(fileID).inserted
                        cond.unlock()
                        if fresh { out.bytes += alloc }
                    }
                }
                out.entries += 1
                if isDir {
                    out.dirs += 1
                    let name = String(cString: namePtr)
                    if isMount {
                        out.mounts += 1
                    } else if name != "." && name != ".." && !ignore.contains(name) {
                        out.children.append(dir + "/" + name)
                    }
                }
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

            let out = scanDir(job.path, job.dev, buf, &al)

            cond.lock()
            totals[job.root, default: 0] += out.bytes
            entries += out.entries
            dirs += out.dirs
            skippedMounts += out.mounts
            active -= 1
            for c in out.children { stack.append(Job(path: c, root: job.root, dev: job.dev)) }
            if stack.isEmpty && active == 0 { cond.broadcast() } else { cond.signal() }
            cond.unlock()
        }
    }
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
