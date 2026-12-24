//
//  Server.swift
//  feather
//
//  Created by samara on 22.08.2024.
//  Copyright © 2024 Lakr Aream. All Rights Reserved.
//  ORIGINALLY LICENSED UNDER GPL-3.0, MODIFIED FOR USE FOR FEATHER
//

import Foundation
import Vapor
import NIOSSL
import NIOTLS
import SwiftUI
import IDeviceSwift

// MARK: - Class
class ServerInstaller: Identifiable, ObservableObject {
	let id = UUID()
	private(set) var port = 0
	/// Why the server is not running, if it could not start.
	private(set) var startError: Error?
	private var _needsShutdown = false
	
	var packageUrl: URL?
	var app: AppInfoPresentable
	@ObservedObject var viewModel: InstallerStatusViewModel
	private var _server: Application?

	init(app: AppInfoPresentable, viewModel: InstallerStatusViewModel) {
		self.app = app
		self.viewModel = viewModel
		_start()
	}
	
	/// The port is picked at random and can be taken: tries others before
	/// giving up. Failing here (or on an unreadable certificate) ended the app
	/// when the install screen opened; the screen now shows the error.
	private func _start() {
		for _ in 0..<10 {
			port = Int.random(in: 4000...8000)
			do {
				let tls = ServerInstaller.getServerMethod() != 1 ? try Self.tls() : nil
				let server = Self.setupApp(port: port, tls: tls)
				_configureRoutes(on: server)
				do {
					try server.server.start()
				} catch {
					server.shutdown()
					startError = error
					print("[Server] Port \(port): \(error)")
					continue
				}
				_server = server
				_needsShutdown = true
				startError = nil
				return
			} catch {
				// The certificate: another port would not help.
				print("[Server] Certificate: \(error)")
				startError = error
				return
			}
		}
	}
	
	deinit {
		_shutdownServer()
	}
		
	private func _configureRoutes(on server: Application) {
		server.get("*") { [weak self] req in
			guard let self else { return Response(status: .badGateway) }
			switch req.url.path {
			case plistEndpoint.path:
				self._updateStatus(.sendingManifest)
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "text/xml",
				], body: .init(data: installManifestData))
			case displayImageSmallEndpoint.path:
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "image/png",
				], body: .init(data: displayImageSmallData))
			case displayImageLargeEndpoint.path:
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "image/png",
				], body: .init(data: displayImageLargeData))
			case payloadEndpoint.path:
				guard let packageUrl = packageUrl else {
					return Response(status: .notFound)
				}
				
				// HEAD only asks for the size: nothing is being sent.
				guard req.method == .GET else {
					return req.fileio.streamFile(at: packageUrl.path)
				}
				
				self._updateStatus(.sendingPayload)
				
				// 2 MB reads instead of Vapor's 128 KB: measured with this Vapor
				// version over local HTTPS, a 525 MB package goes out in 0.35 s
				// instead of 0.55 s (Linux x86), fewer hops between threads.
				return PayloadSender.response(
					for: req,
					path: packageUrl.path,
					chunkSize: 2 * 1024 * 1024,
					progress: { self._updateUploadProgress($0) }
				) { result in
					switch result {
					case .success(let report):
						if let report { print("[Install] Payload: \(report.summary)") }
						self._updateUploadProgress(1)
						self._updateStatus(.installing)
					case .failure(let error):
						print("[Install] Payload stopped: \(error)")
						self._updateStatus(.broken(error))
					}
				}
			case "/install":
				var headers = HTTPHeaders()
				headers.add(name: .contentType, value: "text/html")
				return Response(status: .ok, headers: headers, body: .init(string: self.html))
			default:
				return Response(status: .notFound)
			}
		}
	}
	
	private func _shutdownServer() {
		guard _needsShutdown, let server = _server else { return }
		
		_needsShutdown = false
		server.server.shutdown()
		server.shutdown()
	}
	
    private func _updateStatus(_ newStatus: InstallerStatusViewModel.InstallerStatus) {
		DispatchQueue.main.async {
			self.viewModel.status = newStatus
		}
	}
	
	private func _updateUploadProgress(_ progress: Double) {
		DispatchQueue.main.async {
			self.viewModel.uploadProgress = progress
		}
	}
		
	static func getServerMethod() -> Int {
		UserDefaults.standard.integer(forKey: "Feather.serverMethod")
	}
	
	static func getIPFix() -> Bool {
		UserDefaults.standard.bool(forKey: "Feather.ipFix")
	}
	
	static func setServerMethod(_ method: Int) {
		UserDefaults.standard.set(method, forKey: "Feather.serverMethod")
	}
	
	static func setIPFix(_ enabled: Bool) {
		UserDefaults.standard.set(enabled, forKey: "Feather.ipFix")
	}
}
