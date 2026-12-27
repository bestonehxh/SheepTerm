import Foundation

/// The files of one paste: names made fit for Windows and sizes, both as they were at the paste. Their contents are read
/// only when the far end asks (MS-RDPECLIP 2.2.5.2.3, 2.2.5.3).
public final class FileOffer: @unchecked Sendable {
    public struct Item: Sendable, Equatable {
        /// `folder\file`; a folder comes before what is in it.
        public let name: String, size: Int, folder: Bool
        /// Seconds since 1970.
        public let written: Double
        public init(name: String, size: Int, folder: Bool, written: Double) { self.name = name; self.size = size; self.folder = folder; self.written = written }
    }
    public let items: [Item]
    /// Item, offset, count → that many bytes; nil = it cannot be read (any more). Never on the link's thread.
    let read: (Int, Int, Int) -> [UInt8]?
    /// A paste of more than this is refused: every one of them is 592 bytes of list before the first byte is copied.
    public static let most = 10_000
    static let longestName = 259

    public init?(_ items: [Item], read: @escaping (Int, Int, Int) -> [UInt8]?) {
        guard !items.isEmpty, items.count <= Self.most, items.allSatisfy({ $0.name.utf16.count <= Self.longestName && $0.size >= 0 }) else { return nil }
        self.items = items; self.read = read
    }

    /// The list as the far end wants it.
    var list: [UInt8] {
        var o = Out(); o.b.reserveCapacity(4 + items.count * 592); o.le32(items.count)
        for i in items {
            // Attributes, time and size are valid, and Windows shows its progress window.
            o.le32(0x4 | 0x20 | 0x40 | 0x4000); o.zero(32); o.le32(i.folder ? 0x10 : 0x80); o.zero(16)
            let t = Int(max(0, min(4e11, (i.written.isFinite ? i.written : 0) + 11_644_473_600)) * 1e7); o.le32(t); o.le32(t >> 32)
            o.le32(i.size >> 32); o.le32(i.size); o.fixed(i.name, 520)
        }
        return o.b
    }

    /// One part of a path the way Windows can store it. The Mac's own names are decomposed: "é" would arrive as two characters.
    public static func windowsName(_ s: String) -> String {
        var n = String(String.UnicodeScalarView(s.precomposedStringWithCanonicalMapping.unicodeScalars.map { $0.value < 32 || "<>:\"/\\|?*".unicodeScalars.contains($0) ? "_" : $0 }))
        while let l = n.last, l == "." || l == " " { n.removeLast(); if n.isEmpty { break } }
        if n.isEmpty { return "_" }
        let stem = n.prefix { $0 != "." }.trimmingCharacters(in: .whitespaces).uppercased()
        let device = ["CON", "PRN", "AUX", "NUL"].contains(stem) || stem.count == 4 && (stem.hasPrefix("COM") || stem.hasPrefix("LPT")) && "123456789¹²³".contains(stem.last!)
        return device ? "_" + n : n
    }

    /// Not there: gone since the folder was read, so it is left out. A name that is no text (Linux allows any bytes) was read with
    /// U+FFFD in it and is not found by that; the file is there, and a copy without it would have a hole.
    static func left(_ path: String, _ error: Int32) -> Bool { error == ENOENT && !path.unicodeScalars.contains("\u{FFFD}") }

