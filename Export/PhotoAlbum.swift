import CoreLocation
import Foundation
import Photos
import os
import UIKit
import UniformTypeIdentifiers

extension Position {
    var location: CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                   altitude: altitude ?? 0, horizontalAccuracy: accuracy,
                   verticalAccuracy: altitude == nil ? -1 : 0, timestamp: date)
    }
}

struct AlbumItem: Identifiable, Hashable, Sendable {
    let id: String
}

/// The Photos objects stay on the library worker or inside one Photos change
/// block. Album paging and sharing use stable identifiers and original resources.
actor PhotoAlbum {
    private static let title = "LumenRaw"
    static var authorized: Bool {
        let permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return permission == .authorized || permission == .limited
    }

    private static func collection() -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title == %@", title)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options).firstObject
    }

    private static func asset(_ item: AlbumItem) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject
    }

    func importFile(_ url: URL, shot: Shot) async throws {
        guard Self.authorized else { throw CameraFailure("Allow Photos access to save to LumenRaw.") }
        let existing = Self.collection()?.localIdentifier
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            autoreleasepool {
                let album: PHAssetCollectionChangeRequest
                if let existing, let found = PHAssetCollection.fetchAssetCollections(
                    withLocalIdentifiers: [existing], options: nil).firstObject,
                   let request = PHAssetCollectionChangeRequest(for: found) {
                    album = request
                } else {
                    album = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: Self.title)
                }
                let create = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                create.addResource(with: .photo, fileURL: url, options: options)
                create.creationDate = shot.date
                create.location = shot.location?.location
                if let placeholder = create.placeholderForCreatedAsset { album.addAssets([placeholder] as NSArray) }
            }
        }
    }

    func recent() -> [AlbumItem] {
        guard Self.authorized, let album = Self.collection() else { return [] }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType = %d", PHAssetMediaType.image.rawValue)
        options.fetchLimit = 100
        let assets = PHAsset.fetchAssets(in: album, options: options)
        return (0..<assets.count).map { AlbumItem(id: assets.object(at: $0).localIdentifier) }
    }

    func thumbnail(_ item: AlbumItem) async -> UIImage? {
        guard let asset = Self.asset(item) else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            let finished = OSAllocatedUnfairLock(initialState: false)
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 210, height: 210),
                                                  contentMode: .aspectFill, options: options) { @Sendable image, info in
                let cancelled = info?[PHImageCancelledKey] as? Bool == true
                if !cancelled && info?[PHImageErrorKey] == nil && info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                let first = finished.withLock { flag in
                    defer { flag = true }
                    return !flag
                }
                if first { continuation.resume(returning: image) }
            }
        }
    }

    func original(_ item: AlbumItem) async throws -> URL {
        guard let asset = Self.asset(item),
              let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) else {
            throw CameraFailure("This original is no longer available in Photos.")
        }
        let suffix = ((resource.filename ?? "") as NSString).pathExtension
        let ext = suffix.isEmpty ? (resource.contentType.preferredFilenameExtension ?? "img") : suffix
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LumenRaw-\(UUID().uuidString)")
            .appendingPathExtension(ext)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return url
    }

    func delete(_ item: AlbumItem) async throws {
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil)
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }
}
