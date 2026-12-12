#!/usr/bin/env bash
# Executable repository invariant checks replacing prose rules from AGENTS.md and Technotes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

fail() {
	echo "INVARIANT FAILED: $1" >&2
	exit 1
}

echo "[1/10] SwiftLint (strict)"
swiftlint lint --strict --quiet

echo "[2/10] No force unwrapping in NetNewsList-authored modules and Shared areas"
swiftlint lint --strict --quiet --only-rule force_unwrapping \
	Modules/Extraction/Sources \
	Modules/Account/Sources/Account/Account+ReadingList.swift \
	Modules/Account/Sources/Account/Account+Backup.swift \
	Modules/Account/Sources/Account/URLCanonicalizer.swift \
	Modules/Account/Sources/Account/CloudKit/CloudKitWebSync.swift \
	Modules/CloudKitSync/Sources/CloudKitSync/CloudKitWebService.swift \
	Modules/CloudKitSync/Sources/CloudKitSync/CloudKitWebDatabase.swift \
	Modules/CloudKitSync/Sources/CloudKitSync/CloudKitWebRecordCoder.swift \
	Shared/Extraction \
	Shared/ArticleAssets \
	Shared/AddArticle \
	Shared/AppIntents \
	Shared/ShareExtension \
	Shared/SmartFeeds \
	Shared/Extensions/CacheCleaner.swift

echo "[3/10] No buildSettings in project.pbxproj (VerifyNoBS)"
xcrun -sdk macosx swift buildscripts/VerifyNoBS.swift NetNewsWire.xcodeproj/project.pbxproj

echo "[4/10] SafariExt.js matches vendored Readability.js + DOMPurify + prepare.js"
generated=$(mktemp)
trap 'rm -f "$generated"' EXIT
./buildscripts/make_safari_ext_js.sh "$generated" >/dev/null
cmp -s "$generated" Shared/ShareExtension/SafariExt.js || fail "Regenerate SafariExt.js with buildscripts/make_safari_ext_js.sh"

echo "[5/10] AppGroup Info.plist <-> entitlements <-> xcconfig consistency & work-build isolation"
python3 - <<'PY'
import pathlib, plistlib, sys

plists = [
    "Mac/Resources/Info.plist",
    "Mac/ShareExtension/Info.plist",
    "iOS/Resources/Info.plist",
    "iOS/ShareExtension/Info.plist",
    "Widget/Info.plist",
]
for p in plists:
    data = plistlib.loads(pathlib.Path(p).read_bytes())
    if data.get("AppGroup") != "$(APP_GROUP_ID)":
        sys.exit(f"{p}: AppGroup must be $(APP_GROUP_ID), got {data.get('AppGroup')!r}")

entitlements = [
    "Mac/Resources/NetNewsWire.entitlements",
    "Mac/Resources/NetNewsList-Web.entitlements",
    "Mac/ShareExtension/ShareExtension.entitlements",
    "iOS/Resources/NetNewsWire.entitlements",
    "iOS/ShareExtension/NetNewsWire_iOS_ShareExtension.entitlements",
    "Widget/NetNewsWire_iOS_WidgetExtension.entitlements",
]
for e in entitlements:
    data = plistlib.loads(pathlib.Path(e).read_bytes())
    groups = data.get("com.apple.security.application-groups", [])
    if "$(APP_GROUP_ID)" not in groups:
        sys.exit(f"{e}: com.apple.security.application-groups must contain $(APP_GROUP_ID)")

web_ent = plistlib.loads(pathlib.Path("Mac/Resources/NetNewsList-Web.entitlements").read_bytes())
for forbidden in ("com.apple.developer.icloud-container-identifiers", "com.apple.developer.icloud-services"):
    if forbidden in web_ent:
        sys.exit(f"Mac/Resources/NetNewsList-Web.entitlements must not declare {forbidden}")

mac_cc = pathlib.Path("xcconfig/common/NetNewsWire_mac_target_common.xcconfig").read_text()
ios_cc = pathlib.Path("xcconfig/common/NetNewsWire_ios_target_common.xcconfig").read_text()
if "APP_GROUP_ID = $(DEVELOPMENT_TEAM)." not in mac_cc:
    sys.exit("Mac APP_GROUP_ID must be Team-ID-prefixed ($(DEVELOPMENT_TEAM).)")
if "APP_GROUP_ID = group." not in ios_cc:
    sys.exit("iOS APP_GROUP_ID must be group.-prefixed")
PY

echo "[6/10] iOS dark mode articleBackgroundColor matches stylesheet.css and blank.html"
python3 - <<'PY'
import json, pathlib, re, sys

