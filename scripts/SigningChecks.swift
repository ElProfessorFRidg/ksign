//
//  SigningChecks.swift
//  Checks for PluginIdentifiers (run in CI with the app's source file).
//

import Foundation

@main
enum SigningChecks {
	static func expect(_ condition: Bool, _ message: String) {
		if !condition {
			FileHandle.standardError.write("FAILED: \(message)\n".data(using: .utf8)!)
			exit(1)
		}
	}

	/// A .deb comes from anywhere: read it, or refuse it, never crash.
	static func tweakArchives() {
		func require(_ condition: Bool, _ message: String) {
			if !condition { print("FAIL .deb: \(message)"); exit(1) }
		}
		func member(_ name: String, _ content: String, owner: String = "0", size: String? = nil) -> Data {
			func pad(_ text: String, _ width: Int) -> String { text.padding(toLength: width, withPad: " ", startingAt: 0) }
			let header = pad(name, 16) + pad("1700000000", 12) + pad(owner, 6) + pad(owner, 6) + pad("100644", 8) + pad(size ?? String(content.utf8.count), 10) + "`\n"
			return Data(header.utf8) + Data(content.utf8) + (content.utf8.count % 2 == 1 ? Data("\n".utf8) : Data())
		}
		let magic = Data("!<arch>\n".utf8)
		func read(_ data: Data) -> [ARFileModel]? { try? AR(data: data).extract() }
		
		let good = magic + member("debian-binary", "2.0\n") + member("control.tar.gz", "abc") + member("data.tar.xz/", "hello")
		let files = read(good)
		require(files?.map(\.name) == ["debian-binary", "control.tar.gz", "data.tar.xz"], "names \(files?.map(\.name) ?? [])")
		require(files?.last.map { String(decoding: $0.content, as: UTF8.self) } == "hello", "content")
		// Blank owner, empty member and padding at the end are all legitimate.
		require(read(magic + member("a", "x", owner: "") + member("empty", "") + Data("\n\n".utf8))?.count == 2, "blank fields")
		// A slice does not start at index 0.
		require(read((Data("junk".utf8) + good).dropFirst(4))?.count == 3, "slice of a larger file")
		for (label, data) in [
			("empty file", Data()), ("short file", Data("!<ar".utf8)), ("not an archive", Data(repeating: 65, count: 500)),
			("truncated", good.dropLast(4)), ("size too large", magic + member("a", "x", size: "9999999999")),
			("negative size", magic + member("a", "x", size: "-5")), ("no size", magic + member("a", "x", size: "")),
			("path in a name", magic + member("../../evil", "x")), ("no name", magic + member("", "x")), ("parent folder", magic + member("..", "x")),
		] { require(read(data) == nil, "\(label) accepted") }
		
		var random = SystemRandomNumberGenerator()
		for _ in 0..<20_000 {
			var bytes = Data(good)
			for _ in 0..<Int.random(in: 1...6, using: &random) { bytes[Int.random(in: 0..<bytes.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
			_ = read(bytes.prefix(Int.random(in: 0...bytes.count, using: &random)))
		}
		
		let folder = URL(fileURLWithPath: "/tmp/tweak")
		require(folder.appendingArchivePath("./Library/A/b.dylib")?.path == "/tmp/tweak/Library/A/b.dylib", "path in the archive")
		require(folder.appendingArchivePath("/var/jb/a")?.path == "/tmp/tweak/var/jb/a", "absolute path kept inside")
		require(folder.appendingArchivePath("a/../../x") == nil && folder.appendingArchivePath("../x") == nil, "path out of the archive")
		require(folder.appendingArchivePath("a..b/c")?.path == "/tmp/tweak/a..b/c", "dots in a name")
	}
	
	/// The system's decoder may refuse a file (SWCompression then reads it), but
	/// it must never give something else than the content.
	static func decompression() {
		let output = FileManager.default.temporaryDirectory.appendingPathComponent("decoded-\(UUID().uuidString)")
		func read(_ decode: (Data, URL) -> Bool, _ data: Data) -> Data? {
			defer { try? FileManager.default.removeItem(at: output) }
			let isDone = decode(data, output)
			expect(isDone == FileManager.default.fileExists(atPath: output.path), "a refused file leaves nothing behind")
			return isDone ? try? Data(contentsOf: output) : nil
		}
		let content = Data(String(repeating: "tweak data 0123456789\n", count: 150_000).utf8)
		let xz = Data(base64Encoded: "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj//8mAYRdADodyM2G7yckqaB3UyvtEgDSEBW1n5JGHgWAforzKkpyvj1yh21GPJyCeyeQ1HqxMMEvNnvVFf+eHeJkmVgGkK90V1ukixgpcfYQ/D3QF10U9r9aW2UfLfJP9Dm3bNxL/VOubqFC6EufE/4elfvNXeDkRvZU8Ih1LDDbwlBUkSKXBgNfyXA7FMAyN5ilFQGl6KMJKuyq/1omrHIMFpKnvjmPJOFwnqcjX+woy4XRlZiKfiqR8id19xnABphNmP3Yr9WQD8QlU/j1kTYxBaWw7m/BcE1HDNGREaqtYB26zrEnGFxZhulmUli+6XasWeTlWwUI+cfarfz7Uit0zR5bIEL53VM9+ClkCTuAyyps37U78MS9Ll+qDz5LZkKQEw7/EJP4cXhZ+AvN/5UoRg+p/Hze+5owLlbAj4Xzg4HAZcQlU/j1kTYxBaWw7m/BcE1HDNGREaqtYB26zrEnGFxZhulmUli+6XasWeTlWwUI+cfarfz7Uit0zR5bIEL53VM99+LrCdOSW3gArwDsc1On/b6ufDEan7eNMW5wnqcjX+woy4XRlZiKfiqR8id19xnABphNmP3Yr9WQD8QlU/j1kTYxBaWw7m/BcE1HDNGREaqtYB26zrEnGFxZhulmUli+6XasWeTlWwUI+cfarfz7Uit0zR5bIEL53VM9+ClkCTuAyyps37U78MS9Ll+qDz5LZkKQEw7/EJP4cXhZ+AvN/5UoRg+p/Hze+5owLlbAj4Xzg4HAYMcsVQAAAAAAAIy6httv5eKfAAHVBKC1yQHuhueXscRn+wIAAAAABFla")!
		let xz32 = Data(base64Encoded: "/Td6WFoAAAFpIt42AgAhARYAAAB0L+Wj//8mAYRdADodyM2G7yckqaB3UyvtEgDSEBW1n5JGHgWAforzKkpyvj1yh21GPJyCeyeQ1HqxMMEvNnvVFf+eHeJkmVgGkK90V1ukixgpcfYQ/D3QF10U9r9aW2UfLfJP9Dm3bNxL/VOubqFC6EufE/4elfvNXeDkRvZU8Ih1LDDbwlBUkSKXBgNfyXA7FMAyN5ilFQGl6KMJKuyq/1omrHIMFpKnvjmPJOFwnqcjX+woy4XRlZiKfiqR8id19xnABphNmP3Yr9WQD8QlU/j1kTYxBaWw7m/BcE1HDNGREaqtYB26zrEnGFxZhulmUli+6XasWeTlWwUI+cfarfz7Uit0zR5bIEL53VM9+ClkCTuAyyps37U78MS9Ll+qDz5LZkKQEw7/EJP4cXhZ+AvN/5UoRg+p/Hze+5owLlbAj4Xzg4HAZcQlU/j1kTYxBaWw7m/BcE1HDNGREaqtYB26zrEnGFxZhulmUli+6XasWeTlWwUI+cfarfz7Uit0zR5bIEL53VM99+LrCdOSW3gArwDsc1On/b6ufDEan7eNMW5wnqcjX+woy4XRlZiKfiqR8id19xnABphNmP3Yr9WQD8QlU/j1kTYxBaWw7m/BcE1HDNGREaqtYB26zrEnGFxZhulmUli+6XasWeTlWwUI+cfarfz7Uit0zR5bIEL53VM9+ClkCTuAyyps37U78MS9Ll+qDz5LZkKQEw7/EJP4cXhZ+AvN/5UoRg+p/Hze+5owLlbAj4Xzg4HAYMcsVQAAAAAAANMYrPoAAdEEoLXJAfjEdgw+MA2LAgAAAAABWVo=")!
		let gzip = Data(base64Encoded: "H4sICAAAAAAC/2RhdGEudGFyAO3IsQ2AIBAAwN4pGEFQUMf5RCvaT1zfNSzuysv3iVnuyChrbdvex3FeS1prrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa621v94P0xis+qBaMgA=")!
		
		expect(SystemDecompression.gzipBodyOffset(in: gzip) == 19, "gzip header with a name")
		expect(SystemDecompression.gzipSize(in: gzip) == UInt32(content.count), "gzip size")
		for (label, result) in [
			("xz (CRC64)", read(SystemDecompression.xz, xz)), ("xz (CRC32)", read(SystemDecompression.xz, xz32)),
			("gzip", read(SystemDecompression.gzip, gzip)), ("gzip, slice", read(SystemDecompression.gzip, (Data([1, 2, 3]) + gzip).dropFirst(3))),
		] {
			expect(result == nil || result == content, "\(label): wrong content")
			print("\(label): \(result == nil ? "left to SWCompression" : "read by the system")")
		}
		for (label, result) in [
			("truncated xz", read(SystemDecompression.xz, xz.dropLast(60))), ("two xz streams", read(SystemDecompression.xz, xz + xz)),
			("truncated gzip", read(SystemDecompression.gzip, gzip.dropLast(20))), ("two gzip members", read(SystemDecompression.gzip, gzip + gzip)),
			("empty xz", read(SystemDecompression.xz, Data())), ("empty gzip", read(SystemDecompression.gzip, Data())),
		] { expect(result == nil, "\(label) accepted") }
	}
	
	static func main() {
		decompression()
		let r = PluginIdentifiers.renamed
		expect(r("app.ish.iSH.FileProvider", "app.ish.iSH", "app.ish.iSH.a") == "app.ish.iSH.a.FileProvider", "extension gets the new prefix")
		expect(r("app.ish.iSH.a.FileProvider", "app.ish.iSH", "app.ish.iSH.a") == nil, "already renamed: not renamed twice")
		expect(r("com.app.long.ext", "com.app.long", "com.app") == "com.app.ext", "shorter new identifier")
		expect(r("group.com.old", "com.old", "com.new") == "group.com.new", "document group")
		expect(r("com.other", "com.old", "com.new") == nil, "unrelated identifier kept")
		expect(r("com.old", "com.old", "com.old") == nil, "same identifier: nothing to do")
		expect(r("com.old", "", "com.new") == nil, "empty old identifier ignored")

		// Plist rewrite, with nested immutable dictionaries as read from disk.
		func plist() -> NSMutableDictionary {
			let ext = NSDictionary(dictionary: [
				"NSExtensionAttributes": NSDictionary(dictionary: ["WKAppBundleIdentifier": "com.old.watchkitapp"]),
				"NSExtensionFileProviderDocumentGroup": "group.com.old",
			])
			return NSMutableDictionary(dictionary: [
				"CFBundleIdentifier": "com.old.ext",
				"WKCompanionAppBundleIdentifier": "com.old",
				"NSExtension": ext,
			])
		}

		let modifyOnly = plist()
		expect(PluginIdentifiers.rewrite(modifyOnly, old: "com.old", new: "com.new", zsignRenames: false), "only modify: changed")
		expect(modifyOnly["CFBundleIdentifier"] as? String == "com.new.ext", "only modify: bundle ID")
		expect(modifyOnly["WKCompanionAppBundleIdentifier"] as? String == "com.new", "only modify: companion")
		let ext = modifyOnly["NSExtension"] as? NSDictionary
		expect((ext?["NSExtensionAttributes"] as? NSDictionary)?["WKAppBundleIdentifier"] as? String == "com.new.watchkitapp", "only modify: watch app")
		expect(ext?["NSExtensionFileProviderDocumentGroup"] as? String == "group.com.new", "only modify: document group")

		let withZsign = plist()
		expect(PluginIdentifiers.rewrite(withZsign, old: "com.old", new: "com.new", zsignRenames: true), "zsign: changed")
		expect(withZsign["CFBundleIdentifier"] as? String == "com.old.ext", "zsign: bundle ID left to zsign")
		let zext = withZsign["NSExtension"] as? NSDictionary
		expect((zext?["NSExtensionAttributes"] as? NSDictionary)?["WKAppBundleIdentifier"] as? String == "com.old.watchkitapp", "zsign: watch app left to zsign")
		expect(zext?["NSExtensionFileProviderDocumentGroup"] as? String == "group.com.new", "zsign: document group renamed here")

		let plain = NSMutableDictionary(dictionary: ["CFBundleIdentifier": "com.other"])
		expect(!PluginIdentifiers.rewrite(plain, old: "com.old", new: "com.new", zsignRenames: false), "nothing to change: file not rewritten")

		// On disk: a nested .appex is found and rewritten, the root is not.
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("signing-checks-\(UUID().uuidString)/Test.app")
		let appex = root.appendingPathComponent("PlugIns/Share.appex")
		try! FileManager.default.createDirectory(at: appex, withIntermediateDirectories: true)
		PluginIdentifiers.writePlist(NSDictionary(dictionary: ["CFBundleIdentifier": "com.old"]), to: root.appendingPathComponent("Info.plist"))
		PluginIdentifiers.writePlist(NSDictionary(dictionary: ["CFBundleIdentifier": "com.old.share"]), to: appex.appendingPathComponent("Info.plist"))
		PluginIdentifiers.rewriteBundles(in: root, old: "com.old", new: "com.new", zsignRenames: false)
		expect(PluginIdentifiers.readPlist(appex.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String == "com.new.share", "nested extension renamed on disk")
		expect(PluginIdentifiers.readPlist(root.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String == "com.old", "root left to the signing options")
		try? FileManager.default.removeItem(at: root.deletingLastPathComponent())

		tweakArchives()
		print("Signing checks passed (identifiers, plist keys, nested bundles, .deb archives)")
	}
}
