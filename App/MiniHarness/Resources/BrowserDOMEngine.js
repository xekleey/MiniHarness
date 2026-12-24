// MiniHarness Browser DOM & Readability Engine
// Injected once per document strictly inside WKContentWorld.defaultClient via WKUserScript.
// Design invariants:
// - Zero DOM attribute mutation: element handles live strictly in an isolated in-memory Map.
// - Zero WKScriptMessageHandler bridges exposed to page scripts.
// - Supports Shadow DOM, same-origin iframes, modal detection, viewport-first occlusion filtering,
//   and official Mozilla Readability -> Markdown extraction.
(function () {
  if (globalThis.__mhBrowser) {
    return;
  }

  const refStore = new Map();

  const SKIP_TAGS = new Set([
    "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "SVG", "META", "LINK",
    "HEAD", "TITLE", "BR", "WBR", "PARAM", "SOURCE", "TRACK"
  ]);

  const NATIVE_INTERACTIVE = new Set([
    "A", "BUTTON", "INPUT", "TEXTAREA", "SELECT", "SUMMARY"
  ]);

  const INTERACTIVE_ROLES = new Set([
    "button", "link", "textbox", "searchbox", "checkbox", "radio", "switch",
    "combobox", "menuitem", "menuitemcheckbox", "menuitemradio", "tab",
    "option", "slider", "spinbutton", "treeitem"
  ]);

  const SEMANTIC_CONTAINERS = new Set([
    "MAIN", "ARTICLE", "FORM", "NAV", "ASIDE", "DIALOG", "TABLE", "UL", "OL"
  ]);

  const STATUS_ROLES = new Set(["alert", "status", "log", "dialog", "alertdialog"]);

  // MARK: - Visibility, Occlusion & Shadow/Iframe Helpers

  function getWindow(el) {
    return el && el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;
  }

  function isStyleVisible(el) {
    if (!el || el.nodeType !== 1 || SKIP_TAGS.has(el.tagName)) return false;
    if (el.hidden || el.getAttribute("aria-hidden") === "true") return false;
    const win = getWindow(el);
    const st = win.getComputedStyle(el);
    if (!st || st.display === "none" || st.visibility === "hidden" || parseFloat(st.opacity) === 0) {
      return false;
    }
    return true;
  }

  function hasNonZeroBox(el) {
    const r = el.getBoundingClientRect();
    return r.width >= 2 && r.height >= 2;
  }

  function rectIntersectsViewport(rect, margin) {
    const vh = window.innerHeight || 800;
    const vw = window.innerWidth || 1280;
    return rect.bottom >= -margin && rect.top <= vh + margin && rect.right >= -margin && rect.left <= vw + margin;
  }

  function isExposedAtCenter(el, rect) {
    const vw = window.innerWidth || 1280;
    const vh = window.innerHeight || 800;
    const left = Math.max(0, rect.left);
    const right = Math.min(vw - 1, rect.right);
    const top = Math.max(0, rect.top);
    const bottom = Math.min(vh - 1, rect.bottom);
    if (right <= left || bottom <= top) {
      // Element is outside current viewport (only checked in viewport mode).
      return false;
    }
    const cx = left + (right - left) / 2;
    const cy = top + (bottom - top) / 2;
    const root = typeof el.getRootNode === "function" ? el.getRootNode() : el.ownerDocument;
    const hit = root && typeof root.elementFromPoint === "function"
      ? root.elementFromPoint(cx, cy)
      : (el.ownerDocument ? el.ownerDocument.elementFromPoint(cx, cy) : null);
    if (!hit) return true;
    if (hit === el || el.contains(hit) || hit.contains(el)) return true;
    // Associated <label> wrapping or targeting an <input>.
    if (hit.tagName === "LABEL" && hit.control === el) return true;
    if (el.labels && Array.from(el.labels).some(l => l === hit || l.contains(hit))) return true;
    return false;
  }

  function isInteractiveElement(el) {
    const tag = el.tagName;
    if (NATIVE_INTERACTIVE.has(tag)) {
      if (tag === "INPUT" && (el.type || "").toLowerCase() === "hidden") return false;
      if (tag === "A" && !el.hasAttribute("href") && !el.hasAttribute("onclick") && (el.getAttribute("role") || "").toLowerCase() !== "button") {
        // Bare anchor without href/handler: check cursor below.
      } else {
        return true;
      }
    }
    const role = (el.getAttribute("role") || "").toLowerCase();
    if (INTERACTIVE_ROLES.has(role)) return true;
    if (el.isContentEditable || el.hasAttribute("onclick")) return true;
    const tabIndex = el.getAttribute("tabindex");
    if (tabIndex !== null && parseInt(tabIndex, 10) >= 0) return true;

    // Detect modern JS-delegated clickable controls styled with cursor: pointer.
    const win = getWindow(el);
    const st = win.getComputedStyle(el);
    if (st && st.cursor === "pointer") {
      // Avoid flagging inherited pointer on huge layout wrappers or body.
      const parentSt = el.parentElement ? win.getComputedStyle(el.parentElement) : null;
      if (!parentSt || parentSt.cursor !== "pointer") {
        const rect = el.getBoundingClientRect();
        const isReasonableControl = rect.width <= (window.innerWidth * 0.92) && rect.height <= 260;
        if (isReasonableControl && rect.width >= 8 && rect.height >= 8) {
          return true;
        }
      }
    }
    return false;
  }

  function hasNestedInteractiveDescendant(el) {
    const q = el.querySelectorAll("a[href], button, input:not([type='hidden']), textarea, select, [role='button'], [role='link'], [role='textbox'], [tabindex]");
    for (let i = 0; i < q.length; i++) {
      const child = q[i];
      if (child !== el && isStyleVisible(child) && hasNonZeroBox(child)) {
        return true;
      }
    }
    return false;
  }

  function accessibleLabel(el) {
    const ariaLabel = (el.getAttribute("aria-label") || "").trim();
    if (ariaLabel) return collapseSpaces(ariaLabel).slice(0, 100);

    const labelledBy = (el.getAttribute("aria-labelledby") || "").trim();
    if (labelledBy && el.ownerDocument) {
      const parts = labelledBy.split(/\s+/)
        .map(id => el.ownerDocument.getElementById(id))
        .filter(Boolean)
        .map(n => collapseSpaces(n.innerText || n.textContent || ""))
        .filter(Boolean);
      if (parts.length) return parts.join(" ").slice(0, 100);
    }

    if (el.tagName === "INPUT" || el.tagName === "TEXTAREA" || el.tagName === "SELECT") {
      if (el.labels && el.labels.length > 0) {
        const lbl = Array.from(el.labels)
          .map(l => collapseSpaces(l.innerText || l.textContent || ""))
          .filter(Boolean)
          .join(" ");
        if (lbl) return lbl.slice(0, 100);
      }
      const ph = (el.getAttribute("placeholder") || el.getAttribute("title") || el.getAttribute("name") || "").trim();
      if (ph) return collapseSpaces(ph).slice(0, 100);
    }

    const titleAttr = (el.getAttribute("title") || el.getAttribute("alt") || "").trim();
    const text = collapseSpaces(el.innerText || el.textContent || "");
    if (text) return text.slice(0, 100);
    if (titleAttr) return collapseSpaces(titleAttr).slice(0, 100);

    const img = el.querySelector("img[alt]");
    if (img) {
      const alt = (img.getAttribute("alt") || "").trim();
      if (alt) return collapseSpaces(alt).slice(0, 100);
    }
    return "";
  }

  function roleName(el) {
    const explicit = (el.getAttribute("role") || "").toLowerCase();
    if (explicit) return explicit;
    switch (el.tagName) {
      case "A": return "link";
      case "BUTTON": return "button";
      case "TEXTAREA": return "textarea";
      case "SELECT": return "select";
      case "INPUT": return "input:" + ((el.type || "text").toLowerCase());
      case "SUMMARY": return "summary";
      default:
        return el.isContentEditable ? "textbox" : "clickable";
    }
  }

  function collapseSpaces(str) {
    return String(str || "").replace(/\s+/g, " ").trim();
  }

  function directOwnText(el) {
    let out = "";
    for (let i = 0; i < el.childNodes.length; i++) {
      const n = el.childNodes[i];
      if (n.nodeType === 3) {
        out += " " + (n.nodeValue || "");
      }
    }
    return collapseSpaces(out);
  }

  // Deep CSS selector lookup piercing open Shadow DOMs.
  function deepQuerySelector(selector, root) {
    const start = root || document;
    try {
      const direct = start.querySelector(selector);
      if (direct) return direct;
    } catch (e) {
      throw new Error('Invalid CSS selector "' + selector + '": ' + e.message);
    }
    const walker = document.createTreeWalker(start === document ? (document.documentElement || document) : start, NodeFilter.SHOW_ELEMENT);
    let node = walker.nextNode();
    while (node) {
      if (node.shadowRoot) {
        const hit = deepQuerySelector(selector, node.shadowRoot);
        if (hit) return hit;
      }
      if (node.tagName === "IFRAME") {
        try {
          if (node.contentDocument) {
            const hit = deepQuerySelector(selector, node.contentDocument);
            if (hit) return hit;
          }
        } catch (_) {}
      }
      node = walker.nextNode();
    }
    return null;
  }

  function resolveTarget(ref, selector, coordX, coordY) {
    if (ref && typeof ref === "string" && ref.trim().length > 0) {
      const normalized = ref.replace(/^@/, "").trim();
      const entry = refStore.get(normalized);
      if (!entry) {
        return { error: "stale_ref", message: "Unknown ref @" + normalized + ". Run snapshot to refresh refs." };
      }
      if (!entry.el || !entry.el.isConnected) {
        return { error: "stale_ref", message: "Ref @" + normalized + " is no longer in the DOM. Run snapshot to refresh refs." };
      }
      return { el: entry.el };
    }
    if (selector && typeof selector === "string" && selector.trim().length > 0) {
      try {
        const found = deepQuerySelector(selector.trim(), document);
        if (found) return { el: found };
        return { error: "element_not_found", message: 'No element matches selector "' + selector + '".' };
      } catch (e) {
        return { error: "invalid_selector", message: e.message };
      }
    }
    if (typeof coordX === "number" && typeof coordY === "number") {
      const hit = document.elementFromPoint(coordX, coordY);
      if (hit) return { el: hit };
      return { error: "element_not_found", message: "No element at (" + coordX + ", " + coordY + ")." };
    }
    return { error: "invalid_arguments", message: "No target ref, selector, or coordinates provided." };
  }

  // MARK: - Modal Detection

  function findActiveModal() {
    const candidates = [];
    const dialogs = document.querySelectorAll('dialog[open], [aria-modal="true"], [role="dialog"], [role="alertdialog"]');
    for (let i = 0; i < dialogs.length; i++) {
      const d = dialogs[i];
      if (!isStyleVisible(d) || !hasNonZeroBox(d)) continue;
      const r = d.getBoundingClientRect();
      if (r.width >= 120 && r.height >= 60 && rectIntersectsViewport(r, 0)) {
        const z = parseInt(window.getComputedStyle(d).zIndex, 10) || 0;
        candidates.push({ el: d, z });
      }
    }
    if (candidates.length === 0) return null;
    candidates.sort((a, b) => b.z - a.z);
    return candidates[0].el;
  }

  // MARK: - Viewport-First Semantic Snapshot (Zero DOM Mutation)

  function snapshot(scope) {
    const mode = scope === "full" ? "full" : "viewport";
    const MAX_LINES = mode === "full" ? 260 : 150;
    const MAX_CHARS = mode === "full" ? 14000 : 7500;

    refStore.clear();
    let refCounter = 0;
    const lines = [];
    let charCount = 0;
    const seenTextKeys = new Set();

    function pushLine(line) {
      if (lines.length >= MAX_LINES || charCount >= MAX_CHARS) return false;
      lines.push(line);
      charCount += line.length + 1;
      return true;
    }

    function registerRef(el) {
      refCounter += 1;
      const id = "e" + refCounter;
      refStore.set(id, { el, doc: el.ownerDocument || document });
      return id;
    }

    function formatInteractiveLine(el, indentLevel) {
      const ref = registerRef(el);
      const pad = "  ".repeat(Math.min(indentLevel, 4));
      const label = accessibleLabel(el);
      let line = pad + "- " + roleName(el);
      if (label) line += ' "' + label.replace(/"/g, "'") + '"';
      line += " [" + ref + "]";

      const tag = el.tagName;
      if (tag === "INPUT" || tag === "TEXTAREA") {
        const t = (el.type || "").toLowerCase();
        if (t === "checkbox" || t === "radio") {
          line += el.checked ? " checked" : " unchecked";
        } else if (el.value) {
          const val = t === "password" ? "••••" : String(el.value).slice(0, 60);
          line += ' value="' + val.replace(/"/g, "'") + '"';
        }
      } else if (tag === "SELECT") {
        const selected = el.options && el.selectedIndex >= 0 ? el.options[el.selectedIndex] : null;
        if (selected) {
          line += ' selected="' + collapseSpaces(selected.text).slice(0, 50).replace(/"/g, "'") + '"';
        }
        const optCount = el.options ? el.options.length : 0;
        if (optCount > 0) {
          const preview = Array.from(el.options).slice(0, 6).map(o => collapseSpaces(o.text)).filter(Boolean).join(" | ");
          line += " options=(" + preview + (optCount > 6 ? " …+" + (optCount - 6) : "") + ")";
        }
      }

      if (el.disabled || el.getAttribute("aria-disabled") === "true") line += " disabled";
      if (el.getAttribute("aria-expanded") === "true") line += " expanded";
      if (el.getAttribute("aria-expanded") === "false") line += " collapsed";
      if (tag === "A" && el.href && !el.href.startsWith("javascript:")) {
        line += ' href="' + el.href.slice(0, 110) + '"';
      }
      return line;
    }

    function visit(node, semanticDepth, inViewportOnly) {
      if (!node || lines.length >= MAX_LINES || charCount >= MAX_CHARS) return;
      if (node.nodeType !== 1) return;
      if (!isStyleVisible(node)) return;

      const tag = node.tagName;
      const rect = node.getBoundingClientRect();

      // Skip zero-sized leaf elements unless they have shadowRoot or overflow visible children.
      const hasShadow = Boolean(node.shadowRoot);
      const isZero = rect.width < 2 || rect.height < 2;
      if (isZero && !hasShadow && node.children.length === 0) return;

      // In viewport mode, skip subtrees completely outside viewport buffer when clipping or leaf.
      if (inViewportOnly && !isZero && !rectIntersectsViewport(rect, 180)) {
        const st = getWindow(node).getComputedStyle(node);
        const clips = st && (st.overflow === "hidden" || st.overflow === "clip" || st.overflowY === "hidden" || st.overflowY === "scroll" || st.overflowY === "auto");
        if (clips || node.children.length === 0) return;
      }

      // Same-origin iframe traversal.
      if (tag === "IFRAME") {
        try {
          if (node.contentDocument && node.contentDocument.body) {
            pushLine("  ".repeat(Math.min(semanticDepth, 4)) + "[iframe " + (node.title || node.src || "embedded").slice(0, 80) + "]");
            visitChildren(node.contentDocument.body, semanticDepth + 1, inViewportOnly);
          }
        } catch (_) {
          pushLine("  ".repeat(Math.min(semanticDepth, 4)) + "[iframe cross-origin: " + (node.src || "").slice(0, 90) + "]");
        }
        return;
      }

      // Headings
      if (/^H[1-6]$/.test(tag)) {
        if (!inViewportOnly || rectIntersectsViewport(rect, 180)) {
          const txt = collapseSpaces(node.innerText || node.textContent || "");
          if (txt) {
            const key = "h:" + txt.slice(0, 80);
            if (!seenTextKeys.has(key)) {
              seenTextKeys.add(key);
              pushLine("  ".repeat(Math.min(semanticDepth, 4)) + "[" + tag.toLowerCase() + "] " + txt.slice(0, 120));
            }
          }
        }
        // Headings sometimes contain links/buttons; still inspect interactive descendants.
        if (!hasNestedInteractiveDescendant(node)) return;
      }

      // Interactive elements
      if (isInteractiveElement(node)) {
        const visibleEnough = !isZero && (!inViewportOnly || (rectIntersectsViewport(rect, 120) && (rectIntersectsViewport(rect, 0) ? isExposedAtCenter(node, rect) : true)));
        if (visibleEnough) {
          pushLine(formatInteractiveLine(node, semanticDepth));
        }
        // Critical: do NOT drop nested interactive controls inside composite containers (cards, modals, tabs).
        if (hasShadow || hasNestedInteractiveDescendant(node)) {
          visitChildren(node, semanticDepth + 1, inViewportOnly);
        }
        return;
      }

      // Status / alert banners or concise non-interactive context text (prices, errors, captions)
      const role = (node.getAttribute("role") || "").toLowerCase();
      if (STATUS_ROLES.has(role) && (!inViewportOnly || rectIntersectsViewport(rect, 120))) {
        const alertText = collapseSpaces(node.innerText || "");
        if (alertText && alertText.length <= 200) {
          const key = "r:" + alertText.slice(0, 80);
          if (!seenTextKeys.has(key)) {
            seenTextKeys.add(key);
            pushLine("  ".repeat(Math.min(semanticDepth, 4)) + "[" + role + "] " + alertText);
          }
        }
      } else if (!inViewportOnly || rectIntersectsViewport(rect, 140)) {
        // Avoid duplicating text from <label> elements already surfaced on their associated control.
        const isBoundLabel = tag === "LABEL" && Boolean(node.control);
        if (!isBoundLabel) {
          const own = directOwnText(node);
          if (own.length >= 2 && own.length <= 140) {
            const key = "t:" + own.slice(0, 80);
            if (!seenTextKeys.has(key)) {
              seenTextKeys.add(key);
              pushLine("  ".repeat(Math.min(semanticDepth, 4)) + own.slice(0, 120));
            }
          }
        }
      }

      // Semantic container folding: only real semantic landmarks/groups increase indentation.
      const isSemanticContainer = SEMANTIC_CONTAINERS.has(tag) || (tag === "SECTION" && Boolean(node.getAttribute("aria-label")));
      let nextDepth = semanticDepth;
      if (isSemanticContainer) {
        const containerLabel = (node.getAttribute("aria-label") || "").trim();
        if (containerLabel && (!inViewportOnly || rectIntersectsViewport(rect, 180))) {
          pushLine("  ".repeat(Math.min(semanticDepth, 4)) + "[" + tag.toLowerCase() + ' "' + containerLabel.slice(0, 60) + '"]');
        }
        nextDepth = Math.min(semanticDepth + 1, 4);
      }

      visitChildren(node, nextDepth, inViewportOnly);
    }

    function visitChildren(node, depth, inViewportOnly) {
      if (node.shadowRoot) {
        const shadowKids = node.shadowRoot.children;
        for (let i = 0; i < shadowKids.length && lines.length < MAX_LINES && charCount < MAX_CHARS; i++) {
          visit(shadowKids[i], depth, inViewportOnly);
        }
      }
      const kids = node.children;
      for (let i = 0; i < kids.length && lines.length < MAX_LINES && charCount < MAX_CHARS; i++) {
        visit(kids[i], depth, inViewportOnly);
      }
    }

    const activeModal = findActiveModal();
    if (activeModal) {
      pushLine("[Active Modal]");
      visit(activeModal, 1, mode === "viewport");
    } else if (document.body) {
      visit(document.body, 0, mode === "viewport");
    }

    const scrollY = Math.round(window.scrollY || 0);
    const docHeight = document.documentElement ? document.documentElement.scrollHeight : 0;
    const vh = window.innerHeight || 800;
    const belowFold = Math.max(0, docHeight - (scrollY + vh));

    const header = "[Page] " + (document.title || "(untitled)") + " (" + location.href + ")";
    const meta = "Viewport: " + window.innerWidth + "x" + vh +
      " | Scroll: " + scrollY + "/" + docHeight +
      " | Scope: " + mode +
      " | Refs: " + refCounter +
      (activeModal ? " | Modal: active" : "");

    const bodyLines = lines.length ? lines : ["(no visible elements detected in current " + mode + ")"];
    if (mode === "viewport" && belowFold > 120) {
      bodyLines.push("");
      bodyLines.push("[More content below: ~" + belowFold + "px — use scroll(down) or snapshot(scope='full')]");
    }
    if (lines.length >= MAX_LINES || charCount >= MAX_CHARS) {
      bodyLines.push("[Snapshot budget reached; scroll or target a narrower section if needed]");
    }

    return JSON.stringify({
      ok: true,
      title: document.title || "",
      url: location.href || "",
      refCount: refCounter,
      hasModal: Boolean(activeModal),
      viewport: { width: window.innerWidth, height: vh },
      scroll: { y: scrollY, height: docHeight, belowFold: belowFold },
      snapshot: [header, meta, ""].concat(bodyLines).join("\n")
    });
  }

  // MARK: - Mozilla Readability + Structured HTML -> Markdown

  function resolveHref(href) {
    if (!href) return "";
    const trimmed = href.trim();
    if (!trimmed || trimmed.startsWith("#") || /^javascript:/i.test(trimmed)) return "";
    try {
      return new URL(trimmed, document.baseURI).href;
    } catch (_) {
      return trimmed;
    }
  }

  function inlineMarkdown(node) {
    if (!node) return "";
    if (node.nodeType === 3) return (node.nodeValue || "").replace(/\s+/g, " ");
    if (node.nodeType !== 1) return "";
    const tag = node.tagName;
    if (tag === "BR") return "\n";
    if (SKIP_TAGS.has(tag)) return "";
    if (tag === "CODE") {
      const t = (node.textContent || "").trim();
      return t ? "`" + t.replace(/`/g, "\\`") + "`" : "";
    }
    if (tag === "A") {
      const label = Array.from(node.childNodes).map(inlineMarkdown).join("").trim();
      if (!label) return "";
      const url = resolveHref(node.getAttribute("href"));
      return url ? "[" + label + "](" + url + ")" : label;
    }
    if (tag === "STRONG" || tag === "B") {
      const inner = Array.from(node.childNodes).map(inlineMarkdown).join("").trim();
      return inner ? "**" + inner + "**" : "";
    }
    if (tag === "EM" || tag === "I") {
      const inner = Array.from(node.childNodes).map(inlineMarkdown).join("").trim();
      return inner ? "*" + inner + "*" : "";
    }
    if (tag === "IMG") {
      const alt = (node.getAttribute("alt") || "").trim();
      return alt ? "[Image: " + alt + "]" : "";
    }
    return Array.from(node.childNodes).map(inlineMarkdown).join("");
  }

  function tableToMarkdown(table) {
    const rows = Array.from(table.querySelectorAll("tr")).slice(0, 80);
    if (!rows.length) return "";
    const matrix = rows.map(tr =>
      Array.from(tr.children)
        .filter(c => c.tagName === "TH" || c.tagName === "TD")
        .map(c => inlineMarkdown(c).replace(/\|/g, "\\|").replace(/\n/g, " ").trim())
    ).filter(r => r.length > 0);
    if (!matrix.length) return "";
    const cols = Math.max(...matrix.map(r => r.length));
    const padRow = r => {
      const out = r.slice(0, cols);
      while (out.length < cols) out.push("");
      return "| " + out.join(" | ") + " |";
    };
    const out = [padRow(matrix[0]), "| " + Array(cols).fill("---").join(" | ") + " |"];
    for (let i = 1; i < matrix.length; i++) out.push(padRow(matrix[i]));
    return "\n\n" + out.join("\n") + "\n\n";
  }

  function htmlNodeToMarkdown(node, listDepth) {
    if (!node) return "";
    if (node.nodeType === 3) return (node.nodeValue || "").replace(/\s+/g, " ");
    if (node.nodeType !== 1) return "";
    const tag = node.tagName;
    if (SKIP_TAGS.has(tag)) return "";

    if (/^H[1-6]$/.test(tag)) {
      const level = parseInt(tag.charAt(1), 10);
      const text = inlineMarkdown(node).trim();
      return text ? "\n\n" + "#".repeat(level) + " " + text + "\n\n" : "";
    }
    if (tag === "PRE") {
      const codeEl = node.querySelector("code");
      const cls = codeEl && typeof codeEl.className === "string" ? codeEl.className : (typeof node.className === "string" ? node.className : "");
      const langMatch = cls.match(/(?:language-|lang-)([a-zA-Z0-9_+-]+)/);
      const lang = langMatch ? langMatch[1] : "";
      const raw = (codeEl ? codeEl.textContent : node.textContent) || "";
      return "\n\n```" + lang + "\n" + raw.replace(/^\n+|\n+$/g, "") + "\n```\n\n";
    }
    if (tag === "BLOCKQUOTE") {
      const body = Array.from(node.childNodes).map(c => htmlNodeToMarkdown(c, listDepth)).join("").trim();
      return body ? "\n\n" + body.split("\n").map(l => "> " + l).join("\n") + "\n\n" : "";
    }
    if (tag === "UL" || tag === "OL") {
      const items = Array.from(node.children).filter(c => c.tagName === "LI");
      const out = [];
      for (let i = 0; i < items.length; i++) {
        const prefix = tag === "OL" ? (i + 1) + ". " : "- ";
        const indent = "  ".repeat(listDepth);
        const content = Array.from(items[i].childNodes).map(c => htmlNodeToMarkdown(c, listDepth + 1)).join("").trim();
        if (content) out.push(indent + prefix + content.replace(/\n{2,}/g, "\n" + indent + "  "));
      }
      return out.length ? "\n\n" + out.join("\n") + "\n\n" : "";
    }
    if (tag === "TABLE") return tableToMarkdown(node);
    if (tag === "P") {
      const text = inlineMarkdown(node).trim();
      return text ? "\n\n" + text + "\n\n" : "";
    }
    if (tag === "HR") return "\n\n---\n\n";
    if (tag === "A" || tag === "CODE" || tag === "STRONG" || tag === "B" || tag === "EM" || tag === "I" || tag === "IMG") {
      return inlineMarkdown(node);
    }

    const blockTags = new Set(["DIV", "SECTION", "ARTICLE", "MAIN", "HEADER", "FIGURE", "FIGCAPTION", "DL", "DT", "DD"]);
    const inner = Array.from(node.childNodes).map(c => htmlNodeToMarkdown(c, listDepth)).join("");
    return blockTags.has(tag) ? "\n" + inner + "\n" : inner;
  }

  function cleanMarkdown(md) {
    return md
      .replace(/\r\n/g, "\n")
      .replace(/[ \t]+\n/g, "\n")
      .replace(/\n{3,}/g, "\n\n")
      .trim();
  }

  function read(maxChars) {
    const limit = typeof maxChars === "number" && maxChars >= 512 ? Math.min(maxChars, 64000) : 20000;
    let title = document.title || "";
    let byline = "";
    let source = "fallback";
    let md = "";

    if (typeof Readability === "function") {
      try {
        const cloned = document.cloneNode(true);
        const parsed = new Readability(cloned, { charThreshold: 120 }).parse();
        if (parsed && parsed.content) {
          title = parsed.title || title;
          byline = parsed.byline || "";
          const container = document.createElement("div");
          container.innerHTML = parsed.content;
          md = cleanMarkdown(htmlNodeToMarkdown(container, 0));
          if (!md && parsed.textContent) {
            md = cleanMarkdown(parsed.textContent);
          }
          if (md) source = "mozilla_readability";
        }
      } catch (_) {
        // Fall through to clean DOM root extraction.
      }
    }

    if (!md) {
      const fallbackRoot = document.querySelector("article, main, [role='main']") || document.body;
      if (fallbackRoot) {
        md = cleanMarkdown(htmlNodeToMarkdown(fallbackRoot, 0));
        if (!md) {
          md = cleanMarkdown(fallbackRoot.innerText || "");
        }
      }
    }

    if (byline && md && !md.startsWith("By ")) {
      md = "By " + byline + "\n\n" + md;
    }

    const truncated = md.length > limit;
    if (truncated) {
      md = md.slice(0, limit) + "\n\n[Truncated at " + limit + " chars]";
    }

    return JSON.stringify({
      ok: true,
      title: title,
      url: location.href || "",
      source: source,
      truncated: truncated,
      markdown: md
    });
  }

  // MARK: - Interaction Actions

  function click(ref, selector, coordX, coordY) {
    const res = resolveTarget(ref, selector, coordX, coordY);
    if (res.error) return JSON.stringify({ ok: false, errorCode: res.error, error: res.message });
    const el = res.el;
    el.scrollIntoView({ behavior: "instant", block: "center", inline: "center" });
    const rect = el.getBoundingClientRect();
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    const win = getWindow(el);
    const opts = { bubbles: true, cancelable: true, view: win, clientX: cx, clientY: cy };
    el.dispatchEvent(new MouseEvent("pointerdown", opts));
    el.dispatchEvent(new MouseEvent("mousedown", opts));
    if (typeof el.focus === "function") el.focus({ preventScroll: true });
    el.dispatchEvent(new MouseEvent("mouseup", opts));
    el.click();
    const label = accessibleLabel(el).slice(0, 80);
    return JSON.stringify({
      ok: true,
      tag: el.tagName.toLowerCase(),
      label: label,
      url: location.href
    });
  }

  function type(ref, selector, text, clear, submit) {
    const res = resolveTarget(ref, selector, null, null);
    if (res.error) return JSON.stringify({ ok: false, errorCode: res.error, error: res.message });
    const el = res.el;
    el.scrollIntoView({ behavior: "instant", block: "center" });
    if (typeof el.focus === "function") el.focus({ preventScroll: true });

    const shouldClear = clear !== false;
    if (el.isContentEditable) {
      if (shouldClear) {
        el.textContent = "";
      }
      const nextText = shouldClear ? text : (el.textContent || "") + text;
      const inserted = typeof document.execCommand === "function" && document.execCommand("insertText", false, text);
      if (!inserted) {
        el.textContent = nextText;
        el.dispatchEvent(new InputEvent("input", { bubbles: true, data: text, inputType: "insertText" }));
      }
    } else {
      const win = getWindow(el);
      const proto = el.tagName === "TEXTAREA" ? win.HTMLTextAreaElement.prototype : win.HTMLInputElement.prototype;
      const setter = Object.getOwnPropertyDescriptor(proto, "value")?.set;
      const nextVal = shouldClear ? text : String(el.value || "") + text;
      if (setter) {
        setter.call(el, nextVal);
      } else {
        el.value = nextVal;
      }
      el.dispatchEvent(new Event("input", { bubbles: true }));
      el.dispatchEvent(new Event("change", { bubbles: true }));
    }

    if (submit === true) {
      const keyResult = dispatchKeyEvents(el, "Enter");
      if (!keyResult.defaultPrevented && el.form) {
        if (typeof el.form.requestSubmit === "function") {
          el.form.requestSubmit();
        } else {
          el.form.submit();
        }
      }
    }

    return JSON.stringify({
      ok: true,
      tag: el.tagName.toLowerCase(),
      length: text.length,
      cleared: shouldClear,
      submitted: submit === true
    });
  }

  function selectOption(ref, selector, value, label) {
    const res = resolveTarget(ref, selector, null, null);
    if (res.error) return JSON.stringify({ ok: false, errorCode: res.error, error: res.message });
    const el = res.el;
    if (el.tagName !== "SELECT") {
      return JSON.stringify({ ok: false, errorCode: "invalid_target", error: "Target <" + el.tagName.toLowerCase() + "> is not a <select> element." });
    }
    const options = Array.from(el.options || []);
    let match = null;
    if (value && value.length > 0) {
      match = options.find(o => o.value === value);
    }
    if (!match && label && label.length > 0) {
      const target = collapseSpaces(label).toLowerCase();
      match = options.find(o => collapseSpaces(o.text).toLowerCase() === target)
        || options.find(o => collapseSpaces(o.text).toLowerCase().includes(target));
    }
    if (!match) {
      const available = options.slice(0, 10).map(o => o.value + ":" + collapseSpaces(o.text)).join(", ");
      return JSON.stringify({ ok: false, errorCode: "option_not_found", error: "No matching option found. Available: " + available });
    }
    el.value = match.value;
    match.selected = true;
    el.dispatchEvent(new Event("input", { bubbles: true }));
    el.dispatchEvent(new Event("change", { bubbles: true }));
    return JSON.stringify({
      ok: true,
      value: match.value,
      label: collapseSpaces(match.text)
    });
  }

  const KEY_SPECS = {
    enter: { key: "Enter", code: "Enter", keyCode: 13 },
    escape: { key: "Escape", code: "Escape", keyCode: 27 },
    esc: { key: "Escape", code: "Escape", keyCode: 27 },
    tab: { key: "Tab", code: "Tab", keyCode: 9 },
    backspace: { key: "Backspace", code: "Backspace", keyCode: 8 },
    delete: { key: "Delete", code: "Delete", keyCode: 46 },
    space: { key: " ", code: "Space", keyCode: 32 },
    arrowup: { key: "ArrowUp", code: "ArrowUp", keyCode: 38 },
    arrowdown: { key: "ArrowDown", code: "ArrowDown", keyCode: 40 },
    arrowleft: { key: "ArrowLeft", code: "ArrowLeft", keyCode: 37 },
    arrowright: { key: "ArrowRight", code: "ArrowRight", keyCode: 39 },
    home: { key: "Home", code: "Home", keyCode: 36 },
    end: { key: "End", code: "End", keyCode: 35 },
    pageup: { key: "PageUp", code: "PageUp", keyCode: 33 },
    pagedown: { key: "PageDown", code: "PageDown", keyCode: 34 }
  };

  function dispatchKeyEvents(target, rawKey) {
    const spec = KEY_SPECS[String(rawKey || "").toLowerCase()] || {
      key: String(rawKey || ""),
      code: String(rawKey || ""),
      keyCode: String(rawKey || "").charCodeAt(0) || 0
    };
    const opts = {
      key: spec.key,
      code: spec.code,
      keyCode: spec.keyCode,
      which: spec.keyCode,
      bubbles: true,
      cancelable: true
    };
    const keydownNotCanceled = target.dispatchEvent(new KeyboardEvent("keydown", opts));
    target.dispatchEvent(new KeyboardEvent("keypress", opts));
    target.dispatchEvent(new KeyboardEvent("keyup", opts));
    return { key: spec.key, code: spec.code, keyCode: spec.keyCode, defaultPrevented: !keydownNotCanceled };
  }

  function pressKey(key, ref, selector) {
    let target = document.activeElement || document.body || document.documentElement;
    if ((ref && ref.length > 0) || (selector && selector.length > 0)) {
      const res = resolveTarget(ref, selector, null, null);
      if (res.error) return JSON.stringify({ ok: false, errorCode: res.error, error: res.message });
      target = res.el;
      if (typeof target.focus === "function") target.focus({ preventScroll: true });
    }
    const spec = dispatchKeyEvents(target, key);
    if (spec.key === "Enter" && !spec.defaultPrevented && target.form && typeof target.form.requestSubmit === "function") {
      target.form.requestSubmit();
    }
    return JSON.stringify({
      ok: true,
      key: spec.key,
      target: target && target.tagName ? target.tagName.toLowerCase() : "document"
    });
  }

  function hover(ref, selector) {
    const res = resolveTarget(ref, selector, null, null);
    if (res.error) return JSON.stringify({ ok: false, errorCode: res.error, error: res.message });
    const el = res.el;
    el.scrollIntoView({ behavior: "instant", block: "center" });
    const rect = el.getBoundingClientRect();
    const win = getWindow(el);
    const opts = { bubbles: true, cancelable: true, view: win, clientX: rect.left + rect.width / 2, clientY: rect.top + rect.height / 2 };
    el.dispatchEvent(new MouseEvent("pointerover", opts));
    el.dispatchEvent(new MouseEvent("mouseover", opts));
    el.dispatchEvent(new MouseEvent("mouseenter", opts));
    return JSON.stringify({ ok: true, tag: el.tagName.toLowerCase(), label: accessibleLabel(el).slice(0, 80) });
  }

  function scroll(direction, amount, ref, selector) {
    const delta = direction === "up" ? -Math.abs(amount || 550) : Math.abs(amount || 550);
    if ((ref && ref.length > 0) || (selector && selector.length > 0)) {
      const res = resolveTarget(ref, selector, null, null);
      if (res.error) return JSON.stringify({ ok: false, errorCode: res.error, error: res.message });
      const el = res.el;
      if (el.scrollHeight > el.clientHeight + 4) {
        el.scrollBy({ top: delta, behavior: "instant" });
        return JSON.stringify({
          ok: true,
          scrollTop: Math.round(el.scrollTop),
          scrollHeight: el.scrollHeight,
          clientHeight: el.clientHeight
        });
      }
      el.scrollIntoView({ behavior: "instant", block: "center" });
      return JSON.stringify({
        ok: true,
        scrolledIntoView: true,
        scrollTop: Math.round(window.scrollY),
        scrollHeight: document.documentElement ? document.documentElement.scrollHeight : 0,
        clientHeight: window.innerHeight
      });
    }
    window.scrollBy({ top: delta, behavior: "instant" });
    return JSON.stringify({
      ok: true,
      scrollTop: Math.round(window.scrollY),
      scrollHeight: document.documentElement ? document.documentElement.scrollHeight : 0,
      clientHeight: window.innerHeight
    });
  }

  async function waitFor(kind, value, timeoutSeconds) {
    const maxMs = Math.max(500, Math.min((timeoutSeconds || 10) * 1000, 30000));
    const start = Date.now();

    function checkMatch() {
      if (kind === "selector") {
        const el = deepQuerySelector(value, document);
        return Boolean(el && isStyleVisible(el) && hasNonZeroBox(el));
      }
      if (kind === "text") {
        const hay = (document.body ? document.body.innerText : "") || "";
        return hay.toLowerCase().includes(String(value || "").toLowerCase());
      }
      return false;
    }

    if (kind === "selector" || kind === "text") {
      try {
        if (checkMatch()) {
          return JSON.stringify({ ok: true, matched: true, kind, value, elapsedMs: Date.now() - start });
        }
      } catch (e) {
        return JSON.stringify({ ok: false, errorCode: "invalid_selector", error: e.message });
      }

      return await new Promise(resolve => {
        let done = false;
        const finish = (matched) => {
          if (done) return;
          done = true;
          observer.disconnect();
          clearInterval(timer);
          clearTimeout(deadline);
          resolve(JSON.stringify({ ok: matched, matched, kind, value, elapsedMs: Date.now() - start, error: matched ? undefined : "Timed out waiting for " + kind + " '" + value + "'." }));
        };
        const probe = () => {
          try { if (checkMatch()) finish(true); } catch (_) {}
        };
        const observer = new MutationObserver(probe);
        if (document.documentElement) {
          observer.observe(document.documentElement, { childList: true, subtree: true, characterData: true, attributes: true });
        }
        const timer = setInterval(probe, 200);
        const deadline = setTimeout(() => finish(false), maxMs);
      });
    }

    // dom_idle: wait for 800ms of DOM quietness within timeout.
    let mutations = 0;
    const observer = new MutationObserver(list => { mutations += list.length; });
    if (document.body) {
      observer.observe(document.body, { childList: true, subtree: true, characterData: true });
    }
    let quietPolls = 0;
    while (Date.now() - start < maxMs) {
      const before = mutations;
      await new Promise(r => setTimeout(r, 250));
      if (mutations === before) {
        quietPolls += 1;
        if (quietPolls >= 3) {
          observer.disconnect();
          return JSON.stringify({ ok: true, matched: true, kind: "dom_idle", elapsedMs: Date.now() - start, mutations });
        }
      } else {
        quietPolls = 0;
      }
    }
    observer.disconnect();
    return JSON.stringify({ ok: true, matched: false, kind: "dom_idle", elapsedMs: Date.now() - start, mutations });
  }

  function serializeValue(val, depth) {
    if (depth > 4) return "[MaxDepth]";
    if (val === null || val === undefined) return null;
    if (typeof val === "string" || typeof val === "number" || typeof val === "boolean") return val;
    if (val instanceof Date) return val.toISOString();
    if (val instanceof Error) return { error: val.message, name: val.name };
    if (val instanceof DOMRect) return { x: val.x, y: val.y, width: val.width, height: val.height };
    if (val instanceof Element) {
      return { tag: val.tagName.toLowerCase(), id: val.id || null, text: collapseSpaces(val.innerText || "").slice(0, 200) };
    }
    if (val instanceof NodeList || Array.isArray(val)) {
      return Array.from(val).slice(0, 50).map(v => serializeValue(v, depth + 1));
    }
    if (typeof val === "object") {
      const out = {};
      const keys = Object.keys(val).slice(0, 50);
      for (const k of keys) out[k] = serializeValue(val[k], depth + 1);
      return out;
    }
    return String(val);
  }

  globalThis.__mhBrowser = {
    snapshot,
    read,
    click,
    type,
    selectOption,
    pressKey,
    hover,
    scroll,
    waitFor,
    serializeValue
  };
})();
