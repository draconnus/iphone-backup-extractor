import Foundation
import Photos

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
    private var stream = ComponentStream()
    func read(_ resource: PHAssetResource, against prefixes: Set<String>? = nil) async throws -> ComponentCheck? {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let wait = ReadWait<ComponentCheck?>(.resourceTimeout)
        let status = ImportStatus.current
        let diagnostics = Diagnostics.current
        diagnostics?.update { $0.resourceRequests += 1 }
        status?.startResource()
        return try await wait.wait {
            let id = PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                guard !data.isEmpty, wait.pulse() else { return }
                let excluded = self.lock.withLock { self.stream.receive(data, against: prefixes) }
                status?.advance(data.count)
                diagnostics?.update { $0.cumulativePhotosBytesDelivered += Int64(data.count) }
                if let excluded { wait.finish(.success(excluded), cancelProvider: true) }
            } completionHandler: { error in
                let result = self.lock.withLock { self.stream.finish(success: error == nil) }
                wait.finish(.success(result))
            }
            return {
                Task.detached { PHAssetResourceManager.default().cancelDataRequest(id) }
            }
        }
    }
}

private final class BatchObserver: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var assets: PHFetchResult<PHAsset>
    private var metadata = Set<String>()
    private var ambiguous = Set<String>()
    private var continuous = true

    init(_ assets: PHFetchResult<PHAsset>) {
        self.assets = assets
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }

    func photoLibraryDidChange(_ change: PHChange) {
        lock.withLock {
            guard continuous, let diff = change.changeDetails(for: assets) else { return }
            defer { assets = diff.fetchResultAfterChanges }
            guard diff.hasIncrementalChanges else {
                continuous = false
                metadata.removeAll()
                return
            }
            for after in diff.changedObjects {
                let id = after.localIdentifier
                let index = assets.index(of: after)
                guard index != NSNotFound, !metadata.contains(id), !ambiguous.contains(id),
                      let details = change.changeDetails(for: assets.object(at: index)),
                      !details.assetContentChanged, !details.objectWasDeleted,
                      let current = details.objectAfterChanges, current.localIdentifier == id,
                      current.mediaType == details.objectBeforeChanges.mediaType,
                      current.mediaSubtypes == details.objectBeforeChanges.mediaSubtypes else {
                    ambiguous.insert(id)
                    metadata.remove(id)
                    continue
                }
                metadata.insert(id)
            }
        }
    }

    func drain() -> Set<String> {
        lock.withLock {
            defer { metadata.removeAll(); ambiguous.removeAll() }
            return metadata
        }
    }
}

private final class Creation: @unchecked Sendable {
    var assetID: String?
    var albumID: String?
}

final class SystemPhotos: PhotoStore, HiddenStore {
    private var hiddenToken: PHPersistentChangeToken?

