import Foundation
import CloudKit
import CloudKitSync
import RSCore

/// A small record in the Articles zone, independent of both article content
/// and read/starred writes. The same conditional save works over the web.
enum CloudKitReadingPosition {
	static let recordType = "ReadingPosition"
	static let prefix = "p|"

	static func decode(_ record: CKRecord) -> ReadingBookmark? {
		guard record.recordType == recordType, record.recordID.recordName.hasPrefix(prefix),
			  let payload = record["payload"] as? String, payload.utf8.count <= 8192,
			  let value = try? JSONDecoder().decode(ReadingBookmark.self, from: Data(payload.utf8)),
			  value.version == 1, value.anchor.isValid, value.updatedAt > 0, value.updatedAt < Int64.max else {
			return nil
		}
		return value
	}

	static func recordID(_ id: String, in zoneID: CKRecordZone.ID) -> CKRecord.ID {
		CKRecord.ID(recordName: prefix + id, zoneID: zoneID)
	}

	static func record(_ bookmark: ReadingBookmark, for id: String, in zoneID: CKRecordZone.ID, updating existing: CKRecord?) throws -> CKRecord {
		let record = existing ?? CKRecord(recordType: recordType, recordID: recordID(id, in: zoneID))
		let status = CKRecord.ID(recordName: CloudKitArticlesZone.statusRecordName(id), zoneID: zoneID)
		record["articleStatus"] = CKRecord.Reference(recordID: status, action: .deleteSelf)
		record["payload"] = String(decoding: try JSONEncoder().encode(bookmark), as: UTF8.self)
		return record
	}
}

extension CloudKitArticlesZone {
	/// Read before writing, including on a timer send that precedes a refresh.
	/// A conflict gets one fresh lookup. Any failures stay pending for the next sync.
	func sendReadingPositions(_ store: ReadingPositionStore, excluding firstUploads: Set<String>) async throws {
		let pending = store.pending().filter { !firstUploads.contains($0.key) }
		for ids in Array(pending.keys).chunked(into: 150) {
			var remaining = ids
			for _ in 0..<2 {
				let recordIDs = remaining.map { CloudKitReadingPosition.recordID($0, in: zoneID) }
				let results = try await records(for: recordIDs)
				let plan = try ReadingPositionPlan(ids: remaining, zoneID: zoneID, pending: pending, results: results, store: store)
				guard !plan.records.isEmpty else {
					break
				}
				let failures = try await saveIfNew(plan.records)
				remaining = plan.finish(failures: failures, store: store)
				if remaining.isEmpty {
					break
				}
			}
		}
	}

	@MainActor struct ReadingPositionPlan {
		var records = [CKRecord]()
		private var sent = [CKRecord.ID: (String, ReadingBookmark)]()

		init(ids: [String], zoneID: CKRecordZone.ID, pending: [String: ReadingBookmark], results: [CKRecord.ID: Result<CKRecord, Error>], store: ReadingPositionStore) throws {
			for id in ids {
				guard let bookmark = pending[id], store.isCurrent(bookmark, for: id) else {
					continue
				}
				let recordID = CloudKitReadingPosition.recordID(id, in: zoneID)
				let existing: CKRecord?
				switch results[recordID] {
				case .success(let record):
					// Leave a newer format alone if this build cannot read it.
					guard let remote = CloudKitReadingPosition.decode(record) else {
						continue
					}
					guard bookmark.isNewer(than: remote) else {
						store.receive(remote, for: id)
						continue
					}
					existing = record
				case .failure(let error as CKError) where error.code == .unknownItem:
					existing = nil
				default:
					continue
				}
				records.append(try CloudKitReadingPosition.record(bookmark, for: id, in: zoneID, updating: existing))
				sent[recordID] = (id, bookmark)
			}
		}

		func finish(failures: CloudKitUnsavedRecords, store: ReadingPositionStore) -> [String] {
			var retry = [String]()
			for (recordID, (id, bookmark)) in sent {
				switch failures[recordID]?.code {
				case nil, .referenceViolation:
					// The parent was deleted elsewhere. A bookmark never creates a status.
					store.acknowledge(bookmark, for: id)
				case .serverRecordChanged:
					retry.append(id)
				default:
					break
				}
			}
			return retry
		}
	}
}
