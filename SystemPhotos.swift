import Foundation
import Photos
import CryptoKit

private extension PHAssetResource {
    var comparisonName: String? {
        #if compiler(>=6.4)
        if #available(macOS 27, *) { return filename?.lowercased() }
        #endif
        return originalFilename.lowercased()
    }
}

private final class ResourceHash: @unchecked Sendable {
    private let lock = NSLock()
    private var hash = SHA256()
    private var count = 0
    private var request: PHAssetResourceDataRequestID?
    private var cancelled = false

    private func cancel() {
        let id = lock.withLock { cancelled = true; return request }
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func read(_ resource: PHAssetResource) async -> String? {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let id = PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                    self.lock.withLock {
                        self.hash.update(data: data)
                        self.count += data.count
                    }
                } completionHandler: { error in
                    let result: String? = self.lock.withLock {
                        guard error == nil, self.count > 0 else { return nil }
                        return Data(self.hash.finalize()).base64EncodedString()
                    }
                    continuation.resume(returning: result)
                }
                if lock.withLock({ request = id; return cancelled }) { cancel() }
            }
        } onCancel: { self.cancel() }
    }
}

private final class Creation: @unchecked Sendable {
    var assetID: String?
    var albumID: String?
}

final class SystemPhotos: PhotoStore {
    private var token: PHPersistentChangeToken?
    private var albumID: String?
    private var ownInserts = Set<String>()

    func authorize() async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized else { throw SyncError.denied }
    }

    private func album() throws -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title == %@", albumTitle)
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options)
        guard albums.count <= 1, albums.firstObject?.canPerform(.addContent) != false else { throw SyncError.album }
        return albums.firstObject
    }

    private var options: PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = true
        return options
    }

    func index(progress: ProgressUpdate) async throws -> LibraryIndex {
        token = PHPhotoLibrary.shared().currentChangeToken
        albumID = try album()?.localIdentifier
        var index = LibraryIndex()
        index.albumExists = albumID != nil
        let assets = PHAsset.fetchAssets(with: options)
        for i in 0..<assets.count {
            try Task.checkCancellation()
            await progress("Comparing local Photos originals", i + 1, assets.count)
            let asset = assets.object(at: i)
            index.assets.insert(asset.localIdentifier)
            let live = asset.mediaSubtypes.contains(.photoLive)
            let types: [PHAssetResourceType] = live ? [.photo, .pairedVideo] : [asset.mediaType == .video ? .video : .photo]
            let resources = PHAssetResource.assetResources(for: asset)
            var hashes = [String]()
            for type in types {
                let matches = resources.filter { $0.type == type }
                if matches.count == 1, let hash = await ResourceHash().read(matches[0]) {
                    hashes.append(hash)
                    index.components.insert(hash)
                }
            }
            var incomplete = hashes.count != types.count
            if !incomplete {
                index.exact[hashes.joined(separator: ":")] = asset.localIdentifier
            }
            for resource in resources where resource.type == .alternatePhoto {
                if let hash = await ResourceHash().read(resource) { index.components.insert(hash) }
                else { incomplete = true }
            }
            if incomplete {
                index.unreadable += 1
                index.unavailable.formUnion(resources.compactMap(\.comparisonName))
                if let date = asset.creationDate { index.unavailableDates.insert(Int(date.timeIntervalSince1970)) }
            }
        }
        return index
    }

    func validate() throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw SyncError.denied }
        guard let start = token, try album()?.localIdentifier == albumID else { throw SyncError.changed }
        let library = PHPhotoLibrary.shared()
        let next = library.currentChangeToken
        do {
            for change in try library.fetchPersistentChanges(since: start) {
                let details = try change.changeDetails(for: .asset)
                guard details.insertedLocalIdentifiers.isSubset(of: ownInserts),
                      details.deletedLocalIdentifiers.isEmpty else { throw SyncError.changed }
            }
        } catch { throw SyncError.changed }
        token = next
    }

    func insert(_ candidate: Candidate, resources: [Staged]) async throws -> String {
        let destination = try album()
        guard destination?.localIdentifier == albumID else { throw SyncError.changed }
        let types: [PHAssetResourceType] = resources.count == 2 ? [.photo, .pairedVideo] :
            [resources[0].file.video ? .video : .photo]
        guard PHAssetCreationRequest.supportsAssetResourceTypes(types.map { NSNumber(value: $0.rawValue) })
        else { throw SyncError.rejected }
        let creation = Creation()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let add: PHAssetCollectionChangeRequest
                if let destination {
                    guard let request = PHAssetCollectionChangeRequest(for: destination) else { return }
                    add = request
                    creation.albumID = destination.localIdentifier
                } else {
                    add = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumTitle)
                    creation.albumID = add.placeholderForCreatedAssetCollection.localIdentifier
                }
                let request = PHAssetCreationRequest.forAsset()
                if let date = candidate.date { request.creationDate = date }
                for (type, part) in zip(types, resources) {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = part.file.name
                    options.shouldMoveFile = false
                    request.addResource(with: type, fileURL: part.url, options: options)
                }
                guard let placeholder = request.placeholderForCreatedAsset else { return }
                creation.assetID = placeholder.localIdentifier
                add.addAssets([placeholder] as NSArray)
            }
        } catch {
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized { throw SyncError.denied }
            throw SyncError.rejected
        }
        guard let id = creation.assetID, let target = creation.albumID,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject,
              let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [target], options: nil).firstObject,
              PHAsset.fetchAssets(in: collection, options: options).contains(asset),
              resources.count != 2 || asset.mediaSubtypes.contains(.photoLive)
        else { throw SyncError.unverified }
        albumID = target
        ownInserts.insert(id)
        return id
    }
}
