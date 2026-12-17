import Foundation
import WebKit
import Testing
@testable import NetNewsWire

/// Exercise the bundled scripts in WebKit with page JavaScript disabled, just
/// as it is in the readers. No page fetches, real articles or CloudKit account.
@MainActor struct ReadingPositionWebViewTests {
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

	private func render(width: CGFloat, body: String, anchor: [String: Any]? = nil, fraction: Double? = nil) async throws -> WKWebView {
		let config = WebViewConfiguration.configuration(with: messages)
		config.defaultWebpagePreferences.allowsContentJavaScript = false
		config.userContentController.add(messages, name: "readingPosition")
		config.userContentController.add(messages, name: "windowDidScroll")
		config.userContentController.add(messages, name: "mediaSourceURLs")
		let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 480), configuration: config)
		var page: [String: Any] = ["id": UUID().uuidString, "revision": 1, "topInset": 52, "legacyOffset": 0]
		page["anchor"] = anchor
		page["fraction"] = fraction
		let data = try JSONSerialization.data(withJSONObject: page).base64EncodedString()
		webView.loadHTMLString("""
			<html><head><meta name="viewport" content="width=device-width, initial-scale=1"><style>body {font: 18px/1.6 Georgia; margin: 20px} h2 {height: 60px}</style></head>
			<body data-reading-position="\(data)"><div id="bodyContainer" class="articleBody">\(body)</div></body></html>
			""", baseURL: nil)
		for _ in 0..<500 where webView.isLoading {
			try await Task.sleep(for: .milliseconds(10))
		}
		let ready = try await webView.evaluateJavaScript("typeof window.nnlTakePosition === 'function'") as? Bool
		try #require(ready == true)
		return webView
	}

	private func capture(_ webView: WKWebView) async throws -> [String: Any] {
		let id = ObjectIdentifier(webView)
		_ = try await webView.evaluateJavaScript("""
			window.nnlBeginReading();
			const rect = document.getElementById('target').getBoundingClientRect();
			window.scrollTo(0, rect.top + window.scrollY - 52 + rect.height * 0.4);
			window.dispatchEvent(new Event('scroll'));
			""")
		for _ in 0..<100 where messages.samples[id] == nil {
			try await Task.sleep(for: .milliseconds(10))
		}
		let json = try #require(messages.samples[id]?.first)
		return try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
	}

	private let paragraph = "<p>Before the bend, the river narrows. On the far bank it flows past a stand of old trees.</p>"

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
			window.dispatchEvent(new Event('scrollend'));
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
}
