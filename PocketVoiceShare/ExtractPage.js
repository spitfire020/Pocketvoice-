// Safari JavaScript preprocessor for PocketVoiceShare.
// Registered via NSExtensionJavaScriptPreprocessingFile in PocketVoiceShare/Info.plist.
// Extracts either the user's selected text or the readable article text directly
// from the live Safari DOM (including logged-in and JS-rendered pages).
var PocketVoiceExtractPage = function() {};

PocketVoiceExtractPage.prototype = {
    run: function(arguments) {
        var args = arguments;
        var MAX_CHARS = 60000;
        var title = (document.title || "").trim();
        var url = (document.URL || window.location.href || "").trim();

        function finish(text) {
            var cleaned = (text || "").replace(/\u00a0/g, " ").trim();
            if (cleaned.length > MAX_CHARS) {
                cleaned = cleaned.slice(0, MAX_CHARS);
            }
            args.completionFunction({
                "text": cleaned,
                "title": title,
                "url": url
            });
        }

        try {
            // Prefer explicit user selection when present.
            var selection = window.getSelection ? window.getSelection().toString().trim() : "";
            if (selection && selection.length >= 10) {
                finish(selection);
                return;
            }

            var root = null;
            var candidates = ["article", "[role='main']", "main"];
            for (var i = 0; i < candidates.length; i++) {
                var el = document.querySelector(candidates[i]);
                if (el && (el.innerText || "").trim().length >= 200) {
                    root = el;
                    break;
                }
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
            var noiseRegex = /cookie|consent|gdpr|advert|adsbygoogle|promo|newsletter|subscribe|paywall|social|share|related|recommend|sidebar|breadcrumb|pagination|comment|popup|modal|toolbar|signup|sign-up|outbrain|taboola/i;
            var boxes = clone.querySelectorAll("div, section, ul, ol");
            for (var b = boxes.length - 1; b >= 0; b--) {
                var box = boxes[b];
                if (!box || !box.parentNode) { continue; }
                var marker = ((box.className && typeof box.className === "string" ? box.className : "") + " " + (box.id || "") + " " + (box.getAttribute("aria-label") || ""));
                if (noiseRegex.test(marker) && (box.textContent || "").trim().length < 2000) {
                    box.parentNode.removeChild(box);
                }
            }

            var blocks = clone.querySelectorAll("h1, h2, h3, h4, h5, h6, p, li, blockquote, pre");
            var lines = [];
            var seen = Object.create(null);
            for (var k = 0; k < blocks.length; k++) {
                var block = blocks[k];
                if (block.tagName === "BLOCKQUOTE" && block.querySelector("p")) {
                    continue;
                }
                var raw = (block.textContent || "").replace(/\s+/g, " ").trim();
                if (raw.length < 2) { continue; }
                var key = raw.toLowerCase();
                if (seen[key]) { continue; }
                seen[key] = true;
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
