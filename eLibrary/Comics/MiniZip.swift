import Foundation
import Compression

/// A small ZIP reader and writer, just enough for comic books (CBZ).
///
/// Why not a package: Readium already brings its own fork of ZIPFoundation, and Swift Package Manager refuses two
/// packages with the same name, so the PanelSnap one can't come along. Reading handles stored and deflated entries and
/// ZIP64 archives; writing only stores (pages are already compressed images).
enum MiniZip {
    struct Entry {
        let path: String
        let method: UInt16
        let compressedSize: UInt64
        let size: UInt64
        let localHeader: UInt64
        var isFile: Bool { !path.hasSuffix("/") }
    }

    enum Failure: Error { case notZip, badEntry, unsupportedMethod, tooBig }

    // MARK: Reading

    final class Reader {
        let entries: [Entry]
        private let handle: FileHandle
        private let lock = NSLock()

        init(url: URL) throws {
            let h = try FileHandle(forReadingFrom: url)
            entries = try Reader.readDirectory(h)
            handle = h
        }

        deinit { try? handle.close() }

        func data(for e: Entry) throws -> Data {
            guard e.size < 1_500_000_000, e.compressedSize < 1_500_000_000 else { throw Failure.tooBig }
            lock.lock(); defer { lock.unlock() }
            try handle.seek(toOffset: e.localHeader)
            let head = try handle.read(upToCount: 30) ?? Data()
            guard head.count == 30, head.u32(0) == 0x04034b50 else { throw Failure.badEntry }
            let start = e.localHeader + 30 + UInt64(head.u16(26)) + UInt64(head.u16(28))
            try handle.seek(toOffset: start)
            let raw = try handle.read(upToCount: Int(e.compressedSize)) ?? Data()
            switch e.method {
            case 0: return raw
            case 8: return try Reader.inflate(raw, size: Int(e.size))
            default: throw Failure.unsupportedMethod
            }
        }

        private static func inflate(_ src: Data, size: Int) throws -> Data {
            if size == 0 { return Data() }
            guard !src.isEmpty else { throw Failure.badEntry }
            var out = Data(count: size)
            let n = out.withUnsafeMutableBytes { dst in
                src.withUnsafeBytes { s in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                              s.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard n == size else { throw Failure.badEntry }
            return out
        }

        private static func readDirectory(_ h: FileHandle) throws -> [Entry] {
            let fileSize = try h.seekToEnd()
            guard fileSize >= 22 else { throw Failure.notZip }
            let tailLen = min(fileSize, 66_000)
            try h.seek(toOffset: fileSize - tailLen)
            let tail = try h.read(upToCount: Int(tailLen)) ?? Data()
            guard tail.count >= 22 else { throw Failure.notZip }
            var eocd = -1
            var i = tail.count - 22
            while i >= 0 { if tail.u32(i) == 0x06054b50 { eocd = i; break }; i -= 1 }
            guard eocd >= 0 else { throw Failure.notZip }

            var count = UInt64(tail.u16(eocd + 10))
            var cdSize = UInt64(tail.u32(eocd + 12))
            var cdOffset = UInt64(tail.u32(eocd + 16))
            // ZIP64: the real numbers live in a second record pointed to by a locator just before this one.
            if (count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF), eocd >= 20, tail.u32(eocd - 20) == 0x07064b50 {
                let z64 = tail.u64(eocd - 20 + 8)
                try h.seek(toOffset: z64)
                let rec = try h.read(upToCount: 56) ?? Data()
                if rec.count == 56, rec.u32(0) == 0x06064b50 {
                    count = rec.u64(32); cdSize = rec.u64(40); cdOffset = rec.u64(48)
                }
            }
            guard cdOffset + cdSize <= fileSize, cdSize < 200_000_000 else { throw Failure.notZip }
            try h.seek(toOffset: cdOffset)
            let cd = try h.read(upToCount: Int(cdSize)) ?? Data()

            var out: [Entry] = []
            out.reserveCapacity(Int(min(count, 100_000)))
            var p = 0
            while p + 46 <= cd.count, cd.u32(p) == 0x02014b50 {
                let flags = cd.u16(p + 8), method = cd.u16(p + 10)
                var csize = UInt64(cd.u32(p + 20)), usize = UInt64(cd.u32(p + 24))
                let nLen = Int(cd.u16(p + 28)), xLen = Int(cd.u16(p + 30)), cLen = Int(cd.u16(p + 32))
                var offset = UInt64(cd.u32(p + 42))
                guard p + 46 + nLen + xLen <= cd.count else { break }
                let nameData = cd.subdata(in: (p + 46)..<(p + 46 + nLen))
                let name = (flags & 0x0800 != 0 ? String(data: nameData, encoding: .utf8) : nil)
                    ?? String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1) ?? ""
                // ZIP64 extra field: only the values that overflowed are stored, in this order.
                var x = p + 46 + nLen
                let xEnd = x + xLen
                while x + 4 <= xEnd {
                    let id = cd.u16(x), len = Int(cd.u16(x + 2))
                    if id == 0x0001 {
                        var q = x + 4
                        if usize == 0xFFFF_FFFF, q + 8 <= x + 4 + len { usize = cd.u64(q); q += 8 }
                        if csize == 0xFFFF_FFFF, q + 8 <= x + 4 + len { csize = cd.u64(q); q += 8 }
                        if offset == 0xFFFF_FFFF, q + 8 <= x + 4 + len { offset = cd.u64(q) }
                    }
                    x += 4 + len
                }
                out.append(Entry(path: name, method: method, compressedSize: csize, size: usize, localHeader: offset))
                p += 46 + nLen + xLen + cLen
            }
            if out.isEmpty && count > 0 { throw Failure.notZip }
            return out
        }
    }

