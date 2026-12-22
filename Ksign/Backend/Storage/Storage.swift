//
//  Persistence.swift
//  Feather
//
//  Created by samara on 10.04.2025.
//

import CoreData

// MARK: - Class
final class Storage: ObservableObject {
	static let shared = Storage()
	let container: NSPersistentContainer
	
	private let _name: String = "Feather"
	
	/// The library could not be opened and was started again (its old file
	/// is kept next to it). Read once at launch to tell the user.
	private(set) var recoveredFromDamage = false
	
	init(inMemory: Bool = false) {
		container = NSPersistentContainer(name: _name)
		
		if inMemory {
			container.persistentStoreDescriptions.first?.url = URL(fileURLWithPath: "/dev/null")
		}
		
		_loadStores()
		
		container.viewContext.automaticallyMergesChangesFromParent = true
		// A save that meets a newer background change keeps the newer values
		// instead of failing (saves here are `try?`: a failure lost the change).
		container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
	}
	
	/// A damaged store (for example rewritten by a malicious .deb) used to
	/// crash Ksign at every launch. It is moved aside and a new one is made;
	/// apps and certificates on disk are left alone (Settings > Storage
	/// lists what no longer belongs to the library).
	private func _loadStores() {
		// Loading SQLite stores is synchronous: the stores that failed are the
		// ones missing from the coordinator afterwards.
		container.loadPersistentStores { description, error in
			if let error { print("[Storage] Could not open \(description.url?.path ?? "store"): \(error)") }
		}
		guard _hasMissingStores else { return }
		
		let loaded = Set(container.persistentStoreCoordinator.persistentStores.compactMap(\.url))
		for description in container.persistentStoreDescriptions where !loaded.contains(description.url ?? URL(fileURLWithPath: "/")) {
			Self._moveAside(description.url)
		}
		UserDefaults.standard.set(0, forKey: "feather.selectedCert")
		recoveredFromDamage = true
		
		container.loadPersistentStores { _, _ in }
		guard _hasMissingStores else { return }
		
		// Last resort: work in memory for this launch rather than crash.
		print("[Storage] Store still unavailable, using memory for this launch")
		for store in container.persistentStoreCoordinator.persistentStores {
			try? container.persistentStoreCoordinator.remove(store)
		}
		let description = NSPersistentStoreDescription()
		description.type = NSInMemoryStoreType
		container.persistentStoreDescriptions = [description]
		container.loadPersistentStores { _, error in
			if let error { fatalError("Core Data unrecoverable: \(error)") }
		}
	}
	
	private var _hasMissingStores: Bool {
		container.persistentStoreCoordinator.persistentStores.count < container.persistentStoreDescriptions.count
	}
	
	/// Moves the store and its journal into a dated "Damaged" folder.
	private static func _moveAside(_ url: URL?) {
		guard let url, url.path != "/dev/null" else { return }
		let fileManager = FileManager.default
		let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
		let folder = url.deletingLastPathComponent().appendingPathComponent("Damaged \(stamp)", isDirectory: true)
		try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
		for suffix in ["", "-wal", "-shm"] {
			let file = URL(fileURLWithPath: url.path + suffix)
			guard fileManager.fileExists(atPath: file.path) else { continue }
			let destination = folder.appendingPathComponent(file.lastPathComponent)
			if (try? fileManager.moveItem(at: file, to: destination)) == nil {
				try? fileManager.removeItem(at: file)
			}
		}
	}
	
	var context: NSManagedObjectContext {
		container.viewContext
	}
	
	/// Runs `work` on the main thread, where `context` and its objects live,
	/// and waits for it. Imports and signings run in the background: creating
	/// objects from there, while the library list reads the same context,
	/// crashed or corrupted it from time to time.
	func onContext<Value>(_ work: () -> Value) -> Value {
		if Thread.isMainThread { return work() }
		return DispatchQueue.main.sync(execute: work)
	}
	
	func saveContext() {
        DispatchQueue.main.async {
            if self.context.hasChanges {
                try? self.context.save()
            }
        }
	}
	
	func clearContext<T: NSManagedObject>(request: NSFetchRequest<T>) {
		let deleteRequest = NSBatchDeleteRequest(fetchRequest: (request as? NSFetchRequest<NSFetchRequestResult>)!)
		do {
			_ = try context.execute(deleteRequest)
		} catch {
			print("clear: \(error.localizedDescription)")
		}
	}
    
    func countContent<T: NSManagedObject>(for type: T.Type) -> String {
        let request = T.fetchRequest()
        return "\((try? context.count(for: request)) ?? 0)"
    }
}
