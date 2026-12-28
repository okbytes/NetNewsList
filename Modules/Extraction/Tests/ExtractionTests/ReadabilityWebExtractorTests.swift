//
//  ReadabilityWebExtractorTests.swift
//  ExtractionTests
//

import Foundation
import Testing
@testable import Extraction

@Suite(.serialized) @MainActor struct ReadabilityWebExtractorTests {

	private static var didStartWebKit = false

	/// Shared, as in the app: a new extractor starts new WebKit processes, over two seconds in the simulator.
	private static let extractor = ReadabilityWebExtractor()

	init() async {
		// On a CI simulator the first web views in the process can take longer than the extractor's
		// timeout to start, sometimes more than a minute. Warm-up extractions absorb that: up to
		// eight (about two and a half minutes), until one comes back.
		guard !Self.didStartWebKit, let url = URL(string: "https://example.com/") else {
			return
		}
		Self.didStartWebKit = true
		for _ in 0..<8 {
			if (try? await Self.extractor.extract(html: "<p>Warm-up</p>", url: url)) != nil {
				break
			}
		}
	}

	private func extract(_ fixture: String, url: String) async throws -> ExtractedPage {
		let fileURL = try #require(Bundle.module.url(forResource: fixture, withExtension: "html", subdirectory: "Fixtures"))
		let html = try String(contentsOf: fileURL, encoding: .utf8)
		let pageURL = try #require(URL(string: url))
		return try await Self.extractor.extract(html: html, url: pageURL)
	}

	@Test func newsArticle() async throws {
		let page = try await extract("news-article", url: "https://news.example.com/2026/09/water")
		let content = try #require(page.contentHTML)
		#expect(page.hasReadableContent)
		#expect(page.title?.contains("Towns Pool Money for Water Repairs") == true)
		#expect(page.byline?.contains("Dana Rivera") == true)
		#expect(page.siteName == "Example News")
		#expect(page.publishedTime == "2026-09-14T08:30:00Z")
		#expect(page.leadImageURL == "https://news.example.com/images/water-lead.jpg")
		#expect(content.contains("regional fund"))
		#expect(content.contains("https://news.example.com/topics/water"))
		#expect(!content.contains("Most read"))
		#expect(!content.contains("All rights reserved"))
	}

	@Test func lazyImagesKeepTheirRealSource() async throws {
		let page = try await extract("blog-lazy-images", url: "https://blog.example.org/wheel")
		let content = try #require(page.contentHTML)
		#expect(page.hasReadableContent)
		#expect(content.contains("https://cdn.example.org/wheel-1.jpg"))
	}

	@Test func codeBlocksSurvive() async throws {
		let page = try await extract("docs-code", url: "https://docs.example.com/cache")
		let content = try #require(page.contentHTML)
		#expect(content.contains("<pre>"))
		#expect(content.contains("maxSize = 2048"))
	}

	@Test func pageScriptsNeverRunAndActiveContentIsRemoved() async throws {
		let page = try await extract("xss", url: "https://example.com/post")
		let content = try #require(page.contentHTML)
		#expect(page.title == "Harmless Looking Post")
		for forbidden in ["onerror", "onload", "<script", "javascript:", "<iframe", "<form", "<input", "style=", "data-pwned"] {
			#expect(!content.contains(forbidden), "found \(forbidden)")
		}
		#expect(content.contains("https://example.com/safe"))
		#expect(content.contains("Styled paragraph"))
	}

	@Test func relativeURLsBecomeAbsolute() async throws {
		let page = try await extract("relative-base", url: "https://example.com/blog/part-one.html")
		let content = try #require(page.contentHTML)
		#expect(content.contains("https://example.com/blog/part-two.html"))
		#expect(content.contains("https://example.com/archive/"))
		#expect(content.contains("https://cdn.example.com/file.pdf"))
		#expect(content.contains("https://example.com/blog/images/diagram.png"))
	}

	@Test func scriptOnlyPageHasNoReadableContent() async throws {
		let page = try await extract("spa-shell", url: "https://app.example.com/")
		#expect(!page.hasReadableContent)
	}

	@Test func consentBannerDoesNotHideTheArticle() async throws {
		let page = try await extract("consent-wall", url: "https://trains.example.eu/night")
		let content = try #require(page.contentHTML)
		#expect(page.hasReadableContent)
		#expect(content.contains("Sleeper services"))
	}

	@Test func tinyPageIsNotReadable() async throws {
		let page = try await extract("short-post", url: "https://example.com/note")
		#expect(!page.hasReadableContent)
	}

