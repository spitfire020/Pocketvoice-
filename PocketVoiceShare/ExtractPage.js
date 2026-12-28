// Safari JavaScript preprocessor for PocketVoiceShare.
// Registered via NSExtensionJavaScriptPreprocessingFile in PocketVoiceShare/Info.plist.
// Extracts either the user's selected text or the readable article text directly
// from the live Safari DOM (including logged-in and JS-rendered pages).
var PocketVoiceExtractPage = function() {};

PocketVoiceExtractPage.prototype = {
    run: function(arguments) {
        var args = arguments;
        var MAX_CHARS = 2000000;
        var title = (document.title || "").trim();
        var url = (document.URL || window.location.href || "").trim();

        function finish(text) {
            var cleaned = (text || "").replace(/\u00a0/g, " ").trim();
            var wasTruncated = cleaned.length > MAX_CHARS;
            if (wasTruncated) {
                cleaned = cleaned.slice(0, MAX_CHARS);
            }
            args.completionFunction({
                "text": cleaned,
                "title": title,
                "url": url,
                "truncated": wasTruncated
            });
        }

        try {
            // Prefer explicit user selection when present.
            var selection = window.getSelection ? window.getSelection().toString().trim() : "";
            if (selection && selection.length >= 10) {
                finish(selection);
                return;
            }

            // Largest candidate wins: the first <article> is often a
            // teaser/card, not the story body.
            var root = null;
            var rootLength = 199;
            var candidates = document.querySelectorAll("article, [role='main'], main");
            for (var i = 0; i < candidates.length; i++) {
                var len = (candidates[i].innerText || "").trim().length;
                if (len > rootLength) { root = candidates[i]; rootLength = len; }
            }
            if (!root) {
                root = document.body || document.documentElement;
            }
            if (!root) {
                finish("");
                return;
            }

            var clone = root.cloneNode(true);
            var removeSelectors = [
                "script", "style", "noscript", "svg", "iframe", "canvas",
                "nav", "header", "footer", "aside", "form", "button",
                "select", "textarea", "dialog", "[role='dialog']",
                "[role='navigation']", "[aria-hidden='true']"
            ];
            for (var r = 0; r < removeSelectors.length; r++) {
                var nodes = clone.querySelectorAll(removeSelectors[r]);
                for (var n = nodes.length - 1; n >= 0; n--) {
                    var node = nodes[n];
                    if (node && node.parentNode) {
                        node.parentNode.removeChild(node);
                    }
                }
            }

            // Strip obvious ad/cookie/newsletter widgets when short.
            // Token match, not substring: "shared"/"unrelated"/
            // "commentary" in a class name must not delete article text.
            var noiseTokens = {cookie:1, consent:1, gdpr:1, advert:1, adsbygoogle:1,
                promo:1, newsletter:1, subscribe:1, paywall:1, social:1, share:1,
                related:1, recommend:1, sidebar:1, breadcrumb:1, pagination:1,
                comment:1, comments:1, popup:1, modal:1, toolbar:1, signup:1,
                outbrain:1, taboola:1};
            function isNoise(marker) {
                var tokens = marker.toLowerCase().split(/[^a-z0-9]+/);
                for (var t = 0; t < tokens.length; t++) {
                    if (noiseTokens[tokens[t]]) { return true; }
                }
                return false;
            }
            var boxes = clone.querySelectorAll("div, section, ul, ol");
            for (var b = boxes.length - 1; b >= 0; b--) {
                var box = boxes[b];
                if (!box || !box.parentNode) { continue; }
                var marker = ((box.className && typeof box.className === "string" ? box.className : "") + " " + (box.id || "") + " " + (box.getAttribute("aria-label") || ""));
                if (isNoise(marker) && (box.textContent || "").trim().length < 2000) {
                    box.parentNode.removeChild(box);
                }
            }

            var blocks = clone.querySelectorAll("h1, h2, h3, h4, h5, h6, p, li, blockquote, pre");
            var lines = [];
            var previousKey = null;
            for (var k = 0; k < blocks.length; k++) {
                var block = blocks[k];
                if (block.tagName === "BLOCKQUOTE" && block.querySelector("p")) {
                    continue;
                }
                if (block.tagName === "LI" && block.querySelector("p")) {
                    continue;
                }
                // Nested lists: a parent <li> textContent includes its
                // children, duplicating them. Read the parent without
                // nested lists; children are visited as their own blocks.
                var source = block;
                if (block.tagName === "LI" && block.querySelector("ul, ol")) {
                    source = block.cloneNode(true);
                    var nested = source.querySelectorAll("ul, ol");
                    for (var q = nested.length - 1; q >= 0; q--) {
                        nested[q].parentNode.removeChild(nested[q]);
                    }
                }
                var raw = (source.textContent || "").replace(/\s+/g, " ").trim();
                if (raw.length < 2) { continue; }
                // Preserve original structure for the reader.
                var tag = block.tagName;
                if (tag === "H1") { raw = "# " + raw; }
                else if (tag === "H2") { raw = "## " + raw; }
                else if (tag === "H3" || tag === "H4" || tag === "H5" || tag === "H6") { raw = "### " + raw; }
                else if (tag === "LI") { raw = "\u2022 " + raw; }
                else if (tag === "BLOCKQUOTE") { raw = "> " + raw; }
                // Only collapse consecutive duplicates; repeated lines
                // later in the piece (refrains, headings) are content.
                var key = raw.toLowerCase();
                if (key === previousKey) { continue; }
                previousKey = key;
                lines.push(raw);
            }

            var extracted = lines.join("\n\n");
            if (extracted.length < 80) {
                var fallback = (clone.textContent || "").replace(/[ \t]+/g, " ").replace(/\n{3,}/g, "\n\n").trim();
                finish(fallback);
                return;
            }
            finish(extracted);
        } catch (err) {
            finish("");
        }
    },

    finalize: function(arguments) {
        // No DOM mutation needed when returning to Safari.
    }
};

var ExtensionPreprocessingJS = new PocketVoiceExtractPage();
