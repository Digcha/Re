import Combine
import Foundation

struct SampleImportSummary: Hashable {
    let inserted: Int
    let updated: Int
    let total: Int
    let newestSampleDate: Date?
    let transferBytes: Int?
    let format: ReLifeTransferFormat?
    let highestStoredRecordID: UInt32?
}

struct SampleStoreMetadata: Codable, Hashable {
    var schemaVersion: Int
    var totalSamples: Int
    var lastImportedAt: Date?
    var lastImportedRecordCount: Int
    var lastImportedByteCount: Int?
    var lastImportedFormat: ReLifeTransferFormat?
    var newestSampleTimestamp: UInt32?
    var highestStoredRecordID: UInt32?
    var lastConfirmedRecordID: UInt32?

    static let empty = SampleStoreMetadata(
        schemaVersion: 3,
        totalSamples: 0,
        lastImportedAt: nil,
        lastImportedRecordCount: 0,
        lastImportedByteCount: nil,
        lastImportedFormat: nil,
        newestSampleTimestamp: nil,
        highestStoredRecordID: nil,
        lastConfirmedRecordID: nil
    )
}

private struct PersistedSampleArchive: Codable {
    var schemaVersion: Int
    var metadata: SampleStoreMetadata
    var samples: [ReLifeSample]
}

final class SampleStore: ObservableObject {
    @Published private(set) var samples: [ReLifeSample] = []
    @Published private(set) var isLoading: Bool = true
    @Published private(set) var metadata: SampleStoreMetadata = .empty

    private let queue = DispatchQueue(label: "relife.sample.store", qos: .utility)
    private let storageURL: URL
    private var storage: [ReLifeSample] = []
    private var keyedIndex: [String: ReLifeSample] = [:]
    private var recordIndex: [UInt32: ReLifeSample] = [:]
    private var archiveMetadata: SampleStoreMetadata = .empty

    init(fileName: String = "relife_samples.json") {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        storageURL = folder.appendingPathComponent(fileName)
        loadFromDisk()
    }

    var highestStoredRecordID: UInt32 {
        queue.sync {
            archiveMetadata.highestStoredRecordID ?? 0
        }
    }

    var lastConfirmedRecordID: UInt32 {
        queue.sync {
            archiveMetadata.lastConfirmedRecordID ?? 0
        }
    }

    func prepareForSync() {
        DispatchQueue.main.async { [weak self] in
            self?.isLoading = true
        }
    }

    func finishLoading() {
        DispatchQueue.main.async { [weak self] in
            self?.isLoading = false
        }
    }

    func resetAll() {
        queue.async { [weak self] in
            guard let self else { return }

            storage.removeAll()
            keyedIndex.removeAll()
            recordIndex.removeAll()
            archiveMetadata = .empty

            if FileManager.default.fileExists(atPath: storageURL.path) {
                do {
                    try FileManager.default.removeItem(at: storageURL)
                    debug("SampleStore: deleted cache file")
                } catch {
                    debug("SampleStore: cache delete failed (\(error.localizedDescription))")
                }
            }

            publish(storage, metadata: archiveMetadata)
        }
    }

    func importSamples(_ incoming: [ReLifeSample],
                       transferBytes: Int? = nil,
                       completion: ((SampleImportSummary) -> Void)? = nil) {
        guard !incoming.isEmpty else {
            finishLoading()
            return
        }

        queue.async { [weak self] in
            guard let self else { return }

            var inserted = 0
            var updated = 0
            let sortedIncoming = incoming.sorted(by: sortPredicate)

            for sample in sortedIncoming {
                let key = storageKey(for: sample)
                if let existing = keyedIndex[key] {
                    let merged = existing.merged(with: sample)
                    if merged != existing {
                        keyedIndex[key] = merged
                        if let recordID = merged.recordID {
                            recordIndex[recordID] = merged
                        }
                        updated += 1
                    }
                } else {
                    keyedIndex[key] = sample
                    if let recordID = sample.recordID {
                        recordIndex[recordID] = sample
                    }
                    inserted += 1
                }
            }

            storage = keyedIndex.values.sorted(by: sortPredicate)
            archiveMetadata.schemaVersion = 3
            archiveMetadata.totalSamples = storage.count
            archiveMetadata.lastImportedAt = Date()
            archiveMetadata.lastImportedRecordCount = incoming.count
            archiveMetadata.lastImportedByteCount = transferBytes
            archiveMetadata.lastImportedFormat = sortedIncoming.last?.format
            archiveMetadata.newestSampleTimestamp = storage.last?.timestamp
            archiveMetadata.highestStoredRecordID = storage.compactMap(\.recordID).max()
            if let highestStored = archiveMetadata.highestStoredRecordID {
                let existingConfirmed = archiveMetadata.lastConfirmedRecordID ?? 0
                archiveMetadata.lastConfirmedRecordID = min(existingConfirmed, highestStored)
            }

            persistToDisk()
            let summary = SampleImportSummary(
                inserted: inserted,
                updated: updated,
                total: storage.count,
                newestSampleDate: storage.last?.date,
                transferBytes: transferBytes,
                format: sortedIncoming.last?.format,
                highestStoredRecordID: archiveMetadata.highestStoredRecordID
            )
            publish(storage, metadata: archiveMetadata)
            DispatchQueue.main.async {
                completion?(summary)
            }
        }
    }

