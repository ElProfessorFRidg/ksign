//
//  FRAppIconView.swift
//  Feather
//
//  Created by samara on 18.04.2025.
//

import SwiftUI

struct FRAppIconView: View {
	private var _app: AppInfoPresentable
	private var _size: CGFloat
	
	init(app: AppInfoPresentable, size: CGFloat = 87) {
		self._app = app
		self._size = size
	}
	
	var body: some View {
		if let uiImage = Self._icon(for: _app) {
			Image(uiImage: uiImage)
				.appIconStyle(size: _size)
		} else {
			Image("App_Unknown")
				.appIconStyle(size: _size)
		}
	}
	
	/// An app in the library never changes (signing makes a new one). Without
	/// this, each refresh of each row listed the app's folder and decoded its
	/// icon again.
	private static let _icons: NSCache<NSString, UIImage> = {
		let cache = NSCache<NSString, UIImage>()
		cache.countLimit = 300
		return cache
	}()
	
	private static func _icon(for app: AppInfoPresentable) -> UIImage? {
		guard let uuid = app.uuid, let name = app.icon, !name.isEmpty else { return nil }
		let key = "\(uuid)/\(name)" as NSString
		if let icon = _icons.object(forKey: key) { return icon }
		guard
			let file = Storage.shared.getAppDirectory(for: app)?.appendingPathComponent(name),
			let icon = UIImage(contentsOfFile: file.path)
		else {
			return nil
		}
		_icons.setObject(icon, forKey: key)
		return icon
	}
}
