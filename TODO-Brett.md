# TODO for Brett

Things only you can do. Everything else is tracked in `Technotes/NetNewsList/Plan.md`; how the app works is in `Technotes/NetNewsList/ReadingList.md`.

## Updating the work Mac

On this Mac, with everything committed: `scripts/release-work-mac.sh` builds, notarizes and publishes the next version (pass a number, like `scripts/release-work-mac.sh 2.0`, to choose it). Then on the work Mac: `gh api repos/okbytes/NetNewsList/contents/scripts/install-work-mac.sh -H "Accept: application/vnd.github.raw" | bash`. A fresh install asks once for the API token: the `apiToken` in `local-config.json` in the repo folder on this Mac.

## 1. Before a TestFlight or App Store build

Only if you ever ship a TestFlight or App Store build (Plan.md, 2026-10-09: the apps stay on Development). Xcode builds use CloudKit's Development environment, and that is where your data lives. Never click "Reset Development Environment" in CloudKit Console; it deletes everything saved.

- [ ] In CloudKit Console, deploy the Development schema to Production. Include the `Article.datePublished` timestamp and the `ReadingPosition` record type with a `payload` string and an `articleStatus` reference.
- [ ] CloudKit Console → the container → Tokens & Keys: create a **Production** API token (the current one only works for Development), put it in `local-config.json` with `"environment": "production"`, and rebuild the work copy.
- [ ] Try the TestFlight build on the iPhone, the Mac and the work Mac before relying on it.

## 2. When you get to it

- [ ] Try importing Apple Notes, Markdown files, and PDFs on Mac and iPhone:
  - Mac: copy a native Apple Note (⌘A, ⌘C) and press ⇧⌘V (File → Import from Clipboard); try File → Import… (⇧⌘I) or dragging `.md`, `.rtf`, and `.pdf` files onto the timeline; try Share → Send Copy from Apple Notes.
  - iPhone: Share → Send Copy from Apple Notes, and use `…` → Import File… / Import from Clipboard; verify Breve typography, reading-position persistence, Find in Article (in Share sheet), and iCloud sync to the other device.
  - Shortcuts: try "Import to NetNewsList" with Apple Notes' "Find Notes" / "Get Contents of Note" if you want to batch-import a folder of notes.

- [ ] On Mac and iPhone, open an article, change the size under View → Article Text Size (Mac) or Settings (iPhone), then reopen the app. Check that the article changes without a reload, the choice persists, and iPhone text still follows Dynamic Type.

- [ ] Check reading positions on updated iPhone, Mac and work Mac builds using the same iCloud account.
  - Before scrolling, reopen an old iPhone bookmark. It should keep its place locally. Then scroll halfway through a paragraph in a long article, switch articles and reopen in Airplane Mode. It should keep the precise spot.
  - Reconnect and let sync finish. Open the article on a Mac at a different text size. Look for the start of the same paragraph below the toolbar and a brief margin mark. Read backward on the Mac, then check the iPhone. Repeat with a document and near the end of a page. On the work Mac, switch away and back to pick up changes.
  - Open a long article on the Mac and immediately leave it on the phone after scrolling. If the bookmark arrives in the first three seconds, the untouched Mac page should move to the paragraph and briefly mark it. Repeat in the other direction.
  - For a slower sync, open the article on the receiving device offline. Wait a few seconds, reconnect and sync without touching the page. Check that “Resume from other device” takes you to the paragraph when tapped and goes away after ten seconds if ignored. Repeat while scrolling or paging. A bookmark arriving after you start reading should leave the page still.
  - Switch rapidly between articles, resize the window, rotate the phone and try a page with slow images. Leaving an untouched article should preserve the newest bookmark.
  - Make an offline edit on one device and then a different edit on the other. When the first reconnects, the later edit should win. Archive should keep your place. Try Article → Back to Top on Mac and ⋯ → Back to Top on iPhone. Each should reset both readers without changing Queue or Archive. Delete a test page and save it again to check it starts fresh.

- [ ] Install the 2026-10-24 stability pass: `scripts/install-mac.sh`, `scripts/mine.sh`, and the next work-Mac release (above). Then:
  - Save a page on the Mac and it shows up on the iPhone; archive it on the iPhone and it leaves the Mac's Queue (the 2026-10-22 cleanups stopped using the `Account` zone).
  - iPhone, app closed: share a link from an app other than Safari, leave the phone a few hours, then open the app. The page saves rather than showing "Couldn't save the page".
  - iPhone: save a page in Airplane Mode, open the app a few times over 15 minutes, then turn Airplane Mode off and open it again. The page saves.
  - Mac: select two lines of links in Notes and choose Save to NetNewsList from the Services menu. Both are saved.
  - Work Mac: quit while it syncs on a slow or missing network. It quits within about 12 seconds, and the next launch is still signed in (or signs in again by itself).
  - Tell Claude if anything stalls or the Error Log shows an iCloud error.
- [ ] Once the work Mac runs the next release (1.4 or later), delete the old `Account` zone: in CloudKit Console, open `iCloud.eitherslice.NetNewsList` (Development), act as your iCloud account, find the zones of the private database and delete `Account`. Since 2026-10-22 the apps neither read nor write it (it holds one feed record and one account record); an older build still running somewhere would just create it again, empty. Don't touch the `Articles` zone: that's your reading list.

- [ ] Check the white background behind article images and inline SVG charts (2026-12-19), in dark mode on Mac and iPhone: open an X article whose chart or screenshot used to be unreadable (a transparent PNG), and the archived “The bitter lesson for agent memory” article whose inline SVG charts draw in black. Each now sits on white, sized exactly to its own box, with no white edge around normal photos. Emoji stay without a box, a broken image's alt text stays readable, and on iPhone a tapped transparent image keeps its white background while zooming in, in the viewer and zooming back. An SVG drawn only in light strokes keeps the dark page behind it instead of getting a white box.

- [ ] Check recirculation cleanup and X Article metadata on updated Mac and iPhone builds (2026-12-24):
  - Open the already-saved Michelin NYTimes article and New Yorker “The Age of Instagram Face” without re-saving: the trailing “Related Content” thumbnails, “Shared with you by a Times subscriber” dock, and “Read More” cards should be gone.
  - Retry Saving Page on an already-saved X Article whose title was stuck as “X” or “Author on X: …” (or save a new `/<handle>/article/<id>` link): verify the Article's own title, author byline, and publication date appear.

- [ ] Check the soft top scroll-edge blur on iPhone in Queue and Archive (2026-12-30): scroll rows underneath the title bar in light and dark mode (including after opening and returning from an article) and verify a smooth progressive glassy blur behind the title and count chip with no hard cutoff or opaque bar edge.

- [ ] Check the new SwiftUI iOS Settings screen on iPhone and iPad (2027-01-01):
  - On iPhone from Queue and Archive (`…` → Settings): verify it pushes with a large title, minimal chevron Back, true-black dark mode, aligned icons (`Article Text Size`, `Sort Articles` Oldest First / Newest First picker, `Activity Log`, `Error Log`, `Reset iCloud Sync`), and returns cleanly to the Queue/Archive title bar.
  - On iPhone while reading an article (`⌘,`) and on iPad: verify it opens as a form sheet with a glass Close button, and that Activity Log and Error Log push cleanly inside it with inline titles and `doc.on.doc` Copy buttons.
  - Check light mode, dark mode, largest Dynamic Type size, rotating a Max iPhone / resizing an iPad window with Settings open, and tapping a widget while Settings is open.