    #if !os(Windows)          // Windows has neither `lstat` nor `pread`: its app gathers and reads by its own calls
    /// Files and folders with all they hold, in the order given. Links inside folders, sockets and the like are left out,
    /// and `.DS_Store` with them. nil = nothing to copy, too many, or a path too long for Windows.
    public static func gather(_ paths: [String]) -> FileOffer? {
        let fm = FileManager.default; var items: [Item] = [], from: [Reader.File] = [], taken = Set<String>(), looked = 0.0
        func unused(_ parent: String, _ name: String) -> String {
            let n = windowsName(name); var full = parent + n, k = 2
            // Windows does not tell "A" from "a".
            let dot = n.lastIndex(of: ".").flatMap { $0 == n.startIndex ? nil : $0 } ?? n.endIndex
            while !taken.insert(full.lowercased()).inserted { full = parent + n[..<dot] + " (\(k))" + n[dot...]; k += 1 }
            return full
        }
        func add(_ path: String, _ name: String, _ parent: String, top: Bool) -> Bool {
            var path = path; if top { guard let r = realpath(path, nil) else { return false }; path = String(cString: r); free(r) }
            var a = stat(); guard lstat(path, &a) == 0 else { let e = errno; return !top && left(path, e) }
            let folder = a.st_mode & S_IFMT == S_IFDIR; guard folder || a.st_mode & S_IFMT == S_IFREG else { return true }
            let n = unused(parent, name); guard n.utf16.count <= longestName, items.count < most else { return false }
            items.append(Item(name: n, size: folder ? 0 : Int(a.st_size), folder: folder, written: Reader.time(a))); from.append((path, a, folder ? nil : Reader.end(path, a, &looked)))
            guard folder else { return true }
            // One that cannot be read refuses it all: a copy with a hole must not look whole.
            guard let inside = try? fm.contentsOfDirectory(atPath: path) else { return false }
            for c in inside.sorted() where c != ".DS_Store" { guard add(path + "/" + c, c, n + "\\", top: false) else { return false } }
            return true
        }
        for p in paths { guard add(p, (p as NSString).lastPathComponent, "", top: true) else { return nil } }
        let reader = Reader(from); return FileOffer(items) { reader.read($0, $1, $2) }
    }
    /// Keeps the last file open: a big one is asked for in thousands of pieces. It must be the file it was at the paste, or
    /// that one grown at its end (a log); anything else is an error over there, not a copy that looks whole.
    final class Reader {
        /// `end` = its last bytes at the paste, nil when nobody looked.
        typealias File = (path: String, was: stat, end: [UInt8]?)
        private let files: [File], lock = NSLock(); private var open: (item: Int, fd: Int32)?, last: (item: Int, at: Int, bytes: [UInt8])?
        init(_ f: [File]) { files = f }
        deinit { if let open { close(open.fd) } }
        static func time(_ a: stat) -> Double {
            #if canImport(Darwin)
            let t = a.st_mtimespec
            #else
            let t = a.st_mtim
            #endif
            return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
        }
        /// By another name: `open` is the file in hand.
        private static func opened(_ path: String) -> Int32 { posixOpen(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        /// Longer now: grown at its end, or written anew? Its old end tells. Looked at only where a file may still be growing
        /// (changed within the hour), for a second in all, and never where that would fetch it from the cloud.
        static func end(_ path: String, _ a: stat, _ looked: inout Double) -> [UInt8]? {
            let size = Int(a.st_size), n = min(256, size), now = Date().timeIntervalSince1970; guard n > 0 else { return [] }
            #if canImport(Darwin)
            guard a.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            #endif
            guard now - time(a) < 3600, looked < 1 else { return nil }; defer { looked += Date().timeIntervalSince1970 - now }
            let fd = opened(path); guard fd >= 0 else { return nil }; defer { close(fd) }
            var b = [UInt8](repeating: 0, count: n); return pread(fd, &b, n, off_t(size - n)) == n ? b : nil
        }
        private static func holds(_ fd: Int32, _ was: [UInt8], at: Int) -> Bool {
            was.withUnsafeBytes { w in w.isEmpty || withUnsafeTemporaryAllocation(byteCount: w.count, alignment: 1) { now in pread(fd, now.baseAddress, w.count, off_t(at)) == w.count && memcmp(now.baseAddress!, w.baseAddress!, w.count) == 0 } }
        }
        private func same(_ fd: Int32, _ f: File) -> Bool {
            var a = stat(); guard fstat(fd, &a) == 0, a.st_dev == f.was.st_dev, a.st_ino == f.was.st_ino, a.st_mode & S_IFMT == S_IFREG else { return false }
            if a.st_size == f.was.st_size { return Self.time(a) == Self.time(f.was) }
            guard a.st_size > f.was.st_size, let end = f.end else { return false }
            return Self.holds(fd, end, at: Int(f.was.st_size) - end.count)
        }
        func read(_ i: Int, _ offset: Int, _ count: Int) -> [UInt8]? {
            lock.lock(); defer { lock.unlock() }; let f = files[i]
            if open?.item != i {
                if let open { close(open.fd) }; open = nil
                let fd = Self.opened(f.path); guard fd >= 0 else { return nil }; open = (i, fd)
            }
            let fd = open!.fd; guard same(fd, f) else { return nil }
            // What was sent before must still be there too.
            if let last, last.item == i, !Self.holds(fd, last.bytes, at: last.at) { return nil }
            var got = 0
            let b = [UInt8](unsafeUninitializedCapacity: count) { p, n in
                while got < count { let r = pread(fd, p.baseAddress! + got, count - got, off_t(offset + got)); if r > 0 { got += r } else if r == 0 || errno != EINTR { break } }
                n = got
            }
            guard got == count, same(fd, f) else { return nil }
            // Read to its end: a file left open keeps its disk from being ejected.
            if offset + count >= Int(f.was.st_size) { close(fd); open = nil }
            let k = min(4096, count); if k > 0 { last = (i, offset + count - k, Array(b.suffix(k))) }
            return b
        }
    }
    #endif
}
#if !os(Windows)
private func posixOpen(_ path: String, _ how: Int32) -> Int32 { open(path, how) }
#endif

/// A piece of a file the far end wants: call `load` off the link's thread, then hand it to `RDPClient.answer` on it.
public struct FileRead: @unchecked Sendable {
    let offer: FileOffer, stream: Int, index: Int, offset: Int, count: Int; var number = 0
    public func load() -> [UInt8]? { count == 0 ? [] : offer.read(index, offset, count) }
}