    func markConfirmed(upTo recordID: UInt32) {
        queue.async { [weak self] in
            guard let self else { return }
            let highestStored = archiveMetadata.highestStoredRecordID ?? 0
            let newConfirmed = min(recordID, highestStored)
            let currentConfirmed = archiveMetadata.lastConfirmedRecordID ?? 0
            guard newConfirmed > currentConfirmed else { return }
            archiveMetadata.lastConfirmedRecordID = newConfirmed
            persistToDisk()
            publish(storage, metadata: archiveMetadata)
        }
    }

    func highestContiguousStoredRecordID(startingAfter startRecordID: UInt32, upTo upperBound: UInt32) -> UInt32 {
        queue.sync {
            guard upperBound > startRecordID else {
                return startRecordID
            }

            var nextExpected = startRecordID + 1
            while nextExpected <= upperBound {
                guard recordIndex[nextExpected] != nil else {
                    return nextExpected - 1
                }
                nextExpected += 1
            }

            return upperBound
        }
    }

    func reloadFromDisk() {
        loadFromDisk()
    }

    private func publish(_ items: [ReLifeSample], metadata: SampleStoreMetadata) {
        DispatchQueue.main.async { [weak self] in
            self?.samples = items
            self?.metadata = metadata
            self?.isLoading = false
        }
    }

    private func loadFromDisk() {
        queue.async { [weak self] in
            guard let self else { return }

            do {
                let data = try Data(contentsOf: storageURL)
                if let archive = try? JSONDecoder().decode(PersistedSampleArchive.self, from: data) {
                    storage = archive.samples.sorted(by: sortPredicate)
                    rebuildIndexes()
                    archiveMetadata = archive.metadata
                    archiveMetadata.schemaVersion = 3
                    archiveMetadata.totalSamples = storage.count
                    archiveMetadata.highestStoredRecordID = storage.compactMap(\.recordID).max()
                    archiveMetadata.newestSampleTimestamp = storage.last?.timestamp
                    if let highestStored = archiveMetadata.highestStoredRecordID {
                        archiveMetadata.lastConfirmedRecordID = min(archiveMetadata.lastConfirmedRecordID ?? 0, highestStored)
                    } else {
                        archiveMetadata.lastConfirmedRecordID = nil
                    }
                    publish(storage, metadata: archiveMetadata)
                    debug("SampleStore loaded \(storage.count) samples from archive")
                    return
                }

                let decoded = try JSONDecoder().decode([ReLifeSample].self, from: data)
                storage = decoded.sorted(by: sortPredicate)
                rebuildIndexes()
                archiveMetadata = SampleStoreMetadata(
                    schemaVersion: 3,
                    totalSamples: storage.count,
                    lastImportedAt: nil,
                    lastImportedRecordCount: storage.count,
                    lastImportedByteCount: nil,
                    lastImportedFormat: storage.last?.format,
                    newestSampleTimestamp: storage.last?.timestamp,
                    highestStoredRecordID: storage.compactMap(\.recordID).max(),
                    lastConfirmedRecordID: nil
                )
                persistToDisk()
                publish(storage, metadata: archiveMetadata)
                debug("SampleStore migrated legacy cache with \(storage.count) samples")
            } catch {
                storage = []
                keyedIndex = [:]
                recordIndex = [:]
                archiveMetadata = .empty
                publish([], metadata: archiveMetadata)
                debug("SampleStore load failed: \(error.localizedDescription)")
            }
        }
    }

    private func rebuildIndexes() {
        keyedIndex = Dictionary(uniqueKeysWithValues: storage.map { (storageKey(for: $0), $0) })
        recordIndex = Dictionary(uniqueKeysWithValues: storage.compactMap { sample in
            guard let recordID = sample.recordID else {
                return nil
            }
            return (recordID, sample)
        })
    }

    private func persistToDisk() {
        do {
            let archive = PersistedSampleArchive(
                schemaVersion: archiveMetadata.schemaVersion,
                metadata: archiveMetadata,
                samples: storage
            )
            let data = try JSONEncoder().encode(archive)
            try data.write(to: storageURL, options: .atomic)
            debug("SampleStore persisted \(storage.count) samples")
        } catch {
            debug("SampleStore persist failed: \(error.localizedDescription)")
        }
    }

    private func storageKey(for sample: ReLifeSample) -> String {
        if let recordID = sample.recordID {
            return "record:\(recordID)"
        }
        return "timestamp:\(sample.timestamp)"
    }

    private func sortPredicate(_ lhs: ReLifeSample, _ rhs: ReLifeSample) -> Bool {
        if lhs.timestamp == rhs.timestamp {
            return (lhs.recordID ?? 0) < (rhs.recordID ?? 0)
        }
        return lhs.timestamp < rhs.timestamp
    }
}
