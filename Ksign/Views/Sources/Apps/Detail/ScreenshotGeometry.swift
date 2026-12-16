//
//  ScreenshotGeometry.swift
//  Ksign
//

import Foundation

/// Sizes of the screenshot cells, known before any image arrives so nothing
/// moves while they load. Pure, checked by scripts/StoreActionChecks.swift.
enum ScreenshotGeometry {
	/// Height of the screenshot row; every cell is this tall.
	static let height: CGFloat = 400
	/// Width / height of a current iPhone screenshot (1290 × 2796).
	static let phoneRatio: CGFloat = 1290.0 / 2796.0

	/// Width / height read from an App Store image URL, whose last component
	/// is the size: ".../392x696bb.jpg". Nil for any other URL.
	static func ratio(fromStoreURL url: URL) -> CGFloat? {
		guard url.host?.hasSuffix("mzstatic.com") == true else { return nil }
		let parts = url.lastPathComponent.split(separator: "x", maxSplits: 1)
		guard
			parts.count == 2,
			let width = Int(parts[0]),
			let height = Int(parts[1].prefix(while: \.isNumber)),
			width > 0, height > 0
		else { return nil }
		return CGFloat(width) / CGFloat(height)
	}

	/// Cell size for a ratio: full height, as wide as the ratio asks, never
	/// wider than `maxWidth` (a landscape screenshot is then centered in it).
	static func cellSize(ratio: CGFloat, maxWidth: CGFloat) -> CGSize {
		let ratio = ratio.isFinite && ratio > 0 ? ratio : phoneRatio
		return CGSize(width: min(maxWidth, (height * ratio).rounded()), height: height)
	}
}
