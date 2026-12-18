import Foundation
import Articles
import RSDatabase
import RSDatabaseObjC

/// A passage in the rendered article. The neighboring text disambiguates repeated headings.
public struct ReadingAnchor: Codable, Equatable, Sendable {
	public let index: Int
	public let quote: String?
	public let before: String?
	public let after: String?
	public let repeated: Bool?
	public let top: Bool

	public static let beginning = ReadingAnchor(index: 0, quote: nil, before: nil, after: nil, repeated: nil, top: true)

	var isValid: Bool {
		index >= 0 && (top || quote?.isEmpty == false) && (quote?.utf8.count ?? 0) <= 1024 &&
			(before?.utf8.count ?? 0) <= 512 && (after?.utf8.count ?? 0) <= 512
	}
}

/// Only the bookmark travels to iCloud. A nil fraction means to show the start of
/// the block and briefly mark it in the margin on the receiving device.
public struct ReadingPosition: Codable, Equatable, Sendable {
	let bookmark: ReadingBookmark
	public let fraction: Double?
	// A late flush from a previously open page must not undo a more recent
	// adjustment within this paragraph. This time stays on this device.
	var refinedAt: Int64?

	public var anchor: ReadingAnchor { bookmark.anchor }
}

struct ReadingBookmark: Codable, Equatable, Sendable {
	var version = 1
	let anchor: ReadingAnchor
	var savedAt: Int64?
	let updatedAt: Int64
	var changeID = UUID()

	static func milliseconds(_ date: Date) -> Int64 {
		Int64((date.timeIntervalSince1970 * 1000).rounded())
	}

	// Re-saving a deleted URL reuses its article ID. A bookmark for the previous save
	// must not follow it, even if the delete and re-save went up as one content update.
	func matches(_ savedDate: Date?) -> Bool {
		guard let savedAt, let savedDate else {
			return true
		}
		return abs(Double(savedAt) - Double(Self.milliseconds(savedDate))) <= 1
	}

	func isNewer(than other: Self) -> Bool {
		if let savedAt, let previous = other.savedAt, abs(Double(savedAt) - Double(previous)) > 1 {
			return savedAt > previous
		}
		return (updatedAt, changeID.uuidString) > (other.updatedAt, other.changeID.uuidString)
	}
}

@MainActor public extension Account {
	func readingPosition(for article: Article) -> ReadingPosition? {
		readingPositions.position(for: article)
	}

	func readingPositionRevision(for articleID: String) -> Int {
		readingPositions.revision(for: articleID)
	}

	func recordReadingPosition(_ anchor: ReadingAnchor, fraction: Double, in article: Article, revision: Int, at timestamp: Int64) {
		if readingPositions.record(anchor, fraction: fraction, in: article, revision: revision, at: timestamp) {
			(delegate as? CloudKitAccountDelegate)?.scheduleReadingPositionSync()
		}
	}

	func resetReadingPosition(in article: Article) {
		readingPositions.reset(in: article)
		(delegate as? CloudKitAccountDelegate)?.scheduleReadingPositionSync(immediately: true)
	}

	func flushReadingPositions() {
		(delegate as? CloudKitAccountDelegate)?.flushReadingPositions()
	}
}

/// A single small row per article, including the pending flag. A crash between
/// scrolling offline and sending must not leave a bookmark without its upload.
@MainActor final class ReadingPositionStore {
	private let database: FMDatabase
	private let didReceive: (String) -> Void
	private var revisions = [String: Int]()

	init(dataFolder: String, didReceive: @escaping (String) -> Void = { _ in }) {
		self.didReceive = didReceive
		database = FMDatabase.openAndSetUpDatabase(path: (dataFolder as NSString).appendingPathComponent("ReadingPositions.sqlite3"))
		database.runCreateStatements("CREATE TABLE IF NOT EXISTS positions (articleID TEXT PRIMARY KEY, position BLOB NOT NULL, pending INTEGER NOT NULL);")
	}

	func revision(for articleID: String) -> Int {
		revisions[articleID, default: 0]
	}

	func position(for article: Article) -> ReadingPosition? {
		if let stored = storedPosition(article.articleID) {
			return stored.bookmark.matches(article.datePublished) ? stored : nil
		}
		// Existing iPhone bookmarks have no edit time. Keep them local until the
		// reader moves, so an upgrade can never supersede a newer iCloud bookmark.
		let key = legacyKey(article.articleID)
		guard let legacy = UserDefaults.standard.dictionary(forKey: key),
			  let data = try? JSONSerialization.data(withJSONObject: legacy),
			  let anchor = try? JSONDecoder().decode(ReadingAnchor.self, from: data), anchor.isValid else {
			return nil
		}
		let bookmark = ReadingBookmark(anchor: anchor, savedAt: article.datePublished.map(ReadingBookmark.milliseconds), updatedAt: 0)
		let position = ReadingPosition(bookmark: bookmark, fraction: legacy["fraction"] as? Double ?? 0)
		write(position, for: article.articleID, pending: false)
		return position
	}

