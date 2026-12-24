//
//  Storage+Signed.swift
//  Feather
//
//  Created by samara on 17.04.2025.
//

import CoreData
import UIKit.UIImpactFeedbackGenerator

// MARK: - Class extension: Signed Apps
extension Storage {
	func addSigned(
		uuid: String,
		source: URL? = nil,
		certificate: CertificatePair? = nil,
		
		appName: String? = nil,
		appIdentifier: String? = nil,
		appVersion: String? = nil,
		appIcon: String? = nil,
		
		completion: @escaping (Error?) -> Void
	) {
		onContext {
			let generator = UIImpactFeedbackGenerator(style: .light)
		
			let new = Signed(context: context)
		
			new.uuid = uuid
			new.source = source
			new.date = Date()
			// if nil, we assume adhoc or certificate was deleted afterwards
			new.certificate = certificate
			// could possibly be nil, but thats fine.
			new.identifier = appIdentifier
			new.name = appName
			new.icon = appIcon
			new.version = appVersion
		
			saveContext()
			generator.impactOccurred()
		}
        completion(nil)
	}
	
	/// The signed apps with these identifiers, in the same order.
	func getSigned(uuids: [String]) -> [Signed] {
		let request = NSFetchRequest<Signed>(entityName: "Signed")
		request.predicate = NSPredicate(format: "uuid IN %@", uuids)
		let apps = (try? context.fetch(request)) ?? []
		return uuids.compactMap { uuid in apps.first { $0.uuid == uuid } }
	}
}
