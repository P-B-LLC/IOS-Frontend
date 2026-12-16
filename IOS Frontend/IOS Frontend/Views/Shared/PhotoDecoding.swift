//
//  PhotoDecoding.swift
//  IOS Frontend
//
//  Turning picked photo data into an image, away from the main thread.
//
//  Both places that read a photo out of the system picker had the same shape:
//  await the bytes, then `UIImage(data:)`. That call looks cheap because it
//  is -- it parses the header and leaves the pixels alone. The decode happens
//  the first time something draws the image, which is on the main thread,
//  during whatever animation is running at the time. For a photograph off a
//  modern phone camera that is twelve megapixels of work in the middle of a
//  sheet presentation.
//

import UIKit
import ImageIO

enum PhotoDecoding {
    /// A picked photo, with its pixels already decoded.
    ///
    /// `preparingForDisplay` is what forces the work to happen here instead
    /// of at the first draw. It answers nil for an image it cannot prepare,
    /// which is no reason to throw away one that decoded perfectly well, so
    /// the undecoded image is still returned in that case -- the pixels then
    /// land on the main thread as before, which is the old behaviour rather
    /// than a new failure.
    ///
    /// `@concurrent` is the part that moves it. Callers are main-actor
    /// isolated views, and an unstructured `Task {}` inside one inherits that
    /// isolation, so a plain `nonisolated` function would still have run on
    /// the main actor: `nonisolated` says the work does not need the main
    /// actor, not that it leaves it.
    @concurrent
    nonisolated static func decoded(_ data: Data) async -> UIImage? {
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }

    /// Decodes at the size being drawn rather than the size that was uploaded.
    ///
    /// `CGImageSourceCreateThumbnailAtIndex` never builds the full-size bitmap,
    /// so a four-megabyte photograph costs what a small one costs.
    ///
    /// `@concurrent` is what actually keeps this off the main thread, and it
    /// is doing more work than it looks like. This type is main-actor
    /// isolated, and an unstructured `Task {}` started inside it inherits
    /// that isolation -- so the body above ran on the main actor, and this
    /// function ran there with it. `nonisolated` never moved it: that says
    /// the work does not *need* the main actor, not that it leaves it. Every
    /// photo in the feed was therefore decoded on the main thread, which is
    /// the one thing the comment at the top of this file promises it is not.
    @concurrent
    nonisolated static func downsample(_ data: Data, maxPixel: CGFloat) async -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return nil
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 1),
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}
