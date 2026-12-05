//
//  ReadingListTests.swift
//  AccountTests
//

import Foundation
import CloudKit
import Testing
import Articles
import RSParser
import SyncDatabase
@testable import Account

@MainActor struct URLCanonicalizerTests {

	private struct Vectors: Decodable {
		struct Vector: Decodable {
			let input: String
			let output: String?
		}
		let vectors: [Vector]
	}

	@Test func sharedVectors() throws {
		let url = try #require(Bundle.module.url(forResource: "url-canonicalization", withExtension: "json", subdirectory: "Resources"))
		let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url)).vectors
		#expect(!vectors.isEmpty)
		for vector in vectors {
			#expect(URLCanonicalizer.canonicalString(for: vector.input) == vector.output, "input: \(vector.input)")
		}
	}
}

@MainActor struct ReadingListTests {

	private let accountManager = TestAccountManager()

	@Test func savedArticleIsUnreadInTheReadingListWithItsSavedDate() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		// Shared earlier; the app is only now processing the share.
		let dateSaved = Date(timeIntervalSince1970: 1_790_000_000)
		let article = try await account.saveArticle(url: "https://Example.com/post?utm_source=x", title: "Post", content: nil, dateSaved: dateSaved)

		#expect(article.feedID == Account.readingListFeedURL)
		#expect(article.uniqueID == "https://example.com/post")
		#expect(article.rawExternalLink == "https://Example.com/post?utm_source=x")
		// The saved date goes to iCloud as datePublished. dateArrived doesn't sync: each device sets
		// it when the article reaches it, so a new device would show its own install time.
		#expect(article.datePublished == dateSaved)
		#expect(!article.status.read)
		#expect(article.contentHTML == nil)
		#expect(await account.pendingExtractionArticleIDs() == [article.articleID])
	}

	@Test func savingTheSamePageTwiceKeepsOneArticleAndItsContent() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let first = try await account.saveArticle(url: "https://example.com/post", title: "Post", content: ReadingListContent(contentHTML: "<p>Body</p>"))
		try await account.markArticles(articleIDs: [first.articleID], statusKey: .read, flag: true)

		let second = try await account.saveArticle(url: "https://example.com/post/#top", title: nil, content: nil)

		#expect(second.articleID == first.articleID)
		#expect(second.contentHTML == "<p>Body</p>")
		#expect(!second.status.read)
		let feed = try #require(account.readingListFeed)
		#expect(await account.fetchArticlesAsync(.feed(feed)).count == 1)
	}

	@Test func extractedContentReplacesPending() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let saved = try await account.saveArticle(url: "https://example.com/post", title: "Link title", content: nil)
		try await account.updateArticleContent(articleID: saved.articleID, content: ReadingListContent(title: "Real title", contentHTML: "<p>Body</p>", summary: "Body"))

		let article = try #require(await account.fetchArticlesAsync(.articleIDs([saved.articleID])).first)
		#expect(article.title == "Real title")
		#expect(article.contentHTML == "<p>Body</p>")
		#expect(await account.pendingExtractionArticleIDs().isEmpty)
	}

	@Test func failedExtractionsTitleKeepsTheBody() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		// A Shortcut saved the page with a body and no title; a Retry then found only a bot
		// check, whose title is all a failed extraction keeps.
		let saved = try await account.saveArticle(url: "https://example.com/post", title: nil, content: ReadingListContent(contentHTML: "<p>Body</p>"))
		try await account.updateArticleContent(articleID: saved.articleID, content: ReadingListContent(title: "Just a moment"))

		let article = try #require(await account.fetchArticlesAsync(.articleIDs([saved.articleID])).first)
		#expect(article.contentHTML == "<p>Body</p>")
		#expect(article.title == nil)
	}

	@Test func extractedContentKeepsAnImportedSaveDate() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		// Imported from Matter on another device: the date saved there arrives as datePublished.
		typealias Fields = CloudKitArticlesZone.CloudKitArticle.Fields
		let dateSaved = Date(timeIntervalSince1970: 1_780_000_000)
		let feed = account.ensureReadingListFeed()
		let record = CKRecord(recordType: CloudKitArticlesZone.CloudKitArticle.recordType)
		record[Fields.feedURL] = feed.feedID
		record[Fields.uniqueID] = "https://example.com/post"
		record[Fields.url] = "https://example.com/post"
		record[Fields.title] = "Post"
		record[Fields.datePublished] = dateSaved
		let item = try #require(makeParsedItem(record))
		let imported = try #require(await account.updateAsync(feedID: feed.feedID, parsedItems: [item]).new?.first)

		// Losing it would move the article to the end of the Queue on every device.
		try await account.updateArticleContent(articleID: imported.articleID, content: ReadingListContent(contentHTML: "<p>Body</p>"))

		let article = try #require(await account.fetchArticlesAsync(.articleIDs([imported.articleID])).first)
		#expect(article.contentHTML == "<p>Body</p>")
		#expect(article.datePublished == dateSaved)
	}

	@Test func backupHoldsEveryArticleWithItsTextDateAndList() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let queued = try await account.saveArticle(url: "https://example.com/queued", title: "Queued", content: ReadingListContent(contentHTML: "<p>Queued body</p>"))
		let archived = try await account.saveArticle(url: "https://example.com/archived", title: "Archived", content: nil)
		try await account.markArticles(articleIDs: [archived.articleID], statusKey: .read, flag: true)

		let data = try await account.readingListBackupData()
		let backup = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
		let articles = try #require(backup["articles"] as? [[String: Any]])
		#expect(articles.compactMap { $0["url"] as? String } == ["https://example.com/queued", "https://example.com/archived"])
		#expect(articles.map { $0["isArchived"] as? Bool } == [false, true])
		#expect(articles[0]["contentHTML"] as? String == "<p>Queued body</p>")
		#expect(articles[0]["dateSaved"] as? String == queued.datePublished?.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
		// Unchanged lists give identical bytes, so an unchanged day writes no new backup.
		#expect(try await account.readingListBackupData() == data)
	}

	@Test func archiveListsReadArticles() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let kept = try await account.saveArticle(url: "https://example.com/inbox", title: nil, content: nil)
		let archived = try await account.saveArticle(url: "https://example.com/archived", title: nil, content: nil)
		try await account.markArticles(articleIDs: [archived.articleID], statusKey: .read, flag: true)

		#expect(await account.fetchArticlesAsync(.read()).map(\.articleID) == [archived.articleID])
		#expect(await account.fetchArticlesAsync(.unread()).map(\.articleID) == [kept.articleID])
	}

	@Test func deleteRemovesTheArticle() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let saved = try await account.saveArticle(url: "https://example.com/post", title: nil, content: nil)
		let deletion = DeletedArticleIDs()
		let observer = NotificationCenter.default.addObserver(forName: .AccountDidDeleteArticles, object: account, queue: nil) { note in
			deletion.articleIDs = note.userInfo?[Account.UserInfoKey.articleIDs] as? Set<String>
		}
		defer {
			NotificationCenter.default.removeObserver(observer)
		}
		await account.deleteArticles(articleIDs: [saved.articleID])

		#expect(await account.fetchArticlesAsync(.articleIDs([saved.articleID])).isEmpty)
		// Timelines remove deleted articles when told; their merge would otherwise keep them.
		#expect(deletion.articleIDs == [saved.articleID])

		// A read status of the page arrives from iCloud without the page (another device archived it
		// before it saw the delete). Saving the page again still puts it in the Queue.
		await account.markAsReadAsync(articleIDs: [saved.articleID])
		let savedAgain = try await account.saveArticle(url: "https://example.com/post", title: nil, content: nil)
		#expect(!savedAgain.status.read)
	}

	@Test func invalidURLIsRejected() async {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		await #expect(throws: ReadingListError.self) {
			try await account.saveArticle(url: "ftp://example.com/file", title: nil, content: nil)
		}
	}

	@Test func importedArticleHasNoWebURLAndIsNotPendingExtraction() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let dateSaved = Date(timeIntervalSince1970: 1_795_000_000)
		let content = ReadingListContent(title: "My Note", contentHTML: "<p>Note body</p>", summary: "Note body", byline: "Brett")
		let article = try await account.importArticle(title: "My Note", content: content, dateSaved: dateSaved)

		#expect(article.feedID == Account.readingListFeedURL)
		#expect(article.uniqueID.hasPrefix(Account.importedArticleUniqueIDPrefix))
		#expect(article.rawLink == nil)
		#expect(article.rawExternalLink == nil)
		#expect(article.title == "My Note")
		#expect(article.contentHTML == "<p>Note body</p>")
		#expect(article.datePublished == dateSaved)
		#expect(!article.status.read)
		#expect(await account.pendingExtractionArticleIDs().isEmpty)
	}

	@Test func importingSameDocumentTwiceDeduplicatesAndMovesToQueue() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let content = ReadingListContent(title: "Note", contentHTML: "<p>Same body</p>")
		let first = try await account.importArticle(title: "Note", content: content)
		try await account.markArticles(articleIDs: [first.articleID], statusKey: .read, flag: true)

		let second = try await account.importArticle(title: "Note", content: content)
		#expect(second.articleID == first.articleID)
		#expect(!second.status.read)

		let edited = try await account.importArticle(title: "Note", content: ReadingListContent(title: "Note", contentHTML: "<p>Updated body</p>"))
		#expect(edited.articleID != first.articleID)

		let feed = try #require(account.readingListFeed)
		#expect(await account.fetchArticlesAsync(.feed(feed)).count == 2)
	}

	@Test func importedArticleRoundTripsThroughCloudKitRecordAndBackup() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let feed = account.ensureReadingListFeed()
		typealias Fields = CloudKitArticlesZone.CloudKitArticle.Fields
		let record = CKRecord(recordType: CloudKitArticlesZone.CloudKitArticle.recordType)
		record[Fields.feedURL] = feed.feedID
		record[Fields.uniqueID] = Account.importedArticleUniqueIDPrefix + "abc123"
		record[Fields.title] = "Imported Note"
		record[Fields.contentHTML] = "<p>Synced note</p>"

		let item = try #require(makeParsedItem(record))
		#expect(item.url == nil)
		#expect(item.uniqueID == Account.importedArticleUniqueIDPrefix + "abc123")
		let inserted = try #require(await account.updateAsync(feedID: feed.feedID, parsedItems: [item]).new?.first)
		#expect(inserted.rawLink == nil)
		#expect(inserted.contentHTML == "<p>Synced note</p>")

		let backupData = try await account.readingListBackupData()
		let backup = try #require(try JSONSerialization.jsonObject(with: backupData) as? [String: Any])
		let articles = try #require(backup["articles"] as? [[String: Any]])
		#expect(articles.count == 1)
		#expect(articles[0]["url"] as? String == Account.importedArticleUniqueIDPrefix + "abc123")
		#expect(articles[0]["contentHTML"] as? String == "<p>Synced note</p>")
	}

	@Test func importingEmptyDocumentThrows() async {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		await #expect(throws: ReadingListError.self) {
			try await account.importArticle(title: "Empty", content: ReadingListContent(contentHTML: "   "))
		}
	}

	@Test func readingListFeedIdentityIsImmutable() {
		// Changing readingListFeedURL alters every articleID across devices and iCloud.
		#expect(Account.readingListFeedURL == "netnewslist://reading-list")
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let feed = account.ensureReadingListFeed()
		#expect(feed.feedID == "netnewslist://reading-list")
		#expect(feed.externalID == "netnewslist://reading-list".md5String)
		#expect(Article.calculatedArticleID(feedID: Account.readingListFeedURL, uniqueID: "https://example.com/post") == "netnewslist://reading-list https://example.com/post".md5String)
	}

	@Test func pendingExtractionIgnoresLinklessImportedArticlesWithoutContent() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let webArticle = try await account.saveArticle(url: "https://example.com/pending", title: "Pending Web", content: nil)
		let feed = account.ensureReadingListFeed()
		let bodylessImport = ParsedItem(syncServiceID: nil,
										uniqueID: Account.importedArticleUniqueIDPrefix + "bodyless",
										feedURL: feed.feedID,
										url: nil,
										externalURL: nil,
										title: "Imported Without Body",
										language: nil,
										contentHTML: nil,
										contentText: nil,
										markdown: nil,
										summary: nil,
										imageURL: nil,
										bannerImageURL: nil,
										datePublished: Date(),
										dateModified: nil,
										authors: nil,
										tags: nil)
		let inserted = try #require(await account.updateAsync(feedID: feed.feedID, parsedItems: [bodylessImport]).new?.first)
		#expect(inserted.rawLink == nil)
		#expect(inserted.contentHTML == nil)

		#expect(await account.pendingExtractionArticleIDs() == [webArticle.articleID])
	}

	@Test func syncQueueInspectionUsesSeparateDatabaseConnectionAndLookupSurvivesDetachedFeed() async throws {
		let account = accountManager.createAccount(type: .cloudKit)
		defer {
			accountManager.deleteAccount(account)
		}

		let articleID = Article.calculatedArticleID(feedID: Account.readingListFeedURL, uniqueID: "https://example.com/orphan-read")
		await account.markAsReadAsync(articleIDs: [articleID])
		let saved = try await account.saveArticle(url: "https://example.com/orphan-read", title: "Saved", content: nil)
		#expect(!saved.status.read)

		let syncDatabasePath = (account.dataFolder as NSString).appendingPathComponent("Sync.sqlite3")
		let syncDB = SyncDatabase(databasePath: syncDatabasePath)
		let pending = try await syncDB.selectForProcessing(limit: 100)
		let articleStatuses = pending.filter { $0.articleID == saved.articleID }
		#expect(articleStatuses.contains { $0.key == .new && $0.flag })
		#expect(articleStatuses.contains { $0.key == .read && !$0.flag })

		// Detaching the feed from the tree must not hide existing stored rows from ID lookups.
		if let feed = account.readingListFeed {
			account.removeFeedFromTreeAtTopLevel(feed)
		}
		#expect(account.readingListFeed == nil)
		#expect(await account.fetchArticlesAsync(.articleIDs([saved.articleID])).map(\.articleID) == [saved.articleID])
	}
}

private final class DeletedArticleIDs: @unchecked Sendable {
	var articleIDs: Set<String>?
}
