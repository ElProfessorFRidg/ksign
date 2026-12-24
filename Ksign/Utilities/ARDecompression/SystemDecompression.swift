//
//  SystemDecompression.swift
//  Ksign
//

import Foundation
#if canImport(Compression)
import Compression
#endif

/// .xz and .gz through the system's decoder. nil means "not handled": the file
/// is damaged, or uses something that the system does not support.
enum SystemDecompression {
	static func xz(_ data: Data) -> Data? {
		#if canImport(Compression)
		guard data.starts(with: xzMagic), let (output, rest) = _decode(data, COMPRESSION_LZMA) else { return nil }
		// Several streams one after the other are rare: not handled here.
		return data.suffix(rest).range(of: xzMagic) == nil ? output : nil
		#else
		return nil
		#endif
	}
	
	static func gzip(_ data: Data) -> Data? {
		#if canImport(Compression)
		guard
			let start = gzipBodyOffset(in: data),
			let (output, rest) = _decode(data.dropFirst(start), COMPRESSION_ZLIB),
			rest == 8,
			gzipSize(in: data) == UInt32(truncatingIfNeeded: output.count)
		else {
			return nil
		}
		return output
		#else
		return nil
		#endif
	}
	
	static let xzMagic = Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])
	
	/// Where the deflate data starts, after a header with optional fields.
	static func gzipBodyOffset(in data: Data) -> Int? {
		let bytes = [UInt8](data.prefix(64 * 1024))
		guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
		let flags = bytes[3]
		var offset = 10
		if flags & 0x04 != 0 {
			guard bytes.count >= offset + 2 else { return nil }
			offset += 2 + Int(bytes[offset]) + Int(bytes[offset + 1]) << 8
		}
		for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
			guard offset < bytes.count, let end = bytes[offset...].firstIndex(of: 0) else { return nil }
			offset = end + 1
		}
		if flags & 0x02 != 0 { offset += 2 }
		return offset < data.count - 8 ? offset : nil
	}
	
	/// The size of the content, modulo 4 GB, that the file ends with.
	static func gzipSize(in data: Data) -> UInt32 {
		data.suffix(4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
	}
	
	#if canImport(Compression)
	/// The decoded data and the number of input bytes left after its end.
	private static func _decode(_ data: Data, _ algorithm: compression_algorithm) -> (output: Data, rest: Int)? {
		let capacity = 1 << 20
		let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
		defer { buffer.deallocate() }
		let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
		defer { stream.deallocate() }
		guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else { return nil }
		defer { compression_stream_destroy(stream) }
		
		return data.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> (output: Data, rest: Int)? in
			guard let source = input.bindMemory(to: UInt8.self).baseAddress else { return nil }
			stream.pointee.src_ptr = source
			stream.pointee.src_size = input.count
			var output = Data()
			while true {
				stream.pointee.dst_ptr = buffer
				stream.pointee.dst_size = capacity
				let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
				let count = capacity - stream.pointee.dst_size
				output.append(buffer, count: count)
				if status == COMPRESSION_STATUS_END { return (output, stream.pointee.src_size) }
				// An error, or a file that stops before its end.
				guard status == COMPRESSION_STATUS_OK, count > 0 else { return nil }
			}
		}
	}
	#endif
}
