import Foundation
import CloudKit
import CloudKitSync
import SyncDatabase
import Testing
import Articles
@testable import Account

@MainActor struct ReadingPositionTests {
	private let manager = TestAccountManager()
	private let zone = CKRecordZone.ID(zoneName: "Articles", ownerName: CKCurrentUserDefaultName)
	private let saved = Date(timeIntervalSince1970: 1_790_000_000)

	private func save(in account: Account, date: Date? = nil) async throws -> Article {
		try await account.saveArticle(url: "https://example.com/reading-position", title: "Test",
									  content: ReadingListContent(contentHTML: "<p>One</p><p>Two</p>"), dateSaved: date ?? saved)
	}

	private func paragraph(_ index: Int) -> ReadingAnchor {
		ReadingAnchor(index: index, quote: "Paragraph \(index)", before: "Previous", after: "Next", repeated: false, top: false)
	}

	private func bookmark(_ index: Int, _ timestamp: Int64) -> ReadingBookmark {
		ReadingBookmark(anchor: paragraph(index), savedAt: ReadingBookmark.milliseconds(saved), updatedAt: timestamp)
	}

	@Test func localFractionSurvivesRestartAndServerEchoWithoutTouchingBackup() async throws {
		let account = manager.createAccount(type: .cloudKit)
		defer { manager.deleteAccount(account) }
		let article = try await save(in: account)
		let id = article.articleID
		let backup = try await account.readingListBackupData()
		let store = account.readingPositions
		#expect(store.record(paragraph(12), fraction: 0.3, in: article, revision: 0, at: 100))
		let pending = try #require(store.pending()[id])
		#expect(!store.record(paragraph(12), fraction: 0.7, in: article, revision: 0, at: 105))
		#expect(!store.record(paragraph(11), fraction: 0.9, in: article, revision: 0, at: 102))
		#expect(!store.record(paragraph(12), fraction: 0.4, in: article, revision: 0, at: 103))
		let reopened = ReadingPositionStore(dataFolder: account.dataFolder)
		#expect(reopened.pending()[id] == pending)
		reopened.receive(pending, for: id)
		#expect(store.pending().isEmpty)
		#expect(account.readingPosition(for: article)?.fraction == 0.7)
		#expect(try await account.readingListBackupData() == backup)
		try await account.markArticles(articleIDs: [id], statusKey: .read, flag: true)
		#expect(account.readingPosition(for: article)?.anchor == paragraph(12))
	}

	@Test func incomingBookmarkCanArriveBeforeArticleAndMoveBackward() async throws {
		let account = manager.createAccount(type: .cloudKit)
		defer { manager.deleteAccount(account) }
		let id = Article.calculatedArticleID(feedID: Account.readingListFeedURL, uniqueID: "https://example.com/reading-position")
		let receiver = CloudKitArticlesZoneDelegate(account: account, database: SyncDatabase(databasePath: ":memory:"), syncErrorHandler: nil)
		let record = try CloudKitReadingPosition.record(bookmark(12, 100), for: id, in: zone, updating: nil)
		try await receiver.cloudKitDidModify(changed: [record], deleted: [])
		let article = try await save(in: account)
		#expect(account.readingPosition(for: article)?.anchor == paragraph(12))
		#expect(account.readingPosition(for: article)?.fraction == nil)
		let store = account.readingPositions
		store.record(paragraph(30), fraction: 0.3, in: article, revision: 0, at: 300)
		store.receive(bookmark(14, 200), for: id)
		#expect(store.pending()[id]?.anchor == paragraph(30))
		store.receive(bookmark(8, 400), for: id)
		#expect(account.readingPosition(for: article)?.anchor == paragraph(8))
		#expect(store.pending().isEmpty)
		#expect(!article.status.read)
		#expect(!article.status.starred)
		try await receiver.cloudKitDidModify(changed: [], deleted: [(record.recordType, record.recordID)])
		#expect(account.readingPosition(for: article) == nil)
		#expect(await account.fetchArticlesAsync(.articleIDs([id])).count == 1)
	}

