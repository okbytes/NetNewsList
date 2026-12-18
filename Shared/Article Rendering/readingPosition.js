// Installed by the reader. Stored HTML never runs scripts. Build the index after
// main.js has normalized the page, independently of width, fonts and image loads.
document.addEventListener("DOMContentLoaded", () => {
	const body = document.getElementById("bodyContainer");
	const encoded = document.body.dataset.readingPosition;
	if (!body || !encoded) return;
	function decode(data) {
		const bytes = Uint8Array.from(atob(data), c => c.charCodeAt(0));
		return JSON.parse(new TextDecoder().decode(bytes));
	}
	const page = decode(encoded);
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

	function passage(anchor) {
		if (!anchor || anchor.top) return;
		return anchor.before === undefined ? legacyBlock(anchor) : blocks[locate(anchor)]?.element;
	}

	const inset = () => Math.max(page.topInset, window.visualViewport?.offsetTop || 0);
	const resumeUntil = performance.now() + 3000;
	let target = passage(page.anchor);
	let observer, frame, marker, offer;
	let interrupted = false;
	let restoredY = window.scrollY;

	function restore() {
		if (interrupted) return;
		if (target === undefined) {
			window.scrollTo(0, page.anchor ? 0 : page.legacyOffset);
			restoredY = window.scrollY;
			return;
		}
		const rect = target.getBoundingClientRect();
		if (!rect.height) return;
		const y = window.scrollY + rect.top;
		const remote = page.fraction === undefined;
		window.scrollTo(0, y - inset() + (remote ? -12 : rect.height * page.fraction));
		restoredY = window.scrollY;
		if (remote && !marker) {
			marker = document.createElement("div");
			marker.setAttribute("aria-hidden", "true");
			marker.style.cssText = "position:absolute;pointer-events:none;width:3px;border-radius:2px;background:var(--accent-color,var(--primary-accent-color,#4386df))";
			document.body.appendChild(marker);
			if (!matchMedia("(prefers-reduced-motion: reduce)").matches) {
				marker.animate([{opacity: 0.75}, {opacity: 0.75, offset: 0.5}, {opacity: 0}], {duration: 1800, fill: "forwards"});
			}
			setTimeout(cue => cue.remove(), 1800, marker);
		}
		if (marker?.isConnected) {
			marker.style.top = y + "px";
			marker.style.left = Math.max(2, rect.left - 12) + "px";
			marker.style.height = Math.min(56, rect.height) + "px";
		}
	}

	function startRestoring() {
		if (!observer) {
			observer = new ResizeObserver(() => {
				cancelAnimationFrame(frame);
				frame = requestAnimationFrame(restore);
			});
			observer.observe(document.body);
			document.fonts.ready.then(restore);
		}
		restore();
	}

	function stopRestoring() {
		if (interrupted) return;
		interrupted = true;
		observer?.disconnect();
		cancelAnimationFrame(frame);
		marker?.remove();
		offer?.remove();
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
	const targetIndex = () => target ? Math.max(0, blocks.findIndex(block => block.element === target)) : 0;
	let cursor = targetIndex();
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
	window.nnlStopRestoring = stopRestoring;
	window.nnlReceivePosition = (id, revision, data) => {
		if (interrupted || id !== page.id || revision !== page.revision) return;
		const anchor = decode(data);
		const next = passage(anchor);
		offer?.remove();
		// Preserve the current location when the passage no longer exists.
		if (!next && !anchor.top) return;
		if (anchor.top ? window.scrollY <= 1 : next === target) return;
		// A scrollbar drag or text selection can bypass our gesture listeners.
		if (Math.abs(window.scrollY - restoredY) > 1 || window.getSelection()?.isCollapsed === false) {
			stopRestoring();
			return;
		}

		function resume() {
			if (interrupted) return;
			offer?.remove();
			marker?.remove();
			marker = undefined;
			page.anchor = anchor;
			page.fraction = undefined;
			target = next;
			cursor = targetIndex();
			startRestoring();
		}

		// A brief opening race can finish the initial restore. After that the
		// reader may already be reading, even without having touched the page.
		if (performance.now() <= resumeUntil) {
			resume();
			return;
		}
		const button = document.createElement("button");
		button.type = "button";
		button.className = "nnl-resume";
		button.textContent = anchor.top ? "Go to beginning" : "Resume from other device";
		button.addEventListener("click", () => {
			if (button.isConnected) resume();
		});
		document.body.appendChild(button);
		offer = button;
		setTimeout(() => button.remove(), 10000);
	};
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
		window.addEventListener(event, e => {
			if (offer?.isConnected && e.key === "Tab") return;
			if (e.target === offer && (e.type === "pointerdown" || e.type === "touchstart" || e.key === "Enter" || e.key === " ")) return;
			stopRestoring();
		}, {passive: true});
	}
	window.addEventListener("wheel", event => { if (event.deltaY) beginReading(); }, {passive: true});
	window.addEventListener("touchmove", beginReading, {passive: true});
	window.addEventListener("keydown", event => {
		if (event.target === offer && event.key === " ") return;
		if (["ArrowUp", "ArrowDown", "PageUp", "PageDown", "Home", "End", " "].includes(event.key)) beginReading();
	});
	window.addEventListener("scroll", () => {
		if (offer?.isConnected && Math.abs(window.scrollY - restoredY) > 1) stopRestoring();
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
	if (page.anchor || page.legacyOffset) startRestoring();
	window.webkit.messageHandlers.readingPosition.postMessage({ready: page.id});
});
