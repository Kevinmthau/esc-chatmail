import Foundation
import SwiftUI

enum HTMLPreviewSizing {
    static let defaultPreviewHeight: CGFloat = 180
    static let minimumPreviewHeight: CGFloat = 120
    static let maximumPreviewHeight: CGFloat = 320

    static func clampedHeight(_ height: CGFloat) -> CGFloat {
        min(max(height, minimumPreviewHeight), maximumPreviewHeight)
    }
}

enum HTMLPreviewScalingWrapper {
    static func wrap(_ html: String, scale: CGFloat) -> String {
        if html.range(of: "<!doctype", options: .caseInsensitive) != nil ||
            html.range(of: "<html", options: .caseInsensitive) != nil {
            return injectScaleStyles(into: html, scale: scale)
        }

        return wrapPartialHTMLWithScale(html, scale: scale)
    }

    private static func injectScaleStyles(into html: String, scale: CGFloat) -> String {
        let injected = """
        <style id="esc-preview-scale">
            html, body {
                overflow: hidden !important;
                min-height: 1px !important;
            }
            /* Use higher specificity + !important so template body rules don't override preview scaling. */
            html body {
                -webkit-text-size-adjust: 100% !important;
                transform: scale(\(scale)) !important;
                transform-origin: top left !important;
                width: \(100.0 / scale)% !important;
                /* The widened width is also the body's floor. An email's own inline
                   `<body style="width:100% !important">` (Disney+, 2026-12-13) beats any stylesheet
                   `!important`, so its body stayed one viewport wide and the scaled layout filled
                   half the card, clipped; an inline width leaves `min-width` alone. Not done by
                   widening `<html>` instead: the common template rule
                   `html, body { width: 100% !important }` comes later and beats a rule on `html`,
                   as does an inline `<html style="width:100% !important">`, and either then drew
                   the email in half its card (`HTMLPreviewScalingWrapperLayoutTests`). An email
                   that marks its own `min-width` important beats this one too, so the body's
                   `style` attribute carries the floor as well (`HTMLPreviewBodyFloor`). */
                min-width: \(100.0 / scale)% !important;
                min-height: 1px !important;
                display: block !important;
            }
            img { max-width: 100%; height: auto; }
            table { max-width: 100%; }
        </style>
        """

        if (html as NSString).range(of: "id=\"esc-preview-scale\"", options: [.caseInsensitive, .literal]).location != NSNotFound,
           html.range(of: "id=\"esc-preview-scale\"", options: .caseInsensitive) != nil {
            return ensureDoctype(html)
        }

        var result = HTMLPreviewBodyFloor.applying(minimumWidthPercent: 100.0 / scale, to: html)

        if let headRange = result.range(of: "<head>", options: .caseInsensitive) {
            result.insert(contentsOf: "\n" + injected + "\n", at: headRange.upperBound)
            return ensureDoctype(result)
        }

        if let headStart = result.range(of: "<head", options: .caseInsensitive),
           let closing = result[headStart.lowerBound...].firstIndex(of: ">") {
            let insertIndex = result.index(after: closing)
            result.insert(contentsOf: "\n" + injected + "\n", at: insertIndex)
            return ensureDoctype(result)
        }

        if let htmlStart = result.range(of: "<html", options: .caseInsensitive),
           let closing = result[htmlStart.lowerBound...].firstIndex(of: ">") {
            let insertIndex = result.index(after: closing)
            result.insert(contentsOf: "\n<head>\n" + injected + "\n</head>\n", at: insertIndex)
            return ensureDoctype(result)
        }

        return wrapPartialHTMLWithScale(result, scale: scale)
    }

