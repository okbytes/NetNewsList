import Foundation
import WebKit
import Testing
@testable import Account
@testable import NetNewsWire

/// Exercise the bundled scripts in WebKit with page JavaScript disabled, just
/// as it is in the readers. No page fetches, real articles or CloudKit account.
@Suite(.serialized) @MainActor struct ReadingPositionWebViewTests {
	private final class Messages: NSObject, WKScriptMessageHandler, WKURLSchemeHandler {
		func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
			urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
		}

		func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
		var samples = [ObjectIdentifier: [String]]()

		func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
			if let webView = message.webView, let sample = message.body as? String {
				samples[ObjectIdentifier(webView), default: []].append(sample)
			}
		}
	}

	private let messages = Messages()

	private func makeWebView(width: CGFloat) -> WKWebView {
		let config = WebViewConfiguration.configuration(with: messages)
		config.defaultWebpagePreferences.allowsContentJavaScript = false
		config.userContentController.addUserScript(WKUserScript(source: """
			window.addEventListener('scrollend', event => {
				if (event.isTrusted) window.settledY = window.scrollY;
			});
			""", injectionTime: .atDocumentStart, forMainFrameOnly: true))
		config.userContentController.add(messages, name: "readingPosition")
		config.userContentController.add(messages, name: "windowDidScroll")
		config.userContentController.add(messages, name: "mediaSourceURLs")
		return WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 480), configuration: config)
	}

	/// WebKit can report the requested Y, briefly return to zero, then settle
	/// at the requested Y when the native scroll view catches up.
	private func waitForScroll(_ webView: WKWebView, targetY: Int? = nil) async throws {
		let target = targetY.map { "Math.abs(document.getElementById('target').getBoundingClientRect().top - \($0)) < 1" } ?? "true"
		for _ in 0..<100 {
			let settled = try await webView.evaluateJavaScript("""
				window.scrollY > 0 && (!('onscrollend' in window) || window.settledY === window.scrollY) && \(target)
				""") as? Bool
			if settled == true {
				return
			}
			try await Task.sleep(for: .milliseconds(10))
		}
		Issue.record("The reader did not settle at the expected position")
	}

	private func render(width: CGFloat, body: String, anchor: [String: Any]? = nil, fraction: Double? = nil, css: String = "") async throws -> WKWebView {
		let webView = makeWebView(width: width)
		var page: [String: Any] = ["id": "test", "revision": 1, "topInset": 52, "legacyOffset": 0]
		page["anchor"] = anchor
		page["fraction"] = fraction
		let data = try JSONSerialization.data(withJSONObject: page).base64EncodedString()
		try await load(webView, body: body, pageData: data, css: css)
		return webView
	}

	private func load(_ webView: WKWebView, body: String, pageData: String, css: String = "") async throws {
		webView.loadHTMLString("""
			<html><head><meta name="viewport" content="width=device-width, initial-scale=1"><style>body {font: 18px/1.6 Georgia; margin: 20px} h2 {height: 60px} \(css)</style></head>
			<body data-reading-position="\(pageData)"><div id="bodyContainer" class="articleBody">\(body)</div></body></html>
			""", baseURL: nil)
		for _ in 0..<500 where webView.isLoading {
			try await Task.sleep(for: .milliseconds(10))
		}
		let ready = try await webView.evaluateJavaScript("typeof window.nnlTakePosition === 'function'") as? Bool
		try #require(ready == true)
	}

	private func capture(_ webView: WKWebView) async throws -> [String: Any] {
		let id = ObjectIdentifier(webView)
		_ = try await webView.evaluateJavaScript("""
			window.nnlBeginReading();
			const rect = document.getElementById('target').getBoundingClientRect();
			window.scrollTo(0, rect.top + window.scrollY - 52 + rect.height * 0.4);
			window.dispatchEvent(new Event('scroll'));
			window.dispatchEvent(new Event('scrollend'));
			""")
		for _ in 0..<100 where messages.samples[id] == nil {
			try await Task.sleep(for: .milliseconds(10))
		}
		try await waitForScroll(webView)
		let json = try #require(messages.samples[id]?.first)
		return try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
	}

	private let paragraph = "<p>Before the bend, the river narrows. On the far bank it flows past a stand of old trees.</p>"
	private var handoffBody: String {
		String(repeating: paragraph, count: 6) + "<p id='target'>The path to the river</p>" + String(repeating: paragraph, count: 12)
	}

	private var handoffAnchor: ReadingAnchor {
		let neighbor = String(paragraph.dropFirst(3).prefix(48))
		return ReadingAnchor(index: 6, quote: "The path to the river", before: neighbor, after: neighbor, repeated: false, top: false)
	}

	private func receiveScript(_ anchor: ReadingAnchor, id: String = "test", revision: Int = 1) throws -> String {
		let data = try JSONEncoder().encode(anchor).base64EncodedString()
		return "window.nnlReceivePosition('\(id)', \(revision), '\(data)');"
	}

	@Test func lateSyncOffersAChoiceAndOnlyMovesOnClick() async throws {
		let webView = try await render(width: 370, body: handoffBody, css: ArticleTheme.defaultTheme.css)
		let offered = try await webView.evaluateJavaScript("""
			const later = performance.now() + 4000;
			performance.now = () => later;
			\(try receiveScript(handoffAnchor))
			const resume = document.querySelector('button.nnl-resume');
			const bounds = resume?.getBoundingClientRect();
			window.scrollY === 0 && resume?.textContent === 'Resume from other device' &&
				getComputedStyle(resume).position === 'fixed' && bounds.height >= 44 &&
				bounds.left >= 0 && bounds.right <= window.innerWidth && bounds.bottom <= window.innerHeight
			""") as? Bool
		#expect(offered == true)
		let y = try await webView.evaluateJavaScript("""
			resume.dispatchEvent(new Event('pointerdown', {bubbles: true}));
			resume.click();
			document.getElementById('target').getBoundingClientRect().top
			""") as? Double
		#expect(abs((y ?? 0) - 64) < 1)
		#expect(try await webView.evaluateJavaScript("!resume.isConnected") as? Bool == true)
		#expect(messages.samples.isEmpty)
	}

	@Test func lateOfferDismissesOnScrollAndDoesNotReturn() async throws {
		let webView = try await render(width: 370, body: handoffBody)
		let dismissed = try await webView.evaluateJavaScript("""
			performance.now = () => 1000000;
			\(try receiveScript(handoffAnchor))
			const offer = document.querySelector('button.nnl-resume');
			window.dispatchEvent(new WheelEvent('wheel', {deltaY: 30}));
			\(try receiveScript(handoffAnchor))
			!offer.isConnected && !document.querySelector('button.nnl-resume') && window.scrollY === 0
			""") as? Bool
		#expect(dismissed == true)
		#expect(messages.samples.isEmpty)
	}

	@Test func missingPassagePreservesLocalOffsetAndExplicitResetReturnsToTop() async throws {
		let webView = try await render(width: 370, body: handoffBody,
									   anchor: ["index": 6, "quote": "The path to the river", "top": false], fraction: 0.6)
		let missing = ReadingAnchor(index: 4, quote: "Missing", before: "", after: "", repeated: false, top: false)
		let reset = try await webView.evaluateJavaScript("""
			const startingY = window.scrollY;
			\(try receiveScript(missing))
			const keptOffset = startingY > 0 && window.scrollY === startingY;
			\(try receiveScript(.beginning))
			keptOffset && window.scrollY === 0
			""") as? Bool
		#expect(reset == true)
		#expect(messages.samples.isEmpty)
	}

	@Test func inputAndStaleMessagesPreventAutomaticMovement() async throws {
		let webView = try await render(width: 370, body: handoffBody)
		let stillAtTop = try await webView.evaluateJavaScript("""
			\(try receiveScript(handoffAnchor, id: "old-page"))
			\(try receiveScript(handoffAnchor, revision: 0))
			window.dispatchEvent(new Event('touchstart'));
			\(try receiveScript(handoffAnchor))
			window.scrollY === 0 && !document.querySelector('button.nnl-resume')
			""") as? Bool
		#expect(stillAtTop == true)
		let reading = try await render(width: 370, body: handoffBody)
		_ = try await capture(reading)
		let unchanged = try await reading.evaluateJavaScript("""
			const before = window.scrollY;
			\(try receiveScript(.beginning))
			before > 0 && window.scrollY === before
			""") as? Bool
		#expect(unchanged == true)
	}

	@Test(arguments: [true, false], [true, false])
	func syncDuringOpenRestoresOnceWithoutPublishing(beforePageReady: Bool, hasLocalPosition: Bool) async throws {
		// Let the system clean up after the test host exits. The account keeps
		// SQLite connections open for its lifetime.
		let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
												 appropriateFor: FileManager.default.temporaryDirectory, create: true)
		let account = Account(dataFolder: folder.path, type: .cloudKit, accountID: UUID().uuidString)
		defer { account.deleteSettings() }
		let article = try await account.importArticle(title: "Handoff", content: ReadingListContent(contentHTML: handoffBody))
		let webView = makeWebView(width: 370)
		let handler = try #require(ArticleReadingPosition(article: article, webView: webView, account: account))
		if hasLocalPosition {
			let quote = String(paragraph.dropFirst(3).dropLast(4))
			let neighbor = String(quote.prefix(48))
			let old = ReadingAnchor(index: 2, quote: quote, before: neighbor, after: neighbor, repeated: true, top: false)
			account.recordReadingPosition(old, fraction: 0.5, in: article, revision: 0, at: 50)
		}
		let pageData = handler.pageData(legacyOffset: 0)
		let bookmark = ReadingBookmark(anchor: handoffAnchor, savedAt: article.datePublished.map(ReadingBookmark.milliseconds), updatedAt: 200)
		if beforePageReady {
			account.readingPositions.receive(bookmark, for: article.articleID)
		}
		try await load(webView, body: handoffBody, pageData: pageData)
		if !beforePageReady {
			if hasLocalPosition {
				try await waitForScroll(webView)
			}
			let initialY = try await webView.evaluateJavaScript("window.scrollY") as? Double
			account.readingPositions.receive(bookmark, for: "another-article")
			#expect(try await webView.evaluateJavaScript("window.scrollY") as? Double == initialY)
			account.readingPositions.receive(bookmark, for: article.articleID)
		}
		try await waitForScroll(webView, targetY: 12)
		account.readingPositions.receive(ReadingBookmark(anchor: .beginning, savedAt: bookmark.savedAt, updatedAt: 100), for: article.articleID)
		#expect(account.readingPosition(for: article)?.anchor == handoffAnchor)
		#expect(try await webView.evaluateJavaScript("window.scrollY > 0") as? Bool == true)
		#expect(account.readingPosition(for: article)?.fraction == nil)
		#expect(!account.readingPositions.hasPending())
	}

	@Test func bookmarkFollowsTheLastVisibleLineInBothDirections() async throws {
		let body = String(repeating: paragraph, count: 11) +
			"<p id='target'>Paragraph twelve</p><p hidden>Hidden</p><p>Paragraph thirteen</p>" + String(repeating: paragraph, count: 12)
		let webView = try await render(width: 370, body: body)
		let id = ObjectIdentifier(webView)
		for (delta, expected) in [(-2, "Paragraph twelve"), (2, "Paragraph thirteen"), (-2, "Paragraph twelve")] {
			let count = messages.samples[id]?.count ?? 0
			_ = try await webView.evaluateJavaScript("""
				window.nnlBeginReading();
				window.scrollTo(0, window.scrollY + document.getElementById('target').getBoundingClientRect().bottom - 52 + \(delta));
				window.dispatchEvent(new Event('scroll'));
				window.dispatchEvent(new Event('scrollend'));
				""")
			for _ in 0..<100 where (messages.samples[id]?.count ?? 0) == count {
				try await Task.sleep(for: .milliseconds(10))
			}
			let json = try #require(messages.samples[id]?.last)
			let sample = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
			#expect((sample["anchor"] as? [String: Any])?["quote"] as? String == expected)
		}
	}

	@Test func localPrecisionAndRemoteParagraphStartInsideLongQuote() async throws {
		let body = String(repeating: paragraph, count: 6) + "<blockquote>" + paragraph +
			"<p id='target'>A different paragraph about hiking through the valley. The path winds down to the water.</p>" +
			paragraph + "</blockquote>" + String(repeating: paragraph, count: 12)
		let phone = try await render(width: 370, body: body)
		let sample = try await capture(phone)
		let anchor = try #require(sample["anchor"] as? [String: Any])
		#expect(anchor["index"] as? Int == 7)
		let fraction = try #require(sample["fraction"] as? Double)
		#expect(abs(fraction - 0.4) < 0.02)
		let wide = try await render(width: 850, body: body, anchor: anchor)
		let y = try await wide.evaluateJavaScript("document.getElementById('target').getBoundingClientRect().top") as? Double
		#expect(abs((y ?? 0) - 64) < 1)
		let local = try await render(width: 370, body: body, anchor: anchor, fraction: fraction)
		let localY = try await local.evaluateJavaScript("window.scrollY") as? Double
		let originalY = try await phone.evaluateJavaScript("window.scrollY") as? Double
		#expect(abs((localY ?? -10) - (originalY ?? 0)) < 1)
		#expect(messages.samples[ObjectIdentifier(wide)] == nil)
		#expect(messages.samples[ObjectIdentifier(local)] == nil)
	}

	@Test func repeatedHeadingUsesContextAndMissingPassageStaysAtTop() async throws {
		let start = "<h2>Summary</h2>" + String(repeating: paragraph, count: 6) + "<p>Second part</p>"
		let end = "<p>Closing thoughts</p>" + String(repeating: paragraph, count: 12)
		let body = start + "<h2 id='target'>Summary</h2>" + end
		let wide = try await render(width: 850, body: body)
		let sample = try await capture(wide)
		let anchor = try #require(sample["anchor"] as? [String: Any])
		let phone = try await render(width: 370, body: "<p>New preface</p>" + body, anchor: anchor)
		let y = try await phone.evaluateJavaScript("document.getElementById('target').getBoundingClientRect().top") as? Double
		#expect(abs((y ?? 0) - 64) < 1)
		let removed = try await render(width: 370, body: start + end, anchor: anchor)
		let fallback = try await removed.evaluateJavaScript("window.scrollY") as? Double
		#expect(fallback == 0)
	}

	@Test func clickingRestoringAndResettingDoNotPublishScrollEdits() async throws {
		let body = String(repeating: paragraph, count: 12)
		let webView = try await render(width: 370, body: body, anchor: ["index": 4, "quote": String(paragraph.dropFirst(3).dropLast(4)), "top": false], fraction: 0.25)
		let restored = try await webView.evaluateJavaScript("window.scrollY > 0") as? Bool
		#expect(restored == true)
		let untouched = try await webView.evaluateJavaScript("""
			window.dispatchEvent(new Event('pointerdown'));
			window.scrollTo(0, 240);
			window.dispatchEvent(new Event('scroll'));
			window.nnlBackToTop(2);
			window.dispatchEvent(new Event('scroll'));
			window.nnlTakePosition() === null && window.scrollY === 0
			""") as? Bool
		#expect(untouched == true)
		#expect(messages.samples.isEmpty)
	}

	@Test func oldPhoneBookmarkInsideQuotationKeepsItsFraction() async throws {
		let body = String(repeating: paragraph, count: 6) +
			"<blockquote id='target'><p>First line</p><p>Second line</p></blockquote>" + String(repeating: paragraph, count: 12)
		let webView = try await render(width: 370, body: body, anchor: ["index": 6, "quote": "First lineSecond line", "top": false], fraction: 0.75)
		let y = try await webView.evaluateJavaScript("""
			const quote = document.getElementById('target').getBoundingClientRect();
			quote.top + quote.height * 0.75
			""") as? Double
		#expect(abs((y ?? 0) - 52) < 1)
		#expect(messages.samples.isEmpty)
	}

	@Test func textResizeKeepsCurrentPassageWithoutPublishing() async throws {
		let body = "<style>.bigger {font-size: 28px}</style>" + String(repeating: paragraph, count: 6) +
			"<p id='target'>The trail starts by the river and climbs to the top of the hill.</p>" + String(repeating: paragraph, count: 12)
		let webView = try await render(width: 370, body: body)
		let sample = try await capture(webView)
		let fraction = try #require(sample["fraction"] as? Double)
		_ = try await webView.evaluateJavaScript("""
			document.getElementById('bodyContainer').classList.add('bigger');
			""")
		let y = try await webView.evaluateJavaScript("""
			const resized = document.getElementById('target').getBoundingClientRect();
			resized.top + resized.height * \(fraction)
			""") as? Double
		#expect(abs((y ?? 0) - 52) < 1)
		let edited = try await webView.evaluateJavaScript("window.dispatchEvent(new Event('scroll')); window.nnlTakePosition() !== null") as? Bool
		#expect(edited == false)
		#expect(messages.samples[ObjectIdentifier(webView)]?.count == 1)
	}

	@Test func savedRecirculationBlocksAreRemovedOnRender() async throws {
		let body = """
		<article id="story">
			<section name="articleBody">
				<p id="real-copy">The real story ends here.</p>
				<figure><img id="real-img" src="https://cdn.example.com/story.jpg" alt="Story"></figure>
			</section>
			<section aria-labelledby="recirculation-title" data-testid="recirculation" id="bottom-sheet-sensor">
				<h2 id="recirculation-title">Related Content</h2>
				<div data-testid="recirc-item"><figure><img src="https://cdn.example.com/thumb.jpg" alt="Thumb"></figure></div>
			</section>
			<div data-testid="onsite-messaging-unit-dock" id="dock-container"><p>Shared with you by a Times subscriber</p></div>
			<div data-testid="ContentFooterBottom">
				<header>Read More</header>
				<div data-item="{}"><a data-component-type="recirc-river" data-recirc-id="item-hed-1" href="https://example.com/other"><p>Other Story</p></a></div>
			</div>
		</article>
		"""
		let webView = try await render(width: 370, body: body)
		let result = try await webView.evaluateJavaScript("""
			JSON.stringify({
				hasRealCopy: !!document.getElementById('real-copy'),
				imgCount: document.querySelectorAll('#bodyContainer img').length,
				hasRecirc: !!document.querySelector('[data-testid="recirculation"], [data-testid="onsite-messaging-unit-dock"], [data-testid="ContentFooterBottom"], [data-recirc-id]')
			})
			""") as? String
		let json = try #require(result.flatMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] })
		#expect(json["hasRealCopy"] as? Bool == true)
		#expect(json["imgCount"] as? Int == 1)
		#expect(json["hasRecirc"] as? Bool == false)
	}
}
