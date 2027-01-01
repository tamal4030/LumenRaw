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

// A cancellation may arrive before Photos returns the request ID.
// Never call a Photos API while holding the state lock.
private final class PhotoRequest<ID: Sendable>: Sendable {
    private struct State {
        var id: ID?
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    func register(_ id: ID) -> Bool {
        state.withLock { s in
            s.id = id
            return s.cancelled
        }
    }
    func cancel() -> ID? {
        state.withLock { s in
            s.cancelled = true
            return s.id
        }
    }
}

/// The Photos objects stay on the library worker or inside one Photos change
/// block. Album paging and sharing use stable identifiers and original resources.
actor PhotoAlbum {
    private static let title = "LumenRaw"
    static func sweepTemporaryFiles() {
        let files = FileManager.default
        let exports = URL.applicationSupportDirectory.appending(path: "LumenRaw/Exports")
        for folder in [files.temporaryDirectory,exports] {
            guard let entries = try? files.contentsOfDirectory(at: folder,includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
            for file in entries {
                let name = file.deletingPathExtension().lastPathComponent
                let prefix = folder == exports ? "" : "LumenRaw-"
                guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                try? files.removeItem(at: file)
            }
        }
    }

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

    @discardableResult
    func importFile(_ url: URL, shot: Shot, identify: Bool = false) async throws -> AlbumItem? {
        let saved = identify ? OSAllocatedUnfairLock<AlbumItem?>(initialState: nil) : nil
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
                if let placeholder = create.placeholderForCreatedAsset {
                    if let saved {
                        let item = AlbumItem(id: placeholder.localIdentifier)
                        saved.withLock { $0 = item }
                    }
                    album.addAssets([placeholder] as NSArray)
                }
            }
        }
        return saved?.withLock { $0 }
    }

    func diagnosticAssetCount() -> Int? {
        guard Self.authorized else { return nil }
        guard let album = Self.collection() else { return 0 }
        return PHAsset.fetchAssets(in: album,options: nil).count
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
        let request = PhotoRequest<PHImageRequestID>()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled, let asset = Self.asset(item) else { return nil }
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            return await withCheckedContinuation { continuation in
                let finished = OSAllocatedUnfairLock(initialState: false)
                let id = PHImageManager.default().requestImage(for: asset,targetSize: CGSize(width: 210,height: 210),
                    contentMode: .aspectFill,options: options) { @Sendable image, info in
                    let cancelled = info?[PHImageCancelledKey] as? Bool == true
                    if !cancelled && info?[PHImageErrorKey] == nil && info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                    let first = finished.withLock { flag in
                        defer { flag = true }
                        return !flag
                    }
                    if first { continuation.resume(returning: cancelled ? nil : image) }
                }
                if request.register(id) { PHImageManager.default().cancelImageRequest(id) }
            }
        } onCancel: {
            if let id = request.cancel() { PHImageManager.default().cancelImageRequest(id) }
        }
    }

    func original(_ item: AlbumItem) async throws -> URL {
        let request = PhotoRequest<PHAssetResourceDataRequestID>()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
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
                try Data().write(to: url)
                let file = try FileHandle(forWritingTo: url)
                let failure = OSAllocatedUnfairLock<Error?>(initialState: nil)
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void,Error>) in
                    let id = PHAssetResourceManager.default().requestData(for: resource,options: options,
                        dataReceivedHandler: { @Sendable data in
                            failure.withLock { error in
                                guard error == nil else { return }
                                do { try file.write(contentsOf: data) } catch let problem { error = problem }
                            }
                        }, completionHandler: { @Sendable error in
                            do {
                                try file.close()
                                if let problem = failure.withLock({ $0 }) ?? error { throw problem }
                                done.resume()
                            } catch { done.resume(throwing: error) }
                        })
                    if request.register(id) { PHAssetResourceManager.default().cancelDataRequest(id) }
                }
                try Task.checkCancellation()
                return url
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        } onCancel: {
            if let id = request.cancel() { PHAssetResourceManager.default().cancelDataRequest(id) }
        }
    }

    func delete(_ item: AlbumItem) async throws {
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil)
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }
}
