//
//  ScreenshotStrip.swift
//  Ksign
//

import SwiftUI
import Nuke
import NukeUI

/// Horizontal list of screenshots whose cells have their final size before
/// any image arrives: loading never moves a cell, the row, or the page.
///
/// The size comes from the App Store URL when it has one, else from the first
/// screenshot (remembered for the session). Until then the row stays empty at
/// its final height. A screenshot of another shape is centered in its cell.
@MainActor
struct ScreenshotStrip: View {
	let urls: [URL]
	var onSelect: (Int) -> Void

	@State private var _measured: CGFloat?
	private static var _ratios: [URL: CGFloat] = [:]

	private static var _maxWidth: CGFloat { UIScreen.main.bounds.width - 32 }

	private static func _request(_ url: URL) -> ImageRequest {
		.thumbnail(url, fitting: CGSize(width: _maxWidth, height: ScreenshotGeometry.height))
	}

	private var _ratio: CGFloat? {
		guard let first = urls.first else { return nil }
		return _measured ?? Self._ratios[first] ?? ScreenshotGeometry.ratio(fromStoreURL: first)
	}

	var body: some View {
		Group {
			if let ratio = _ratio {
				let size = ScreenshotGeometry.cellSize(ratio: ratio, maxWidth: Self._maxWidth)
				ScrollView(.horizontal, showsIndicators: false) {
					// Lazy: only the screenshots on screen are downloaded and decoded,
					// and each one at the size it is shown at.
					LazyHStack(spacing: 12) {
						ForEach(urls.indices, id: \.self) { index in
							_cell(urls[index], size: size)
								.contentShape(Rectangle())
								.onTapGesture { onSelect(index) }
						}
					}
					.padding(.horizontal)
					.compatScrollTargetLayout()
				}
				.compatScrollTargetBehavior()
			} else {
				Color.clear
			}
		}
		.frame(height: ScreenshotGeometry.height)
		.padding(.horizontal, -16)
		.transaction { $0.animation = nil }
		.task(id: urls.first) { await _measure() }
	}

	private func _cell(_ url: URL, size: CGSize) -> some View {
		LazyImage(request: Self._request(url)) { state in
			ZStack {
				if let image = state.image {
					image
						.resizable()
						.aspectRatio(contentMode: .fit)
						.clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
						.overlay {
							RoundedRectangle(cornerRadius: 16, style: .continuous)
								.strokeBorder(.gray.opacity(0.3), lineWidth: 1)
						}
				} else {
					RoundedRectangle(cornerRadius: 16, style: .continuous)
						.fill(Color(.quaternarySystemFill))
				}
			}
			.frame(width: size.width, height: size.height)
		}
		.frame(width: size.width, height: size.height)
	}

	/// Loads the first screenshot (into the cache its cell then reads) to learn the shape.
	private func _measure() async {
		guard _ratio == nil, let first = urls.first else { return }
		var ratio = ScreenshotGeometry.phoneRatio
		if
			let image = try? await ImagePipeline.shared.image(for: Self._request(first)),
			image.size.width > 0, image.size.height > 0
		{
			ratio = image.size.width / image.size.height
			Self._ratios[first] = ratio
		}
		guard !Task.isCancelled else { return }
		_measured = ratio
	}
}
