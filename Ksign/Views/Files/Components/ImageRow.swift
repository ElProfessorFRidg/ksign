//
//  ImageRow.swift
//  Ksign
//
//  Created by Nagata Asami on 25/7/25.
//

import SwiftUI
import ImageIO

struct ImageRow: View {
    let file: FileItem
    
    @State private var loadedImage: UIImage?
    @State private var isLoading = true
    
    var body: some View {
        Group {
            if let image = loadedImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .clipped()
            } else if isLoading {
                ProgressView()
                    .scaleEffect(0.6)
            } else {
                Image(systemName: "photo")
                    .foregroundColor(.accentColor)
                    .font(.title2)
            }
        }
        .frame(width: 32, height: 32)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .onAppear {
            loadImage()
        }
    }
    
    /// The row shows 32 points: decoding a whole photo for it took tens of MB.
    private static func _thumbnail(of url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 128
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }
    
    private func loadImage() {
        guard file.isImageFile else {
            isLoading = false
            return
        }
        
        DispatchQueue.global(qos: .userInteractive).async {
            let image = Self._thumbnail(of: file.url) ?? UIImage.fromFile(file.url)
            
            DispatchQueue.main.async {
                self.loadedImage = image
                self.isLoading = false
            }
        }
    }
}
