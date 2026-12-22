// Checks FileManager.cloneItem (Ksign/Utilities/Packaging/FileClone.swift) and
// times it against copyItem on an app-shaped folder. On the CI Mac (APFS) this
// measures clonefile(); elsewhere it checks the copyItem fallback.
// Usage: clone-checks
import Foundation

@main
enum CloneChecks {
	static func main() throws {
		let fm = FileManager.default
		let root = fm.temporaryDirectory.appendingPathComponent("clone-checks-\(UUID().uuidString)")
		defer { try? fm.removeItem(at: root) }
		let app = root.appendingPathComponent("Test.app")

		// 6,000 small files in nested folders, three large binaries, a symlink.
		var bytes = 0
		var generator = SystemRandomNumberGenerator()
		var noise = Data(count: 32 * 1024)
		noise.withUnsafeMutableBytes { buffer in
			for i in stride(from: 0, to: buffer.count, by: 8) {
				buffer.storeBytes(of: generator.next() as UInt64, toByteOffset: i, as: UInt64.self)
			}
		}
		for i in 0..<6_000 {
			let folder = app.appendingPathComponent("Assets/\(i % 40)/\(i % 7)")
			try fm.createDirectory(at: folder, withIntermediateDirectories: true)
			let size = 1_000 + Int(generator.next() % 30_000)
			var file = noise.prefix(size)
			file[file.startIndex] = UInt8(truncatingIfNeeded: i) // no two files alike
			try file.write(to: folder.appendingPathComponent("f\(i).bin"))
			bytes += size
		}
		var bigData = Data(count: 64 * 1024 * 1024)
		bigData.withUnsafeMutableBytes { buffer in
			for i in stride(from: 0, to: buffer.count, by: 8) {
				buffer.storeBytes(of: UInt64(i) &* 0x9E3779B97F4A7C15, toByteOffset: i, as: UInt64.self)
			}
		}
		for name in ["Test", "Frameworks/A.framework/A", "Frameworks/B.framework/B"] {
			let url = app.appendingPathComponent(name)
			try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try bigData.write(to: url)
			bytes += bigData.count
		}
		try fm.createSymbolicLink(atPath: app.appendingPathComponent("Frameworks/A.framework/Current").path, withDestinationPath: "A")

		func time(_ body: () throws -> Void) rethrows -> Double {
			let start = Date()
			try body()
			return Date().timeIntervalSince(start)
		}
		let copied = root.appendingPathComponent("copied.app")
		let cloned = root.appendingPathComponent("cloned.app")
		let copyTime = try time { try fm.copyItem(at: app, to: copied) }
		let cloneTime = try time { try fm.cloneItem(at: app, to: cloned) }

		// Same tree, same bytes, the link still a link.
		var failures = 0
		let names = try fm.subpathsOfDirectory(atPath: app.path).sorted()
		if try fm.subpathsOfDirectory(atPath: cloned.path).sorted() != names {
			print("FAIL clone: different file list"); failures += 1
		}
		for name in names {
			let a = app.appendingPathComponent(name), b = cloned.appendingPathComponent(name)
			let kind = try fm.attributesOfItem(atPath: a.path)[.type] as? FileAttributeType
			if kind == .typeSymbolicLink {
				if (try? fm.destinationOfSymbolicLink(atPath: b.path)) != "A" { print("FAIL clone: \(name) is not a link"); failures += 1 }
			} else if kind == .typeRegular, (try Data(contentsOf: a)) != (try Data(contentsOf: b)) {
				print("FAIL clone: \(name) differs"); failures += 1
			}
		}

		// Changing the clone leaves the original alone.
		let exe = cloned.appendingPathComponent("Test")
		let handle = try FileHandle(forWritingTo: exe)
		try handle.seek(toOffset: 1000)
		try handle.write(contentsOf: Data(repeating: 0xAB, count: 4096))
		try handle.close()
		if try Data(contentsOf: app.appendingPathComponent("Test")) != bigData {
			print("FAIL clone: writing the copy changed the original"); failures += 1
		}

		// An existing destination is refused, like copyItem.
		do {
			try fm.cloneItem(at: app, to: cloned)
			print("FAIL clone: overwrote an existing folder"); failures += 1
		} catch {}
		// A missing source is an error, not an empty copy.
		do {
			try fm.cloneItem(at: root.appendingPathComponent("missing"), to: root.appendingPathComponent("x"))
			print("FAIL clone: cloned a missing file"); failures += 1
		} catch {}

		let megabytes = Double(bytes) / 1_048_576
		print(String(format: "%d files, %.0f MB: copyItem %.3f s, cloneItem %.3f s", names.count, megabytes, copyTime, cloneTime))
		if failures > 0 {
			print("\(failures) clone check(s) failed")
			exit(1)
		}
		print("Clone checks passed (tree, bytes, links, copy-on-write, existing destination, missing source)")
	}
}
