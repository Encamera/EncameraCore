//
//  RecordDatabase.swift
//  EncameraVideoRepairTests
//
//  An in-memory CloudKit database for repairs. As on the server, a save writes only
//  the fields the record carries, and an asset's bytes are kept.
//

import CloudKit
import EncameraCore

final class RecordDatabase: CloudKitDatabaseAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var saves: [CKRecord] = []
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("repair-database-\(UUID().uuidString)", isDirectory: true)

    /// Runs before each save, with the record about to be written. Throwing fails it.
    var willSave: ((CKRecord) async throws -> Void)?
    /// Runs before each fetch, with the record's name.
    var willFetch: ((String) async throws -> Void)?

    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: directory) }

    var savedRecordNames: [String] { lock.withLock { saves.map(\.recordID.recordName) } }
    var lastSavedKeys: [String] { lock.withLock { saves.last?.allKeys().sorted() ?? [] } }
    func forgetSaves() { lock.withLock { saves = [] } }

    func record(named name: String) -> CKRecord? {
        lock.withLock { records.values.first { $0.recordID.recordName == name } }
    }

    /// Writes a record as another device would, without counting as a save.
    func store(_ record: CKRecord) {
        lock.withLock {
            let stored = (records[record.recordID] ?? CKRecord(recordType: record.recordType, recordID: record.recordID))
                .copy() as! CKRecord
            for key in record.allKeys() {
                if let source = (record[key] as? CKAsset)?.fileURL {
                    let file = directory.appendingPathComponent(UUID().uuidString)
                    try! FileManager.default.copyItem(at: source, to: file)
                    stored[key] = CKAsset(fileURL: file)
                } else {
                    stored[key] = record[key]
                }
            }
            records[record.recordID] = stored
        }
    }

    func save(records batch: [CKRecord], savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
              perRecordProgress: @escaping (CKRecord.ID, Double) -> Void) async throws -> [CKRecord] {
        // Atomic, like a save into a custom zone: every record is checked first.
        for record in batch { try await willSave?(record) }
        for record in batch {
            store(record)
            lock.withLock { saves.append(record) }
        }
        return batch
    }

    func fetch(recordIDs: [CKRecord.ID], desiredKeys: [CKRecord.FieldKey]?, qualityOfService: QualityOfService,
               perRecordProgress: @escaping (CKRecord.ID, Double) -> Void) async throws -> [CKRecord.ID: CKRecord] {
        for id in recordIDs { try await willFetch?(id.recordName) }
        return lock.withLock {
            recordIDs.reduce(into: [:]) { result, id in
                result[id] = records[id].map { Self.projected($0, to: desiredKeys) }
            }
        }
    }

    func query(recordType: String, predicate: NSPredicate, zoneID: CKRecordZone.ID, desiredKeys: [CKRecord.FieldKey]?,
               qualityOfService: QualityOfService) async throws -> [CKRecord] {
        lock.withLock { records.values.filter { $0.recordType == recordType }.map { Self.projected($0, to: desiredKeys) } }
    }

    func fetchZoneChanges(zoneID: CKRecordZone.ID, since token: CKServerChangeToken?,
                          desiredKeys: [CKRecord.FieldKey]?) async throws -> ZoneChangesResult {
        let changed = lock.withLock {
            records.values.filter { $0.recordID.zoneID == zoneID }.map { Self.projected($0, to: desiredKeys) }
        }
        return ZoneChangesResult(changed: changed, deleted: [], token: token, moreComing: false)
    }

    func delete(recordIDs: [CKRecord.ID]) async throws -> [CKRecord.ID] {
        lock.withLock { recordIDs.forEach { records[$0] = nil } }
        return recordIDs
    }

    func saveSubscription(_ subscription: CKSubscription) async throws {}
    func cancelAll() {}

    private static func projected(_ record: CKRecord, to keys: [CKRecord.FieldKey]?) -> CKRecord {
        let copy = record.copy() as! CKRecord
        guard let keys else { return copy }
        for key in copy.allKeys() where !keys.contains(key) { copy[key] = nil }
        return copy
    }
}