contents = json.loads(pathlib.Path("iOS/Resources/Assets.xcassets/articleBackgroundColor.colorset/Contents.json").read_text())
dark = [c for c in contents["colors"] if any(a.get("value") == "dark" for a in c.get("appearances", []))]
if not dark:
    sys.exit("Missing dark appearance in articleBackgroundColor.colorset")
comp = dark[0]["color"]["components"]
asset_hex = "#{:02x}{:02x}{:02x}".format(int(comp["red"], 16), int(comp["green"], 16), int(comp["blue"], 16))

blank = pathlib.Path("iOS/Resources/blank.html").read_text()
m_blank = re.search(r"background-color:\s*(#[0-9a-fA-F]{6})\s*;\s*/\*\s*articleBackgroundColor", blank)
if not m_blank or m_blank.group(1).lower() != asset_hex:
    sys.exit(f"iOS/Resources/blank.html dark color does not match asset {asset_hex}")

css = pathlib.Path("Shared/Article Rendering/stylesheet.css").read_text()
m_css = re.search(r"background-color:\s*(#[0-9a-fA-F]{6})\s*;\s*/\*\s*articleBackgroundColor", css)
if not m_css or m_css.group(1).lower() != asset_hex:
    sys.exit(f"Shared/Article Rendering/stylesheet.css dark color does not match asset {asset_hex}")
PY

echo "[7/10] Stored articles always disable content JavaScript"
grep -q "preferences.allowsContentJavaScript = false" Mac/MainWindow/Detail/DetailWebViewController.swift || fail "Mac DetailWebViewController must disable content JavaScript"
grep -q "preferences.allowsContentJavaScript = false" iOS/Article/WebViewController.swift || fail "iOS WebViewController must disable content JavaScript"

echo "[8/10] main.js convertImgSrc preserves scheme:// (nnlasset://) image sources"
/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc -e '
const src = readFile("Shared/Article Rendering/main.js");
const m = src.match(/function convertImgSrc\(\)\s*\{[\s\S]*?\n\}/);
if (!m) { throw new Error("missing convertImgSrc"); }
globalThis.URL = function(rel, base) {
	this.href = base.replace(/[^/]+$/, "") + rel;
};
const imgs = [
	{ src: "nnlasset://art1/abc", attrs: { src: "nnlasset://art1/abc" } },
	{ src: "data:image/png;base64,AA==", attrs: { src: "data:image/png;base64,AA==" } },
	{ src: "img/pic.png", attrs: { src: "img/pic.png" } }
].map(item => ({
	get src() { return item.src; },
	set src(v) { item.src = v; },
	getAttribute(k) { return item.attrs[k]; },
	hasAttribute(k) { return Object.prototype.hasOwnProperty.call(item.attrs, k); }
}));
globalThis.document = {
	baseURI: "https://example.com/blog/post",
	querySelectorAll() { return imgs; }
};
eval(m[0] + "\nconvertImgSrc();");
if (imgs[0].src !== "nnlasset://art1/abc") { throw new Error("nnlasset:// was rewritten to " + imgs[0].src); }
if (imgs[1].src !== "data:image/png;base64,AA==") { throw new Error("data: was rewritten to " + imgs[1].src); }
if (imgs[2].src !== "https://example.com/blog/img/pic.png") { throw new Error("relative src was not resolved: " + imgs[2].src); }
'

echo "[9/10] Secrets (local-config.json) and licensed fonts (ArticleFonts) are gitignored and untracked"
git check-ignore -q local-config.json || fail "local-config.json must be gitignored"
git check-ignore -q iOS/Resources/ArticleFonts/dummy.otf || fail "iOS/Resources/ArticleFonts/ must be gitignored"
if git ls-files --error-unmatch local-config.json >/dev/null 2>&1; then
	fail "local-config.json must never be tracked in git"
fi
if [ -n "$(git ls-files iOS/Resources/ArticleFonts/)" ]; then
	fail "Licensed fonts in iOS/Resources/ArticleFonts/ must never be tracked in git"
fi

echo "[10/10] CloudKitAccountDelegate.syncDatabase stays private"
grep -Eq '^[[:space:]]*private[[:space:]]+let[[:space:]]+syncDatabase:[[:space:]]*SyncDatabase' \
	Modules/Account/Sources/Account/CloudKit/CloudKitAccountDelegate.swift \
	|| fail "CloudKitAccountDelegate.syncDatabase must remain private; inspect Sync.sqlite3 via a separate SyncDatabase connection in tests"

echo "ALL_REPO_INVARIANTS_OK"
