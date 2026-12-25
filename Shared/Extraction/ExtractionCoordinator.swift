//
//  ExtractionCoordinator.swift
//  NetNewsList
//
//  Turns saved URLs into readable, offline copies: one fetch and one Readability
//  pass per article, one article at a time, only while the app is in the
//  foreground. Pending articles (no body yet) are picked up on launch, on
//  foreground and after every iCloud fetch, so an article saved elsewhere is
//  extracted by whichever device sees it first. See Technotes/NetNewsList/Plan.md,
//  D2 and D3.
//

import Foundation
import os
import Security
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import RSCore
import RSWeb
import Articles
import Account
import Extraction

extension Notification.Name {
	/// userInfo[Account.UserInfoKey.articleIDs] is the Set<String> of affected article IDs,
	/// the same shape as StatusesDidChange, so the timelines reload those cells the same way.
	static let ExtractionStateDidChange = Notification.Name("ExtractionStateDidChange")
}

extension Notification {

	/// The article IDs named by ExtractionStateDidChange, StatusesDidChange or AccountDidDownloadArticles.
	var affectedArticleIDs: Set<String> {
		var articleIDs = userInfo?[Account.UserInfoKey.articleIDs] as? Set<String> ?? Set<String>()
		for key in [Account.UserInfoKey.newArticles, Account.UserInfoKey.updatedArticles] {
			if let articles = userInfo?[key] as? Set<Article> {
				articleIDs.formUnion(articles.map(\.articleID))
			}
		}
		return articleIDs
	}
}

@MainActor final class ExtractionCoordinator {

	static let shared = ExtractionCoordinator()

	enum State: Equatable {
		case pending
		case extracting
		case failed(String)
	}

	fileprivate struct Job {
		let articleID: String
		let usesLivePage: Bool
		let isManual: Bool
	}

	private static let logger = Logger(subsystem: Logger.nnwSubsystem, category: "Extraction")

	private let fetcher = PageFetcher()
	private let extractor = ReadabilityWebExtractor()
	/// Separate extractor for cleaning imported HTML so an import never collides with an
	/// in-flight web extraction job.
	private let importHTMLCleaner = ReadabilityWebExtractor()
	private var ledger = ExtractionLedger()
	private var ledgerFileURL: URL?
	private var jobs = [Job]()
	private var currentJob: Job?
	private var currentTask: Task<Void, Never>?
	private var isStarted = false
#if os(macOS)
	private var isSuspended = false
#else
	/// iOS also launches the app in the background (a refresh, a silent push, a Shortcut), where
	/// WebKit can’t be relied on and a job cut short would count as a failure. Extraction waits
	/// until the app first becomes active.
	private var isSuspended = true
#endif
	private var isDrainScheduled = false

	private var account: Account {
		AccountManager.shared.defaultAccount
	}

	/// Call once at launch, after the account is set up.
	func start() {
		guard !isStarted else {
			return
		}
		isStarted = true

		let fileURL = URL(fileURLWithPath: account.dataFolder).appendingPathComponent("ExtractionLedger.json")
		ledgerFileURL = fileURL
		ledger = ExtractionLedger.load(from: fileURL)
		extractor.webViewHost = { webView in
			Self.host(webView)
		}
		importHTMLCleaner.webViewHost = { webView in
			Self.host(webView)
		}
		Self.removeXSignInLeftovers()

		NotificationCenter.default.addObserver(self, selector: #selector(accountDidDownloadArticles(_:)), name: .AccountDidDownloadArticles, object: nil)
#if os(macOS)
		NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive(_:)), name: NSApplication.didBecomeActiveNotification, object: nil)
#else
		NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil)