	@Test func resetAndDeletionInvalidateCapturesAndReSaveStartsFresh() async throws {
		let account = manager.createAccount(type: .cloudKit)
		defer { manager.deleteAccount(account) }
		let article = try await save(in: account)
		let id = article.articleID
		let store = account.readingPositions
		store.record(paragraph(4), fraction: 0.5, in: article, revision: 0, at: 100)
		let old = try #require(store.pending()[id])
		account.resetReadingPosition(in: article)
		let reset = try #require(store.pending()[id])
		#expect(reset.anchor.top)
		store.acknowledge(old, for: id)
		#expect(!store.record(paragraph(7), fraction: 0.5, in: article, revision: 0, at: reset.updatedAt + 1))
		#expect(store.pending()[id] == reset)
		let record = try CloudKitReadingPosition.record(reset, for: id, in: zone, updating: nil)
		#expect(CloudKitReadingPosition.decode(record) == reset)
		await account.deleteArticles(articleIDs: [id])
		#expect(store.pending().isEmpty)
		#expect(!store.record(paragraph(9), fraction: 0.5, in: article, revision: 1, at: reset.updatedAt + 2))
		let resaved = try await save(in: account, date: saved.addingTimeInterval(10))
		store.receive(old, for: id)
		#expect(account.readingPosition(for: resaved) == nil)
		#expect(store.record(paragraph(1), fraction: 0.5, in: resaved, revision: store.revision(for: id), at: 200))
		store.receive(reset, for: id)
		#expect(account.readingPosition(for: resaved)?.anchor == paragraph(1))
	}

	@Test func legacyBookmarkIsLocalUntilReadingContinues() async throws {
		let account = manager.createAccount(type: .cloudKit)
		defer { manager.deleteAccount(account) }
		let article = try await account.importArticle(title: UUID().uuidString, content: ReadingListContent(contentHTML: "<p>Imported</p>"))
		let key = "articleReadingPosition." + article.articleID
		UserDefaults.standard.set(["index": 4, "quote": "Imported", "top": false, "fraction": 0.6], forKey: key)
		defer { UserDefaults.standard.removeObject(forKey: key) }
		let legacy = try #require(account.readingPosition(for: article))
		#expect(legacy.fraction == 0.6)
		#expect(legacy.anchor.index == 4)
		#expect(UserDefaults.standard.object(forKey: key) == nil)
		account.readingPositions.queueForReset(articles: [article])
		#expect(account.readingPositions.pending().isEmpty)
		account.recordReadingPosition(legacy.anchor, fraction: 0.7, in: article, revision: 0, at: 200)
		#expect(account.readingPositions.pending()[article.articleID]?.updatedAt == 200)
	}

	@Test func duplicateFirstSaveAdoptsCloudDateAndResetOnlyQueuesExistingArticles() async throws {
		let account = manager.createAccount(type: .cloudKit)
		defer { manager.deleteAccount(account) }
		let article = try await save(in: account)
		let id = article.articleID
		let store = account.readingPositions
		store.record(paragraph(9), fraction: 0.5, in: article, revision: 0, at: 100)
		let copy = CKRecord(recordType: "Article", recordID: CKRecord.ID(recordName: "a|" + id, zoneID: zone))
		copy["webFeedURL"] = article.feedID
		copy["uniqueID"] = article.uniqueID
		copy["url"] = article.uniqueID
		let earlier = saved.addingTimeInterval(-600)
		copy["datePublished"] = earlier
		let receiver = CloudKitArticlesZoneDelegate(account: account, database: SyncDatabase(databasePath: ":memory:"), syncErrorHandler: nil)
		await receiver.mergeICloudCopies([copy])
		let merged = try #require(await account.fetchArticlesAsync(.articleIDs([id])).first)
		#expect(merged.datePublished == earlier)
		let pending = try #require(store.pending()[id])
		#expect(pending.savedAt == ReadingBookmark.milliseconds(earlier))
		#expect(store.position(for: merged)?.fraction == 0.5)
		store.acknowledge(pending, for: id)
		store.queueForReset(articles: [])
		#expect(!store.hasPending())
		store.queueForReset(articles: [merged])
		#expect(store.pending()[id] == pending)
	}

