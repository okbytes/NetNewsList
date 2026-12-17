// Installed by the reader. Stored HTML never runs scripts. Build the index after
// main.js has normalized the page, independently of width, fonts and image loads.
document.addEventListener("DOMContentLoaded", () => {
	const body = document.getElementById("bodyContainer");
	const encoded = document.body.dataset.readingPosition;
	if (!body || !encoded) return;
	const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
	const page = JSON.parse(new TextDecoder().decode(bytes));
	document.body.removeAttribute("data-reading-position");

	const selector = "p,h1,h2,h3,h4,h5,h6,pre,li,blockquote,figure,figcaption,dt,dd,tr,div";
	const atomic = "pre,figure,tr";
	const blocks = [];
	const byQuote = new Map();
	for (const element of body.querySelectorAll(selector)) {
		// A quote can span many paragraphs. Prefer those paragraphs over the
		// outer wrapper. Keep code, figures and table rows as single units.
		if (element.parentElement.closest(atomic)) continue;
		if (!element.matches(atomic) && element.querySelector(selector)) continue;
		const image = element.querySelector("img");
		const text = element.textContent.trim().replace(/\s+/g, " ") || image?.alt || image?.getAttribute("src");
		if (!text) continue;
		// Don't split surrogate pairs in the text sent through the JSON bridge.
		const quote = Array.from(text.slice(0, 321)).slice(0, 160).join("");
		if (!byQuote.has(quote)) byQuote.set(quote, []);
		byQuote.get(quote).push(blocks.length);
		blocks.push({element, quote});
	}

	function neighbor(index) {
		return Array.from(blocks[index]?.quote || "").slice(0, 48).join("");
	}

	function anchorAt(index) {
		const quote = blocks[index].quote;
		return {index, quote, before: neighbor(index - 1), after: neighbor(index + 1),
			repeated: byQuote.get(quote).length > 1, top: false};
	}

	// Old iPhone indexes included both a quotation and its paragraphs. Restore
	// against that original list once, even if the target is now a wrapper.
	function legacyBlock(anchor) {
		const old = Array.from(body.querySelectorAll("p,h1,h2,h3,h4,h5,h6,pre,li,blockquote,figure"))
			.filter(el => el.getBoundingClientRect().height > 0);
		const matches = el => el.textContent.trim().replace(/\s+/g, " ").slice(0, 160) === anchor.quote;
		if (old[anchor.index] && matches(old[anchor.index])) return old[anchor.index];
		const candidates = old.filter(matches);
		if (candidates.length === 1) return candidates[0];
	}

	function locate(anchor) {
		const candidates = byQuote.get(anchor.quote) || [];
		const exact = candidates.filter(i => neighbor(i - 1) === anchor.before && neighbor(i + 1) === anchor.after);
		if (exact.includes(anchor.index)) return anchor.index;
		if (exact.length === 1) return exact[0];
		const supported = candidates.filter(i => (anchor.before && neighbor(i - 1) === anchor.before) ||
			(anchor.after && neighbor(i + 1) === anchor.after));
		if (supported.length === 1) return supported[0];
		// A short heading like "Summary" may now be the only one left, and
		// still belong to a completely different part of the article.
		if (!anchor.repeated && anchor.quote.length >= 48 && candidates.length === 1) return candidates[0];
	}

	const inset = () => Math.max(page.topInset, window.visualViewport?.offsetTop || 0);
	const saved = page.anchor;
	const remote = saved && page.fraction === undefined;
	const target = saved && !saved.top ?
		(saved.before === undefined ? legacyBlock(saved) : blocks[locate(saved)]?.element) : undefined;
	let observer, frame, marker;
	let interrupted = false;
	let indicated = false;

	function restore() {
		if (interrupted) return;
		if (target === undefined) {
			window.scrollTo(0, saved ? 0 : page.legacyOffset);
			return;
		}
		const rect = target.getBoundingClientRect();
		if (!rect.height) return;
		const y = window.scrollY + rect.top;
		window.scrollTo(0, y - inset() + (remote ? -12 : rect.height * page.fraction));
		if (remote && !indicated) {
			indicated = true;
			marker = document.createElement("div");
			marker.setAttribute("aria-hidden", "true");
			marker.style.cssText = "position:absolute;pointer-events:none;width:3px;border-radius:2px;background:var(--accent-color,var(--primary-accent-color,#4386df))";
			document.body.appendChild(marker);
			if (!matchMedia("(prefers-reduced-motion: reduce)").matches) {
				marker.animate([{opacity: 0.75}, {opacity: 0.75, offset: 0.5}, {opacity: 0}], {duration: 1800, fill: "forwards"});
			}
			setTimeout(() => marker.remove(), 1800);
		}
		if (marker?.isConnected) {
			marker.style.top = y + "px";
			marker.style.left = Math.max(2, rect.left - 12) + "px";
			marker.style.height = Math.min(56, rect.height) + "px";
		}
	}

	function stopRestoring() {
		interrupted = true;
		observer?.disconnect();
		cancelAnimationFrame(frame);
		marker?.remove();
	}

	// Only a scroll following a gesture or paging command creates an edit.
	// Clicking, reflow, restoration and closing an idle article never do.
	// Older WebKit versions have no scrollend. Expire unused scroll intent
	// (for example a key pressed at the bottom) before a later layout change.
	let scrollingUntil = 0;
	let lastY = 0;
	let changedAt = 0;
	let lastSent = 0;
	let timer;
	let cursor = target ? Math.max(0, blocks.findIndex(block => block.element === target)) : 0;
	let lastRead;
	function beginReading() {
		stopRestoring();
		if (Date.now() > scrollingUntil) lastY = window.scrollY;
		scrollingUntil = Date.now() + 500;
	}

	function takePosition() {
		clearTimeout(timer);
		if (!changedAt || !blocks.length) return null;
		const timestamp = changedAt;
		changedAt = 0;
		lastSent = Date.now();
		let anchor, fraction = 0;
		if (window.scrollY <= 1) {
			lastRead = undefined;
			anchor = {index: 0, top: true};
		} else {
			// Start near the previous sample, even in book-length documents.
			const top = inset();
			const rect = i => blocks[i].element.getBoundingClientRect();
			while (cursor > 0 && (!rect(cursor).height || rect(cursor).top > top)) cursor--;
			while (cursor < blocks.length - 1 && (!rect(cursor).height || rect(cursor).bottom <= top)) cursor++;
			const current = rect(cursor);
			if (!current.height || (cursor === 0 && current.top > top + 24)) return null;
			anchor = anchorAt(cursor);
			fraction = Math.max(0, Math.min(1, (top - current.top) / current.height));
			lastRead = {element: blocks[cursor].element, fraction};
		}
		return JSON.stringify({pageID: page.id, revision: page.revision, anchor, fraction, timestamp});
	}

	function publish() {
		const sample = takePosition();
		if (sample) window.webkit.messageHandlers.readingPosition.postMessage(sample);
	}

	// After the first gesture, late images can no longer pull the reader back.
	// An explicit text size or window width change keeps the last passage.
	function reflow() {
		if (!lastRead || changedAt) return;
		const rect = lastRead.element.getBoundingClientRect();
		if (!rect.height) return;
		scrollingUntil = 0;
		window.scrollTo(0, window.scrollY + rect.top - inset() + rect.height * lastRead.fraction);
	}
	let width = window.innerWidth;
	window.addEventListener("resize", () => {
		if (width !== window.innerWidth) reflow();
		width = window.innerWidth;
	});
	new MutationObserver(reflow).observe(body, {attributes: true, attributeFilter: ["class"]});

	window.nnlBeginReading = beginReading;
	window.nnlTakePosition = takePosition;
	window.nnlBackToTop = revision => {
		stopRestoring();
		page.revision = revision;
		scrollingUntil = 0;
		changedAt = 0;
		lastRead = undefined;
		clearTimeout(timer);
		window.scrollTo(0, 0);
	};
	for (const event of ["pointerdown", "touchstart", "keydown", "wheel"]) {
		window.addEventListener(event, stopRestoring, {once: true, passive: true});
	}
	window.addEventListener("wheel", event => { if (event.deltaY) beginReading(); }, {passive: true});
	window.addEventListener("touchmove", beginReading, {passive: true});
	window.addEventListener("keydown", event => {
		if (["ArrowUp", "ArrowDown", "PageUp", "PageDown", "Home", "End", " "].includes(event.key)) beginReading();
	});
	window.addEventListener("scroll", () => {
		if (Date.now() > scrollingUntil || window.scrollY === lastY) return;
		scrollingUntil = Date.now() + 500;
		lastY = window.scrollY;
		changedAt = Date.now();
		clearTimeout(timer);
		const delay = lastSent + 300 - changedAt;
		if (delay <= 0) publish();
		else timer = setTimeout(publish, delay);
	}, {passive: true});
	window.addEventListener("scrollend", () => {
		scrollingUntil = 0;
		publish();
	});
	if (saved || page.legacyOffset) {
		observer = new ResizeObserver(() => {
			cancelAnimationFrame(frame);
			frame = requestAnimationFrame(restore);
		});
		observer.observe(document.body);
		document.fonts.ready.then(restore);
		restore();
	}
});