    private static func wrapPartialHTMLWithScale(_ html: String, scale: CGFloat) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
            <meta charset="UTF-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0, user-scalable=no">
            <style>
                * { box-sizing: border-box; }
                html, body {
                    margin: 0;
                    padding: 0;
                    overflow: hidden;
                    -webkit-text-size-adjust: 100%;
                    min-height: 1px;
                }
                .scale-wrapper {
                    transform: scale(\(scale));
                    transform-origin: top left;
                    width: \(100.0 / scale)%;
                    min-height: 1px;
                    display: inline-block;
                }
                /* Only constrain, don't force widths */
                img { max-width: 100%; height: auto; }
                table { max-width: 100%; }
            </style>
        </head>
        <body>
            <div class="scale-wrapper">
                \(html)
            </div>
        </body>
        </html>
        """
    }

    private static func ensureDoctype(_ html: String) -> String {
        if html.range(of: "<!doctype", options: .caseInsensitive) != nil {
            return html
        }
        return "<!DOCTYPE html>\n" + html
    }
}

enum HTMLPreviewHeightMeasurementScript {
    static func script(scale: CGFloat) -> String {
        """
        (function() {
            var heights = [];
            function push(value) {
                if (typeof value === 'number' && isFinite(value) && value > 0) {
                    heights.push(value);
                }
            }

            var wrapper = document.querySelector('.scale-wrapper');
            if (wrapper) {
                push(wrapper.getBoundingClientRect().height);
                push(wrapper.scrollHeight * \(scale));
                push(wrapper.offsetHeight * \(scale));
            }

            if (document.body) {
                push(document.body.getBoundingClientRect().height);
                push(document.body.scrollHeight * \(scale));
                push(document.body.offsetHeight * \(scale));
            }

            if (document.documentElement) {
                push(document.documentElement.getBoundingClientRect().height);
                push(document.documentElement.scrollHeight * \(scale));
                push(document.documentElement.offsetHeight * \(scale));
            }

            return heights.length ? Math.ceil(Math.max.apply(null, heights)) : 0;
        })();
        """
    }
}

/// Shared by the settle wait and final outcome. A dimensionless image can grow into the
/// capture after loading, so its position is tested without a minimum-size floor.
enum HTMLPreviewSnapshotPendingImageScript {
    static func script(captureWidth: String, captureHeight: String) -> String {
        """
        (function(captureWidth, captureHeight) {
            var states = new Map();
            var root = { hidden: false, left: 0, top: 0, right: captureWidth, bottom: captureHeight };
            function stateOf(element) {
                var chain = [], node = element;
                while (node && node.nodeType === 1 && !states.has(node)) {
                    chain.push(node); node = node.parentElement;
                }
                var state = node && states.has(node) ? states.get(node) : root;
                for (var i = chain.length - 1; i >= 0; i--) {
                    var current = chain[i], style = getComputedStyle(current);
                    var next = { hidden: state.hidden || parseFloat(style.opacity) === 0,
                        left: state.left, top: state.top, right: state.right, bottom: state.bottom };
                    if (!next.hidden && (style.overflowX !== 'visible' || style.overflowY !== 'visible')) {
                        var clip = current.getBoundingClientRect();
                        if (style.overflowX !== 'visible') {
                            next.left = Math.max(next.left, clip.left); next.right = Math.min(next.right, clip.right);
                        }
                        if (style.overflowY !== 'visible') {
                            next.top = Math.max(next.top, clip.top); next.bottom = Math.min(next.bottom, clip.bottom);
                        }
                    }
                    states.set(current, next); state = next;
                }
                return state;
            }
            function overlaps(start, end, lower, upper) {
                if (upper <= lower) { return false; }
                return start === end ? start >= lower && start < upper : end > lower && start < upper;
            }
            function hasResponsiveSource(image) {
                if ((image.getAttribute('srcset') || '').trim()) { return true; }
                var picture = image.parentElement;
                if (!picture || picture.localName !== 'picture') { return false; }
                for (var source = picture.firstElementChild; source && source !== image; source = source.nextElementSibling) {
                    if (source.localName === 'source' && (source.getAttribute('srcset') || '').trim()) { return true; }
                }
                return false;
            }
            return Array.from(document.images).some(function(image) {
                if (image.complete || !image.getClientRects().length) { return false; }
                if (!image.currentSrc && !image.getAttribute('src') && !hasResponsiveSource(image)) { return false; }
                var rect = image.getBoundingClientRect();
                if (!overlaps(rect.left, rect.right, 0, captureWidth) || !overlaps(rect.top, rect.bottom, 0, captureHeight)) { return false; }
                var style = getComputedStyle(image);
                if (style.visibility !== 'visible' || style.display === 'none' || parseFloat(style.opacity) === 0) { return false; }
                var state = image.parentElement ? stateOf(image.parentElement) : root;
                return !state.hidden && overlaps(rect.left, rect.right, state.left, state.right) &&
                    overlaps(rect.top, rect.bottom, state.top, state.bottom);
            });
        })(\(captureWidth), \(captureHeight))
        """
    }
}

/// Reports the images a snapshot would capture (architecture review 2026-11,
/// `web-content-rendering#3`): the ones that did not load, broken (`naturalWidth` 0 once complete)
/// or not complete yet, and the `cid:` source of every one, loaded or not. Only images that show in
/// the capture area are reported: with a source (`src`, `srcset`, or a `picture` source;
/// lazy-loader markup with only `data-src` asks for nothing), with no ancestor of opacity 0, not
/// hidden, and inside the first `captureHeight` points of the view at its `captureWidth`. An image that did not load is reported as
/// `scheme://host/` for http(s), which is all `HTMLPreviewSnapshotImageOutcome` needs to know
/// whether it was blocked on purpose, and as its scheme otherwise (a `data:` URL can be megabytes).
/// A `cid:` image the app could not supply loads as the scheme handler's transparent stand-in, so
/// it is not among those; its source is reported so that `CIDSchemeHandler`'s record of it counts
/// only if it is in the capture. Each list holds at most 256 entries, past which the outcome is
/// truncated and reads as incomplete. Broken images have a 2×2 point floor after clipping; pending
/// images do not, because a dimensionless image may grow into the capture when it loads.
enum HTMLPreviewSnapshotImageOutcomeScript {
    static func script(captureWidth: CGFloat, captureHeight: CGFloat) -> String {
        """
        (function(captureWidth, captureHeight) {
            var limit = 256;
            var outcome = { incomplete: [], cids: [], pending: false, truncated: false };
            function push(list, value) {
                if (list.length >= limit) { outcome.truncated = true; return; }
                list.push(value);
            }
            function schemeOf(source) {
                var colon = source.indexOf(':');
                return colon < 0 ? '' : source.slice(0, colon + 1).toLowerCase();
            }
            // Each element's state (whether it or an ancestor is transparent, and the rect its
            // clipping ancestors and itself leave visible) is worked out once and kept, top down
            // from the nearest element already known, so a deep tree of many images costs each
            // element one style read and one rect read. Read per image up its ancestors, 2,000
            // images 300 levels deep took 1.8 s, and 5,000 at 500 levels took 12 s, past the
            // render's timeout (measured on macOS in review).
            var states = new Map();
            var rootState = { transparent: false, left: -Infinity, top: -Infinity, right: Infinity, bottom: Infinity };
            function stateOf(element) {
                var chain = [];
                var node = element;
                while (node && node.nodeType === 1 && !states.has(node)) {
                    chain.push(node);
                    node = node.parentElement;
                }
                var state = (node && states.has(node)) ? states.get(node) : rootState;
                for (var index = chain.length - 1; index >= 0; index--) {
                    var current = chain[index];
                    var currentStyle = window.getComputedStyle(current);
                    var next = {
                        transparent: state.transparent || parseFloat(currentStyle.opacity) === 0,
                        left: state.left, top: state.top, right: state.right, bottom: state.bottom
                    };
                    if (!next.transparent && (currentStyle.overflowX !== 'visible' || currentStyle.overflowY !== 'visible')) {
                        var clip = current.getBoundingClientRect();
                        if (currentStyle.overflowX !== 'visible') {
                            next.left = Math.max(next.left, clip.left);
                            next.right = Math.min(next.right, clip.right);
                        }
                        if (currentStyle.overflowY !== 'visible') {
                            next.top = Math.max(next.top, clip.top);
                            next.bottom = Math.min(next.bottom, clip.bottom);
                        }
                    }
                    states.set(current, next);
                    state = next;
                }
                return state;
            }
            function isInCapture(left, top, right, bottom) {
                if (right - left <= 2 || bottom - top <= 2) { return false; }
                if (bottom <= 0 || top >= captureHeight) { return false; }
                if (right <= 0 || left >= captureWidth) { return false; }
                return true;
            }
            var images = document.images;
            for (var i = 0; i < images.length; i++) {
                var image = images[i];
                if (!image.getAttribute('src') && !image.currentSrc) { continue; }
                // The image's own rect first: one outside the capture reads no ancestor.
                var rect = image.getBoundingClientRect();
                if (!isInCapture(rect.left, rect.top, rect.right, rect.bottom)) { continue; }
                var style = window.getComputedStyle(image);
                if (style.visibility === 'hidden' || style.display === 'none' || parseFloat(style.opacity) === 0) { continue; }
                var parentState = image.parentElement ? stateOf(image.parentElement) : rootState;
                if (parentState.transparent) { continue; }
                if (!isInCapture(
                    Math.max(rect.left, parentState.left),
                    Math.max(rect.top, parentState.top),
                    Math.min(rect.right, parentState.right),
                    Math.min(rect.bottom, parentState.bottom)
                )) { continue; }
                var source = image.currentSrc || image.src;
                var scheme = schemeOf(source);
                if (scheme === 'cid:') { push(outcome.cids, source.length <= 2048 ? source : 'cid:'); }
                if (image.complete && image.naturalWidth !== 0) { continue; }
                if (scheme === 'http:' || scheme === 'https:') {
                    var origin = scheme + '//';
                    try { origin = scheme + '//' + new URL(source).host + '/'; } catch (error) {}
                    push(outcome.incomplete, origin);
                } else {
                    push(outcome.incomplete, scheme);
                }
            }
            outcome.pending = \(HTMLPreviewSnapshotPendingImageScript.script(captureWidth: "captureWidth", captureHeight: "captureHeight"));
            return outcome;
        })(\(Int(captureWidth.rounded())), \(Int(captureHeight.rounded())));
        """
    }
}

/// What `HTMLPreviewSnapshotImageOutcomeScript` found, and whether it makes the capture complete.
struct HTMLPreviewSnapshotImageOutcome: Equatable, Sendable {
    /// One entry for each image in the capture that did not load: `scheme://host/` for http(s),
    /// its scheme otherwise.
    let incompleteSources: [String]
    /// The `cid:` source of each image in the capture, loaded or not.
    let capturedCIDSources: [String]
    /// A list reached the script's limit, so the outcome is not known whole.
    let isTruncated: Bool
    let hasPendingImages: Bool

    init(incompleteSources: [String], capturedCIDSources: [String], isTruncated: Bool, hasPendingImages: Bool = false) {
        self.incompleteSources = incompleteSources
        self.capturedCIDSources = capturedCIDSources
        self.isTruncated = isTruncated
        self.hasPendingImages = hasPendingImages
    }

    /// Reads the script's result; nil for anything else, which the caller reads as incomplete.
    init?(scriptResult: Any?) {
        guard let dictionary = scriptResult as? [String: Any],
              let incomplete = dictionary["incomplete"] as? [String],
              let cids = dictionary["cids"] as? [String] else {
            return nil
        }
        self.init(
            incompleteSources: incomplete,
            capturedCIDSources: cids,
            isTruncated: (dictionary["truncated"] as? Bool) ?? true,
            hasPendingImages: (dictionary["pending"] as? Bool) ?? false
        )
    }

    /// Whether an image that did not load was on a host an email's web content is not to reach: a
    /// private, loopback, link-local, single-label or otherwise reserved one, as
    /// `PrivateNetworkAddressDetector` reads it (the same predicate a rule list refusing such
    /// loads is built from), or any IPv6 literal, which the rule list refuses whole
    /// (`EmailWebContentNetworkRuleSource.ipv6LiteralFilter`) where the detector refuses only the
    /// private ones: counted, `https://[2606:4700::1111]/` kept its card off disk for good. Such an
    /// image does not load at a later render either, so counting it kept the card off disk for
    /// good and rendered it again every ten minutes: a NAS or router notification, or any mail with
    /// an image on such a host. Any blocking of image loads in the snapshot web view (a rule list,
    /// an image-consent gate) must be answered here too, or every card it blocks is incomplete.
    ///
    /// Not covered: a public image that redirects to a blocked host. The probe sees the URL the
    /// page asked for, never where it was redirected, so such an image is counted and its card is
    /// rendered again whenever its memory-only entry lapses. Only a sender, or a host the sender
    /// chose, makes one.
    static func isBlockedOnPurpose(_ source: String) -> Bool {
        guard let url = URL(string: source),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return false
        }
        // The script reports `scheme://host/`, with no user info, so a bracket right after the
        // scheme's slashes is an IPv6 literal, as it is for the rule list's filter.
        if source.dropFirst(scheme.count).hasPrefix("://[") {
            return true
        }
        return PrivateNetworkAddressDetector.isPrivateOrReserved(url)
    }

    /// Whether a later render could load an image that did not load in this one, so that it keeps
    /// the card incomplete: an http(s) image on a host the web content may reach. A `data:` image
    /// is its own bytes, which do not decode at a later render either, and the web view loads no
    /// other scheme from the network; a `cid:` image is counted by `capturedCIDSources` and the
    /// scheme handler's record, never here. Counted, a corrupt `data:` image kept its card off
    /// disk for good.
    static func couldLoadAtALaterRender(_ source: String) -> Bool {
        let scheme = source.prefix { $0 != ":" }.lowercased()
        guard scheme == "http" || scheme == "https" else { return false }
        return !isBlockedOnPurpose(source)
    }

    /// Complete when no image in the capture that did not load could load at a later render
    /// (`couldLoadAtALaterRender`) and no `cid:` image in the capture is one the scheme handler
    /// could not supply for now (`CIDSchemeHandler.unavailableContentIDs`).
    func isComplete(unavailableContentIDs: Set<String>) -> Bool {
        guard !isTruncated, !hasPendingImages else { return false }
        if incompleteSources.contains(where: Self.couldLoadAtALaterRender) {
            return false
        }
        return !capturedCIDSources.contains { source in
            guard let contentID = CIDSchemeHandler.normalizedContentID(fromSource: source) else {
                return false
            }
            return unavailableContentIDs.contains(contentID)
        }
    }
}

enum HTMLPreviewSnapshotHeightMeasurementScript {
    static func script(scale: CGFloat) -> String {
        """
        (function() {
            var heights = [];
            function push(value) {
                if (typeof value === 'number' && isFinite(value) && value > 0) {
                    heights.push(value);
                }
            }

            var wrapper = document.querySelector('.scale-wrapper');
            if (wrapper) {
                push(wrapper.getBoundingClientRect().height);
                push(wrapper.scrollHeight * \(scale));
                push(wrapper.offsetHeight * \(scale));
            }

            function pushContentBounds(root) {
                if (!root) { return; }

                var rootRect = root.getBoundingClientRect();
                var range = document.createRange();
                range.selectNodeContents(root);
                var rects = range.getClientRects();
                for (var i = 0; i < rects.length; i++) {
                    push(rects[i].bottom - rootRect.top);
                }

                var elements = root.querySelectorAll('*');
                for (var j = 0; j < elements.length; j++) {
                    var rect = elements[j].getBoundingClientRect();
                    if (rect.width > 0 || rect.height > 0) {
                        push(rect.bottom - rootRect.top);
                    }
                }
            }

            pushContentBounds(document.body);

            return heights.length ? Math.ceil(Math.max.apply(null, heights)) : 0;
        })();
        """
    }
}