#endif

		scheduleDrain()
	}

	// MARK: - API

	/// Saves a page to the reading list and starts extracting it. A `body` supplied by the
	/// caller (a Shortcut using Safari Reader, for instance) is stored instead, and the page isn’t fetched.
	/// `dateSaved` is when the person saved it, which for a share is earlier than now.
	@discardableResult
	func saveArticle(url urlString: String, title: String?, body: String? = nil, dateSaved: Date = Date()) async throws -> Article {
		var content: ReadingListContent?
		// An X page is read by the X extractor, which gets the whole thread, photos and
		// quoted posts; a body captured from it (Safari runs Readability) has only part.
		if URLCanonicalizer.xPage(for: urlString) == nil, let contentHTML = ExtractedContentFormatter.storedHTML(forSuppliedBody: body) {
			content = ReadingListContent(title: title, contentHTML: contentHTML)
		}
		let article = try await account.saveArticle(url: urlString, title: title, content: content, dateSaved: dateSaved)
		if article.contentHTML == nil {
			enqueue(Job(articleID: article.articleID, usesLivePage: false, isManual: false))
		}
		return article
	}

	/// Saves an already-converted local/shared document (note, Markdown, RTF, HTML, or PDF)
	/// as a reading-list article without a web source URL.
	@discardableResult
	func importDocument(_ document: ImportedDocument, dateSaved: Date = Date()) async throws -> Article {
		let content = ReadingListContent(title: document.title,
										 contentHTML: document.contentHTML,
										 summary: document.summary,
										 imageURL: nil,
										 byline: document.byline)
		return try await account.importArticle(title: document.title, content: content, dateSaved: dateSaved)
	}

	@discardableResult
	func importFile(at url: URL, title: String? = nil, dateSaved: Date = Date()) async throws -> Article {
		let document = try await DocumentImporter.importFile(at: url, title: title, htmlCleaner: makeHTMLCleaner())
		return try await importDocument(document, dateSaved: dateSaved)
	}

	@discardableResult
	func importData(_ data: Data, contentType: UTType?, fileName: String? = nil, title: String? = nil, dateSaved: Date = Date()) async throws -> Article {
		let document = try await DocumentImporter.importData(data, contentType: contentType, fileName: fileName, title: title, htmlCleaner: makeHTMLCleaner())
		return try await importDocument(document, dateSaved: dateSaved)
	}

	@discardableResult
	func importText(_ text: String, title: String? = nil, dateSaved: Date = Date()) async throws -> Article {
		let document = try await DocumentImporter.importText(text, title: title, htmlCleaner: makeHTMLCleaner())
		return try await importDocument(document, dateSaved: dateSaved)
	}

	@discardableResult
	func importHTML(_ html: String, title: String? = nil, dateSaved: Date = Date()) async throws -> Article {
		let document = try await DocumentImporter.importHTML(html, title: title, htmlCleaner: makeHTMLCleaner())
		return try await importDocument(document, dateSaved: dateSaved)
	}

	private func makeHTMLCleaner() -> DocumentImporter.HTMLCleaner {
		{ [weak self] html in
			guard let self else {
				throw ExtractionError.noReadableContent
			}
			return try await self.importHTMLCleaner.cleanImportedHTML(html)
		}
	}

	/// Extracts these articles again now, replacing their stored body when the page yields one.
	/// With `usesLivePage`, the page is loaded with its JavaScript on first.
	func retry(articleIDs: Set<String>, usesLivePage: Bool) {
		for articleID in articleIDs {
			ledger.remove(articleID)
			enqueue(Job(articleID: articleID, usesLivePage: usesLivePage, isManual: true))
		}
		saveLedger()
	}

	/// The extraction state to show for an article, or nil when it has a body and nothing is in progress.
	func state(for article: Article) -> State? {
		let articleID = article.articleID
		if currentJob?.articleID == articleID {
			return .extracting
		}
		if jobs.contains(where: { $0.articleID == articleID }) {
			return .pending
		}
		guard article.contentHTML == nil else {
			return nil
		}
		if let message = ledger.failureMessage(for: articleID) {
			return .failed(message)
		}
		return .pending
	}

	/// A short line for the timeline in place of the article summary, or nil.
	func statusText(for article: Article) -> String? {
		switch state(for: article) {
		case .pending:
			return NSLocalizedString("Waiting to save the page…", comment: "Timeline: extraction pending")
		case .extracting:
			return NSLocalizedString("Saving the page…", comment: "Timeline: extraction in progress")
		case .failed(let message):
			return String(format: NSLocalizedString("Couldn’t save the page: %@", comment: "Timeline: extraction failed"), message)
		case nil:
			return nil
		}
	}

	/// The body shown for an article whose page hasn’t been saved yet.
	func placeholderHTML(for article: Article) -> String {
		let message: String
		switch state(for: article) {
		case .failed(let error):
			message = String(format: NSLocalizedString("This page couldn’t be saved for offline reading: %@ Use Retry Saving Page to try again.", comment: "Article view: extraction failed"), error)
		default:
			message = NSLocalizedString("This page hasn’t been saved for offline reading yet. It will be saved the next time NetNewsList is open and online.", comment: "Article view: extraction pending")
		}
		var html = "<p class=\"systemMessage\">\(message.escapingSpecialXMLCharacters)</p>"
		if let link = article.preferredLink {
			let label = NSLocalizedString("Open the original page", comment: "Article view: link to the live page")
			html += "\n<p><a href=\"\(link.escapingSpecialXMLCharacters)\">\(label.escapingSpecialXMLCharacters)</a></p>"
		}
		return html
	}
}

