//
//  SourceNewsCardView.swift
//  Feather
//

import SwiftUI
import AltSourceKit
import Nuke
import NukeUI

struct SourceNewsCardView: View {
    var new: ASRepository.News

    private var imageURLs: [URL] { new.allImageURLs }

    // One fixed-size image per card: a paging TabView nested in the
    // horizontal card list scrolled by itself when it appeared, and fought
    // the list for horizontal swipes. Every photo is in the news page.
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let url = imageURLs.first {
                image(url)
            } else {
                Color.gray.opacity(0.2)
            }

            LinearGradient(
                colors: [.black.opacity(0.8), .clear],
                startPoint: .bottom,
                endPoint: .top
            )
            .frame(height: 100)
            .allowsHitTesting(false)

            Text(new.title)
                .font(.headline)
                .foregroundColor(.white)
                .lineLimit(2)
                .padding()
                .allowsHitTesting(false)
        }
        .frame(width: 250, height: 150)
        .background(new.tintColor ?? Color.secondary)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if imageURLs.count > 1 {
                Label {
                    Text(verbatim: "\(imageURLs.count)")
                } icon: {
                    Image(systemName: "photo.on.rectangle")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(8)
                .allowsHitTesting(false)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.gray.opacity(0.2), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func image(_ url: URL) -> some View {
        LazyImage(request: .thumbnail(url, fitting: CGSize(width: 250, height: 150))) { state in
            if let image = state.image {
                image.resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 250, height: 150)
            } else {
                Color.gray.opacity(0.2)
            }
        }
        .frame(width: 250, height: 150)
    }
}

