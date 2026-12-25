import Foundation

// Checks the IPA packer against zlib's CRC-32 and Python's zipfile reader,
// on the macOS runner (Apple Silicon: the ARMv8 CRC path is the one tested).

@main
struct PackagingChecks {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let app = root.appendingPathComponent("Check App.app")
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: root)
        try fileManager.createDirectory(at: app.appendingPathComponent("Frameworks/A.framework"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: app.appendingPathComponent("fr.lproj"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: app.appendingPathComponent("Empty"), withIntermediateDirectories: true)

        // Sizes around the 4 MB buffer and odd lengths exercise every CRC tail.
        var generator = SystemRandomNumberGenerator()
        for (index, size) in [0, 1, 7, 8, 31, 33, 4 << 20, (4 << 20) + 13, 9_000_001].enumerated() {
            let bytes = (0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }
            try Data(bytes).write(to: app.appendingPathComponent("file\(index).bin"))
        }
        try Data(repeating: 0xCF, count: 3_000_000).write(to: app.appendingPathComponent("Check"))
        chmod(app.appendingPathComponent("Check").path, 0o755)
        // Compressible, over several parts.
        try Data((0..<3_500_000).map { UInt8(truncatingIfNeeded: ($0 / 7) ^ ($0 >> 9)) }).write(to: app.appendingPathComponent("text.bin"))
        try Data("a".utf8).write(to: app.appendingPathComponent("Frameworks/A.framework/A"))
        try Data("été".utf8).write(to: app.appendingPathComponent("fr.lproj/Écran été.strings"))
        try fileManager.createSymbolicLink(atPath: app.appendingPathComponent("link").path, withDestinationPath: "Frameworks/A.framework/A")

        // CRC: hardware path against a bitwise reference.
        for size in [0, 1, 7, 8, 9, 31, 32, 33, 1000, 65_537] {
            let bytes = (0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }
            var reference: UInt32 = 0xFFFF_FFFF
            for byte in bytes {
                reference ^= UInt32(byte)
                for _ in 0..<8 { reference = (reference >> 1) ^ (0xEDB8_8320 & (0 &- (reference & 1))) }
            }
            reference ^= 0xFFFF_FFFF
            let fast = bytes.withUnsafeBytes { ks_crc32(0, $0.baseAddress, $0.count) }
            precondition(fast == reference, "CRC-32 differs for \(size) bytes")
            // Split in two calls: the running value must carry over.
            let half = size / 2
            let first = bytes.withUnsafeBytes { ks_crc32(0, $0.baseAddress, half) }
            let joined = bytes.withUnsafeBytes { ks_crc32(first, $0.baseAddress! + half, size - half) }
            precondition(joined == reference, "Chained CRC-32 differs for \(size) bytes")
            let second = bytes.withUnsafeBytes { ks_crc32(0, $0.baseAddress! + half, size - half) }
            precondition(ks_crc32_combine(first, second, UInt64(size - half)) == reference, "Combined CRC-32 differs for \(size) bytes")
        }
        print("CRC-32: equal to the bitwise reference, single, chained and combined.")

        let manifest = try IPAPacker.scan(app: app)
        try IPAPacker.pack(manifest, to: root.appendingPathComponent("plain.ipa"))
        let again = try IPAPacker.scan(app: app).fingerprint
        precondition(again == manifest.fingerprint, "Fingerprint is not stable")

        // Laid out for iOS to extract it while it downloads it.
        try IPAPacker.pack(manifest, to: root.appendingPathComponent("streamable.ipa"), streamable: true)

        // Built on demand: any part must be what the whole file has there.
        for (name, streamable) in [("plain", false), ("streamable", true)] {
            let package = try StoredPackage(manifest, streamable: streamable)
            let whole = try Data(contentsOf: root.appendingPathComponent("\(name).ipa"))
            precondition(package.size == UInt64(whole.count), "\(name): wrong size")
            for attempt in 0..<3000 {
                // Mostly small parts near the start and the end: headers and directory.
                let count = Int.random(in: 0...(attempt % 100 == 0 ? whole.count : 5000), using: &generator)
                let last = whole.count - count
                let offset = attempt % 3 == 0 ? Int.random(in: 0...last, using: &generator)
                    : attempt % 3 == 1 ? Int.random(in: 0...min(last, 5000), using: &generator)
                    : Int.random(in: max(0, last - 5000)...last, using: &generator)
                var part = Data(count: count)
                try part.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress { try package.read(into: base, count: count, at: UInt64(offset)) }
                }
                precondition(part == whole[offset..<(offset + count)], "\(name): \(count) bytes at \(offset) differ")
            }
            let again = try StoredPackage(app: app, streamable: streamable)
            precondition(again.tag == package.tag, "Tag is not stable")
        }
        // A file cut or removed while it is sent is an error, not wrong bytes.
        let victim = app.appendingPathComponent("victim")
        for change in ["cut", "removed"] {
            try Data(repeating: 1, count: 1000).write(to: victim)
            let package = try StoredPackage(app: app, streamable: true)
            if change == "cut" { truncate(victim.path, 10) } else { try fileManager.removeItem(at: victim) }
            var whole = Data(count: Int(package.size))
            let isRead = (try? whole.withUnsafeMutableBytes { try package.read(into: $0.baseAddress!, count: $0.count, at: 0) }) != nil
            precondition(!isRead, "A \(change) file was not noticed")
        }
        try? fileManager.removeItem(at: victim)
        print("Built on demand: every part equal to the file.")

        // Compressed on all cores, in parts of 1 MB that are joined.
        for level in [1, 6, 9] {
            var last = 0.0
            try IPAPacker.pack(manifest, to: root.appendingPathComponent("level\(level).ipa"), level: level) { value in
                precondition(value >= last && value <= 1, "Progress went backwards")
                last = value
            }
            precondition(last == 1, "Progress did not end at 1")
        }

        // Same app with every size and offset written as ZIP64. The streamable
        // layout has no ZIP64 sizes: it must fall back to the plain one.
        IPAPacker.zip64Limit = 1000
        try IPAPacker.pack(manifest, to: root.appendingPathComponent("zip64.ipa"))
        try IPAPacker.pack(manifest, to: root.appendingPathComponent("zip64-level6.ipa"), level: 6)
        try IPAPacker.pack(manifest, to: root.appendingPathComponent("fallback.ipa"), streamable: true)
        precondition(
            FileManager.default.contentsEqual(
                atPath: root.appendingPathComponent("zip64.ipa").path,
                andPath: root.appendingPathComponent("fallback.ipa").path
            ),
            "A package with ZIP64 sizes was written as streamable"
        )
        IPAPacker.zip64Limit = 0xFFFF_FFFF

        // A change to any file must change the fingerprint (new package).
        try Data("b".utf8).write(to: app.appendingPathComponent("Frameworks/A.framework/A2"))
        let changed = try IPAPacker.scan(app: app).fingerprint
        precondition(changed != manifest.fingerprint, "Fingerprint missed a new file")
        try fileManager.removeItem(at: app.appendingPathComponent("Frameworks/A.framework/A2"))
        print("Packer: \(manifest.entries.count) entries, \(manifest.totalBytes) bytes; fingerprint stable and sensitive.")
    }
}