// MARK: - Notifications

private extension ExtractionCoordinator {

	@objc func accountDidDownloadArticles(_ note: Notification) {
		scheduleDrain()
	}

	@objc func appDidBecomeActive(_ note: Notification) {
		isSuspended = false
		scheduleDrain()
		runNextJobIfIdle()
	}

	/// WebKit stops running JavaScript in the background, so put the current job back and wait.
	@objc func appDidEnterBackground(_ note: Notification) {
		isSuspended = true
		guard let currentJob, let currentTask else {
			return
		}
		Self.logger.info("Extraction: pausing \(currentJob.articleID, privacy: .public) in the background")
		jobs.insert(currentJob, at: 0)
		currentTask.cancel()
		extractor.reset()
	}
}

// MARK: - Queue

private extension ExtractionCoordinator {

	func scheduleDrain() {
		guard isStarted, !isDrainScheduled else {
			return
		}
		isDrainScheduled = true
		Task { @MainActor in
			try? await Task.sleep(for: .seconds(1))
			self.isDrainScheduled = false
			await self.drainPending()
		}
	}

	/// Queues every pending article this device may try now.
	func drainPending() async {
		guard !isSuspended else {
			return
		}
		let pendingArticleIDs = await account.pendingExtractionArticleIDs()
		let ledgerBeforePruning = ledger
		ledger.prune(keeping: pendingArticleIDs)
		if ledger != ledgerBeforePruning {
			saveLedger()
		}
		let now = Date()
		for articleID in pendingArticleIDs.sorted() where ledger.allowsAutomaticAttempt(for: articleID, at: now) {
			enqueue(Job(articleID: articleID, usesLivePage: false, isManual: false))
		}
	}

	func enqueue(_ job: Job) {
		if let currentJob, currentJob.articleID == job.articleID, !job.isManual {
			return
		}
		if let index = jobs.firstIndex(where: { $0.articleID == job.articleID }) {
			if job.isManual {
				jobs[index] = job
			}
			return
		}
		jobs.append(job)
		postStateChange(job.articleID)
		runNextJobIfIdle()
	}

	func runNextJobIfIdle() {
		guard currentTask == nil, !isSuspended, !jobs.isEmpty else {
			return
		}
		let job = jobs.removeFirst()
		currentJob = job
		postStateChange(job.articleID)
		currentTask = Task { @MainActor in
			await self.perform(job)
			self.currentJob = nil
			self.currentTask = nil
			self.postStateChange(job.articleID)
			self.runNextJobIfIdle()
		}
	}

	func perform(_ job: Job) async {
		guard let article = await account.fetchArticlesAsync(.articleIDs([job.articleID])).first else {
			ledger.remove(job.articleID)
			saveLedger()
			return
		}
		guard job.isManual || article.contentHTML == nil else {
			return
		}
		guard article.hasWebURL else {
			return
		}
		guard let link = article.rawExternalLink ?? article.rawLink, let url = URL(string: link) else {
			recordFailure(job.articleID, error: ExtractionError.unsupportedURL)
			return
		}

		let userAgent = UserAgent.browserUserAgent
		let xPage = URLCanonicalizer.xPage(for: link)
		var page: ExtractedPage?
		do {
			if let xPage {
				// X's static page is a sign-in wall, so X pages are always read live, signed out,
				// as anyone on the web sees them. A post loads fastest at its canonical address,
				// which skips X's redirects from twitter.com and from an outdated screen name.
				var statusID: String?
				var xURL = url
				if case .post(let id) = xPage {
					statusID = id
					xURL = URL(string: "https://x.com/i/status/\(id)") ?? url
				}
				page = try await extractor.extractXPage(url: xURL, statusID: statusID)
			} else if job.usesLivePage {
				page = try await extractor.extractLivePage(url: url, userAgent: userAgent)
			} else {
				let fetchedPage = try await fetcher.fetch(url, userAgent: userAgent)
				page = try await extractStaticOrLive(fetchedPage, url: url, userAgent: userAgent)
			}
			// A post can be a few words or only a photo, so X pages don't need the usual minimum of text.
			let hasContent = xPage == nil ? page?.hasReadableContent == true : page?.contentHTML?.isEmpty == false
			guard let page, hasContent else {
				throw ExtractionError.noReadableContent
			}
			let title = ExtractedContentFormatter.extractedTitle(articleTitle: article.title,
																 pageTitle: page.title,
																 siteName: page.siteName,
																 prefersPageTitle: xPage != nil)
			let content = ReadingListContent(title: title == article.title ? nil : title,
											 contentHTML: ExtractedContentFormatter.storedHTML(for: page),
											 summary: page.excerpt,
											 imageURL: page.leadImageURL,
											 byline: page.byline)
			// Paused for the background meanwhile: a live page stopped then is half loaded, and the
			// job runs again when the app is back.
			guard !Task.isCancelled else {
				return
			}
			try await account.updateArticleContent(articleID: job.articleID, content: content)
			ledger.remove(job.articleID)
			saveLedger()
			Self.logger.info("Extraction: saved \(job.articleID, privacy: .public) (\(page.textLength) characters)")
		} catch {
			guard !Task.isCancelled else {
				return
			}
			// Offline says nothing about the page, so it stays pending without using up an attempt.
			if !job.isManual, Self.isOffline(error) {
				Self.logger.info("Extraction: offline; \(job.articleID, privacy: .public) stays pending")
				return
			}
			recordFailure(job.articleID, error: error)
			// Keep what little the page offered: its title, when the article has none. Not for
			// X, whose page title is only "Name on X" and would stick once the post saves.
			if article.title == nil, xPage == nil, let title = page?.title {
				try? await account.updateArticleContent(articleID: job.articleID, content: ReadingListContent(title: title))
			}
		}
	}