	@Test func conditionalWriteKeepsLaterEditsAndNeverSendsStatusOrContent() async throws {
		let account = manager.createAccount(type: .cloudKit)
		defer { manager.deleteAccount(account) }
		let article = try await save(in: account)
		let id = article.articleID
		let store = account.readingPositions
		store.record(paragraph(12), fraction: 0.6, in: article, revision: 0, at: 200)
		let recordID = CloudKitReadingPosition.recordID(id, in: zone)
		let cloud = CloudKitArticlesZone(webDatabase: CloudKitWebDatabase(serviceProvider: { nil }))
		#expect(cloud.webRecordType(forDeletedRecordName: recordID.recordName) == "ReadingPosition")
		func plan(_ result: Result<CKRecord, Error>) throws -> CloudKitArticlesZone.ReadingPositionPlan {
			try CloudKitArticlesZone.ReadingPositionPlan(ids: [id], zoneID: zone, pending: store.pending(), results: [recordID: result], store: store)
		}
		#expect(try plan(.failure(CKError(.networkFailure))).records.isEmpty)
		let create = try plan(.failure(CKError(.unknownItem)))
		let record = try #require(create.records.first)
		#expect(record.recordID.recordName == "p|" + id)
		#expect(Set(record.allKeys()) == ["articleStatus", "payload"])
		let parent = try #require(record["articleStatus"] as? CKRecord.Reference)
		#expect(parent.action == .deleteSelf)
		#expect(parent.recordID.recordName == "s|" + id)
		#expect(CloudKitReadingPosition.decode(record) == store.pending()[id])
		#expect(create.finish(failures: [recordID: CKError(.serverRecordChanged)], store: store) == [id])
		let earlier = try CloudKitReadingPosition.record(bookmark(20, 100), for: id, in: zone, updating: nil)
		let update = try plan(.success(earlier))
		#expect(update.records.first === earlier)
		store.record(paragraph(13), fraction: 0.1, in: article, revision: 0, at: 300)
		#expect(update.finish(failures: [:], store: store).isEmpty)
		#expect(store.pending()[id]?.anchor == paragraph(13))
		let newer = try CloudKitReadingPosition.record(bookmark(5, 400), for: id, in: zone, updating: nil)
		#expect(try plan(.success(newer)).records.isEmpty)
		#expect(store.pending().isEmpty)
		#expect(account.readingPosition(for: article)?.anchor == paragraph(5))
	}
}

extension ReadingPositionTests {
	@Test func webSyncCreatesThenConditionallyUpdatesAndResolvesOfflineMoves() async throws {
		let first = manager.createAccount(type: .cloudKit)
		let second = manager.createAccount(type: .cloudKit)
		defer {
			manager.deleteAccount(first)
			manager.deleteAccount(second)
		}
		let one = try await save(in: first)
		let two = try await save(in: second)
		let config = URLSessionConfiguration.ephemeral
		config.protocolClasses = [PositionServer.self]
		let session = URLSession(configuration: config)
		defer { session.invalidateAndCancel() }
		let service = CloudKitWebService(configuration: CloudKitWebConfiguration(containerIdentifier: "iCloud.test", environment: "development", apiToken: "test"), tokenStore: Tokens(), session: session)
		let cloud = CloudKitArticlesZone(webDatabase: CloudKitWebDatabase(serviceProvider: { service }))
		PositionServer.reset()
		first.readingPositions.record(paragraph(12), fraction: 0.3, in: one, revision: 0, at: 200)
		try await cloud.sendReadingPositions(first.readingPositions, excluding: [one.articleID])
		#expect(PositionServer.writes.isEmpty)
		try await cloud.sendReadingPositions(first.readingPositions, excluding: [])
		#expect(PositionServer.writes == ["create"])
		#expect(first.readingPositions.pending().isEmpty)
		second.readingPositions.record(paragraph(15), fraction: 0.6, in: two, revision: 0, at: 100)
		try await cloud.sendReadingPositions(second.readingPositions, excluding: [])
		#expect(second.readingPosition(for: two)?.anchor == paragraph(12))
		#expect(second.readingPosition(for: two)?.fraction == nil)
		second.resetReadingPosition(in: two)
		try await cloud.sendReadingPositions(second.readingPositions, excluding: [])
		#expect(PositionServer.writes == ["create", "update"])
		first.readingPositions.record(paragraph(22), fraction: 0.1, in: one, revision: 0, at: 300)
		try await cloud.sendReadingPositions(first.readingPositions, excluding: [])
		#expect(first.readingPosition(for: one)?.anchor.top == true)
		#expect(first.readingPositions.pending().isEmpty)
	}