    func hiddenScope(_ cursor: Data) throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw SyncError.denied }
        do {
            guard let previous = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: cursor)
            else { throw HiddenError.scope }
            let start = PHPhotoLibrary.shared().currentChangeToken
            _ = try PHPhotoLibrary.shared().fetchPersistentChanges(since: previous)
            hiddenToken = start
        } catch { throw HiddenError.scope }
    }

    func hiddenState(_ target: HiddenTarget) async throws -> HiddenState {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw SyncError.denied }
        let found = PHAsset.fetchAssets(withLocalIdentifiers: [target.id], options: options)
        guard found.count == 1, let asset = found.firstObject, asset.localIdentifier == target.id
        else { return .unavailable(.missing) }
        guard Self.kind(Self.originalTypes(asset)) == target.evidence.kind else { return .unavailable(.changed) }
        if asset.isHidden { return .hidden }
        guard asset.canPerform(.properties) else { return .unavailable(.locked) }
        let current: AssetRead
        do { current = try await Self.readOriginals(asset) }
        catch SyncError.resourceTimeout { return .unavailable(.timeout) }
        guard current.complete else { return .unavailable(.resource) }
        return current.evidence == target.evidence ? .visible : .unavailable(.changed)
    }

    func hide(_ targets: [HiddenTarget]) async throws -> Int {
        let ids = targets.map(\.id)
        let selected = Set(ids)
        guard let hiddenToken, !ids.isEmpty, selected.count == ids.count, ids.count <= 32 else { throw HiddenError.changed }
        let found = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        let assets = (0..<found.count).map { found.object(at: $0) }
        guard Set(assets.map(\.localIdentifier)) == selected,
              assets.allSatisfy({ !$0.isHidden && $0.canPerform(.properties) }) else { throw HiddenError.changed }
        let (_, updates) = try delta(since: hiddenToken)
        guard updates.updated.isDisjoint(with: selected), updates.deleted.isDisjoint(with: selected),
              updates.inserted.isDisjoint(with: selected) else { throw HiddenError.changed }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw SyncError.denied }
        try Task.checkCancellation()
        do {
            try await Task {
                try await PHPhotoLibrary.shared().performChanges {
                    for asset in assets { PHAssetChangeRequest(for: asset).isHidden = true }
                }
            }.value
        } catch { throw HiddenError.write }
        let checked = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options)
        return (0..<checked.count).filter {
            let asset = checked.object(at: $0)
            return selected.contains(asset.localIdentifier) && asset.isHidden
        }.count
    }

    private var token: PHPersistentChangeToken?
    private var albumID: String?
    private var ownInserts = Set<String>()
    private var baseline = [String: OriginalEvidence]()
    private var checks = CandidateChecks()
    private var observer: BatchObserver?
    private var batch = BatchChanges()

    func beginQuick(cursor: Data) throws -> Bool {
        observer = nil
        baseline.removeAll()
        ownInserts.removeAll()
        do {
            token = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: cursor)
        } catch { throw SyncError.needsDeep }
        albumID = try album()?.localIdentifier
        try checkQuickScope()
        return albumID != nil
    }

    func checkQuickScope() throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw SyncError.denied }
        guard let token else { throw SyncError.needsDeep }
        // Validate the library-bound token without enumerating history or fetching assets.
        do { _ = try PHPhotoLibrary.shared().fetchPersistentChanges(since: token) }
        catch { throw SyncError.needsDeep }
        guard try album()?.localIdentifier == albumID else { throw SyncError.album }
    }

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

    private func changes(since data: Data) throws -> Set<String> {
        guard let start = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data)
        else { throw SyncError.changed }
        var changed = Set<String>()
        for change in try PHPhotoLibrary.shared().fetchPersistentChanges(since: start) {
            try Task.checkCancellation()
            let details = try change.changeDetails(for: .asset)
            changed.formUnion(details.insertedLocalIdentifiers)
            changed.formUnion(details.updatedLocalIdentifiers)
            changed.formUnion(details.deletedLocalIdentifiers)
        }
        return changed
    }

    private static func originalTypes(_ asset: PHAsset) -> [PHAssetResourceType] {
        if asset.mediaSubtypes.contains(.photoLive) { return [.photo, .pairedVideo] }
        return [asset.mediaType == .video ? .video : .photo]
    }

    private static func kind(_ types: [PHAssetResourceType]) -> String {
        types.count == 2 ? "Live Photo" : types.first == .video ? "Video" : "Photo"
    }

    private static func evidence(_ types: [PHAssetResourceType], _ hashes: [String],
                                 _ alternates: [String]) -> OriginalEvidence {
        OriginalEvidence(kind: kind(types), hashes: hashes, alternates: alternates.sorted())
    }

    func index(previous: ScanCache, progress: ProgressUpdate) async throws -> LibraryIndex {
        baseline.removeAll()
        observer = nil
        batch = BatchChanges()
        checks = CandidateChecks()
        ownInserts.removeAll()
        let start = PHPhotoLibrary.shared().currentChangeToken
        token = start
        let cursor = try NSKeyedArchiver.archivedData(withRootObject: start, requiringSecureCoding: true)
        albumID = try album()?.localIdentifier
        let assets = PHAsset.fetchAssets(with: options)
        var favourites = Set<String>()
        var index = try await PhotoScan.run(count: assets.count, previous: previous, cursor: cursor,
                                             changes: changes, asset: { i in
            let asset = assets.object(at: i)
            if asset.isFavorite { favourites.insert(asset.localIdentifier) }
            let kind = Self.kind(Self.originalTypes(asset))
            let version = asset.modificationDate.map {
                "\($0.timeIntervalSinceReferenceDate.bitPattern):\(asset.mediaSubtypes.rawValue):\(asset.pixelWidth):\(asset.pixelHeight)"
            }
            return ScanAsset(id: asset.localIdentifier, kind: kind, version: version) {
                try await Self.readOriginals(asset)
            }
        }, progress: progress)
        index.albumExists = albumID != nil
        index.favourites = favourites
        baseline = index.baseline
        return index
    }

    private func reread(_ id: String) async throws -> OriginalEvidence? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject,
              asset.localIdentifier == id else { return nil }
        let result = try await Self.readOriginals(asset)
        return result.complete ? result.evidence : nil
    }

    private static func readOriginals(_ asset: PHAsset) async throws -> AssetRead {
        let resources = PHAssetResource.assetResources(for: asset)
        let types = originalTypes(asset)
        var hashes = [String]()
        var alternates = [String]()
        var complete = true
        for type in types + [.alternatePhoto] {
            let matches = resources.filter { $0.type == type }
            guard type == .alternatePhoto || matches.count == 1 else { complete = false; continue }
            for resource in matches {
                try Task.checkCancellation()
                let result = try await ResourceHash().read(resource)
                try Task.checkCancellation()
                guard case .full(let hash) = result else { complete = false; continue }
                if type == .alternatePhoto { alternates.append(hash) }
                else { hashes.append(hash) }
            }
        }
        return AssetRead(evidence: evidence(types, hashes, alternates), complete: complete,
                         names: complete ? [] : resources.compactMap(\.comparisonName),
                         date: complete ? nil : asset.creationDate.map { Int($0.timeIntervalSince1970) })
    }

    private func delta(since start: PHPersistentChangeToken) throws -> (PHPersistentChangeToken, AssetChanges) {
        var delta = AssetChanges()
        var next = start
        do {
            for change in try PHPhotoLibrary.shared().fetchPersistentChanges(since: start) {
                try Task.checkCancellation()
                let details = try change.changeDetails(for: .asset)
                // Follow exactly the history consumed, not a token sampled before the fetch.
                next = change.changeToken
                delta.inserted.formUnion(details.insertedLocalIdentifiers)
                delta.recordUpdates(details.updatedLocalIdentifiers)
                delta.deleted.formUnion(details.deletedLocalIdentifiers)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw SyncError.history }
        Diagnostics.current?.history(delta)
        return (next, delta)
    }

    private func checkedDelta(_ cursor: PHPersistentChangeToken) throws -> (PHPersistentChangeToken, AssetChanges) {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw SyncError.denied }
        guard try album()?.localIdentifier == albumID else { throw SyncError.album }
        return try delta(since: cursor)
    }

    func validate() async throws {
        guard let start = token else { throw SyncError.history }
        token = try await AssetChanges.validatedCursor(from: start, own: ownInserts, baseline: baseline,
                                                      fetch: checkedDelta, reread: reread)
        observer = BatchObserver(PHAsset.fetchAssets(with: options))
    }

    private func batchDelta(_ cursor: PHPersistentChangeToken) throws -> (PHPersistentChangeToken, AssetChanges) {
        // Never use an observation newer than the persistent history fetch.
        let evidence = observer?.drain() ?? []
        let (next, changes) = try checkedDelta(cursor)
        let before = batch.metadataChecks
        let filtered = try batch.classify(changes, own: ownInserts, baseline: baseline, metadataOnly: evidence)
        if batch.metadataChecks > before { ImportStatus.current?.metadata(batch.metadataChecks) }
        return (next, filtered)
    }

    func validateCandidate(_ parts: [Staged]) async throws {
        guard let start = token else { throw SyncError.history }
        token = try await checks.validate(from: start, own: ownInserts, baseline: baseline,
                                          hashes: Set(parts.map(\.signature.hash)),
                                          staged: { try PrefixProbe.staged(parts) },
                                          fetch: batchDelta, read: compare)
    }

    func reconcile() throws -> String? {
        defer { observer = nil }
        guard let token else { throw SyncError.history }
        if !ownInserts.isEmpty {
            guard let destination = try album(), destination.localIdentifier == albumID else { throw SyncError.album }
            let members = PHAsset.fetchAssets(in: destination, options: options)
            var missing = ownInserts
            for i in 0..<members.count {
                try Task.checkCancellation()
                missing.remove(members.object(at: i).localIdentifier)
                if missing.isEmpty { break }
            }
            guard missing.isEmpty else { throw SyncError.unverified }
        }
        let (_, remaining) = try batchDelta(token)
        return try batch.report(final: remaining, own: ownInserts)
    }

    private func compare(_ id: String, against prefixes: Set<String>) async throws -> [ComponentCheck] {
        guard let expected = baseline[id],
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject,
              asset.localIdentifier == id else { throw SyncError.originalChanged }
        let types = Self.originalTypes(asset)
        let resources = PHAssetResource.assetResources(for: asset)
        guard Self.kind(types) == expected.kind else { throw SyncError.originalChanged }
        var results = [ComponentCheck]()
        for type in types + [.alternatePhoto] {
            let matches = resources.filter { $0.type == type }
            guard matches.count == (type == .alternatePhoto ? expected.alternates.count : 1) else {
                throw SyncError.originalChanged
            }
            for resource in matches {
                try Task.checkCancellation()
                guard let check = try await ResourceHash().read(resource, against: prefixes)
                else { throw SyncError.originalChanged }
                results.append(check)
            }
        }
        return results
    }

    private func editable(_ id: String) -> PHAsset? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject,
              asset.localIdentifier == id, !asset.isFavorite, asset.canPerform(.properties) else { return nil }
        return asset
    }

    func verifyFavourite(_ match: FavouriteMatch) async throws -> Bool {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw SyncError.denied }
        guard baseline[match.asset] == match.expected, let asset = editable(match.asset) else { return false }
        let result = try await Self.readOriginals(asset)
        return result.complete && result.evidence == match.expected
    }

    func markFavourites(_ matches: [FavouriteMatch]) async throws {
        guard let token else { throw SyncError.history }
        let assets = try matches.compactMap { match in
            try Task.checkCancellation()
            return editable(match.asset)
        }
        let (_, changes) = try checkedDelta(token)
        guard assets.count == matches.count, changes.inserted.isEmpty, changes.deleted.isEmpty,
              changes.updated.isEmpty else { throw SyncError.changed }
        try Task.checkCancellation()
        do {
            try await Task {
                try await PHPhotoLibrary.shared().performChanges {
                    for asset in assets { PHAssetChangeRequest(for: asset).isFavorite = true }
                }
            }.value
        } catch { throw SyncError.favouriteWrite }
        let checked = PHAsset.fetchAssets(withLocalIdentifiers: matches.map(\.asset), options: options)
        guard checked.count == matches.count, (0..<checked.count).allSatisfy({ checked.object(at: $0).isFavorite })
        else { throw SyncError.favouriteWrite }
    }

    func insert(_ candidate: Candidate, resources: [Staged]) async throws -> String {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw SyncError.denied }
        ImportStatus.current?.phase("Checking destination album", writing: true, diagnostic: .destination)
        let destination = try album()
        guard destination?.localIdentifier == albumID else { throw SyncError.album }
        let types: [PHAssetResourceType] = resources.count == 2 ? [.photo, .pairedVideo] :
            [resources[0].file.video ? .video : .photo]
        guard PHAssetCreationRequest.supportsAssetResourceTypes(types.map { NSNumber(value: $0.rawValue) })
        else { throw SyncError.rejected }
        let creation = Creation()
        ImportStatus.current?.phase("Waiting for Photos to commit", writing: true, diagnostic: .commit)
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
                if candidate.favourite == true { request.isFavorite = true }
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
            // Once submitted, an ambiguous transaction error must retain its intent.
            throw SyncError.unverified
        }
        ImportStatus.current?.phase("Verifying addition and album membership", writing: true, diagnostic: .membership)
        guard let id = creation.assetID, let target = creation.albumID,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject,
              let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [target], options: nil).firstObject,
              PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil).contains(collection),
              candidate.favourite != true || asset.isFavorite,
              resources.count != 2 || asset.mediaSubtypes.contains(.photoLive)
        else { throw SyncError.unverified }
        albumID = target
        ownInserts.insert(id)
        baseline[id] = Self.evidence(types, candidate.hashes, [])
        return id
    }
}
