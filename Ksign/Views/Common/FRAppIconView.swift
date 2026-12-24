//
//  FRAppIconView.swift
//  Feather
//
//  Created by samara on 18.04.2025.
//

import SwiftUI
import ImageIO

struct FRAppIconView: View {
	private var _app: AppInfoPresentable
	private var _size: CGFloat
	
	init(app: AppInfoPresentable, size: CGFloat = 87) {
		self._app = app
		self._size = size
	}
	
	var body: some View {
		if let uiImage = Self._icon(for: _app, size: _size) {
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
	
	private static func _icon(for app: AppInfoPresentable, size: CGFloat) -> UIImage? {
		guard let uuid = app.uuid, let name = app.icon, !name.isEmpty else { return nil }
		let pixels = Int((size * UIScreen.main.scale).rounded(.up))
		let key = "\(uuid)/\(name)@\(pixels)" as NSString
		if let icon = _icons.object(forKey: key) { return icon }
		guard
			let file = Storage.shared.getAppDirectory(for: app)?.appendingPathComponent(name),
			let icon = _thumbnail(file, pixels: pixels) ?? UIImage(contentsOfFile: file.path)
		else {
			return nil
		}
		_icons.setObject(icon, forKey: key)
		return icon
	}
	
	/// Decoded at the size it is shown at: a 1024 px icon takes 4 MB in memory,
	/// for a row that needs 0.1 MB.
	private static func _thumbnail(_ file: URL, pixels: Int) -> UIImage? {
		guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
		let options: [CFString: Any] = [
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			kCGImageSourceCreateThumbnailWithTransform: true,
			kCGImageSourceShouldCacheImmediately: true,
			kCGImageSourceThumbnailMaxPixelSize: pixels,
		]
		return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
	}
}