	private struct Tokens: CloudKitWebAuthTokenStore {
		func loadWebAuthToken() -> String? { "test" }
		func saveWebAuthToken(_ token: String?) {}
		func loadPreviousWebAuthToken() -> String? { nil }
		func savePreviousWebAuthToken(_ token: String?) {}
	}

	/// In-memory CloudKit Web Services for one bookmark. Rejects any other
	/// record type, an unconditional update, or a missing delete reference.
	private final class PositionServer: URLProtocol {
		private static let lock = NSLock()
		nonisolated(unsafe) private static var record: [String: Any]?
		nonisolated(unsafe) private static var operations = [String]()
		static var writes: [String] { lock.withLock { operations } }

		static func reset() {
			lock.withLock {
				record = nil
				operations = []
			}
		}

		override static func canInit(with request: URLRequest) -> Bool { true }
		override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
		override func stopLoading() {}

		override func startLoading() {
			do {
				var data = request.httpBody ?? Data()
				if let stream = request.httpBodyStream {
					stream.open()
					defer { stream.close() }
					var buffer = [UInt8](repeating: 0, count: 4096)
					while stream.hasBytesAvailable {
						let count = stream.read(&buffer, maxLength: buffer.count)
						guard count > 0 else { break }
						data.append(contentsOf: buffer.prefix(count))
					}
				}
				let input = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
				let output = try Self.lock.withLock { try Self.answer(input) }
				let body = try JSONSerialization.data(withJSONObject: ["records": [output]])
				guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
					throw URLError(.badServerResponse)
				}
				client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
				client?.urlProtocol(self, didLoad: body)
				client?.urlProtocolDidFinishLoading(self)
			} catch {
				client?.urlProtocol(self, didFailWithError: error)
			}
		}

		private static func answer(_ input: [String: Any]) throws -> [String: Any] {
			if let ids = input["records"] as? [[String: String]], let name = ids.first?["recordName"], name.hasPrefix("p|") {
				return record ?? ["recordName": name, "serverErrorCode": "NOT_FOUND"]
			}
			guard let writes = input["operations"] as? [[String: Any]], writes.count == 1,
				  let operation = writes.first, let kind = operation["operationType"] as? String,
				  kind == (record == nil ? "create" : "update"),
				  var value = operation["record"] as? [String: Any],
				  value["recordType"] as? String == "ReadingPosition",
				  value["recordChangeTag"] as? String == record?["recordChangeTag"] as? String,
				  let fields = value["fields"] as? [String: [String: Any]], fields.count == 2,
				  let parent = fields["articleStatus"]?["value"] as? [String: Any], parent["action"] as? String == "DELETE_SELF" else {
				throw URLError(.badServerResponse)
			}
			operations.append(kind)
			value["recordChangeTag"] = "tag-\(operations.count)"
			record = value
			return value
		}
	}
}
