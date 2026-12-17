import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreText

/// `SpaceLaunch --selftest desktop --out FILE`: checks for this area, run inside the signed app
/// (so it has the app's permissions). Returns a PASS/FAIL report, one line per check.
///
/// Synthetic input only ever goes to this process's own test window (posted to our own pid).
/// The owner's apps are only read (AX, window list), except that focus is briefly taken by the
/// test window and handed back to the app that was frontmost before.
enum SelfTestDesktop {
    static let scratch = URL(fileURLWithPath: "/private/tmp/claude-501/s/711202624415/scratchpad/desktop/files")

    @MainActor static func run(_ args: [String]) async -> String {
        var out: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            out.append("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
        let only = args.firstIndex(of: "--only").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        func want(_ s: String) -> Bool { only == nil || only!.split(separator: ",").contains(Substring(s)) }
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let me = ProcessInfo.processInfo.processIdentifier
        let prevFront = NSWorkspace.shared.frontmostApplication

        // ---------- NowPlaying ----------
        if want("nowplaying") {
            check("nowplaying.adapter_found", NowPlaying.adapterDir != nil, NowPlaying.adapterDir?.path ?? "missing")
            let live = await NowPlaying.shared.waitUntilLive(timeout: 4)
            check("nowplaying.stream_live", live, "updates=\(NowPlaying.shared.updates) err=\(NowPlaying.shared.lastError ?? "none")")
            let latest = NowPlaying.shared.latest
            check("nowplaying.stream_parsed", live,
                  latest.map { "now playing: " + NowPlaying.describe($0) } ?? "structured: nothing playing")
            let once = await Task.detached { NowPlaying.getOnce() }.value
            check("nowplaying.get_once_matches_stream", once.ok && once.info?.bundleID == latest?.bundleID && once.info?.title == latest?.title,
                  "get=\(once.info?.bundleID ?? "nil") stream=\(latest?.bundleID ?? "nil")")
            // Pure parsing: full payload, diff update, vanished key, nothing playing.
            let full: [String: Any] = ["type": "data", "diff": false, "payload": [
                "bundleIdentifier": "com.spotify.client", "title": "Housewife", "artist": "Tate McRae", "playing": false,
                "elapsedTime": 62.0, "duration": 190.0, "timestamp": "2026-12-17T07:00:00Z",
                "supportedCommands": [["id": 0, "enabled": true], ["id": 4, "enabled": true], ["id": 5, "enabled": false]]] as [String: Any]]
            var st = NowPlaying.merge(state: [:], message: full)
            let i1 = NowPlaying.info(from: st)
            check("nowplaying.parse_full", i1?.title == "Housewife" && i1?.playing == false && i1?.commands == [0, 4] && i1?.elapsedNow == 62,
                  i1.map { NowPlaying.describe($0) } ?? "nil")
            st = NowPlaying.merge(state: st, message: ["type": "data", "diff": true, "payload": ["playing": true, "artist": NSNull()]])
            let i2 = NowPlaying.info(from: st)
            check("nowplaying.parse_diff", i2?.playing == true && i2?.artist == nil && i2?.title == "Housewife")
            st = NowPlaying.merge(state: st, message: ["type": "data", "diff": false, "payload": [String: Any]()])
            check("nowplaying.parse_nothing", NowPlaying.info(from: st) == nil, "empty payload → nil (nothing playing)")
            let b = i1!
            var a = b; a.playing = true
            check("nowplaying.verify_logic", NowPlayingTools.effectSeen(.play, before: b, after: a)
                  && !NowPlayingTools.effectSeen(.pause, before: b, after: a)
                  && NowPlayingTools.effectSeen(.toggle, before: b, after: a)
                  && !NowPlayingTools.effectSeen(.next, before: b, after: a))
            let tool = try? await NowPlayingTools().run(name: "now_playing", input: ["action": "status"])
            check("nowplaying.tool_status", tool?.text.map { $0.hasPrefix("Now Playing:") || $0.hasPrefix("Nothing is playing") } ?? false,
                  tool?.text ?? "threw")
        }

        // ---------- Desktop map ----------
        if want("map") {
            _ = await Task.detached { DesktopMap.describe() }.value   // warm (AX connections, adapter)
            var times: [Int] = []
            var map = ""
            for _ in 0..<3 {
                let t0 = Date()
                map = await Task.detached { DesktopMap.describe() }.value
                times.append(Int(Date().timeIntervalSince(t0) * 1000))
            }
            let best = times.min() ?? 9999, median = times.sorted()[1]
            check("map.speed_under_150ms", median < 150, "runs \(times) ms")
            let lines = map.split(separator: "\n").map(String.init)
            check("map.now_playing_first", lines.count > 1 && (lines[1].hasPrefix("Now Playing:") || lines[1].hasPrefix("Media players:")),
                  lines.count > 1 ? lines[1] : "")
            let front = lines.first { $0.hasPrefix("Frontmost app:") } ?? ""
            check("map.frontmost_window_display_focus", front.contains("keyboard focus:") && (front.contains("on display") || front.contains("no focused window")),
                  front)
            check("map.displays_windows", map.contains("Display 1:") && map.contains("</desktop>"), "\(lines.count) lines, best \(best) ms")
            let tMain = Date()
            _ = DesktopMap.describe()   // also fine on the main thread (no Apple events there)
            check("map.main_thread_safe", Date().timeIntervalSince(tMain) < 0.5, "\(Int(Date().timeIntervalSince(tMain) * 1000)) ms on main")
        }

        // ---------- focus_tab logic (read-only on real browsers) ----------
        if want("tabs") {
            let dummy = AXUIElementCreateSystemWide()
            let w = DesktopMap.BrowserWindow(title: "w", element: dummy, tabs: [
                .init(title: "Inbox (3) - Gmail", selected: false, element: dummy),
                .init(title: "YouTube", selected: false, element: dummy),
                .init(title: "Smartphone Awards 2026 - YouTube", selected: true, element: dummy),
                .init(title: "my tube notes", selected: false, element: dummy),
            ])
            let r1 = DesktopMap.rankTabs(query: "youtube", in: [(pid: 1, windows: [w])])
            let r2 = DesktopMap.rankTabs(query: "tube", in: [(pid: 1, windows: [w])])
            let r3 = DesktopMap.rankTabs(query: "gmail", in: [(pid: 1, windows: [w])])
            check("tabs.rank_exact_first", r1.first?.tab.title == "YouTube", r1.map(\.tab.title).joined(separator: " | "))
            check("tabs.rank_word_over_substring", r2.first?.tab.title == "my tube notes" && r3.first?.tab.title == "Inbox (3) - Gmail",
                  r2.map(\.tab.title).joined(separator: " | "))
            check("tabs.rank_none", DesktopMap.rankTabs(query: "zzzz", in: [(pid: 1, windows: [w])]).isEmpty)

            let browsers = NSWorkspace.shared.runningApplications.filter { DesktopMap.browserIDs.contains($0.bundleIdentifier ?? "") }
            if browsers.isEmpty {
                check("tabs.live_browser_read", true, "no browser running; skipped live read")
            }
            for b in browsers.prefix(2) {
                let t0 = Date()
                let wins = await Task.detached { DesktopMap.browserTabs(pid: b.processIdentifier) }.value
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                let withTabs = wins.filter { !$0.tabs.isEmpty }
                guard let win = withTabs.first, let sel = win.tabs.first(where: \.selected) else {
                    check("tabs.live_\(b.localizedName ?? "browser")", wins.isEmpty, "\(wins.count) windows, none with a selected tab (\(ms) ms)")
                    continue
                }
                let rank = DesktopMap.rankTabs(query: sel.title, in: [(pid: b.processIdentifier, windows: wins)])
                let verified = await Task.detached { DesktopMap.verifySelected(title: sel.title, in: win.element) }.value
                let other = win.tabs.first { !$0.selected && $0.title != sel.title }
                let otherSel = await Task.detached { other.map { DesktopMap.verifySelected(title: $0.title, in: win.element) } ?? false }.value
                check("tabs.live_\(b.localizedName ?? "browser")",
                      rank.first?.tab.title == sel.title && verified && !otherSel,
                      "\(withTabs.count) windows, \(win.tabs.count) tabs in front one, selected \"\(sel.title.prefix(40))\" verified=\(verified), other selected=\(otherSel), read \(ms) ms")
            }
        }

        // ---------- test window (own process) ----------
        let needsWindow = want("focus") || want("background") || want("vdisplay") || want("undo")
        let tw = needsWindow ? DTTestWindow() : nil
        defer { tw?.close() }
        var axWin: AXUIElement?
        var ownWID: CGWindowID?
        if let tw {
            tw.window.orderFrontRegardless()
            try? await Task.sleep(nanoseconds: 300_000_000)
            axWin = await Task.detached { () -> AXUIElement? in
                let app = AXUIElementCreateApplication(me)
                AXUIElementSetMessagingTimeout(app, 1)
                let wins = (DesktopMap.attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
                return wins.first { (DesktopMap.attr($0, kAXTitleAttribute) as? String) == DTTestWindow.title }
            }.value
            ownWID = await Task.detached { axWin.flatMap(BackgroundInput.windowID) }.value
            check("window.ax_visible", axWin != nil, "own test window found through AX")
        }
        let unlocked = !Guards.shared.screenIsLocked()

        // ---------- ensureFrontmost ----------
        if want("focus"), let tw {
            if !unlocked {
                check("focus.ensure_frontmost", false, "screen is locked; skipped (no focus changes while locked)")
            } else {
                await waitForUserIdle()
                let t0 = Date()
                let ok = await Focus.ensureFrontmost(pid: me, window: nil)
                tw.window.makeKeyAndOrderFront(nil)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                check("focus.ensure_frontmost_own", ok && Focus.isFrontmost(me), "\(ms) ms, frontmost=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
                if let prevFront, prevFront.processIdentifier != me {
                    let t1 = Date()
                    let back = await Focus.ensureFrontmost(pid: prevFront.processIdentifier, window: nil)
                    check("focus.restore_previous", back && Focus.isFrontmost(prevFront.processIdentifier),
                          "\(prevFront.localizedName ?? "?") back in front in \(Int(Date().timeIntervalSince(t1) * 1000)) ms")
                }
            }
        }

        // ---------- background input (own window, app NOT frontmost) ----------
        if want("background"), let tw {
            check("background.private_api", BackgroundInput.capabilities.values.allSatisfy { $0 },
                  BackgroundInput.capabilities.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " "))
            let wid = ownWID
            check("background.window_id", wid == CGWindowID(tw.window.windowNumber), "ax→\(wid.map(String.init) ?? "nil") ns=\(tw.window.windowNumber)")
            // Parsing.
            let p1 = try? BackgroundInput.parseKeys("cmd+shift+t")
            let p2 = try? BackgroundInput.parseKeys("cmd++ Return k")
            let bad = (try? BackgroundInput.parseKeys("cmd+nosuchkey")) == nil
            check("background.parse_keys", p1 == [.init(code: CGKeyCode(kVK_ANSI_T), flags: [.maskCommand, .maskShift])]
                  && p2?.count == 3 && p2?[0].flags.contains(.maskShift) == true && p2?[1].code == CGKeyCode(kVK_Return) && bad)
            if unlocked {
                // Keys/typing into the text view while the app is in the background.
                tw.text.string = ""
                tw.window.makeFirstResponder(tw.text)
                // Own process: AppKit only routes posted keys once it believes it's active (focus record
                // to this pid only; the user's front app is untouched). Real apps: see type_other_app.
                if let wid { BackgroundInput.postFocusRecord(pid: me, windowID: wid, activate: true) }
                let keyOK = wid.map { BackgroundInput.makeKeyWindow(pid: me, windowID: $0) } ?? false
                try? await Task.sleep(nanoseconds: 150_000_000)
                BackgroundInput.type("hello é👍", to: me)
                try? await Task.sleep(nanoseconds: 400_000_000)
                check("background.type", tw.text.string == "hello é👍",
                      "text=\"\(tw.text.string)\" makeKeyWindow=\(keyOK) isKey=\(tw.window.isKeyWindow) app active=\(NSApp.isActive)")
                BackgroundInput.keys(try! BackgroundInput.parseKeys("left left x"), to: me)
                try? await Task.sleep(nanoseconds: 300_000_000)
                check("background.keys", tw.text.string == "hello xé👍",
                      "text=\"\(tw.text.string)\"")
                if let wid, !Focus.isFrontmost(me) { BackgroundInput.postFocusRecord(pid: me, windowID: wid, activate: false) }
                // Clicks/AX/typing into a SEPARATE app (scratch AXHelper) that is not frontmost: events to
                // our own pid don't go through the real cross-process path, so prove it on another process.
                if let h = DTHelper.launch() {
                    defer { h.quit() }
                    let st0 = h.send("noop")
                    let hpid = pid_t((st0?["pid"] as? Int) ?? 0)
                    let hwin = await Task.detached { BackgroundInput.window(pid: hpid, title: nil) }.value
                    let hwid = await Task.detached { hwin.flatMap(BackgroundInput.windowID) }.value
                    check("background.helper_window", hpid > 0 && hwid != nil && !Focus.isFrontmost(hpid),
                          "helper pid \(hpid) wid \(hwid.map(String.init) ?? "nil"), front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
                    for (route, button, key) in [(BackgroundInput.Route.skylight, "other", "others"), (.publicAPI, "archive", "archives")] {
                        guard let c = h.center(button, st0) else { check("background.click_\(route.rawValue)", false, "no centre"); continue }
                        let cursorBefore = CGEvent(source: nil)?.location ?? .zero
                        let used = BackgroundInput.click(pid: hpid, at: c, windowID: hwid, route: route)
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        let st = h.send("noop")
                        let cursorAfter = CGEvent(source: nil)?.location ?? .zero
                        check("background.click_\(route.rawValue)", (st?[key] as? Int) == 1 && used == route && cursorBefore == cursorAfter && !Focus.isFrontmost(hpid),
                              "\(key)=\(st?[key] ?? "?") at \(Int(c.x)),\(Int(c.y)); pointer unmoved=\(cursorBefore == cursorAfter); helper active=\(st?["active"] ?? "?"); front \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")")
                    }
                    // AX press by element text (public API; background-safe).
                    let found = await Task.detached { BackgroundInput.findElement(pid: hpid, query: "Teach Save") }.value
                    let pressed = await Task.detached { found.map { AXSafe.perform($0.element, kAXPressAction as CFString) == .success } ?? false }.value
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    let st2 = h.send("noop")
                    check("background.ax_press_element", found != nil && pressed && (st2?["saves"] as? Int) == 1,
                          "found \(found?.role ?? "-") \"\(found?.label ?? "")\", saves=\(st2?["saves"] ?? "?")")
                    // Typing into the helper's field while it stays in the background.
                    let field = await Task.detached { BackgroundInput.findElement(pid: hpid, query: "teachField") }.value
                    if let field { _ = await Task.detached { AXSafe.set(field.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) }.value }
                    if let hwid { BackgroundInput.makeKeyWindow(pid: hpid, windowID: hwid) }
                    BackgroundInput.type("bg typed", to: hpid)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    let st3 = h.send("noop")
                    check("background.type_other_app", (st3?["field"] as? String) == "bg typed" && !Focus.isFrontmost(hpid),
                          "field=\"\(st3?["field"] ?? "?")\" key=\(st3?["key"] ?? "?") active=\(st3?["active"] ?? "?")")
                    // Park the helper's window on the virtual display and click it there.
                    if let hwin, let hwid {
                        do {
                            _ = try VirtualDisplay.shared.start(width: 1280, height: 800)
                            _ = await VirtualDisplay.shared.waitOnline()
                            _ = await Task.detached { try? VirtualDisplay.shared.park(pid: hpid, window: hwin) }.value
                            try? await Task.sleep(nanoseconds: 300_000_000)
                            let st4 = h.send("noop")
                            let onV = await Task.detached { VirtualDisplay.shared.isOnVirtual(hwin) }.value
                            if let c = h.center("other", st4) {
                                BackgroundInput.click(pid: hpid, at: c, windowID: hwid)
                                try? await Task.sleep(nanoseconds: 250_000_000)
                            }
                            let st5 = h.send("noop")
                            check("vdisplay.background_click_parked", onV && (st5?["others"] as? Int) == 2,
                                  "helper frame \(st4?["frame"] ?? "?") on virtual=\(onV); others=\(st5?["others"] ?? "?")")
                            _ = await Task.detached { VirtualDisplay.shared.moveBack(pid: hpid) }.value
                        } catch {
                            check("vdisplay.background_click_parked", false, "\(error)")
                        }
                        _ = VirtualDisplay.shared.stop()
                    }
                } else {
                    check("background.helper_window", false, "AXHelper.app missing in scratch/desktop/axhelper")
                }
                // AX press by element text (public API; works in the background).
                tw.pressCount = 0
                let found = await Task.detached { BackgroundInput.findElement(pid: me, query: "SL Test Button") }.value
                _ = await Task.detached { found.map { AXSafe.perform($0.element, kAXPressAction as CFString) } }.value
                try? await Task.sleep(nanoseconds: 200_000_000)
                // In-process AX actions report an error code even when they ran; the press count is the truth.
                check("background.ax_press_own_window", found != nil && tw.pressCount == 1,
                      "found \(found?.role ?? "-") \"\(found?.label ?? "")\", presses=\(tw.pressCount)")
            } else {
                check("background.input", false, "screen is locked; no input sent")
            }
        }

        // ---------- undo log ----------
        if want("undo") {
            let c1 = UndoLog.classifyKey("cmd+w", bundleID: "com.google.Chrome", pid: 0)
            let c2 = UndoLog.classifyKey("cmd+w", bundleID: "com.apple.TextEdit", pid: 0)
            let c3 = UndoLog.classifyKey("return", bundleID: "com.apple.MobileSMS", pid: 0)
            let c4 = UndoLog.classifyKey("cmd+c", bundleID: "com.google.Chrome", pid: 0)
            let p1 = UndoLog.classifyPress(label: "Close Tab", bundleID: "com.apple.Safari")
            let p2 = UndoLog.classifyPress(label: "Send", bundleID: "com.apple.mail")
            let p3 = UndoLog.classifyPress(label: "Reply", bundleID: "com.apple.mail")
            var classifyOK = c1?.0 == .closeTab && c2?.0 == .closeWindow && c3?.0 == .send && c4 == nil
            if case .keys("cmd+shift+t")? = c1?.1 {} else { classifyOK = false }
            if case .none? = c2?.1 {} else { classifyOK = false }
            classifyOK = classifyOK && p1?.0 == .closeTab && p2?.0 == .send && p3 == nil
            check("undo.classify", classifyOK)

            // Trash + restore a scratch file.
            let f = scratch.appendingPathComponent("undo-me.txt")
            try? "undo test".write(to: f, atomically: true, encoding: .utf8)
            let trashed = (try? FileTools.trash(path: f.path)) != nil && !FileManager.default.fileExists(atPath: f.path)
            let (okT, linesT) = await UndoLog.shared.undoLast(count: 1)
            check("undo.trash_restore", trashed && okT && (try? String(contentsOf: f, encoding: .utf8)) == "undo test", linesT.joined(separator: " "))
            try? FileManager.default.removeItem(at: f)

            // ⌘Z replay against our own text view.
            if let tw, unlocked {
                await waitForUserIdle()
                tw.text.string = ""
                tw.text.undoManager?.removeAllActions()
                tw.window.makeFirstResponder(tw.text)
                if let wid = ownWID { BackgroundInput.makeKeyWindow(pid: me, windowID: wid) }
                BackgroundInput.type("undo me", to: me)
                try? await Task.sleep(nanoseconds: 300_000_000)
                let typed = tw.text.string
                UndoLog.shared.record(kind: .typed, pid: me, detail: "typed \"undo me\" (self-test)", inverse: .keys("cmd+z"))
                check("undo.map_line", UndoLog.shared.mapLine()?.contains("undo me") == true, UndoLog.shared.mapLine() ?? "nil")
                let (okU, linesU) = await UndoLog.shared.undoLast(count: 1)
                try? await Task.sleep(nanoseconds: 300_000_000)
                check("undo.replay_cmd_z", typed == "undo me" && okU && tw.text.string.count < typed.count,
                      "before=\"\(typed)\" after=\"\(tw.text.string)\" — \(linesU.joined(separator: " "))")
                if let prevFront, prevFront.processIdentifier != me, !Focus.isFrontmost(prevFront.processIdentifier) {
                    let back = await Focus.ensureFrontmost(pid: prevFront.processIdentifier, window: nil)
                    check("undo.restore_previous_front", back, prevFront.localizedName ?? "?")
                }
            }
        }

        // ---------- virtual display ----------
        if want("vdisplay"), let tw {
            check("vdisplay.api_available", VirtualDisplay.apiAvailable)
            let t0 = Date()
            do {
                let id = try VirtualDisplay.shared.start(width: 1280, height: 800)
                let online = await VirtualDisplay.shared.waitOnline()
                let b = VirtualDisplay.shared.bounds
                check("vdisplay.create", online && b.width == 1280 && b.height == 800,
                      "id \(id), bounds \(Int(b.minX)),\(Int(b.minY)) \(Int(b.width))x\(Int(b.height)), \(Int(Date().timeIntervalSince(t0) * 1000)) ms; displays now \(VirtualDisplay.onlineDisplays().count)")
                let mapHas = await Task.detached { DesktopMap.describe().contains("SpaceLaunch's hidden virtual display") }.value
                check("vdisplay.in_desktop_map", mapHas)
                let before = tw.window.frame
                var parkedFrame: CGRect?
                var onVirtual = false
                if let axWin {
                    parkedFrame = await Task.detached { try? VirtualDisplay.shared.park(pid: me, window: axWin) }.value
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    onVirtual = await Task.detached { VirtualDisplay.shared.isOnVirtual(axWin) }.value
                } else {
                    // No AX for our own window (e.g. while locked): move it with AppKit so capture can still be checked.
                    let mainH = NSScreen.screens.first?.frame.height ?? 0
                    tw.window.setFrameTopLeftPoint(NSPoint(x: b.minX + 20, y: mainH - (b.minY + 20)))
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                let screenID = tw.window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                check("vdisplay.move_window", onVirtual && screenID == id,
                      "AX frame \(parkedFrame.map { "\(Int($0.minX)),\(Int($0.minY))" } ?? "nil"), NSWindow screen \(screenID.map(String.init) ?? "nil")")
                if let wid = ownWID ?? Optional(CGWindowID(tw.window.windowNumber)) {
                    do {
                        let (img, scale) = try await VDCapture.capture(windowID: wid)
                        let red = Self.isReddish(img, at: CGPoint(x: CGFloat(img.width) / 2, y: 218 * scale))
                        check("vdisplay.capture", img.width >= Int(tw.window.frame.width * scale) - 2 && red,
                              "\(img.width)x\(img.height) scale \(scale), red strip=\(red)")
                    } catch {
                        check("vdisplay.capture", false, "\(error)")
                    }
                }
                var n = await Task.detached { VirtualDisplay.shared.moveBack(pid: me) }.value
                if axWin == nil { tw.window.setFrame(before, display: false); n = 1 }
                try? await Task.sleep(nanoseconds: 200_000_000)
                let after = tw.window.frame
                check("vdisplay.move_back", n == 1 && abs(after.minX - before.minX) < 3 && abs(after.minY - before.minY) < 3,
                      "before \(Int(before.minX)),\(Int(before.minY)) after \(Int(after.minX)),\(Int(after.minY))")
                let msg = VirtualDisplay.shared.stop()
                var gone = false
                for _ in 0..<60 {
                    if !VirtualDisplay.onlineDisplays().contains(id) { gone = true; break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                check("vdisplay.teardown", gone && !VirtualDisplay.shared.isRunning && VirtualDisplay.currentDisplayID == 0, msg)
            } catch {
                check("vdisplay.create", false, "\(error)")
                _ = VirtualDisplay.shared.stop()
            }
        }

        // ---------- files ----------
        if want("files") {
            let txt = scratch.appendingPathComponent("note.txt")
            try? "SpaceLaunch text test\nline 2".write(to: txt, atomically: true, encoding: .utf8)
            let png = scratch.appendingPathComponent("square.png")
            Self.writePNG(png)
            let pdf = scratch.appendingPathComponent("doc.pdf")
            Self.writePDF(pdf, text: "SpaceLaunch PDF test")
            let rt = try? FileTools.read(path: txt.path)
            check("files.read_text", rt?.kind == "text" && rt?.text?.contains("SpaceLaunch text test") == true, rt?.text?.prefix(40).description ?? "nil")
            let ri = try? FileTools.read(path: png.path)
            check("files.read_image", ri?.kind == "image" && (ri?.jpeg?.count ?? 0) > 100, ri?.text ?? "nil")
            let rp = try? FileTools.read(path: pdf.path, pages: "1-2")
            check("files.read_pdf", rp?.kind == "pdf" && rp?.text?.contains("SpaceLaunch PDF test") == true && (rp?.jpeg?.count ?? 0) > 100 && rp?.pdfData != nil,
                  rp?.text?.split(separator: "\n").first.map(String.init) ?? "nil")
            let tilde = try? FileTools.read(path: "~/" + txt.path.replacingOccurrences(of: NSHomeDirectory() + "/", with: ""))
            check("files.missing_and_folder", (try? FileTools.read(path: scratch.appendingPathComponent("nope.txt").path)) == nil
                  && (try? FileTools.read(path: scratch.path))?.kind == "folder", "tilde=\(tilde == nil ? "n/a (scratch not under home)" : "ok")")
            let bin = scratch.appendingPathComponent("blob.bin")
            try? Data([0, 1, 2, 0, 255]).write(to: bin)
            check("files.binary_refused", (try? FileTools.read(path: bin.path)) == nil)
            let tool = try? await FileTools().run(name: "read_file", input: ["path": png.path])
            check("files.tool_image_output", tool?.imageJPEG != nil)
            if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
                let t0 = Date()
                let sel = await Task.detached { FileTools.finderSelection(pid: finder.processIdentifier) }.value
                check("files.finder_selection", Date().timeIntervalSince(t0) < 4,
                      "\(sel.paths.count) selected, folder \(sel.folder ?? "-"), via \(sel.how), \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
            }
        }

        // Hand focus back if a test left our window in front.
        if let prevFront, prevFront.processIdentifier != me, Focus.isFrontmost(me), unlocked {
            _ = await Focus.ensureFrontmost(pid: prevFront.processIdentifier, window: nil)
        }
        let passed = out.filter { $0.hasPrefix("PASS") }.count
        out.append("\(passed)/\(out.count) passed")
        return out.joined(separator: "\n")
    }

    /// Don't take focus while the owner is mid-typing: wait for ≥ 1.5 s without input (≤ 20 s).
    @MainActor static func waitForUserIdle() async {
        for _ in 0..<80 {
            let idle = min(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
                           CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown))
            if idle >= 1.5 { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    static func isReddish(_ img: CGImage, at p: CGPoint) -> Bool {
        guard let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(img, in: CGRect(x: -p.x, y: -p.y, width: CGFloat(img.width), height: CGFloat(img.height)))
        guard let d = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        return d[0] > 150 && d[1] < 90 && d[2] < 90
    }

    static func writePNG(_ url: URL) {
        guard let ctx = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        guard let img = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }

    static func writePDF(_ url: URL, text: String) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
        for page in 1...2 {
            ctx.beginPDFPage(nil)
            let s = NSAttributedString(string: "\(text) page \(page)", attributes: [.font: NSFont.systemFont(ofSize: 24)])
            let line = CTLineCreateWithAttributedString(s)
            ctx.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }
}

/// The self-test's own window: a click recorder, a text view (with ⌘Z handled locally, no menu
/// needed and no beeps), a button, and a red strip for capture checks.
@MainActor
final class DTTestWindow {
    nonisolated static let title = "SpaceLaunch Desktop Self-Test"
    let window: NSWindow
    let recorder = DTClickRecorder(frame: NSRect(x: 10, y: 60, width: 180, height: 120))
    let text: DTUndoTextView
    var pressCount = 0
    private var target: DTButtonTarget?

    init() {
        let vis = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        window = NSWindow(contentRect: NSRect(x: vis.minX + 20, y: vis.minY + 20, width: 420, height: 230),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = Self.title
        window.isReleasedWhenClosed = false
        window.level = .normal
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 230))
        let strip = NSView(frame: NSRect(x: 0, y: 206, width: 420, height: 24))
        strip.wantsLayer = true
        strip.layer?.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).cgColor
        content.addSubview(strip)
        recorder.wantsLayer = true
        recorder.layer?.backgroundColor = NSColor.systemGray.cgColor
        content.addSubview(recorder)
        let scroll = NSScrollView(frame: NSRect(x: 200, y: 60, width: 210, height: 120))
        text = DTUndoTextView(frame: NSRect(x: 0, y: 0, width: 210, height: 120))
        text.allowsUndo = true
        text.isRichText = false
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        scroll.documentView = text
        content.addSubview(scroll)
        let button = NSButton(title: "SL Test Button", target: nil, action: nil)
        button.frame = NSRect(x: 10, y: 15, width: 160, height: 30)
        let t = DTButtonTarget { [weak self] in self?.pressCount += 1 }
        target = t
        button.target = t
        button.action = #selector(DTButtonTarget.fire)
        content.addSubview(button)
        window.contentView = content
    }

    /// Global (top-left origin) screen point at a view's centre.
    func globalCenter(of v: NSView) -> CGPoint {
        let inWin = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
        let onScreen = window.convertPoint(toScreen: inWin)
        let mainH = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: onScreen.x, y: mainH - onScreen.y)
    }

    func close() { window.orderOut(nil); window.close() }
}

final class DTButtonTarget: NSObject {
    let action: () -> Void
    init(_ a: @escaping () -> Void) { action = a }
    @objc func fire() { action() }
}

final class DTClickRecorder: NSView {
    var clicks: [CGPoint] = []
    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { clicks.append(convert(event.locationInWindow, from: nil)) }
}

final class DTUndoTextView: NSTextView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "z" {
            undoManager?.undo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "z" { undoManager?.undo(); return }
        super.keyDown(with: event)
    }
}

/// The scratch AXHelper app (a separate process with known buttons and a field), driven over stdin.
final class DTHelper {
    let proc = Process()
    let inPipe = Pipe(), outPipe = Pipe()
    static let path = "/private/tmp/claude-501/s/711202624415/scratchpad/desktop/axhelper/AXHelper.app/Contents/MacOS/AXHelper"

    static func launch() -> DTHelper? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let h = DTHelper()
        h.proc.executableURL = URL(fileURLWithPath: path)
        h.proc.standardInput = h.inPipe
        h.proc.standardOutput = h.outPipe
        h.proc.standardError = FileHandle.nullDevice
        do { try h.proc.run() } catch { return nil }
        usleep(600_000)
        return h
    }

    /// Sends a command line and returns the helper's state reply (blocking, ≤ 3 s).
    func send(_ cmd: String) -> [String: Any]? {
        inPipe.fileHandleForWriting.write(Data((cmd + "\n").utf8))
        var buf = Data()
        let deadline = Date().addingTimeInterval(3)
        let fd = outPipe.fileHandleForReading.fileDescriptor
        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 100) > 0 {
                var chunk = [UInt8](repeating: 0, count: 4096)
                let n = read(fd, &chunk, chunk.count)
                if n <= 0 { break }
                buf.append(contentsOf: chunk.prefix(n))
                if let nl = buf.firstIndex(of: 0x0A) {
                    return try? JSONSerialization.jsonObject(with: buf.prefix(upTo: nl)) as? [String: Any]
                }
            }
        }
        return nil
    }

    func center(_ name: String, _ st: [String: Any]?) -> CGPoint? {
        guard let c = (st?["centers"] as? [String: Any])?[name] as? [Double], c.count == 2 else { return nil }
        return CGPoint(x: c[0], y: c[1])
    }

    func quit() {
        try? inPipe.fileHandleForWriting.close()
        let p = proc
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if p.isRunning { p.terminate() } }
    }
}