	/// The fetched page, or the page loaded live when the fetched one has almost no text (often a
	/// page its own scripts build). When the live page fails or reads no better, the fetched
	/// result stands, so the failure says there was no article text rather than why the live load failed.
	func extractStaticOrLive(_ fetchedPage: FetchedPage, url: URL, userAgent: String) async throws -> ExtractedPage? {
		var staticPage: ExtractedPage?
		do {
			staticPage = try await extractor.extract(html: fetchedPage.html, url: fetchedPage.url)
		} catch ExtractionError.noReadableContent {
			staticPage = nil
		}
		if let staticPage, staticPage.hasReadableContent {
			return staticPage
		}
		// Paused for the background, where the live page couldn’t load anyway.
		try Task.checkCancellation()
		Self.logger.info("Extraction: little text in the fetched page; loading it live")
		do {
			let livePage = try await extractor.extractLivePage(url: url, userAgent: userAgent)
			if livePage.textLength > staticPage?.textLength ?? 0 {
				return livePage
			}
		} catch {
			// Going offline in between says nothing about the page, so it isn’t a failure of it.
			if error is CancellationError || Self.isOffline(error) {
				throw error
			}
		}
		return staticPage
	}

	static func isOffline(_ error: any Error) -> Bool {
		guard let urlError = error as? URLError else {
			return false
		}
		return [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff].contains(urlError.code)
	}

	func recordFailure(_ articleID: String, error: any Error) {
		Self.logger.error("Extraction: failed \(articleID, privacy: .public): \(error.localizedDescription, privacy: .public)")
		ledger.recordFailure(for: articleID, message: error.localizedDescription, at: Date())
		saveLedger()
	}

	func saveLedger() {
		guard let ledgerFileURL else {
			return
		}
		do {
			try ledger.save(to: ledgerFileURL)
		} catch {
			Self.logger.error("Extraction: couldn’t save the ledger: \(error.localizedDescription, privacy: .public)")
		}
	}

	func postStateChange(_ articleID: String) {
		NotificationCenter.default.post(name: .ExtractionStateDidChange, object: self, userInfo: [Account.UserInfoKey.articleIDs: Set([articleID])])
	}

	/// The X sign-in is gone (2026-10-22). Removes what it left on this device: X's cookies,
	/// in a website data store of their own and copied to the keychain. Delete this once
	/// every device has launched with it.
	static func removeXSignInLeftovers() {
		let keychainItem: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
										   kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "NetNewsList") + ".XSessionCookies",
										   kSecAttrAccount as String: "cookies"]
		SecItemDelete(keychainItem as CFDictionary)
		guard let dataStoreIdentifier = UUID(uuidString: "9FD79583-BD06-4427-819C-A38EA208E264") else {
			return
		}
		Task { @MainActor in
			// Throws when the store doesn’t exist, which is the usual case after the first launch.
			try? await WKWebsiteDataStore.remove(forIdentifier: dataStoreIdentifier)
		}
	}

	/// WebKit may throttle a web view outside a window. On iOS, keep it in the
	/// key window, behind everything and invisible. On the Mac the window’s content
	/// view is a split view, which would treat another subview as a pane, so the web
	/// view stays windowless there.
	static func host(_ webView: WKWebView) {
#if os(iOS)
		let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
		guard let window = windows.first else {
			return
		}
		webView.alpha = 0
		webView.isUserInteractionEnabled = false
		window.insertSubview(webView, at: 0)
#endif
	}
}
