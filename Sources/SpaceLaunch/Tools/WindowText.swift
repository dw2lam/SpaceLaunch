import AppKit
import ApplicationServices

/// All the text of one window from the Accessibility tree, including what's scrolled out of view
/// (emails, articles, documents, chats): the "appshot" text, for reading and summarizing without
/// scroll-and-screenshot loops. Synchronous; call it off the main thread.
enum WindowText {
    struct Result {
        var text: String
        var title: String
        var url: String?
        var totalChars: Int
        var truncated: Bool
        var visited: Int
        var budgetHit: Bool
    }

    /// Subtrees that are chrome, not content.
    private static let skipRoles: Set<String> = [
        kAXScrollBarRole, kAXGrowAreaRole, kAXSplitterRole, kAXMenuBarRole, kAXMenuRole, kAXRulerRole, kAXToolbarRole,
        "AXRulerMarker", kAXBusyIndicatorRole, kAXProgressIndicatorRole,
    ]
    private static let attrs: [String] = [
        kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXSubroleAttribute,
    ]

    /// `window`: a specific window element, else the app's focused / main / first window.
    /// `fullText` false clips to what's visible on screen.
    static func read(pid: pid_t, window: AXUIElement? = nil, fullText: Bool = true, maxChars: Int = 20_000,
                     visitCap: Int = 40_000, budget: Double = 4.0) -> Result? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.75)
        guard let win = window ?? bestWindow(appEl) else { return nil }
        let deadline = CFAbsoluteTimeGetCurrent() + budget
        var visited = 0, budgetHit = false
        var chunks: [(text: String, frame: CGRect?, para: Bool)] = []
        var url: String?
        let title = (copy(win, kAXTitleAttribute) as? String) ?? ""
        let screens = AXTools.displayBounds()

        func add(_ s: String, _ frame: CGRect?, para: Bool = false) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            if let last = chunks.last, last.text == t { return }
            chunks.append((t, frame, para))
        }

        func walk(_ el: AXUIElement, depth: Int, clip: [CGRect]) {
            if visited >= visitCap || CFAbsoluteTimeGetCurrent() > deadline { budgetHit = true; return }
            visited += 1
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, attrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
                  let v = raw as? [AnyObject], v.count == attrs.count else { return }
            let role = str(v[0])
            if skipRoles.contains(role) { return }
            let title = str(v[1]), desc = str(v[2])
            var frame: CGRect?
            var p = CGPoint.zero, s = CGSize.zero
            if axPoint(v[4], &p), axSize(v[5], &s) { frame = CGRect(origin: p, size: s) }
            var childClip = clip
            if !fullText, let f = frame, f.width > 0, f.height > 0 {
                if !clip.contains(where: { $0.intersects(f) }) { return }
                if [kAXWindowRole, kAXScrollAreaRole, "AXWebArea"].contains(role) {
                    childClip = clip.compactMap { let r = $0.intersection(f); return r.isNull || r.isEmpty ? nil : r }
                }
            }
            switch role {
            case kAXStaticTextRole:
                let t = valueText(v[3])
                add(t.isEmpty ? (title.isEmpty ? desc : title) : t, frame)
                return // static text children only repeat it
            case kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole, "AXSearchField":
                if (str(v[7])) == kAXSecureTextFieldSubrole { return }
                let t = valueText(v[3])
                if !t.isEmpty { add(t, frame, para: role == kAXTextAreaRole); if role == kAXTextAreaRole { return } }
            case "AXHeading":
                if !title.isEmpty { add("## " + title, frame, para: true); return }
            case kAXImageRole:
                if depth > 0, !desc.isEmpty, desc.count > 2, !["image", "icon"].contains(desc.lowercased()) {
                    add("[image: \(desc)]", frame)
                }
                return
            case "AXWebArea":
                if url == nil { url = (copy(el, kAXURLAttribute) as? URL)?.absoluteString }
            case kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole, kAXCheckBoxRole, kAXRadioButtonRole:
                // Controls: only their own visible text, once.
                if !title.isEmpty { add(title, frame) }
            default:
                break
            }
            guard depth < 60 else { return }
            var kids = (v[6] as? [AXUIElement]) ?? []
            if role == kAXTableRole || role == kAXOutlineRole {
                let rowsAttr = fullText ? kAXRowsAttribute : kAXVisibleRowsAttribute
                if let rows = copy(el, rowsAttr) as? [AXUIElement] { kids = rows }
            }
            for k in kids {
                if budgetHit { return }
                walk(k, depth: depth + 1, clip: childClip)
            }
        }
        walk(win, depth: 0, clip: screens)

        // Join: chunks on the same visual line get a space, others a newline; paragraphs a blank line.
        var out = ""
        var prev: CGRect?
        for c in chunks {
            if out.isEmpty {
                out = c.text
            } else if c.para {
                out += "\n\n" + c.text
            } else if let a = prev, let b = c.frame, a.height > 0, b.height > 0,
                      abs(a.midY - b.midY) < min(a.height, b.height) * 0.6, b.minX >= a.minX {
                out += " " + c.text
            } else {
                out += "\n" + c.text
            }
            prev = c.frame ?? prev
        }
        let total = out.count
        var truncated = false
        if total > maxChars {
            out = String(out.prefix(maxChars))
            truncated = true
        }
        return Result(text: out, title: title, url: url, totalChars: total, truncated: truncated, visited: visited, budgetHit: budgetHit)
    }

    /// Focused, else main, else the first standard window (skips panels and overlays).
    static func bestWindow(_ appEl: AXUIElement) -> AXUIElement? {
        var cands: [AXUIElement] = []
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let v = copy(appEl, attr), CFGetTypeID(v) == AXUIElementGetTypeID() { cands.append(unsafeBitCast(v, to: AXUIElement.self)) }
        }
        cands += (copy(appEl, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        func ok(_ w: AXUIElement, standardOnly: Bool) -> Bool {
            guard (copy(w, kAXRoleAttribute) as? String) == kAXWindowRole else { return false }
            if (copy(w, kAXMinimizedAttribute) as? Bool) == true { return false }
            let sub = (copy(w, kAXSubroleAttribute) as? String) ?? ""
            return !standardOnly || sub == kAXStandardWindowSubrole || sub == kAXDialogSubrole
        }
        return cands.first { ok($0, standardOnly: true) } ?? cands.first { ok($0, standardOnly: false) }
    }

    // MARK: helpers (self-contained; AXTools' are file-private)

    private static func copy(_ el: AXUIElement, _ attr: String) -> AnyObject? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v else { return nil }
        return v
    }

    private static func str(_ v: AnyObject) -> String {
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        return ""
    }

    private static func valueText(_ v: AnyObject) -> String {
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        return ""
    }

    private static func axPoint(_ v: AnyObject, _ out: inout CGPoint) -> Bool {
        guard CFGetTypeID(v) == AXValueGetTypeID() else { return false }
        let av = unsafeBitCast(v, to: AXValue.self)
        return AXValueGetType(av) == .cgPoint && AXValueGetValue(av, .cgPoint, &out)
    }

    private static func axSize(_ v: AnyObject, _ out: inout CGSize) -> Bool {
        guard CFGetTypeID(v) == AXValueGetTypeID() else { return false }
        let av = unsafeBitCast(v, to: AXValue.self)
        return AXValueGetType(av) == .cgSize && AXValueGetValue(av, .cgSize, &out)
    }
}