	@Test func nonLatinTextIsPreserved() async throws {
		let page = try await extract("multilingual", url: "https://example.jp/kyoto")
		let content = try #require(page.contentHTML)
		#expect(page.hasReadableContent)
		#expect(content.contains("紅葉"))
		#expect(content.contains("🍁"))
		#expect(page.language == "ja")
	}

	@Test func tablesListsAndQuotesSurvive() async throws {
		let page = try await extract("tables-lists", url: "https://gear.example.com/tents")
		let content = try #require(page.contentHTML)
		#expect(content.contains("<table"))
		#expect(content.contains("<blockquote"))
		#expect(content.contains("Hollow 1"))
	}

	@Test func veryLongPage() async throws {
		let paragraph = "<p>" + String(repeating: "A sentence long enough to count as article text, repeated many times. ", count: 20) + "</p>\n"
		let html = "<html><head><title>Very Long</title></head><body><article><h1>Very Long</h1>" + String(repeating: paragraph, count: 1_500) + "</article></body></html>"
		let page = try await Self.extractor.extract(html: html, url: try #require(URL(string: "https://example.com/long")))
		let content = try #require(page.contentHTML)
		#expect(content.count > 1_000_000)
	}

	@Test func extractionsRunOneAfterAnother() async throws {
		let first = try await extract("news-article", url: "https://news.example.com/a")
		let second = try await extract("docs-code", url: "https://docs.example.com/b")
		#expect(first.hasReadableContent)
		#expect(second.contentHTML?.contains("maxSize") == true)
	}

	@Test func recirculationBlocksAreRemovedBeforeReadability() async throws {
		let html = """
		<!doctype html>
		<html>
		<head><title>Inspecting Restaurants</title></head>
		<body>
			<main>
				<article id="story">
					<h1>Inspecting Restaurants</h1>
					<section name="articleBody">
						<p>Inspectors visit hundreds of restaurants anonymously every year before deciding which ones earn recognition.</p>
						<p>Former employees describe long days on the road, strict expense rules, and carefully guarded identities across every region.</p>
						<figure><img src="https://cdn.example.com/article-photo.jpg" alt="Article photo"><figcaption>Real article caption.</figcaption></figure>
					</section>
					<section aria-labelledby="recirculation-title" data-testid="recirculation" id="bottom-sheet-sensor">
						<h2 id="recirculation-title">Related Content</h2>
						<section data-testid="recirc-package">
							<h3>More in Food</h3>
							<ul>
								<li><div data-testid="recirc-item"><figure><img src="https://cdn.example.com/pasta.jpg" alt="Midnight pasta"><figcaption>Photographer Credit</figcaption></figure></div></li>
							</ul>
						</section>
					</section>
					<div data-testid="onsite-messaging-unit-dock" id="dock-container"><p>Shared with you by a subscriber</p></div>
					<div data-testid="ContentFooterBottom">
						<header>Read More</header>
						<div data-item="{}"><a data-component-type="recirc-river" data-recirc-id="item-hed-1" href="https://example.com/other"><p>Unrelated Magazine Story</p></a><p>A summary for an unrelated story.</p></div>
					</div>
					<div data-item="{}"><a data-recirc-id="standalone-card" href="https://example.com/third"><p>Standalone Recirc Card</p></a><p>Extra card copy.</p></div>
				</article>
			</main>
		</body>
		</html>
		"""
		let page = try await Self.extractor.extract(html: html, url: try #require(URL(string: "https://news.example.com/story")))
		let content = try #require(page.contentHTML)
		#expect(page.hasReadableContent)
		#expect(content.contains("Inspectors visit hundreds of restaurants"))
		#expect(content.contains("https://cdn.example.com/article-photo.jpg"))
		for removed in ["Related Content", "More in Food", "pasta.jpg", "Photographer Credit", "Shared with you by a subscriber", "Unrelated Magazine Story", "Standalone Recirc Card"] {
			#expect(!content.contains(removed), "unexpectedly kept \(removed)")
		}
	}

	@Test func recirculationGuardKeepsArticleWrappedInRecircAttribute() async throws {
		let html = """
		<!doctype html>
		<html>
		<head><title>Protected Story</title></head>
		<body>
			<div data-testid="recirc-page-shell">
				<h1>Protected Story</h1>
				<section name="articleBody">
					<p>This paragraph lives inside an outer wrapper that happens to carry a misleading data-testid attribute, so it must survive extraction.</p>
					<p>A second paragraph ensures Readability sees enough prose to keep the entire story body intact.</p>
				</section>
			</div>
		</body>
		</html>
		"""
		let page = try await Self.extractor.extract(html: html, url: try #require(URL(string: "https://example.com/protected")))
		let content = try #require(page.contentHTML)
		#expect(page.hasReadableContent)
		#expect(content.contains("misleading data-testid attribute"))
	}
}
