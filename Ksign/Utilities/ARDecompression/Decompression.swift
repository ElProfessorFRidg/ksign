//
//  Decompression.swift
//  feather
//
//  Created by samara on 21.08.2024.
//  Copyright (c) 2024 Samara M (khcrysalis)
//

import Foundation
import SWCompression

/// The function that decompresses a file with this extension. The system's
/// decoder comes first for the two usual formats: SWCompression is written in
/// Swift and took many seconds on a large tweak. It still handles the rest, and
/// anything the system refuses, so a damaged file gives the same error as before.
func decompressor(for fileExtension: String) -> ((Data) throws -> Data)? {
	switch fileExtension {
	case "xz": return { data in try SystemDecompression.xz(data) ?? XZArchive.unarchive(archive: data) }
	case "gz": return { data in try SystemDecompression.gzip(data) ?? GzipArchive.unarchive(archive: data) }
	case "lzma": return { data in try LZMA.decompress(data: data) }
	case "bz2": return { data in try BZip2.decompress(data: data) }
	default: return nil
	}
}

func extractFile(at fileURL: inout URL) throws {
	let fileExtension = fileURL.pathExtension.lowercased()
	let fileManager = FileManager.default
	
	if let decompressor = decompressor(for: fileExtension) {
		let outputURL = fileURL.deletingPathExtension()
		try decompressor(Data(contentsOf: fileURL)).write(to: outputURL)
		fileURL = outputURL
		return
	}
	
	if fileExtension == "tar" {
		let tarData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
		let tarContainer = try TarContainer.open(container: tarData)
		
		let extractionDirectory = fileURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
		try fileManager.createDirectory(at: extractionDirectory, withIntermediateDirectories: true)
		
		for entry in tarContainer {
			guard let entryPath = extractionDirectory.appendingArchivePath(entry.info.name) else {
				print("Skipped, outside the archive: \(entry.info.name)")
				continue
			}
			
			if entry.info.type == .directory {
				try fileManager.createDirectory(at: entryPath, withIntermediateDirectories: true)
			} else if entry.info.type == .regular, let entryData = entry.data {
				// Archives do not always list the folder before its files.
				try fileManager.createDirectory(at: entryPath.deletingLastPathComponent(), withIntermediateDirectories: true)
				try entryData.write(to: entryPath)
			}
		}
		
		fileURL = extractionDirectory
		return
	}
	
	throw TweakHandlerError.unsupportedFileExtension(fileExtension)
}