	/// Returns true only for a change to publish. Movement within a paragraph
	/// still refines this device's fraction without triggering an iCloud write.
	@discardableResult
	func record(_ anchor: ReadingAnchor, fraction: Double, in article: Article, revision: Int, at timestamp: Int64) -> Bool {
		let id = article.articleID
		guard revision == self.revision(for: id), anchor.isValid, (0...1).contains(fraction), timestamp > 0 else {
			return false
		}

		if let current = storedPosition(id), current.bookmark.matches(article.datePublished) {
			guard timestamp >= (current.refinedAt ?? current.bookmark.updatedAt) else {
				return false
			}
			if current.anchor == anchor, current.bookmark.updatedAt > 0 {
				if current.fraction != fraction {
					let refined = ReadingPosition(bookmark: current.bookmark, fraction: fraction, refinedAt: timestamp)
					if let data = try? JSONEncoder().encode(refined) {
						database.executeUpdate("UPDATE positions SET position = ? WHERE articleID = ?", withArgumentsIn: [data, id])
					}
				}
				return false
			}
		}
		let bookmark = ReadingBookmark(anchor: anchor, savedAt: article.datePublished.map(ReadingBookmark.milliseconds), updatedAt: timestamp)
		write(ReadingPosition(bookmark: bookmark, fraction: fraction), for: id, pending: true)
		return true
	}

	func reset(in article: Article) {
		let id = article.articleID
		revisions[id, default: 0] += 1
		let last = storedPosition(id)?.bookmark.updatedAt ?? 0
		let now = ReadingBookmark.milliseconds(Date())
		let bookmark = ReadingBookmark(anchor: .beginning, savedAt: article.datePublished.map(ReadingBookmark.milliseconds), updatedAt: max(now, last + 1))
		write(ReadingPosition(bookmark: bookmark, fraction: 0), for: id, pending: true)
	}

	func remove(_ id: String) {
		revisions[id, default: 0] += 1
		database.executeUpdate("DELETE FROM positions WHERE articleID = ?", withArgumentsIn: [id])
		UserDefaults.standard.removeObject(forKey: legacyKey(id))
	}

	func receive(_ bookmark: ReadingBookmark, for id: String) {
		if let local = storedPosition(id)?.bookmark {
			if local == bookmark {
				acknowledge(bookmark, for: id)
				return
			}
			guard bookmark.isNewer(than: local) else {
				return
			}
		}
		if write(ReadingPosition(bookmark: bookmark, fraction: nil), for: id, pending: false) {
			didReceive(id)
		}
	}

	func isCurrent(_ bookmark: ReadingBookmark, for id: String) -> Bool {
		storedPosition(id)?.bookmark == bookmark
	}

	/// Two devices can save the same URL before either sees the other. If the
	/// first upload adopts iCloud's copy, its save date now identifies this read.
	func adoptSavedDateForPendingPosition(in article: Article) {
		let id = article.articleID
		guard let date = article.datePublished, let position = storedPosition(id),
			  !position.bookmark.matches(date), hasPending(for: id) else {
			return
		}
		var bookmark = position.bookmark
		bookmark.savedAt = ReadingBookmark.milliseconds(date)
		write(ReadingPosition(bookmark: bookmark, fraction: position.fraction, refinedAt: position.refinedAt), for: id, pending: true)
	}

	func acknowledge(_ sent: ReadingBookmark, for id: String) {
		guard isCurrent(sent, for: id) else {
			return
		}
		database.executeUpdate("UPDATE positions SET pending = 0 WHERE articleID = ?", withArgumentsIn: [id])
	}

	func hasPending(for id: String? = nil) -> Bool {
		let sql = "SELECT 1 FROM positions WHERE pending = 1" + (id == nil ? "" : " AND articleID = ?") + " LIMIT 1"
		guard let rows = database.executeQuery(sql, withArgumentsIn: id.map { [$0] } ?? []) else {
			return false
		}
		defer { rows.close() }
		return rows.next()
	}

	func pending() -> [String: ReadingBookmark] {
		bookmarks(pending: true)
	}

	private func bookmarks(pending: Bool) -> [String: ReadingBookmark] {
		guard let rows = database.executeQuery("SELECT articleID, position FROM positions WHERE pending = ?", withArgumentsIn: [pending]) else {
			return [:]
		}
		defer { rows.close() }
		var bookmarks = [String: ReadingBookmark]()
		while rows.next() {
			if let id = rows.swiftString(forColumn: "articleID"), let data = rows.data(forColumn: "position"),
			   let position = try? JSONDecoder().decode(ReadingPosition.self, from: data) {
				if position.bookmark.updatedAt > 0 {
					bookmarks[id] = position.bookmark
				}
			}
		}
		return bookmarks
	}

	func queueForReset(articles: Set<Article>) {
		let synced = bookmarks(pending: false)
		guard !synced.isEmpty else {
			return
		}
		database.beginTransaction()
		for article in articles where synced[article.articleID]?.matches(article.datePublished) == true {
			database.executeUpdate("UPDATE positions SET pending = 1 WHERE articleID = ?", withArgumentsIn: [article.articleID])
		}
		database.commit()
	}

	private func storedPosition(_ id: String) -> ReadingPosition? {
		guard let rows = database.executeQuery("SELECT position FROM positions WHERE articleID = ?", withArgumentsIn: [id]) else {
			return nil
		}
		defer { rows.close() }
		guard rows.next(), let data = rows.data(forColumn: "position") else {
			return nil
		}
		return try? JSONDecoder().decode(ReadingPosition.self, from: data)
	}

	@discardableResult
	private func write(_ position: ReadingPosition, for id: String, pending: Bool) -> Bool {
		guard let data = try? JSONEncoder().encode(position),
			  database.executeUpdate("INSERT OR REPLACE INTO positions VALUES (?, ?, ?)", withArgumentsIn: [id, data, pending]) else {
			return false
		}
		if UserDefaults.standard.object(forKey: legacyKey(id)) != nil {
			UserDefaults.standard.removeObject(forKey: legacyKey(id))
		}
		return true
	}

	private func legacyKey(_ id: String) -> String {
		"articleReadingPosition." + id
	}
}