    // MARK: Writing (stored entries only)

    final class Writer {
        private let handle: FileHandle
        private var central = Data()
        private var count = 0
        private var offset: UInt64 = 0

        init(url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
        }

        func add(_ path: String, data: Data) throws {
            guard offset + UInt64(data.count) < 0xFFFF_0000 else { throw Failure.tooBig }
            let name = Data(path.utf8)
            let crc = CRC32.checksum(data)
            var local = Data()
            local.put32(0x04034b50); local.put16(20); local.put16(0x0800); local.put16(0)
            local.put16(0); local.put16(0x21)                 // time 00:00, date 1980-01-01
            local.put32(crc); local.put32(UInt32(data.count)); local.put32(UInt32(data.count))
            local.put16(UInt16(name.count)); local.put16(0)
            local.append(name)
            try handle.write(contentsOf: local)
            try handle.write(contentsOf: data)

            central.put32(0x02014b50); central.put16(20); central.put16(20); central.put16(0x0800); central.put16(0)
            central.put16(0); central.put16(0x21)
            central.put32(crc); central.put32(UInt32(data.count)); central.put32(UInt32(data.count))
            central.put16(UInt16(name.count)); central.put16(0); central.put16(0); central.put16(0); central.put16(0)
            central.put32(0); central.put32(UInt32(offset))
            central.append(name)
            offset += UInt64(local.count + data.count)
            count += 1
        }

        func finish() throws {
            var end = Data()
            end.put32(0x06054b50); end.put16(0); end.put16(0)
            end.put16(UInt16(count)); end.put16(UInt16(count))
            end.put32(UInt32(central.count)); end.put32(UInt32(offset)); end.put16(0)
            try handle.write(contentsOf: central)
            try handle.write(contentsOf: end)
            try handle.close()
        }
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            for b in raw.bindMemory(to: UInt8.self) { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFF_FFFF
    }
}

private extension Data {
    func u16(_ i: Int) -> UInt16 { UInt16(self[startIndex + i]) | UInt16(self[startIndex + i + 1]) << 8 }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | UInt32(u16(i + 2)) << 16 }
    func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | UInt64(u32(i + 4)) << 32 }
    mutating func put16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func put32(_ v: UInt32) { put16(UInt16(v & 0xFFFF)); put16(UInt16(v >> 16)) }
}
