//
//  ExtractionService.swift
//  Ksign
//
//  Created by Nagata Asami on 5/22/25.
//

import Foundation
import Zip
import ZIPFoundation

class ExtractionService {
    static func extractArchive(
        _ file: FileItem,
        to destinationDirectory: URL,
        progressCallback: ((Double) -> Void)? = nil,
        completionCallback: @escaping (Result<Void, Error>) -> Void
    ) {
        guard file.isArchive else {
            completionCallback(.failure(ExtractionError.notAnArchive))
            return
        }
        
        let fileNameWithoutExtension: String
        if let ext = file.fileExtension {
            fileNameWithoutExtension = file.name.replacingOccurrences(of: ".\(ext)", with: "")
        } else {
            fileNameWithoutExtension = file.name
        }
        
        let destinationURL = destinationDirectory.appendingPathComponent(fileNameWithoutExtension)
        
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true, attributes: nil)
                
                progressCallback?(0.1)
                
                if file.isZipArchive {
                    try extractZipArchive(file.url, to: destinationURL, progressCallback: progressCallback)
                } else if file.isDebArchive {
                    try DebArchive.extract(file.url, to: destinationURL, progress: progressCallback)
                }
                
                progressCallback?(1.0)
                completionCallback(.success(()))
                
            } catch {
                completionCallback(.failure(error))
            }
        }
    }
    
    static func packageAppAsIPA(
        _ file: FileItem,
        to destinationDirectory: URL,
        progressCallback: ((Double) -> Void)? = nil,
        completionCallback: @escaping (Result<String, Error>) -> Void
    ) {
        guard file.isAppDirectory else {
            completionCallback(.failure(ExtractionError.notAnAppDirectory))
            return
        }
        
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let appNameWithoutExtension = file.name.replacingOccurrences(of: ".app", with: "")
                
                let ipaFileName = "\(appNameWithoutExtension).ipa"
                let ipaFilePath = destinationDirectory.appendingPathComponent(ipaFileName)
                let package = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).ipa")
                defer { try? FileManager.default.removeItem(at: package) }
                
                // On all cores and straight from the app, which used to be copied first.
                try IPAPacker.pack(IPAPacker.scan(app: file.url), to: package, level: 6, progress: progressCallback)
                
                try? FileManager.default.removeItem(at: ipaFilePath)
                try FileManager.default.moveItem(at: package, to: ipaFilePath)
                
                progressCallback?(1.0)
                completionCallback(.success(ipaFileName))
                
            } catch {
                completionCallback(.failure(error))
            }
        }
    }
    
    // MARK: - Private Methods
    
    private static func extractZipArchive(
        _ fileURL: URL,
        to destinationURL: URL,
        progressCallback: ((Double) -> Void)?
    ) throws {
        switch FastUnzip.selectedLibrary {
        case "ZIPFoundation":
            try _ZIPFoundation(fileURL, to: destinationURL, progressCallback: progressCallback)
        case "Zip":
            try _Zip(fileURL, to: destinationURL, progressCallback: progressCallback)
        default:
            if try !FastUnzip.extract(fileURL, to: destinationURL, progress: progressCallback) {
                try _Zip(fileURL, to: destinationURL, progressCallback: progressCallback)
            }
        }
    }
    
    private static func _Zip(
        _ fileURL: URL,
        to destinationURL: URL,
        progressCallback: ((Double) -> Void)?
    ) throws {
        Zip.addCustomFileExtension("ipa")
        if let progressCallback = progressCallback {
            try Zip.unzipFile(fileURL, destination: destinationURL, overwrite: true, password: nil, progress: progressCallback)
        } else {
            try Zip.unzipFile(
                fileURL,
                destination: destinationURL,
                overwrite: true,
                password: nil
            )
        }
    }
    
    private static func _ZIPFoundation(
        _ fileURL: URL,
        to destinationURL: URL,
        progressCallback: ((Double) -> Void)?
    ) throws {
        let archive = try Archive(url: fileURL, accessMode: .read)
        let entries = Array(archive)
        let totalEntries = max(entries.count, 1)
        
        for (index, entry) in entries.enumerated() {
            let progress = Double(index) / Double(totalEntries)
            progressCallback?(progress)
            
            let destinationPath = destinationURL.appendingPathComponent(entry.path)
            switch entry.type {
            case .directory:
                try FileManager.default.createDirectory(at: destinationPath, withIntermediateDirectories: true)
            default:
                let parent = destinationPath.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                try archive.extract(entry, to: destinationPath)
            }
        }
    }
}

// MARK: - Error Types

enum ExtractionError: LocalizedError {
    case notAnArchive
    case notAnAppDirectory
    case extractionFailed(String)
    
    var errorDescription: String? {
        switch self {
        case .notAnArchive:
            return "File is not a supported archive format"
        case .notAnAppDirectory:
            return "File is not an .app directory"
        case .extractionFailed(let message):
            return "Extraction failed: \(message)"
        }
    }
} 