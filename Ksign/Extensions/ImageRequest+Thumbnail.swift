//
//  ImageRequest+Thumbnail.swift
//  Ksign
//

import Foundation
import Nuke

extension ImageRequest {
    /// Decodes the image straight to the size it is shown at. Source icons are
    /// often 512–1024 px (1–4 MB once decoded) for a 56 pt cell; the original
    /// bytes stay in the disk cache, only the small bitmap is kept in memory.
    static func thumbnail(_ url: URL, size: CGFloat) -> ImageRequest {
        ImageRequest(
            url: url,
            userInfo: [.thumbnailKey: ImageRequest.ThumbnailOptions(
                size: CGSize(width: size, height: size),
                unit: .points,
                contentMode: .aspectFill
            )]
        )
    }
}
