// only reverse geocoding of the asset's stored location; no location authorization, so no usage key
import class CoreLocation.CLGeocoder
import class CoreLocation.CLLocation
import Foundation
import ImageIO
import Photos

/// The PC viewer's extras: the info panel (file, place, camera), favorites and new albums.
enum Details {
    struct Failed: LocalizedError {
        let errorDescription: String?
    }

    /// The asset's row from `list` plus its file name and size, where it was taken and, for photos,
    /// the camera's EXIF. Nil when the asset is gone.
    static func info(_ id: String) async -> [String: Any]? {
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        var o = Library.item(a)
        let rs = PHAssetResource.assetResources(for: a)
        if let r = rs.first(where: { $0.type == .photo || $0.type == .video }) ?? rs.first {
            o["name"] = r.originalFilename
            o["uti"] = r.uniformTypeIdentifier
            if let n = (r.value(forKey: "fileSize") as? NSNumber)?.int64Value { o["size"] = n }
        }
        o["edited"] = rs.contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }
        if let loc = a.location {
            o["lat"] = loc.coordinate.latitude
            o["lon"] = loc.coordinate.longitude
            if let p = await place(loc) { o["place"] = p }
        }
        if a.mediaType == .image {
            for (k, v) in await camera(a) { o[k] = v }
        }
        return o
    }

    /// "City, Country"; nil offline or after 3 s.
    private static func place(_ loc: CLLocation) async -> String? {
        await withTaskGroup(of: String?.self) { g in
            g.addTask {
                guard let p = try? await CLGeocoder().reverseGeocodeLocation(loc).first else { return nil }
                let parts = [p.locality ?? p.name, p.country].compactMap { $0 }
                return parts.isEmpty ? nil : parts.joined(separator: ", ")
            }
            g.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return nil
            }
            let first = await g.next() ?? nil
            g.cancelAll()
            return first
        }
    }

    /// EXIF of the local original; nothing is downloaded from iCloud just for this.
    private static func camera(_ a: PHAsset) async -> [String: Any] {
        let data: Data? = await withCheckedContinuation { c in
            let o = PHImageRequestOptions()
            o.isNetworkAccessAllowed = false
            o.version = .original
            o.deliveryMode = .highQualityFormat
            PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { d, _, _, _ in c.resume(returning: d) }
        }
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return [:] }
        var out: [String: Any] = [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        if let v = tiff[kCGImagePropertyTIFFMake] as? String { out["make"] = v }
        if let v = tiff[kCGImagePropertyTIFFModel] as? String { out["model"] = v }
        if let v = exif[kCGImagePropertyExifLensModel] as? String { out["lens"] = v }
        if let v = exif[kCGImagePropertyExifFocalLength] as? NSNumber { out["focal"] = v.doubleValue }
        if let v = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber { out["focal35"] = v.doubleValue }
        if let v = exif[kCGImagePropertyExifFNumber] as? NSNumber { out["aperture"] = v.doubleValue }
        if let v = exif[kCGImagePropertyExifExposureTime] as? NSNumber { out["exposure"] = v.doubleValue }
        if let v = exif[kCGImagePropertyExifExposureBiasValue] as? NSNumber { out["ev"] = v.doubleValue }
        if let v = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first { out["iso"] = v.intValue }
        return out
    }

    static func favorite(_ id: String, _ on: Bool) async throws {
        guard PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject != nil else {
            throw Failed(errorDescription: "no such asset")
        }
        try await PHPhotoLibrary.shared().performChanges {
            guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return }
            PHAssetChangeRequest(for: a).isFavorite = on
        }
    }

    /// The new album's local identifier.
    static func createAlbum(_ title: String) async throws -> String {
        final class Box: @unchecked Sendable { var id: String? }
        let box = Box()
        try await PHPhotoLibrary.shared().performChanges {
            box.id = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                .placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let id = box.id else { throw Failed(errorDescription: "the album was not made") }
        return id
    }
}
