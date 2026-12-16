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
        thumbnail(url, fitting: CGSize(width: size, height: size), contentMode: .aspectFill)
    }

    /// For images shown whole inside a box (screenshots): a 1290x2796 px
    /// screenshot is 14 MB decoded, 2.7 MB at the 400 pt it is displayed at.
    static func thumbnail(
        _ url: URL,
        fitting size: CGSize,
        contentMode: ImageProcessingOptions.ContentMode = .aspectFit
    ) -> ImageRequest {
        ImageRequest(
            url: url,
            userInfo: [.thumbnailKey: ImageRequest.ThumbnailOptions(
                size: size,
                unit: .points,
                contentMode: contentMode
            )]
        )
    }
}
