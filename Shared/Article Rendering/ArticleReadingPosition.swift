import Account
import Articles
import Foundation
import WebKit

/// One handler per rendered page. A late message from a reused web view has
/// to match both the page and the article's current deletion/reset revision.
@MainActor final class ArticleReadingPosition: NSObject, WKScriptMessageHandler {
	private struct Page: Encodable {
		let id: UUID
		let revision: Int
		let anchor: ReadingAnchor?
		let fraction: Double?
		let legacyOffset: CGFloat
		let topInset: CGFloat
	}

	private struct Sample: Decodable {
		let pageID: UUID
		let revision: Int
		let anchor: ReadingAnchor
		let fraction: Double
		let timestamp: Int64
	}

	private let id = UUID()
	private let account: Account
	private let article: Article
	private weak var webView: WKWebView?
	private var revision: Int
	private var pageIsReady = false
	private var needsSyncedPosition = false

	init?(article: Article?, webView: WKWebView, account: Account = AccountManager.shared.defaultAccount) {
		let controller = webView.configuration.userContentController
		controller.removeScriptMessageHandler(forName: "readingPosition")
		guard let article, article.contentHTML != nil || article.contentText != nil else {
			return nil
		}
		self.account = account
		self.article = article
		self.webView = webView
		self.revision = account.readingPositionRevision(for: article.articleID)
		super.init()
		controller.add(self, name: "readingPosition")
		NotificationCenter.default.addObserver(self, selector: #selector(didReceivePosition(_:)), name: .AccountDidReceiveReadingPosition, object: account)
	}

	/// Base64 keeps arbitrary text out of HTML syntax, including quotes and tags.
	func pageData(legacyOffset: CGFloat) -> String {
		let position = account.readingPosition(for: article)
		var inset = CGFloat.zero
#if os(macOS)
		if #available(macOS 26.0, *) {
			inset = webView?.obscuredContentInsets.top ?? 0
		}
#else
		// UIKit already offsets the layout viewport by the adjusted inset.
		if let webView {
			inset = max(0, webView.safeAreaInsets.top - webView.scrollView.adjustedContentInset.top)
		}
#endif
		let page = Page(id: id, revision: revision, anchor: position?.anchor, fraction: position?.fraction, legacyOffset: legacyOffset, topInset: inset)
		return (try? JSONEncoder().encode(page).base64EncodedString()) ?? ""
	}

	func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
		guard message.frameInfo.isMainFrame, message.webView === webView else {
			return
		}
		if let info = message.body as? [String: String], info["ready"] == id.uuidString {
			pageIsReady = true
			applySyncedPositionIfReady()
			return
		}
		save(message.body)
	}

	@objc private func didReceivePosition(_ note: Notification) {
		guard note.affectedArticleIDs.contains(article.articleID) else {
			return
		}
		needsSyncedPosition = true
		applySyncedPositionIfReady()
	}

	/// Sync can finish between rendering the HTML and WebKit indexing its blocks.
	/// Read the winner once the page is ready, even if multiple updates arrived.
	private func applySyncedPositionIfReady() {
		guard pageIsReady, needsSyncedPosition else {
			return
		}
		needsSyncedPosition = false
		guard revision == account.readingPositionRevision(for: article.articleID),
			  let position = account.readingPosition(for: article), position.fraction == nil,
			  let data = try? JSONEncoder().encode(position.anchor) else {
			return
		}
		webView?.evaluateJavaScript("window.nnlReceivePosition?.('\(id.uuidString)', \(revision), '\(data.base64EncodedString())')")
	}

	/// Most samples have already arrived by message. Pick up the last fraction
	/// of a second too, if WebKit is still available during a switch or dismissal.
	@objc func flush() {
		account.flushReadingPositions()
		webView?.evaluateJavaScript("window.nnlTakePosition?.()") { [self] value, _ in
			if let value {
				save(value)
				account.flushReadingPositions()
			}
		}
	}

	func backToTop() {
		guard revision == account.readingPositionRevision(for: article.articleID) else {
			return
		}
		account.resetReadingPosition(in: article)
		revision = account.readingPositionRevision(for: article.articleID)
		webView?.evaluateJavaScript("window.nnlBackToTop?.(\(revision))")
	}

	private func save(_ value: Any) {
		guard let json = value as? String,
			  let sample = try? JSONDecoder().decode(Sample.self, from: Data(json.utf8)), sample.pageID == id else {
			return
		}
		account.recordReadingPosition(sample.anchor, fraction: sample.fraction, in: article, revision: sample.revision, at: sample.timestamp)
	}
}
