//
//  FR.swift
//  Feather
//
//  Created by samara on 22.04.2025.
//

import Foundation.NSURL
import UIKit.UIImage
import ZsignC
import NimbleJSON
import AltSourceKit
import IDeviceSwift

enum FR {
	// One signing or import already uses every core. A second one fills the
	// moments when the first cannot; more would only add up their memory.
	private static let _signings = Limiter(2)
	private static let _imports = Limiter(2)
	
	static func handlePackageFile(
		_ ipa: URL,
		download: Download? = nil,
		completion: @escaping (Error?) -> Void
	) {
		// The user is waiting on these: not the default (lower) priority.
		Task.detached(priority: .userInitiated) {
			await _imports.enter()
			defer { Task { await _imports.leave() } }
			let handler = AppFileHandler(file: ipa, download: download)
			
			do {
				try await handler.copy()
				try await handler.extract()
				try await handler.move()
				try await handler.addToDatabase()
                
                                try? await handler.clean()
				await MainActor.run {
					completion(nil)
				}
			} catch {
				// `try?`: a failed clean-up must not swallow the answer, the
				// import would stay in progress forever.
				try? await handler.clean()
				await MainActor.run {
					completion(error)
				}
			}
		}
	}
	
	/// - Parameter completion: called on the main thread with the identifier
	///   (`Signed.uuid`) of the signed copy.
	static func signPackageFile(
		_ app: AppInfoPresentable,
		using options: Options,
		icon: UIImage?,
		certificate: CertificatePair?,
		completion: @escaping (Result<String, Error>) -> Void
	) {
		Task.detached(priority: .userInitiated) {
			await _signings.enter()
			defer { Task { await _signings.leave() } }
			let handler = SigningHandler(app: app, options: options)
			if !options.onlyModify {
				handler.appCertificate = certificate
			}
			handler.appIcon = icon
			
			do {
				try await handler.copy()
				try await handler.modify()
                try? await handler.clean()
				// Package it now, in the background: when the user taps Install
				// (or Sign & Install continues), the .ipa is ready or in progress.
				if let appUrl = handler.signedAppURL {
					await PackagingQueue.shared.prepare(appUrl, format: ArchiveHandler.installFormat)
				}
				
				let uuid = handler.signedUUID
				await MainActor.run {
					completion(.success(uuid))
				}
			} catch {
				try? await handler.clean()
				await MainActor.run {
					completion(.failure(error))
				}
			}
		}
	}
	
	static func handleCertificateFiles(
		p12URL: URL,
		provisionURL: URL,
		p12Password: String,
		certificateName: String,
		completion: @escaping (Error?) -> Void
	) {
		Task.detached {
			let handler = CertificateFileHandler(
				key: p12URL,
				provision: provisionURL,
				password: p12Password,
				nickname: certificateName.isEmpty ? nil : certificateName
			)
			
			do {
				try await handler.copy()
				try await handler.addToDatabase()
				await MainActor.run {
					completion(nil)
				}
			} catch {
				await MainActor.run {
					completion(error)
				}
			}
		}
	}
	
	
	static func checkPasswordForCertificate(
		for key: URL,
		with password: String,
		using provision: URL
	) -> Bool {
		defer {
			password_check_fix_free(provision.path)
		}
		
		password_check_fix(provision.path)
		
		if (!p12_password_check(key.path, password)) {
			return false
		}
		
		return true
	}
	
	static func checkPasswordForCertificateData(
		p12Data: Data,
		provisionData: Data,
		password: String
	) -> Bool {
		let tempDir = FileManager.default.temporaryDirectory
		let tempP12 = tempDir.appendingPathComponent("temp_cert.p12")
		let tempProvision = tempDir.appendingPathComponent("temp_provision.mobileprovision")
		
		defer {
			try? FileManager.default.removeItem(at: tempP12)
			try? FileManager.default.removeItem(at: tempProvision)
		}
		
		do {
			try p12Data.write(to: tempP12)
			try provisionData.write(to: tempProvision)
			
			return checkPasswordForCertificate(for: tempP12, with: password, using: tempProvision)
		} catch {
			print("Error creating temporary files for password check: \(error)")
			return false
		}
	}
	
	static func movePairing(_ url: URL) {
		let fileManager = FileManager.default
		let dest = URL.documentsDirectory.appendingPathComponent("pairingFile.plist")

		try? fileManager.removeFileIfNeeded(at: dest)
		
		try? fileManager.copyItem(at: url, to: dest)
		
		HeartbeatManager.shared.start(true)
	}
	
	#if SERVER
	static func downloadSSLCertificates(
		from urlString: String,
		completion: @escaping (Bool) -> Void
	) {
		let generator = UINotificationFeedbackGenerator()
		generator.prepare()
		
		NBFetchService().fetch(from: urlString) { (result: Result<ServerPackModel, Error>) in
			switch result {
			case .success(let pack):
				do {
					let serverDir = URL.documentsDirectory.appendingPathComponent("App").appendingPathComponent("Server")
					let pemURL = serverDir.appendingPathComponent("server.pem")
					let crtURL = serverDir.appendingPathComponent("server.crt")
					let commonNameURL = serverDir.appendingPathComponent("commonName.txt")
					
					try FileManager.default.createDirectoryIfNeeded(at: serverDir)
					try pack.key.write(to: pemURL, atomically: true, encoding: .utf8)
					try pack.cert.write(to: crtURL, atomically: true, encoding: .utf8)
					try pack.info.domains.commonName.write(to: commonNameURL, atomically: true, encoding: .utf8)
					
					generator.notificationOccurred(.success)
					completion(true)
				} catch {
					completion(false)
				}
			case .failure(_):
				completion(false)
			}
		}
	}
	#endif
	
	static func handleSource(
		_ urlString: String,
		competion: @escaping () -> Void
	) {
		guard let url = URL(string: urlString) else { return }
		
		Task { @MainActor in
			do {
				// Download once, decode off the main thread, then hand the result to the
				// sources list so the new source shows without a second download.
				guard case let .modified(data, validators) = try await _sourceFetchService.fetchConditional(from: url, validators: nil) else { return }
				let repository = try await _decodeRepository(data)
				let id = repository.id ?? url.absoluteString
				
				guard !Storage.shared.sourceExists(id) else {
					UIAlertController.showAlertWithOk(title: "Error", message: "Repository already added.")
					return
				}
				SourcesViewModel.shared.prime(repository, data: data, validators: validators, for: url)
				// Core Data's view context must be used on the main thread.
				Storage.shared.addSource(url, repository: repository, id: id) { _ in
					competion()
				}
			} catch {
				UIAlertController.showAlertWithOk(title: "Error", message: error.localizedDescription)
			}
		}
	}
	
	private static let _sourceFetchService = NBFetchService.uncached()
	
	private static func _decodeRepository(_ data: Data) async throws -> ASRepository {
		if let repository = ASRepository.fastDecode(data) { return repository }
		return try NBFetchService.decode(ASRepository.self, from: data)
	}
}

private enum CertificateHandlerError: Error {
	case invalidCertificate
}
