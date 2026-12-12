import AppKit
import WebKit
import Extraction

// Usage: extract-page [--live] [--html] URL...
// Prints one line per URL: OK (readable), THIN (too little text) or FAIL, with timing and metadata.
// --live loads the page with its JavaScript on first (the app's "Retry with Live Page").
// --html also prints the extracted HTML.
// Links to X posts and Articles go through the app's X extractor.

let usage = """
Usage: extract-page [--live] [--html] URL...
Runs Modules/Extraction (PageFetcher + ReadabilityWebExtractor) on real pages without iCloud.
  --live   Load with JavaScript enabled first (Retry with Live Page path)
  --html   Print extracted HTML after the summary line
  -h, --help  Show this help message
Output: OK (readable), THIN (missing or <100 chars), or FAIL, plus timing and metadata.
"""

func writeError(_ message: String) {
	FileHandle.standardError.write(Data((message + "\n").utf8))
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.contains("--help") || arguments.contains("-h") {
	print(usage)
	exit(0)
}

var usesLivePage = false
var printsHTML = false
var urls = [String]()
for argument in arguments {
	switch argument {
	case "--live":
		usesLivePage = true
	case "--html":
		printsHTML = true
	default:
		if argument.hasPrefix("-") {
			writeError("Unknown option: \(argument)\n\(usage)")
			exit(2)
		}
		urls.append(argument)
	}
}

guard !urls.isEmpty else {
	writeError(usage)
	exit(2)
}

let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

@MainActor func run() async {
	_ = NSApplication.shared
	let fetcher = PageFetcher()
	let extractor = ReadabilityWebExtractor()
	for string in urls {
		guard let url = URL(string: string) else {
			print("FAIL not a URL | \(string)")
			continue
		}
		let start = Date()
		do {
			let page: ExtractedPage
			// The app decides this with URLCanonicalizer.xPage(for:); this is the same test, roughly.
			let isXPage = ["x.com", "twitter.com"].contains(url.host?.lowercased().replacingOccurrences(of: "www.", with: "") ?? "")
				&& (url.path.contains("/status/") || url.path.contains("/article/"))
			if isXPage {
				let statusID = url.path.firstMatch(of: #/\/status\/(\d+)/#).map { String($0.1) }
				page = try await extractor.extractXPage(url: url, statusID: statusID)
			} else if usesLivePage {
				page = try await extractor.extractLivePage(url: url, userAgent: userAgent)
			} else {
				let fetched = try await fetcher.fetch(url, userAgent: userAgent)
				page = try await extractor.extract(html: fetched.html, url: fetched.url)
			}
			let elapsed = String(format: "%.1fs", Date().timeIntervalSince(start))
			let verdict = page.hasReadableContent ? "OK  " : "THIN"
			print("\(verdict) \(elapsed) chars=\(page.textLength) title=\(page.title ?? "-") | byline=\(page.byline ?? "-") | site=\(page.siteName ?? "-") | published=\(page.publishedTime ?? "-") | \(string)")
			if printsHTML {
				print(page.contentHTML ?? "(no content)")
			}
		} catch {
			let elapsed = String(format: "%.1fs", Date().timeIntervalSince(start))
			print("FAIL \(elapsed) \(error.localizedDescription) | \(string)")
		}
	}
	exit(0)
}

Task { @MainActor in
	await run()
}
RunLoop.main.run()
